# monitoring — kube-prometheus-stack
#
# Installs Prometheus, Alertmanager, node-exporter, and kube-state-metrics via
# the prometheus-community/kube-prometheus-stack Helm chart. Grafana stays
# disabled: kagent 1.0 removed the grafana-mcp subchart, and the SRE agents
# query Prometheus directly through kagent-tool-server's prometheus provider.
#
# Alertmanager is configured with a single webhook receiver that POSTs to the
# am-kagent-bridge service in the kagent namespace. Two seed PrometheusRule
# objects are installed: KubePodCrashLooping and CPUThrottlingHigh.
#
# Deployment order: this module creates its own CRDs (ServiceMonitor,
# PrometheusRule, etc.) as part of the Helm chart. No external CRD pre-install
# is required. Must land before sre-agents because the agent system prompt
# references Prometheus DNS.

resource "helm_release" "kube_prometheus_stack" {
  name             = "kube-prometheus-stack"
  repository       = "https://prometheus-community.github.io/helm-charts"
  chart            = "kube-prometheus-stack"
  version          = var.chart_version
  namespace        = var.monitoring_namespace
  create_namespace = true
  cleanup_on_fail  = true

  # wait for CRDs + all pods before sre-agents tries to create PrometheusRule objects
  wait    = true
  timeout = 600

  values = [
    yamlencode({
      # ── Prometheus ────────────────────────────────────────────────────────────
      prometheus = {
        prometheusSpec = {
          # Scrape everything in the cluster, not just ServiceMonitors with the
          # chart's release label. kagent and llama-server will be picked up
          # automatically if they expose /metrics.
          serviceMonitorSelectorNilUsesHelmValues = false
          podMonitorSelectorNilUsesHelmValues     = false
          ruleSelectorNilUsesHelmValues           = false

          retention = "15d"
          storageSpec = {
            volumeClaimTemplate = {
              spec = {
                storageClassName = "ebs-gp3"
                resources = {
                  requests = { storage = "50Gi" }
                }
              }
            }
          }

          resources = {
            requests = { cpu = "250m", memory = "512Mi" }
            limits   = { cpu = "1", memory = "2Gi" }
          }

          nodeSelector = { role = "system" }
        }
      }

      # ── Alertmanager ──────────────────────────────────────────────────────────
      alertmanager = {
        alertmanagerSpec = {
          nodeSelector = { role = "system" }
          resources = {
            requests = { cpu = "50m", memory = "64Mi" }
            limits   = { cpu = "200m", memory = "256Mi" }
          }
        }

        config = {
          global = {
            resolve_timeout = "5m"
          }

          route = {
            receiver        = "kagent-bridge"
            group_by        = ["alertname", "namespace", "pod"]
            group_wait      = "10s"
            group_interval  = "30s"
            repeat_interval = "4h"

            routes = [
              {
                # Drop info/none severity noise — only forward actionable alerts.
                matchers = ["severity=~\"info|none\""]
                receiver = "null-receiver"
              }
            ]
          }

          receivers = [
            {
              name = "null-receiver"
            },
            {
              name = "kagent-bridge"
              webhook_configs = [
                {
                  url           = var.bridge_webhook_url
                  send_resolved = false
                  # Cap burst: max 10 alerts per group-interval dispatch to the
                  # bridge to avoid flooding the agent with concurrent A2A tasks.
                  max_alerts = 10
                }
              ]
            }
          ]
        }
      }

      # ── node-exporter ─────────────────────────────────────────────────────────
      nodeExporter = {
        enabled = true
      }

      # ── kube-state-metrics ───────────────────────────────────────────────────
      kubeStateMetrics = {
        enabled = true
      }

      # ── Grafana ───────────────────────────────────────────────────────────────
      # Disabled. kagent 1.0 dropped the grafana-mcp subchart; the SRE agents
      # query Prometheus directly through kagent-tool-server's prometheus
      # provider. Alerting flows through Alertmanager → am-kagent-bridge.
      grafana = {
        enabled = false
      }

      # ── Default alert rules ───────────────────────────────────────────────────
      # Keep built-in kube-prometheus-stack rules enabled; custom SRE rules are
      # added inline via additionalPrometheusRulesMap so Helm applies them after
      # the PrometheusRule CRD exists (avoids plan-time schema validation failure
      # that affects standalone kubernetes_manifest resources).
      defaultRules = {
        create = true
      }

      additionalPrometheusRulesMap = {
        "kagent-sre" = {
          groups = [
            {
              name = "kagent.sre.crashlooping"
              rules = [
                {
                  alert = "KubePodCrashLooping"
                  expr  = "rate(kube_pod_container_status_restarts_total[15m]) * 60 * 5 > 0"
                  for   = "10m"
                  labels = {
                    severity   = "warning"
                    autonomous = "true"
                  }
                  annotations = {
                    summary       = "Pod {{ $labels.namespace }}/{{ $labels.pod }} container {{ $labels.container }} is crash-looping ({{ $value | humanize }} restarts/5m)."
                    description   = "Container {{ $labels.container }} in pod {{ $labels.namespace }}/{{ $labels.pod }} has been restarting repeatedly for more than 10 minutes."
                    kagent_action = "1) Fetch pod logs and describe the pod to identify the crash cause. 2) If the crash is transient (OOMKilled, missing peer pod, init-container race), delete the pod to trigger a clean restart — this action is autonomous. 3) If the crash is structural (bad image tag, malformed ConfigMap, missing Secret, misconfigured env var), draft the corrective manifest patch and call the HITL-gated apply/patch tool to request operator approval. 4) Never restart or patch pods in system or infrastructure namespaces (kube-system, kagent, monitoring, llama-server, kube-public, kube-node-lease, cert-manager)."
                  }
                }
              ]
            },
            {
              name = "kagent.sre.cpu"
              rules = [
                {
                  alert = "CPUThrottlingHigh"
                  expr  = "sum by (namespace, pod, container) (rate(container_cpu_cfs_throttled_periods_total{container!=\"\"}[5m])) / sum by (namespace, pod, container) (rate(container_cpu_cfs_periods_total{container!=\"\"}[5m])) > 0.5"
                  for   = "15m"
                  labels = {
                    severity   = "warning"
                    autonomous = "true"
                  }
                  annotations = {
                    summary       = "Pod {{ $labels.namespace }}/{{ $labels.pod }} container {{ $labels.container }} CPU-throttled >50% for 15m."
                    description   = "More than 50% of CPU scheduling periods for container {{ $labels.container }} in {{ $labels.namespace }}/{{ $labels.pod }} are being throttled. The container's cpu.limit is too low relative to actual demand."
                    kagent_action = "1) Query Prometheus for the p95 CPU usage of the container over 24h. 2) If the deployment is scalable horizontally, scale it out by 1 replica — this action is autonomous. 3) If scaling is not appropriate (DaemonSet, StatefulSet with storage coupling, singleton), draft a resource-limits patch increasing cpu.limit by 25% and call the HITL-gated patch tool to request operator approval. 4) Never act on system or infrastructure namespaces."
                  }
                }
              ]
            },
            {
              name = "kagent.sre.imagepull"
              rules = [
                {
                  alert = "KubePodImagePullBackOff"
                  expr  = "kube_pod_container_status_waiting_reason{reason=\"ImagePullBackOff\"} == 1"
                  for   = "1m"
                  labels = {
                    severity   = "warning"
                    autonomous = "true"
                  }
                  annotations = {
                    summary       = "Pod {{ $labels.namespace }}/{{ $labels.pod }} container {{ $labels.container }} is in ImagePullBackOff."
                    description   = "Container {{ $labels.container }} in pod {{ $labels.namespace }}/{{ $labels.pod }} has been waiting with reason ImagePullBackOff for more than 1 minute — the image cannot be pulled."
                    kagent_action = "1) Describe the pod and read its events to get the exact registry error (NotFound, unauthorized, manifest unknown, rate limit). 2) If the error is transient (registry rate limit, temporary network issue), delete the pod to force a re-pull — this action is autonomous. 3) If the error is structural (wrong image tag, missing pull secret, private registry auth), draft the corrected image/pullSecret patch and call the HITL-gated patch tool for operator approval. 4) Never restart or patch pods in system or infrastructure namespaces (kube-system, kagent, monitoring, llama-server, kube-public, kube-node-lease, cert-manager)."
                  }
                }
              ]
            },
            {
              name = "kagent.sre.oom"
              rules = [
                {
                  alert = "KubePodOOMKilled"
                  expr  = "increase(kube_pod_container_status_last_terminated_reason{reason=\"OOMKilled\"}[10m]) > 0"
                  # No `for`: this is an event-style alert — the container was
                  # OOM-killed at least once in the window, not a sustained state.
                  labels = {
                    severity   = "warning"
                    autonomous = "true"
                  }
                  annotations = {
                    summary       = "Container {{ $labels.container }} in pod {{ $labels.namespace }}/{{ $labels.pod }} was OOMKilled."
                    description   = "Container {{ $labels.container }} in pod {{ $labels.namespace }}/{{ $labels.pod }} terminated with reason OOMKilled within the last 10 minutes. Its memory limit is lower than actual usage."
                    kagent_action = "1) Get the pod's logs and previous-container logs to see what it was doing when killed. 2) Query Prometheus (prometheus_query_tool) for the container's memory usage over the last hour. 3) If usage spiked transiently (burst, cache warm-up), delete the pod for a clean restart — this action is autonomous. 4) If usage chronically exceeds ~80% of the limit, draft a memory-limits patch increasing the limit by 25-50% and call the HITL-gated patch tool for operator approval. 5) Never restart or patch pods in system or infrastructure namespaces (kube-system, kagent, monitoring, llama-server, kube-public, kube-node-lease, cert-manager)."
                  }
                }
              ]
            },
            {
              name = "kagent.sre.memory"
              rules = [
                {
                  alert = "KubeContainerMemoryNearLimit"
                  expr  = "container_memory_working_set_bytes{container!=\"\",container!=\"POD\"} / on(namespace, pod, container) kube_pod_container_resource_limits{resource=\"memory\"} > 0.9"
                  for   = "2m"
                  labels = {
                    severity   = "warning"
                    autonomous = "true"
                  }
                  annotations = {
                    summary       = "Pod {{ $labels.namespace }}/{{ $labels.pod }} container {{ $labels.container }} memory >90% of limit."
                    description   = "Container {{ $labels.container }} in {{ $labels.namespace }}/{{ $labels.pod }} working set is above 90% of its memory limit for 2 minutes. An OOMKill is imminent."
                    kagent_action = "1) Query Prometheus (prometheus_query_range_tool) for the container's memory over 24h to see whether this is a spike or a trend. 2) If the workload is a scalable Deployment under temporary load, scale it out by 1 replica — this action is autonomous. 3) Otherwise draft a memory-limits patch increasing the limit by 25% and call the HITL-gated patch tool for operator approval. 4) Never restart or patch pods in system or infrastructure namespaces (kube-system, kagent, monitoring, llama-server, kube-public, kube-node-lease, cert-manager)."
                  }
                }
              ]
            },
          ]
        }
      }
    })
  ]
}

