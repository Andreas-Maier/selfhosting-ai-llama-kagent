# kagent 1.0 — Kubernetes-native AI agent framework + Agent Substrate
#
# kagent 1.0 runs every agent on Agent Substrate, so an installation sets up
# two systems in this cluster:
#   1. Agent Substrate (ate-system) — sandboxed compute, snapshots, identity,
#      egress gateway. Four Helm releases: substrate-crds, substrate-podcert,
#      substrate-atelet, substrate.
#   2. kagent (kagent namespace) — kagent-crds + kagent charts: controller,
#      UI, kagent-tool-server, WorkerPool.
#
# Database: module.kagent-db provisions a CNPG PostgreSQL cluster and the
# kagent-postgres-{owner,readwrite} / substrate-postgres-{owner,readwrite}
# connection Secrets. Both charts read those Secret names by default.
#
# Namespaces (kagent, ate-system, podcertificate-controller-system) are
# created at the root level so module.kagent-db and this module can share
# them without a module dependency cycle.
#
# Deployment order (enforced via depends_on):
#   kagent-crds / substrate-crds -> identity pools -> substrate-podcert ->
#   substrate-atelet -> substrate -> kagent -> Ingress
#
# The identity bootstrap (signer pools, API authentication) must complete
# before substrate-podcert, substrate-atelet and substrate install: the
# podcert controller pod mounts the signer-pool Secrets in a projected
# ca-state volume and stays in ContainerCreating until the pools exist.
#
# All kagent components run on CPU system nodes. Agent Workers also land on
# system nodes; GPU nodes stay reserved for llama-server inference.

# ── CRD charts ────────────────────────────────────────────────────────────────

resource "helm_release" "kagent_crds" {
  name             = "kagent-crds"
  repository       = "oci://ghcr.io/kagent-dev/kagent/helm"
  chart            = "kagent-crds"
  version          = "1.0.1"
  namespace        = var.kagent_namespace
  create_namespace = false # root-level kubernetes_namespace_v1 owns it
  cleanup_on_fail  = true  # LOW-05

  wait    = true
  timeout = 120
}

resource "helm_release" "substrate_crds" {
  name             = "substrate-crds"
  repository       = "oci://ghcr.io/kagent-dev/substrate/helm"
  chart            = "substrate-crds"
  version          = "1.0.1"
  namespace        = "ate-system"
  create_namespace = false # root-level kubernetes_namespace_v1 owns it
  cleanup_on_fail  = true

  wait    = true
  timeout = 120
}

# ── API key secret ───────────────────────────────────────────────────────────
#
# kagent's ModelConfig schema requires an apiKeySecretRef even when the backend
# (llama-server) does not enforce authentication. A placeholder value satisfies
# the schema validation. If you later pass --api-key to llama-server, update
# this secret with the real key — no other IaC changes are needed.

resource "kubernetes_secret_v1" "kagent_openai" {
  metadata {
    name      = "kagent-openai"
    namespace = var.kagent_namespace
  }

  data = {
    OPENAI_API_KEY = "llama-server-no-auth"
  }

  type = "Opaque"
}

# ── rustfs credentials secret (bundled snapshot object store) ────────────────
#
# The substrate chart's bundled rustfs object store uses published default
# credentials (rustfsadmin/rustfsadmin). The substrate-atelet release reads its
# S3 client credentials from this Secret.

resource "kubernetes_secret_v1" "rustfs_credentials" {
  metadata {
    name      = "kagent-rustfs-credentials"
    namespace = "ate-system"
  }

  data = {
    AWS_ACCESS_KEY_ID     = "rustfsadmin"
    AWS_SECRET_ACCESS_KEY = "rustfsadmin"
  }

  type = "Opaque"
}

# ── Agent Substrate PodCertificate controller ─────────────────────────────────
#
# Signs the certificates that substrate components present to each other.
# Runs AFTER the identity bootstrap: the controller pod mounts the CA pool
# Secrets in its ca-state projected volume and cannot start without them
# (make-ca-pool only talks to the API server, not to this controller).

resource "helm_release" "substrate_podcert" {
  name            = "substrate-podcert"
  repository      = "oci://ghcr.io/kagent-dev/substrate/helm"
  chart           = "substrate-podcert"
  version         = "1.0.1"
  namespace       = "podcertificate-controller-system"
  cleanup_on_fail = true

  wait    = true
  timeout = 300

  depends_on = [
    helm_release.substrate_crds,
    var.podcert_namespace, # root-level namespace resource
    null_resource.substrate_identity_bootstrap, # pod mounts the pool Secrets
  ]
}

# ── Identity material bootstrap (signer pools, API authentication) ───────────
#
# Agent Substrate authenticates its components with mTLS. The CA and JWT pools
# are written to Kubernetes Secrets by the kubectl-ate plugin; no Helm chart
# creates them. make-ca-pool / make-jwt-pool fail when the pool Secret already
# exists, so the script guards each creation with a get-then-create check and
# the resource only re-runs when its inputs change.
#
# The ate-api-authentication ConfigMap configures the substrate API server to
# accept Kubernetes ServiceAccount tokens. EKS advertises an EXTERNAL issuer
# (https://oidc.eks.<region>.amazonaws.com/...), so the jwtProviders entry
# omits certificateAuthorityFile/discoveryTokenFile — setting those against an
# external issuer breaks the TLS handshake.

locals {
  # signer pools in podcertificate-controller-system
  podcert_pools = ["service-dns-ca-pool", "postgres-ca-pool", "pod-identity-ca-pool"]
  # signer pools in ate-system
  ate_pools = ["actor-id-jwt-pool", "actor-id-ca-pool", "egress-mitm-ca-pool"]
}

resource "null_resource" "substrate_identity_bootstrap" {
  triggers = {
    issuer = var.cluster_oidc_issuer_url
    # Re-run when the CRD release changes. (Cannot depend on atelet/substrate
    # releases here — they depend on this bootstrap, so a trigger on them
    # would be a dependency cycle.)
    substrate_crds_revision = helm_release.substrate_crds.metadata[0].revision
  }

  provisioner "local-exec" {
    command = <<-CMD
      set -e
      PLUG="$(mktemp -d)/kubectl-ate"
      ARCH="$(uname -m | sed 's/x86_64/amd64/; s/aarch64/arm64/')"
      curl -fsSL -o "$PLUG" \
        "https://github.com/kagent-dev/substrate/releases/download/v1.0.0/kubectl-ate-$(uname -s | tr '[:upper:]' '[:lower:]')-$ARCH"
      chmod +x "$PLUG"
      KATE() { "$PLUG" "$@"; }

      POOL_NS="podcertificate-controller-system"
      for pool in ${join(" ", local.podcert_pools)}; do
        if ! kubectl get secret "$pool" -n "$POOL_NS" >/dev/null 2>&1; then
          KATE admin make-ca-pool --ca-id=1 --key-type=ED25519 \
            --name="$pool" --secret-namespace="$POOL_NS"
        fi
      done

      ATE_NS="ate-system"
      if ! kubectl get secret actor-id-jwt-pool -n "$ATE_NS" >/dev/null 2>&1; then
        KATE admin make-jwt-pool --key-id=1 \
          --name=actor-id-jwt-pool --secret-namespace="$ATE_NS"
      fi
      for pool in actor-id-ca-pool egress-mitm-ca-pool; do
        if ! kubectl get secret "$pool" -n "$ATE_NS" >/dev/null 2>&1; then
          KATE admin make-ca-pool --ca-id=1 --key-type=ED25519 \
            --name="$pool" --secret-namespace="$ATE_NS"
        fi
      done

      # Egress MITM pool signs the gateway's outbound TLS; the docs use
      # ECDSAP256 for this one (same command, different key type), but the
      # generic ED25519 call above matches what kagent install creates.
      # If a rotation is ever needed: delete the Secret, re-run.

      # actor-id-ca-certs: root cert the substrate API server verifies actor
      # JWTs against, extracted from the actor-id-ca-pool Secret.
      if ! kubectl get secret actor-id-ca-certs -n "$ATE_NS" >/dev/null 2>&1; then
        actor_id_ca_root="$(kubectl get secret actor-id-ca-pool -n "$ATE_NS" \
          -o jsonpath='{.data.pool}' | base64 --decode \
          | jq -r '.CAs[0].RootCertificateDER' | base64 --decode \
          | openssl x509 -inform der -outform pem)"
        kubectl create secret generic actor-id-ca-certs -n "$ATE_NS" \
          --from-literal=ca.crt="$actor_id_ca_root"
      fi

      # API authentication: accept ServiceAccount tokens from the cluster's
      # own issuer. EKS issuer is external, so no certificateAuthorityFile /
      # discoveryTokenFile entries.
      APICFG="jwtProviders:
      - name: kubernetes
        issuer: ${var.cluster_oidc_issuer_url}
        audiences: [api.ate-system.svc]"
      if ! kubectl get configmap ate-api-authentication -n "$ATE_NS" >/dev/null 2>&1; then
        kubectl create configmap ate-api-authentication -n "$ATE_NS" \
          --from-literal=authentication.yaml="$APICFG"
      fi
    CMD
  }

  depends_on = [
    helm_release.substrate_crds,
  ]
}

# ── Agent Substrate atelet (node agent) ────────────────────────────────────────
#
# Runs the atelet DaemonSet that starts Workers on each node. Reads the bundled
# object store's endpoint/credentials from values. The preview gates must match
# the substrate release (kagent 1.0 install guide: "the preview value must
# match the preview value of the substrate release").
#
# Runs AFTER the identity bootstrap: atelet pods mount the signer-pool Secrets
# and stay in ContainerCreating until the pools exist, which would deadlock a
# wait=true release.

resource "helm_release" "substrate_atelet" {
  name            = "substrate-atelet"
  repository      = "oci://ghcr.io/kagent-dev/substrate/helm"
  chart           = "substrate-atelet"
  version         = "1.0.1"
  namespace       = "ate-system"
  cleanup_on_fail = true

  values = [
    yamlencode({
      objectStore = {
        backend           = "s3"
        endpoint          = "http://rustfs.ate-system.svc:9000"
        region            = "us-east-1"
        pathStyle         = true
        credentialsSecret = "kagent-rustfs-credentials"
      }
      preview = ["PerTemplateSnapshotLocation", "GoldenEgressPolicy"]
    })
  ]

  wait    = true
  timeout = 600

  depends_on = [
    helm_release.substrate_crds,
    kubernetes_secret_v1.rustfs_credentials,
    null_resource.substrate_identity_bootstrap,
  ]
}

# ── Agent Substrate control plane + data plane ────────────────────────────────
#
# Values (from the kagent 1.0 Helm installation guide):
#   - atelet.enabled=false: atelet runs in its own release above.
#   - preview gates: PerTemplateSnapshotLocation (per-Harness snapshot
#     locations) and GoldenEgressPolicy (per-agent egress for the golden
#     snapshot actor). Both must match the substrate-atelet release, which
#     sets the same gates.
#   - ateApi.authorization.bootstrapOwners: grant the kagent controller and
#     the ate-client ServiceAccount owner access to the substrate API.
#     Without the controller entry every Agent reports
#     RuntimePreparationFailed (PermissionDenied).
#   - atenetRouter.ingressAllowedSPIFFEIDs: admit the kagent controller's
#     SPIFFE identity so it can route A2A traffic to agents.
#   - credentialProvider.namespacePolicies: let the kagent atespace read
#     Secrets in the kagent namespace (ModelConfig API keys, MCP headers).

resource "helm_release" "substrate" {
  name            = "substrate"
  repository      = "oci://ghcr.io/kagent-dev/substrate/helm"
  chart           = "substrate"
  version         = "1.0.1"
  namespace       = "ate-system"
  cleanup_on_fail = true

  values = [
    yamlencode({
      atelet = {
        enabled = false
      }
      preview = ["PerTemplateSnapshotLocation", "GoldenEgressPolicy"]
      ateApi = {
        authorization = {
          bootstrapOwners = [
            "spiffe://cluster.local/ns/kagent/sa/kagent-controller",
            "system:serviceaccount:ate-system:ate-client",
          ]
        }
      }
      atenetRouter = {
        ingressAllowedSPIFFEIDs = [
          "spiffe://cluster.local/ns/kagent/sa/kagent-controller",
        ]
      }
      credentialProvider = {
        namespacePolicies = [
          {
            atespace          = var.kagent_namespace
            allowedNamespaces = [var.kagent_namespace]
          }
        ]
      }
    })
  ]

  wait    = true
  timeout = 600

  depends_on = [
    helm_release.substrate_atelet,
    null_resource.substrate_identity_bootstrap,
  ]
}

# ── kagent control plane ──────────────────────────────────────────────────────

resource "helm_release" "kagent" {
  name            = "kagent"
  repository      = "oci://ghcr.io/kagent-dev/kagent/helm"
  chart           = "kagent"
  version         = "1.0.1"
  namespace       = var.kagent_namespace
  cleanup_on_fail = true # LOW-05

  wait    = true
  timeout = 600

  values = [
    yamlencode({
      # ── Model provider: llama-server via its OpenAI-compatible API ─────────
      # The chart renders default-model-config (ModelConfig) from these
      # values; agents reference it as modelConfig.name: default-model-config.
      providers = {
        default = "openAI"

        openAI = {
          provider        = "OpenAI"
          model           = var.llm_model
          apiKeySecretRef = "kagent-openai"
          apiKeySecretKey = "OPENAI_API_KEY"
          config = {
            # llama-server serves /v1/chat/completions, /v1/models, /health
            # on port 8080. The model matches the --alias passed to
            # llama-server (qwen3.8-27b by default).
            baseUrl = var.llm_base_url
          }
        }
      }

      # ── Controller ────────────────────────────────────────────────────────
      controller = {
        # Mount the client certificates the controller presents to the
        # substrate API server + the trust bundle for the router endpoint.
        substrateClientCertificate = {
          enabled = true
        }
        nodeSelector = { role = "system" }
        resources = {
          requests = { cpu = "250m", memory = "256Mi" }
          limits   = { cpu = "1", memory = "1Gi" }
        }

        # ── Controller metrics → Prometheus (fix 13) ────────────────────────
        # Exposes the controller's /metrics (secure serving on 8443 by
        # default via config.metrics) and lets the chart render a
        # ServiceMonitor. The chart derives scheme/bearer token/TLS from the
        # secure-serving config, and binds <fullname>-metrics-reader to the
        # named Prometheus ServiceAccount so the authenticated scrape is
        # authorized. kube-prometheus-stack's Prometheus SA is
        # <release>-prometheus in the monitoring namespace; the stack selects
        # all ServiceMonitors (serviceMonitorSelectorNilUsesHelmValues=false).
        metrics = {
          enabled = true
          serviceMonitor = {
            enabled = true
            prometheusServiceAccount = {
              name      = "kube-prometheus-stack-prometheus"
              namespace = "monitoring"
            }
          }
        }
      }

      # grpcurl reflection for the controller gRPC API (debug + verification).
      config = {
        server = {
          grpcReflection = true
        }
      }

      # ── WorkerPool: sandboxed compute for agent Actors ─────────────────────
      substrateWorkerPool = {
        create       = true
        name         = "kagent-default"
        sandboxClass = "gvisor"
        workerImage  = "ghcr.io/kagent-dev/substrate/ateworker-gvisor:v1.0.0"
        template = {
          nodeSelector = { role = "system" }
          resources = {
            requests = { cpu = "500m", memory = "1Gi" }
            limits   = { cpu = "2", memory = "4Gi" }
          }
        }
      }

      # ── kagent-tools subchart (MCP tool server) ────────────────────────────
      # Register only the providers the SRE agents use: kubernetes (read +
      # gated writes) and prometheus (direct PromQL; replaces the removed
      # grafana-mcp subchart). No --read-only and no rbac.readOnly: the
      # agents need k8s write tools (k8s_scale, k8s_delete_resource, ...).
      # shell/helm/istio/cilium/argo/kubescape stay unregistered.
      "kagent-tools" = {
        enabled      = true
        nodeSelector = { role = "system" }
        tools = {
          enabledTools = ["k8s", "prometheus"]
          # Disable the streamable-HTTP session reaper (default 30m idle TTL).
          # The reaper racing the controller's 5-min tool-discovery refresh
          # kills live MCP sessions ("session not found"); the sandbox
          # runtime's one-shot MCP connect at actor startup then fails and
          # CreateToolsets silently drops the whole k8s/prometheus toolset,
          # leaving agents with only the 7 builtin tools.
          args = ["--session-idle-ttl=0"]
        }
        # Two replicas: the tool server is on the path of every agent tool
        # call — a single replica is a SPOF. Spreads across the two system
        # nodes via the nodeSelector.
        replicaCount = 2
        resources = {
          requests = { cpu = "50m", memory = "128Mi" }
          limits   = { cpu = "200m", memory = "256Mi" }
        }
      }

      # ── UI ────────────────────────────────────────────────────────────────
      ui = {
        nodeSelector = { role = "system" }
      }
    })
  ]

  depends_on = [
    helm_release.kagent_crds,
    helm_release.substrate,
    kubernetes_secret_v1.kagent_openai,
  ]
}

# ── kagent UI Ingress ─────────────────────────────────────────────────────────
#
# The AWS Load Balancer Controller watches for Ingress objects with
# ingressClassName: alb and provisions an ALB automatically.
# LOW-03: The ALB hostname is surfaced via outputs.tf from the ingress status.

resource "kubernetes_ingress_v1" "kagent_ui" {
  metadata {
    name      = "kagent-ui"
    namespace = var.kagent_namespace

    annotations = {
      "alb.ingress.kubernetes.io/scheme"           = "internet-facing"
      "alb.ingress.kubernetes.io/target-type"      = "ip"
      "alb.ingress.kubernetes.io/listen-ports"     = jsonencode([{ HTTP = 80 }])
      "alb.ingress.kubernetes.io/healthcheck-path" = "/"
    }
  }

  spec {
    ingress_class_name = "alb"

    rule {
      http {
        path {
          path      = "/"
          path_type = "Prefix"

          backend {
            service {
              name = "kagent-ui"
              port {
                number = 8080
              }
            }
          }
        }
      }
    }
  }

  depends_on = [helm_release.kagent]
}
