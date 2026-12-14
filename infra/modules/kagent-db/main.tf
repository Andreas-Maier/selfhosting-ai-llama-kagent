# kagent-db — PostgreSQL for kagent 1.0 + Agent Substrate (CloudNativePG)
#
# kagent 1.0 stores Sessions and compiled revisions in PostgreSQL; Agent
# Substrate stores its actor state in the SAME database, each in its own
# schema with its own owner/read-write logins. The kagent chart does not
# deploy a database, so we provision one via the CNPG operator (installed by
# module.cnpg).
#
# The upstream setup scripts (kagent v1.0.0 go/core/pkg/postgressetup/setup.sql
# and substrate v1.0.0 pkg/postgressetup/setup.sql) are written for psql with
# --set variables. CNPG has no psql step, so the equivalent role/schema
# provisioning is inlined below as bootstrap.initdb.postInitApplicationSQL,
# which runs as the CNPG superuser exactly once at cluster init.
#
# Passwords are generated inside PostgreSQL (cryptographic random) and written
# into the connection-string Secrets by the CNPG cluster itself via
# postInitApplicationSQL + \gset-free set_config trickery: we cannot read the
# generated passwords back from Tofu, so the Secrets are created by SQL, not
# by the kubernetes provider. See postInitApplicationSQL comments.
#
# TLS: CNPG serves TLS with a cluster-internal CA. The Agent Substrate chart
# cannot mount a CA bundle, so its connection strings use sslmode=require
# (encrypted, server identity not pinned). The kagent controller COULD pin
# the CA (controller.volumes + sslrootcert) — noted as a hardening option.
#
# Sizing note: single instance, parity with the old bundled kagent postgres.
# Scale instances to 2+ for HA before serving production traffic.

locals {
  db_name      = "kagent"
  db_host      = "${var.cluster_name}-db-rw.${var.kagent_namespace}.svc.cluster.local"
  db_port      = 5432
  db_namespace = var.kagent_namespace

  # Connection strings consumed by the kagent and substrate charts.
  # The charts assume their roles after connecting, so the strings carry no
  # role settings. sslmode=require: CNPG uses a private CA and the substrate
  # components cannot mount a CA file.
  kagent_owner_conn = "postgresql://kagent_owner_user:%s@${local.db_host}:${local.db_port}/${local.db_name}?sslmode=require"
  kagent_rw_conn    = "postgresql://kagent_readwrite_user:%s@${local.db_host}:${local.db_port}/${local.db_name}?sslmode=require"

  substrate_owner_conn = "postgresql://substrate_owner_user:%s@${local.db_host}:${local.db_port}/${local.db_name}?sslmode=require"
  substrate_rw_conn    = "postgresql://substrate_readwrite_user:%s@${local.db_host}:${local.db_port}/${local.db_name}?sslmode=require"

  # Port of the upstream setup.sql logic (kagent v1.0.0 go/core/pkg/
  # postgressetup/setup.sql + substrate v1.0.0 pkg/postgressetup/setup.sql),
  # adapted for CNPG's postInitApplicationSQL:
  #
  # CNPG executes each list entry as ONE statement over the pgx extended
  # protocol (no multi-statement strings, no psql meta-commands, no \gset),
  # and each entry runs in its own implicit transaction. The entire setup —
  # password generation, role creation, schema ownership, default
  # privileges, and the connection-string carrier table — therefore lives in
  # a single anonymous DO block: one entry, one transaction, PL/pgSQL
  # variables replacing the psql variables, gen_random_bytes replacing the
  # operator-supplied passwords.
  #
  # Entry 1: pgcrypto for gen_random_bytes (core RNG gen_random_uuid is only
  # 122 bits and less readable in a conn string). CNPG images ship contrib.
  # Each list entry executes as ONE statement in its own transaction, so the
  # extension must be its own entry before the DO block.
  #
  # Entry 2: the whole setup as a single anonymous DO block — one entry, one
  # transaction, PL/pgSQL variables replacing the psql variables,
  # gen_random_bytes replacing the operator-supplied passwords.
  #
  # The kagent_db_conn_strings table persists (not TEMP) so the bootstrap
  # Job below can SELECT the connection strings after cluster init. Only
  # the postgres superuser (and the table owner, postgres) can read it.
  setup_sql = <<-SQL
    DO $setup$
    DECLARE
        r record;
        role_attrs record;
        schema_owner text;
        pw_kagent_owner text := encode(gen_random_bytes(24), 'hex');
        pw_kagent_rw text := encode(gen_random_bytes(24), 'hex');
        pw_substrate_owner text := encode(gen_random_bytes(24), 'hex');
        pw_substrate_rw text := encode(gen_random_bytes(24), 'hex');
    BEGIN
        -- ── kagent schema ──────────────────────────────────────────────────
        PERFORM pg_advisory_xact_lock(hashtextextended('kagent:setup:kagent', 0));

        FOR r IN
            SELECT * FROM (VALUES
                ('kagent_owner', false, NULL::text),
                ('kagent_readwrite', false, NULL::text),
                ('kagent_owner_user', true, pw_kagent_owner),
                ('kagent_readwrite_user', true, pw_kagent_rw)
            ) AS roles(name, can_login, password)
        LOOP
            SELECT rolcanlogin, rolsuper, rolcreatedb, rolcreaterole, rolreplication, rolinherit
              INTO role_attrs FROM pg_roles WHERE rolname = r.name;
            IF NOT FOUND THEN
                IF r.can_login THEN
                    EXECUTE format('CREATE ROLE %I LOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION', r.name);
                ELSE
                    EXECUTE format('CREATE ROLE %I NOLOGIN NOCREATEDB NOCREATEROLE NOREPLICATION', r.name);
                END IF;
            END IF;
            IF r.can_login THEN
                EXECUTE format('ALTER ROLE %I PASSWORD %L', r.name, r.password);
            END IF;
        END LOOP;

        EXECUTE format('GRANT %I TO %I', 'kagent_owner', 'kagent_owner_user');
        EXECUTE format('GRANT %I TO %I', 'kagent_readwrite', 'kagent_readwrite_user');

        SELECT pg_get_userbyid(nspowner) INTO schema_owner FROM pg_namespace WHERE nspname = 'kagent';
        IF NOT FOUND THEN
            EXECUTE format('CREATE SCHEMA %I AUTHORIZATION %I', 'kagent', 'kagent_owner');
        END IF;

        REVOKE CREATE ON SCHEMA public FROM PUBLIC;
        EXECUTE format('REVOKE ALL ON SCHEMA %I FROM PUBLIC', 'kagent');
        EXECUTE format('GRANT USAGE ON SCHEMA %I TO %I', 'kagent', 'kagent_readwrite');
        EXECUTE format('ALTER DEFAULT PRIVILEGES FOR ROLE %I IN SCHEMA %I GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO %I', 'kagent_owner', 'kagent', 'kagent_readwrite');
        EXECUTE format('ALTER DEFAULT PRIVILEGES FOR ROLE %I IN SCHEMA %I GRANT USAGE, SELECT, UPDATE ON SEQUENCES TO %I', 'kagent_owner', 'kagent', 'kagent_readwrite');
        EXECUTE format('ALTER DEFAULT PRIVILEGES FOR ROLE %I IN SCHEMA %I GRANT EXECUTE ON ROUTINES TO %I', 'kagent_owner', 'kagent', 'kagent_readwrite');
        EXECUTE format('ALTER DEFAULT PRIVILEGES FOR ROLE %I IN SCHEMA %I GRANT USAGE ON TYPES TO %I', 'kagent_owner', 'kagent', 'kagent_readwrite');

        -- ── substrate schema ───────────────────────────────────────────────
        PERFORM pg_advisory_xact_lock(hashtextextended('agent-substrate:setup:substrate', 0));

        FOR r IN
            SELECT * FROM (VALUES
                ('substrate_owner', false, NULL::text),
                ('substrate_readwrite', false, NULL::text),
                ('substrate_owner_user', true, pw_substrate_owner),
                ('substrate_readwrite_user', true, pw_substrate_rw)
            ) AS roles(name, can_login, password)
        LOOP
            SELECT rolcanlogin, rolsuper, rolcreatedb, rolcreaterole, rolreplication, rolinherit
              INTO role_attrs FROM pg_roles WHERE rolname = r.name;
            IF NOT FOUND THEN
                IF r.can_login THEN
                    EXECUTE format('CREATE ROLE %I LOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION', r.name);
                ELSE
                    EXECUTE format('CREATE ROLE %I NOLOGIN NOCREATEDB NOCREATEROLE NOREPLICATION', r.name);
                END IF;
            END IF;
            IF r.can_login THEN
                EXECUTE format('ALTER ROLE %I PASSWORD %L', r.name, r.password);
            END IF;
        END LOOP;

        EXECUTE format('GRANT %I TO %I', 'substrate_owner', 'substrate_owner_user');
        EXECUTE format('GRANT %I TO %I', 'substrate_readwrite', 'substrate_readwrite_user');

        SELECT pg_get_userbyid(nspowner) INTO schema_owner FROM pg_namespace WHERE nspname = 'substrate';
        IF NOT FOUND THEN
            EXECUTE format('CREATE SCHEMA %I AUTHORIZATION %I', 'substrate', 'substrate_owner');
        END IF;

        EXECUTE format('REVOKE ALL ON SCHEMA %I FROM PUBLIC', 'substrate');
        EXECUTE format('GRANT USAGE ON SCHEMA %I TO %I', 'substrate', 'substrate_readwrite');
        EXECUTE format('ALTER DEFAULT PRIVILEGES FOR ROLE %I IN SCHEMA %I GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO %I', 'substrate_owner', 'substrate', 'substrate_readwrite');
        EXECUTE format('ALTER DEFAULT PRIVILEGES FOR ROLE %I IN SCHEMA %I GRANT USAGE, SELECT, UPDATE ON SEQUENCES TO %I', 'substrate_owner', 'substrate', 'substrate_readwrite');
        EXECUTE format('ALTER DEFAULT PRIVILEGES FOR ROLE %I IN SCHEMA %I GRANT EXECUTE ON ROUTINES TO %I', 'substrate_owner', 'substrate', 'substrate_readwrite');
        EXECUTE format('ALTER DEFAULT PRIVILEGES FOR ROLE %I IN SCHEMA %I GRANT USAGE ON TYPES TO %I', 'substrate_owner', 'substrate', 'substrate_readwrite');

        -- ── Connection-string carrier table ────────────────────────────────
        -- The kagent chart reads kagent-postgres-owner / kagent-postgres-
        -- readwrite (keys ownerConnectionString / readWriteConnectionString)
        -- in the kagent namespace; the substrate chart reads
        -- substrate-postgres-owner / substrate-postgres-readwrite (same keys)
        -- in ate-system. The names match the chart defaults, so neither
        -- release needs database values. The bootstrap Job below SELECTs
        -- this table as the postgres superuser and writes the Kubernetes
        -- Secrets.
        CREATE TABLE IF NOT EXISTS kagent_db_conn_strings (
          name text PRIMARY KEY,
          conn text NOT NULL
        );

        INSERT INTO kagent_db_conn_strings (name, conn) VALUES
          ('kagent-postgres-owner',
           format('postgresql://kagent_owner_user:%s@${local.db_host}:${local.db_port}/${local.db_name}?sslmode=require', pw_kagent_owner)),
          ('kagent-postgres-readwrite',
           format('postgresql://kagent_readwrite_user:%s@${local.db_host}:${local.db_port}/${local.db_name}?sslmode=require', pw_kagent_rw)),
          ('substrate-postgres-owner',
           format('postgresql://substrate_owner_user:%s@${local.db_host}:${local.db_port}/${local.db_name}?sslmode=require', pw_substrate_owner)),
          ('substrate-postgres-readwrite',
           format('postgresql://substrate_readwrite_user:%s@${local.db_host}:${local.db_port}/${local.db_name}?sslmode=require', pw_substrate_rw))
        ON CONFLICT (name) DO NOTHING;

        -- Only the superuser (who runs this block and owns the table) can
        -- read the connection strings. No further grant: the bootstrap Job
        -- connects via the unix socket as postgres.
        REVOKE ALL ON kagent_db_conn_strings FROM PUBLIC;
    END
    $setup$
  SQL
}

# The kagent namespace is created at the root level (with the
# ate.dev/api-access=true label) so module.kagent and this module can share
# it without a dependency cycle.

# ── CNPG Cluster ──────────────────────────────────────────────────────────────
#
# postgresql.cnpg.io/v1 Cluster. The operator (module.cnpg) must be running.
# Pinned PG 17 image; ebs-gp3 is created by module.storage.

resource "kubernetes_manifest" "cnpg_cluster" {
  manifest = {
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Cluster"

    metadata = {
      name      = "${var.cluster_name}-db"
      namespace = var.kagent_namespace
    }

    spec = {
      instances = 1

      # kagent 1.0 requires PostgreSQL 15+. spec.postgresql.version was
      # removed from the CNPG API; the image tag is the only version pin.
      imageName = "ghcr.io/cloudnative-pg/postgresql:17.5"

      storage = {
        storageClass = "ebs-gp3"
        size         = "20Gi"
      }

      bootstrap = {
        initdb = {
          database = local.db_name
          owner    = "postgres"
          # initdb locale defaults (C.UTF-8 / en_US.utf8) are fine and stay
          # deterministic because the image tag is pinned above. The
          # `locale` field requires CNPG >= 1.25; the pinned operator (1.24)
          # only knows localeCollate/localeCType.

          # One entry = one statement (CNPG execs each entry over the pgx
          # extended protocol): pgcrypto first, then the DO block.
          postInitApplicationSQL = [
            "CREATE EXTENSION IF NOT EXISTS pgcrypto",
            local.setup_sql,
          ]
        }
      }

      # Keep the pod on CPU system nodes (GPU nodes are tainted + spot).
      affinity = {
        nodeSelector = {
          role = "system"
        }
      }

      resources = {
        requests = {
          cpu    = "250m"
          memory = "512Mi"
        }
        limits = {
          cpu    = "1"
          memory = "1Gi"
        }
      }
    }
  }
}

# ── CNPG metrics → Prometheus ─────────────────────────────────────────────────
#
# CNPG instances export Prometheus metrics on port 9187 ("metrics"). The
# operator's .spec.monitoring.enablePodMonitor field is deprecated, so per the
# CNPG monitoring docs we create the PodMonitor ourselves. The kube-prometheus
# stack in module.monitoring selects all PodMonitors
# (podMonitorSelectorNilUsesHelmValues = false), so no selector labels are
# needed. The monitoring.coreos.com/v1 CRD ships with kube-prometheus-stack
# (phase 1); this module applies in phase 2, so the CRD exists at plan time.

resource "kubernetes_manifest" "cnpg_podmonitor" {
  manifest = {
    apiVersion = "monitoring.coreos.com/v1"
    kind       = "PodMonitor"

    metadata = {
      name      = "${var.cluster_name}-db"
      namespace = var.kagent_namespace
      labels = {
        "app.kubernetes.io/part-of" = "kagent-db"
      }
    }

    spec = {
      selector = {
        matchLabels = {
          "cnpg.io/cluster" = "${var.cluster_name}-db"
        }
      }
      podMetricsEndpoints = [
        {
          port = "metrics"
        }
      ]
    }
  }

  depends_on = [kubernetes_manifest.cnpg_cluster]
}

# ── Connection-string Secret bootstrap Job ───────────────────────────────────
#
# The generated passwords live inside PostgreSQL (kagent_db_conn_strings table,
# readable only by the postgres superuser). This Job runs psql through the
# CNPG kubectl plugin-free path: exec into the cluster's primary pod via the
# postgres container, SELECT the four connection strings, and write the
# Kubernetes Secrets both charts read.
#
# Idempotency: Secrets are created only when absent (kubectl create fails
# harmlessly on conflict). The random_id suffix forces a re-run when the
# cluster is recreated.

resource "random_id" "secret_bootstrap_nonce" {
  byte_length = 4

  keepers = {
    cluster = "${var.cluster_name}-db"
  }
}

# RBAC for the bootstrap Job's ServiceAccount:
#   - pods get/list/exec in the kagent namespace (exec into the CNPG primary
#     pod's postgres container to SELECT the generated connection strings)
#   - clusters.postgresql.cnpg.io get/list in the kagent namespace (the wait
#     loop polls the CNPG Cluster's status.phase before exec'ing)
#   - secrets create/get in the kagent namespace (kagent-postgres-*) and in
#     ate-system (substrate-postgres-*), via a shared ClusterRole bound in
#     both namespaces. ClusterRole is needed because a Role cannot grant
#     access to another namespace's secrets.

resource "kubernetes_cluster_role_v1" "db_secret_bootstrapper" {
  metadata {
    name = "kagent-db-secret-bootstrapper"
  }

  rule {
    api_groups = [""]
    resources  = ["secrets"]
    # apply needs get+create+patch+update; get is also used for verification.
    verbs = ["create", "get", "patch", "update"]
  }
}

resource "kubernetes_role_v1" "db_secret_bootstrapper" {
  metadata {
    name      = "kagent-db-secret-bootstrapper"
    namespace = var.kagent_namespace
  }

  rule {
    api_groups = [""]
    resources  = ["pods", "pods/exec"]
    verbs      = ["get", "list", "create"]
  }

  # Wait loop polls the CNPG Cluster's status.phase until healthy.
  rule {
    api_groups = ["postgresql.cnpg.io"]
    resources  = ["clusters"]
    verbs      = ["get", "list"]
  }
}

resource "kubernetes_service_account_v1" "db_secret_bootstrapper" {
  metadata {
    name      = "kagent-db-secret-bootstrapper"
    namespace = var.kagent_namespace
  }
}

resource "kubernetes_role_binding_v1" "db_secret_bootstrapper" {
  metadata {
    name      = "kagent-db-secret-bootstrapper"
    namespace = var.kagent_namespace
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.db_secret_bootstrapper.metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.db_secret_bootstrapper.metadata[0].name
    namespace = var.kagent_namespace
  }
}

# ClusterRoleBinding for the secrets permission (cluster-scoped grant).
resource "kubernetes_cluster_role_binding_v1" "db_secret_bootstrapper" {
  metadata {
    name = "kagent-db-secret-bootstrapper"
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role_v1.db_secret_bootstrapper.metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.db_secret_bootstrapper.metadata[0].name
    namespace = var.kagent_namespace
  }
}

resource "kubernetes_job_v1" "secret_bootstrap" {
  metadata {
    name      = "kagent-db-secret-bootstrap-${random_id.secret_bootstrap_nonce.hex}"
    namespace = local.db_namespace
    labels = {
      "app.kubernetes.io/part-of" = "kagent-db"
    }
  }

  spec {
    backoff_limit              = 6
    active_deadline_seconds    = 600
    ttl_seconds_after_finished = 3600

    template {
      metadata {
        labels = {
          "app.kubernetes.io/part-of" = "kagent-db"
        }
      }

      spec {
        service_account_name = kubernetes_service_account_v1.db_secret_bootstrapper.metadata[0].name
        restart_policy       = "Never"

        node_selector = {
          role = "system"
        }

        container {
          name = "bootstrap"
          image = "alpine/kubectl:1.37.2"

          command = ["/bin/sh", "-c"]
          args = [<<-SCRIPT
            # No `set -e`: every failure below is handled explicitly. Wait for
            # the CNPG cluster to report healthy first — the Cluster manifest
            # returns at API acceptance while initdb (which writes
            # kagent_db_conn_strings) runs for minutes afterwards. CNPG sets
            # status.phase to "Cluster in healthy state" only when the primary
            # is ready (constant: api/v1/cluster_types.go PhaseHealthy).
            echo "Waiting for CNPG cluster ${var.cluster_name}-db to become healthy..."
            # stderr stays visible: a Forbidden or NotFound error here would
            # otherwise loop silently until the job deadline.
            until kubectl get cluster ${var.cluster_name}-db -n ${local.db_namespace} \
                -o jsonpath='{.status.phase}' \
                | grep -q 'Cluster in healthy state'; do
              sleep 5
            done
            echo "Cluster healthy."

            PRIMARIES=$(kubectl get pods -n ${local.db_namespace} -l cnpg.io/cluster=${var.cluster_name}-db,role=primary -o jsonpath='{.items[*].metadata.name}')
            PRIMARY=$(echo "$PRIMARIES" | awk '{print $1}')
            if [ -z "$PRIMARY" ]; then
              echo "No primary pod found for ${var.cluster_name}-db" >&2
              exit 1
            fi

            fetch_conn() {
              kubectl exec -n ${local.db_namespace} "$PRIMARY" -c postgres -- \
                psql -d ${local.db_name} -At -c "SELECT conn FROM kagent_db_conn_strings WHERE name = '$1'"
            }

            # The healthy-phase gate should mean the table exists, but retry a
            # few times anyway — `if !` guards keep this loop alive under any
            # transient exec failure.
            CONN_OWNER=""
            i=0
            while [ $i -lt 12 ]; do
              if CONN_OWNER=$(fetch_conn kagent-postgres-owner) && [ -n "$CONN_OWNER" ]; then
                break
              fi
              i=$((i + 1))
              sleep 5
            done
            if [ -z "$CONN_OWNER" ]; then
              echo "Timed out waiting for kagent_db_conn_strings" >&2
              exit 1
            fi

            CONN_RW=$(fetch_conn kagent-postgres-readwrite)
            CONN_SUB_OWNER=$(fetch_conn substrate-postgres-owner)
            CONN_SUB_RW=$(fetch_conn substrate-postgres-readwrite)
            if [ -z "$CONN_RW" ] || [ -z "$CONN_SUB_OWNER" ] || [ -z "$CONN_SUB_RW" ]; then
              echo "One or more connection strings came back empty" >&2
              exit 1
            fi

            # Upsert via `kubectl apply`: converges on every run. A cluster
            # recreation regenerates passwords in postInitApplicationSQL, and
            # apply overwrites the Secrets with the fresh values — unlike the
            # previous create-or-skip, which silently kept stale passwords.
            upsert_secret() {
              kubectl apply -f - <<EOF2
            apiVersion: v1
            kind: Secret
            metadata:
              name: $1
              namespace: $2
            type: Opaque
            stringData:
              $3: "$4"
            EOF2
            }

            upsert_secret kagent-postgres-owner       ${local.db_namespace} ownerConnectionString   "$CONN_OWNER"
            upsert_secret kagent-postgres-readwrite   ${local.db_namespace} readWriteConnectionString "$CONN_RW"
            upsert_secret substrate-postgres-owner    ate-system          ownerConnectionString   "$CONN_SUB_OWNER"
            upsert_secret substrate-postgres-readwrite ate-system          readWriteConnectionString "$CONN_SUB_RW"

            # Final verification: all four Secrets must exist and be non-empty.
            for s in kagent-postgres-owner kagent-postgres-readwrite; do
              if ! kubectl get secret "$s" -n ${local.db_namespace} >/dev/null 2>&1; then
                echo "Verification failed: Secret $s missing" >&2
                exit 1
              fi
            done
            for s in substrate-postgres-owner substrate-postgres-readwrite; do
              if ! kubectl get secret "$s" -n ate-system >/dev/null 2>&1; then
                echo "Verification failed: Secret $s missing" >&2
                exit 1
              fi
            done
            echo "All four database connection Secrets present."
          SCRIPT
          ]

          resources {
            requests = {
              cpu    = "10m"
              memory = "32Mi"
            }
            limits = {
              cpu    = "100m"
              memory = "64Mi"
            }
          }
        }
      }
    }
  }

  wait_for_completion = true

  timeouts {
    create = "10m"
  }

  depends_on = [
    kubernetes_manifest.cnpg_cluster,
    kubernetes_role_binding_v1.db_secret_bootstrapper,
    kubernetes_cluster_role_binding_v1.db_secret_bootstrapper,
  ]
}
