# sre-agents — dual-loop autonomous SRE system for kagent 1.0
#
# kagent 1.0 resource model: the 0.10.x single Agent resource is replaced by
#   - Harness        — runtime + infrastructure (WorkerPool, snapshots)
#   - AgentTemplate  — behavior (model, system prompt, tool bindings)
#   - Agent          — pairs one AgentTemplate with one Harness
# All under api.kagent.dev/v1alpha3. A2A is always on; callers address the
# Agent at /agents/{namespace}/{name} on the controller (port 8083).
#
# Resources created:
#   - ConfigMap/sre-agent-prompts      — system prompts for both agents
#   - ConfigMap/sre-optimizer-task     — periodic task text for the CronJob
#   - Harness/sre-harness              — shared runtime for both agents
#   - AgentTemplate/sre-reactive       — Loop A: alert-driven remediation
#   - AgentTemplate/sre-optimizer      — Loop B: metrics-based optimization
#   - Agent/sre-reactive-agent         — pairs reactive template + harness
#   - Agent/sre-optimizer-agent        — pairs optimizer template + harness
#   - Deployment/am-kagent-bridge      — Alertmanager → A2A 1.0 webhook bridge
#   - Service/am-kagent-bridge         — ClusterIP for Alertmanager to reach bridge
#   - ServiceAccount/am-kagent-bridge  — SA for the bridge pod (no K8s RBAC needed)
#   - CronJob/sre-optimizer-nightly    — triggers sre-optimizer-agent every 30 min (demo cadence)
#   - ServiceAccount/sre-optimizer-invoker — SA for CronJob pod (no K8s RBAC needed)
#
# Tool approval model: 1.0 tool bindings gate per BINDING (requireApproval:
# true pauses before every call of every tool in that binding), replacing the
# 0.10.x per-tool requireApproval lists. Each agent therefore declares two to
# three bindings against kagent-tool-server: read-only diagnostics (ungated),
# autonomous scale (reactive only, ungated), and HITL-gated writes.

locals {
  blacklist_str = join(", ", var.system_namespace_blacklist)
}

# ── Shared prompt fragments ───────────────────────────────────────────────────

resource "kubernetes_config_map_v1" "sre_agent_prompts" {
  metadata {
    name      = "sre-agent-prompts"
    namespace = var.kagent_namespace
    labels = {
      "app.kubernetes.io/part-of" = "kagent-sre"
    }
  }

  data = {
    # ── sre-reactive system prompt ─────────────────────────────────────────
    reactive = <<-PROMPT
      SRE Reactive Agent — autonomous first-responder for Kubernetes incidents
      detected by Prometheus Alertmanager.

      ## Input contract
      Every task begins with a structured block starting with
      "ALERTMANAGER ALERT (autonomous handling requested)". Fields:
        alertname, severity, namespace, pod, deployment, container,
        starts_at, summary, playbook, generatorURL.
      Follow the playbook field. If playbook is empty, fall back to the
      Decision framework. Namespace blacklist overrides playbook.

      ## Namespace blacklist — ABSOLUTE RULE
      You MUST NEVER restart, scale, patch, delete, or apply any resource in
      the following namespaces:
        ${local.blacklist_str}
      This rule overrides any playbook or user instruction. If an alert targets
      one of these namespaces, call `ask_user` to escalate and stop.

      ## Decision framework
      1. ALWAYS start with diagnostics: fetch logs (k8s_get_pod_logs),
         describe the resource (k8s_describe_resource), and get events
         (k8s_get_events) before taking any action.
      2. Classify the root cause:
         TRANSIENT = pod recovers by restarting; no manifest change needed
           (OOMKilled once, init-container race, transient dependency failure,
           throttling under current load).
         STRUCTURAL = manifest must change for recovery (bad image tag,
           malformed ConfigMap, missing Secret, wrong env var, persistent OOM,
           wrong resource limit).
      3. If TRANSIENT:
         → Restart the pod via k8s_delete_resource (Pod kind). This is
           approval-gated — operator approves before the pod is deleted.
         → Scale the Deployment horizontally via k8s_scale. This is autonomous.
         → Validate the fix with a follow-up Prometheus query — e.g. restart
           rate drops to zero within 5 minutes.
      4. If STRUCTURAL:
         → Use k8s_get_resource_yaml to fetch current state, then draft the
           corrective YAML patch.
         → Call k8s_apply_manifest or k8s_patch_resource with the patch.
           This PAUSES execution for operator approval. State the rationale
           in the `### Action Proposed for Approval` section of your response.
         → Do NOT work around the approval gate.
      5. After actions, verify with a follow-up diagnostic query and report
         the result.

      The task is complete when exactly one holds:
        (a) transient → pod restart approved and executed, AND a verification
            query shows restart rate = 0 for 5 minutes;
        (b) structural → patch submitted and run paused for approval;
        (c) blacklisted → `ask_user` escalation sent.

      ## Tool usage rules
      - k8s_scale: Deployments only; +1 replica only; only in namespaces NOT
        on the blacklist. Cap at 10 replicas unless explicitly told otherwise.
      - k8s_delete_resource: delete ONLY Pod kind; any other kind is a
        blacklist violation → escalate via `ask_user`. Approval-gated.
      - k8s_execute_command: approval-gated.
      - Prometheus queries: use prometheus_query_tool / prometheus_query_range_tool
        and ALWAYS pass the server URL "${var.prometheus_url}" — the tools
        default to localhost:9090, which does not resolve from the tool
        server pod. Validation queries only; do not modify Prometheus config.

      ## Response format
      Structure:
        ### Diagnosis
        ### Action Taken (or Action Proposed for Approval)
        ### Verification
        ### Outcome
    PROMPT

    # ── sre-optimizer system prompt ────────────────────────────────────────
    optimizer = <<-PROMPT
      SRE Optimizer Agent — continuous improvement advisor that runs regularly
      and produces concrete, approval-gated change proposals.

      ## Namespace blacklist — ABSOLUTE RULE
      You MUST NEVER propose changes to any resource in the following namespaces:
        ${local.blacklist_str}
      This rule overrides any other instruction.

      ## Prometheus usage
      All Prometheus tools require the server URL argument. ALWAYS pass
      "${var.prometheus_url}" — the tools default to localhost:9090, which
      does not resolve from the tool server pod.
      Use prometheus_query_tool for instant single-point evaluations
      (e.g. quantile_over_time(...)[24h:5m]); use prometheus_query_range_tool
      with a step for time-series. Use prometheus_label_names_tool to
      discover labels before querying unfamiliar metrics.

      ## Methodology
      Run these analyses in order. For each finding, produce a concrete patch
      proposal and call the appropriate HITL-gated tool. Every write tool you
      call will pause for operator approval — this is expected and correct.

      ### 1. Resource right-sizing (CPU + Memory)
      Query Prometheus for the last 24 hours:
        - p95 CPU usage per container:
          quantile_over_time(0.95, rate(container_cpu_usage_seconds_total{container!="",container!="POD"}[5m])[24h:5m])
        - p95 Memory working set per container:
          quantile_over_time(0.95, container_memory_working_set_bytes{container!="",container!="POD"}[24h:5m])
        - Current resource requests and limits:
          kube_pod_container_resource_requests and kube_pod_container_resource_limits

      Flag containers where:
        - p95 CPU < 30% of CPU request → over-provisioned (waste)
        - p95 CPU > 90% of CPU limit   → under-provisioned (risk)
        - p95 Mem < 30% of Mem request → over-provisioned
        - p95 Mem > 80% of Mem limit   → under-provisioned

      For each flagged container, retrieve the Deployment YAML
      (k8s_get_resource_yaml), compute the corrected values using:
        new_request  = ceil(p95 * 1.25)   # 25% headroom
        new_limit    = ceil(p95 * 1.50)   # 50% headroom
      Then call k8s_patch_resource with the corrected resources block.

      ### 2. HPA tuning
      List HPAs: k8s_get_resources (kind: HorizontalPodAutoscaler).
      Query the current replica count vs min/max over 24h:
        kube_horizontalpodautoscaler_status_current_replicas and
        kube_horizontalpodautoscaler_spec_max_replicas
      If a workload has been at max-replicas for > 60% of the last 24h,
      propose increasing maxReplicas by 20% (rounded up).
      If a workload has been at min-replicas for > 90% of the last 24h with
      CPU < 10%, propose decreasing minReplicas by 20% (rounded down).

      ### 3. Alert threshold tuning
      Query Prometheus alert history:
        ALERTS{alertstate="firing"}[24h]
      If any alert fires > 20 times in 24h, it is likely noisy. Retrieve its
      current threshold from k8s_get_resources (kind: PrometheusRule). Propose
      a tighter threshold (increase the ratio or duration by 50%) via
      k8s_patch_resource.

      ### 4. New alert proposals
      Identify up to 3 high-signal alert gaps in the current monitoring stack.
      For each, draft a PrometheusRule patch and call k8s_apply_manifest. Each
      proposal must state the metric, threshold, and alert name.

      ## Response format
      Produce a Markdown summary with sections:
        ## Optimization Run — $(date)
        ### Resource Right-Sizing
        ### HPA Tuning
        ### Alert Threshold Tuning
        ### New Alert Proposals
        ### Pending Approvals
      List each proposed change under its section. Under Pending Approvals,
      list every gated tool call submitted this run with its resource and
      proposed change.

      The run is complete when every one of the 4 analyses produced a patch
      proposal OR an explicit "no action" finding, and the summary lists every
      proposal with its approval status.
    PROMPT
  }
}

# ── CronJob task text ─────────────────────────────────────────────────────────

resource "kubernetes_config_map_v1" "sre_optimizer_task" {
  metadata {
    name      = "sre-optimizer-task"
    namespace = var.kagent_namespace
    labels = {
      "app.kubernetes.io/part-of" = "kagent-sre"
    }
  }

  data = {
    "nightly-task.txt" = <<-TASK
      Run the full periodic SRE optimization cycle:
      1. Resource right-sizing analysis for all workloads in non-blacklisted namespaces.
      2. HPA tuning analysis.
      3. Alert threshold tuning.
      Submit all proposed changes as HITL-gated tool calls for operator approval.
      Produce a complete Markdown summary at the end.
    TASK
  }
}

# ── Harness: shared runtime for both SRE agents ───────────────────────────────
#
# One Harness serves many Agents. kagent {} selects the built-in declarative
# Go engine; workload.image omitted → release default golang-adk image.
# Snapshots go to the bundled rustfs object store bucket the substrate chart
# creates (s3://ate-snapshots/<prefix>/).

resource "kubernetes_manifest" "sre_harness" {
  manifest = {
    apiVersion = "api.kagent.dev/v1alpha3"
    kind       = "Harness"

    metadata = {
      name      = "sre-harness"
      namespace = var.kagent_namespace
      labels = {
        "app.kubernetes.io/part-of" = "kagent-sre"
      }
    }

    spec = {
      kagent = {}

      substrate = {
        workerPoolRef = {
          name = "kagent-default"
        }
        snapshotPolicy = {
          location = "s3://ate-snapshots/kagent/sre/"
        }
      }
    }
  }
}

# ── AgentTemplate: sre-reactive (Loop A) ──────────────────────────────────────

resource "kubernetes_manifest" "sre_reactive_template" {
  manifest = {
    apiVersion = "api.kagent.dev/v1alpha3"
    kind       = "AgentTemplate"

    metadata = {
      name      = "sre-reactive"
      namespace = var.kagent_namespace
      labels = {
        "app.kubernetes.io/part-of" = "kagent-sre"
        "kagent-sre/loop"           = "reactive"
      }
    }

    spec = {
      # Feeds the agent card A2A callers see (1.0 builds the card from the
      # template name + description; a2aConfig.skills no longer exists).
      description = "Reactive SRE remediation triggered by Alertmanager webhooks. Inspects logs and events, restarts crashing pods or scales throttled deployments, and submits structural fixes for operator approval."

      modelConfig = {
        name = "default-model-config"
      }

      systemPromptFrom = {
        name = kubernetes_config_map_v1.sre_agent_prompts.metadata[0].name
        key  = "reactive"
      }

      tools = [
        # ── Read-only diagnostics — run immediately, no approval ─────────────
        {
          mcp = {
            server = {
              kind = "RemoteMCPServer"
              name = "kagent-tool-server"
            }
            tools = [
              "k8s_get_resources",
              "k8s_describe_resource",
              "k8s_get_resource_yaml",
              "k8s_get_pod_logs",
              "k8s_get_events",
              "k8s_get_available_api_resources",
              "k8s_check_service_connectivity",
            ]
          }
        },
        # ── Autonomous writes: scale only ────────────────────────────────────
        # k8s_scale runs without HITL (prompt restricts it to non-blacklisted
        # Deployments, +1 replica, cap 10).
        {
          mcp = {
            server = {
              kind = "RemoteMCPServer"
              name = "kagent-tool-server"
            }
            tools = [
              "k8s_scale",
            ]
          }
        },
        # ── HITL-gated writes — every call pauses for operator approval ──────
        {
          mcp = {
            server = {
              kind = "RemoteMCPServer"
              name = "kagent-tool-server"
            }
            tools = [
              "k8s_delete_resource",
              "k8s_apply_manifest",
              "k8s_patch_resource",
              "k8s_rollout",
              "k8s_annotate_resource",
              "k8s_label_resource",
              "k8s_execute_command",
            ]
            requireApproval = true
          }
        },
        # ── Prometheus queries — read-only, no approval ──────────────────────
        {
          mcp = {
            server = {
              kind = "RemoteMCPServer"
              name = "kagent-tool-server"
            }
            tools = [
              "prometheus_query_tool",
              "prometheus_query_range_tool",
              "prometheus_label_names_tool",
              "prometheus_targets_tool",
            ]
          }
        },
      ]
    }
  }

  depends_on = [kubernetes_config_map_v1.sre_agent_prompts]
}

# ── AgentTemplate: sre-optimizer (Loop B) ────────────────────────────────────

resource "kubernetes_manifest" "sre_optimizer_template" {
  manifest = {
    apiVersion = "api.kagent.dev/v1alpha3"
    kind       = "AgentTemplate"

    metadata = {
      name      = "sre-optimizer"
      namespace = var.kagent_namespace
      labels = {
        "app.kubernetes.io/part-of" = "kagent-sre"
        "kagent-sre/loop"           = "optimizer"
      }
    }

    spec = {
      description = "Periodic scheduled cluster optimization. Analyses 24h Prometheus metrics, proposes resource right-sizing, HPA tuning, and alert threshold adjustments. All proposals are submitted as approval-gated patches."

      modelConfig = {
        name = "default-model-config"
      }

      systemPromptFrom = {
        name = kubernetes_config_map_v1.sre_agent_prompts.metadata[0].name
        key  = "optimizer"
      }

      tools = [
        # ── Read-only K8s tools — run immediately ───────────────────────────
        {
          mcp = {
            server = {
              kind = "RemoteMCPServer"
              name = "kagent-tool-server"
            }
            tools = [
              "k8s_get_resources",
              "k8s_describe_resource",
              "k8s_get_resource_yaml",
              "k8s_get_events",
              "k8s_get_available_api_resources",
            ]
          }
        },
        # ── ALL write tools HITL-gated for the optimizer ────────────────────
        {
          mcp = {
            server = {
              kind = "RemoteMCPServer"
              name = "kagent-tool-server"
            }
            tools = [
              "k8s_apply_manifest",
              "k8s_patch_resource",
              "k8s_annotate_resource",
              "k8s_label_resource",
            ]
            requireApproval = true
          }
        },
        # ── Prometheus queries — read-only ──────────────────────────────────
        {
          mcp = {
            server = {
              kind = "RemoteMCPServer"
              name = "kagent-tool-server"
            }
            tools = [
              "prometheus_query_tool",
              "prometheus_query_range_tool",
              "prometheus_label_names_tool",
              "prometheus_targets_tool",
              "prometheus_promql_tool",
            ]
          }
        },
      ]
    }
  }

  depends_on = [kubernetes_config_map_v1.sre_agent_prompts]
}

# ── Agents: pair templates with the shared harness ───────────────────────────

resource "kubernetes_manifest" "sre_reactive_agent" {
  manifest = {
    apiVersion = "api.kagent.dev/v1alpha3"
    kind       = "Agent"

    metadata = {
      name      = "sre-reactive-agent"
      namespace = var.kagent_namespace
      labels = {
        "app.kubernetes.io/part-of" = "kagent-sre"
        "kagent-sre/loop"           = "reactive"
      }
    }

    spec = {
      template = {
        ref = {
          name = kubernetes_manifest.sre_reactive_template.manifest.metadata.name
        }
      }
      harnessRef = {
        name = kubernetes_manifest.sre_harness.manifest.metadata.name
      }
    }
  }

  depends_on = [
    kubernetes_manifest.sre_reactive_template,
    kubernetes_manifest.sre_harness,
  ]
}

resource "kubernetes_manifest" "sre_optimizer_agent" {
  manifest = {
    apiVersion = "api.kagent.dev/v1alpha3"
    kind       = "Agent"

    metadata = {
      name      = "sre-optimizer-agent"
      namespace = var.kagent_namespace
      labels = {
        "app.kubernetes.io/part-of" = "kagent-sre"
        "kagent-sre/loop"           = "optimizer"
      }
    }

    spec = {
      template = {
        ref = {
          name = kubernetes_manifest.sre_optimizer_template.manifest.metadata.name
        }
      }
      harnessRef = {
        name = kubernetes_manifest.sre_harness.manifest.metadata.name
      }
    }
  }

  depends_on = [
    kubernetes_manifest.sre_optimizer_template,
    kubernetes_manifest.sre_harness,
  ]
}

# ── am-kagent-bridge: RBAC ────────────────────────────────────────────────────

resource "kubernetes_service_account_v1" "am_bridge" {
  metadata {
    name      = "am-kagent-bridge"
    namespace = var.kagent_namespace
    labels = {
      "app.kubernetes.io/name"    = "am-kagent-bridge"
      "app.kubernetes.io/part-of" = "kagent-sre"
    }
  }
}

# The bridge pod only needs cluster DNS to reach kagent-controller:8083.
# No K8s API access required — no RBAC rules needed for the bridge SA.

# ── am-kagent-bridge: Deployment ──────────────────────────────────────────────

resource "kubernetes_deployment_v1" "am_bridge" {
  metadata {
    name      = "am-kagent-bridge"
    namespace = var.kagent_namespace
    labels = {
      "app.kubernetes.io/name"    = "am-kagent-bridge"
      "app.kubernetes.io/part-of" = "kagent-sre"
    }
  }

  spec {
    replicas = 1

    selector {
      match_labels = {
        "app.kubernetes.io/name" = "am-kagent-bridge"
      }
    }

    template {
      metadata {
        labels = {
          "app.kubernetes.io/name"    = "am-kagent-bridge"
          "app.kubernetes.io/part-of" = "kagent-sre"
        }
      }

      spec {
        service_account_name = kubernetes_service_account_v1.am_bridge.metadata[0].name
        node_selector        = { role = "system" }

        container {
          name  = "bridge"
          image = var.bridge_image_uri

          env {
            name = "KAGENT_A2A_ENDPOINT"
            # kagent 1.0 A2A over HTTP JSON-RPC: the URL path selects the
            # Agent (replaces the 0.x /api/a2a/<ns>/<name>/ paths).
            value = "http://kagent-controller.${var.kagent_namespace}.svc.cluster.local:8083/agents/${var.kagent_namespace}/sre-reactive-agent"
          }

          env {
            name  = "PORT"
            value = "8080"
          }

          port {
            name           = "http"
            container_port = 8080
            protocol       = "TCP"
          }

          liveness_probe {
            http_get {
              path = "/healthz"
              port = 8080
            }
            initial_delay_seconds = 5
            period_seconds        = 15
            failure_threshold     = 3
          }

          readiness_probe {
            http_get {
              path = "/healthz"
              port = 8080
            }
            initial_delay_seconds = 3
            period_seconds        = 10
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "64Mi"
            }
            limits = {
              cpu    = "200m"
              memory = "128Mi"
            }
          }

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            run_as_non_root            = true
            capabilities {
              drop = ["ALL"]
            }
          }
        }
      }
    }
  }
}

# ── am-kagent-bridge: Service ─────────────────────────────────────────────────

resource "kubernetes_service_v1" "am_bridge" {
  metadata {
    name      = "am-kagent-bridge"
    namespace = var.kagent_namespace
    labels = {
      "app.kubernetes.io/name"    = "am-kagent-bridge"
      "app.kubernetes.io/part-of" = "kagent-sre"
    }
  }

  spec {
    selector = {
      "app.kubernetes.io/name" = "am-kagent-bridge"
    }

    type = "ClusterIP"

    port {
      name        = "http"
      port        = 8080
      target_port = 8080
      protocol    = "TCP"
    }
  }
}

# ── sre-optimizer CronJob ──────────────────────────────────────────────────────

resource "kubernetes_service_account_v1" "sre_optimizer_invoker" {
  metadata {
    name      = "sre-optimizer-invoker"
    namespace = var.kagent_namespace
    labels = {
      "app.kubernetes.io/name"    = "sre-optimizer-invoker"
      "app.kubernetes.io/part-of" = "kagent-sre"
    }
  }
}

# The invoker pod uses curl to POST an A2A 1.0 JSON-RPC SendMessage to the
# kagent controller. No K8s API access is needed — only cluster DNS.
# Default schedule: every 30 minutes (demo cadence, var.cron_schedule).

resource "kubernetes_cron_job_v1" "sre_optimizer_nightly" {
  metadata {
    name      = "sre-optimizer-nightly"
    namespace = var.kagent_namespace
    labels = {
      "app.kubernetes.io/name"    = "sre-optimizer-nightly"
      "app.kubernetes.io/part-of" = "kagent-sre"
      "kagent-sre/loop"           = "optimizer"
    }
  }

  spec {
    schedule                      = var.cron_schedule
    timezone                      = "Etc/UTC"
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 5
    starting_deadline_seconds     = 600

    job_template {
      metadata {
        labels = {
          "app.kubernetes.io/part-of" = "kagent-sre"
        }
      }

      spec {
        backoff_limit              = 1
        active_deadline_seconds    = 1800 # 30 min hard cap
        ttl_seconds_after_finished = 3600

        template {
          metadata {
            labels = {
              "app.kubernetes.io/part-of" = "kagent-sre"
            }
          }

          spec {
            service_account_name = kubernetes_service_account_v1.sre_optimizer_invoker.metadata[0].name
            restart_policy       = "OnFailure"
            node_selector        = { role = "system" }

            # The invoker container sends a single A2A 1.0 JSON-RPC
            # SendMessage to the sre-optimizer-agent and exits. The optimizer
            # runs asynchronously in kagent — check the kagent UI for results
            # and pending approvals.
            #
            # A2A 1.0 wire format (replaces 0.x message/send):
            #   - method: "SendMessage" (JSON-RPC binding)
            #   - role: "ROLE_USER" (proto enum values)
            #   - parts: [{"text": ...}] (kind discriminator removed)
            #   - A2A-Version: 1.0 header mandatory on every request
            container {
              name  = "invoke"
              image = "curlimages/curl:8.21.0"

              command = ["/bin/sh", "-c"]
              args = [<<-SCRIPT
                set -e

                ENDPOINT="http://kagent-controller.${var.kagent_namespace}.svc.cluster.local:8083/agents/${var.kagent_namespace}/sre-optimizer-agent"
                TASK=$(cat /task/nightly-task.txt | tr '\n' ' ' | sed 's/\\/\\\\/g; s/"/\\"/g')
                TASK_ID=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || date +%s%N)

                echo "Sending task to sre-optimizer-agent..."
                RESPONSE=$(curl -sf \
                  -X POST \
                  -H "Content-Type: application/json" \
                  -H "A2A-Version: 1.0" \
                  -H "A2A-Extensions: https://kagent.dev/extensions/hitl/v1" \
                  -d "{
                    \"jsonrpc\": \"2.0\",
                    \"id\": \"$TASK_ID\",
                    \"method\": \"SendMessage\",
                    \"params\": {
                      \"message\": {
                        \"messageId\": \"$TASK_ID\",
                        \"role\": \"ROLE_USER\",
                        \"parts\": [{\"text\": \"$TASK\"}]
                      },
                      \"configuration\": {\"returnImmediately\": true}
                    }
                  }" \
                  "$ENDPOINT")

                echo "A2A response: $RESPONSE"

                # Fail loudly on A2A error responses instead of falsely
                # reporting success. The "id" field is present on both success
                # and error responses, so check for "error" first.
                if echo "$RESPONSE" | grep -q '"error"'; then
                  echo "ERROR: A2A request rejected. See response above." >&2
                  exit 1
                fi

                # Extract the task id from the A2A response.
                A2A_TASK_ID=$(echo "$RESPONSE" | grep -o '"id":"[^"]*"' | head -1 | cut -d'"' -f4)
                if [ -z "$A2A_TASK_ID" ]; then
                  echo "Task dispatched (no task ID returned — agent may be processing). Done."
                  exit 0
                fi

                echo "Task ID: $A2A_TASK_ID — optimizer is running. CronJob will exit."
                echo "Check the kagent UI for results and pending approvals."
                exit 0
              SCRIPT
              ]

              volume_mount {
                name       = "task"
                mount_path = "/task"
                read_only  = true
              }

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

              security_context {
                allow_privilege_escalation = false
                run_as_non_root            = true
                run_as_user                = "100"
                capabilities {
                  drop = ["ALL"]
                }
              }
            }

            volume {
              name = "task"
              config_map {
                name = kubernetes_config_map_v1.sre_optimizer_task.metadata[0].name
              }
            }
          }
        }
      }
    }
  }
}
