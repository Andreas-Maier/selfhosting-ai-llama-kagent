# kagent — Kubernetes-native AI agent framework
#
# Deployment order matters:
#   1. kagent-crds  — installs the CRDs (Agent, ModelConfig, ToolServer, …)
#   2. kagent       — controller, UI, engine, built-in agents
#   3. Ingress      — exposes the kagent UI through the AWS ALB
#
# All kagent components run on CPU system nodes. They carry no GPU resource
# requests and no toleration for the nvidia.com/gpu:NoSchedule taint, so the
# scheduler keeps them off GPU nodes automatically.

# ── 1. CRD chart ─────────────────────────────────────────────────────────────

resource "helm_release" "kagent_crds" {
  name             = "kagent-crds"
  repository       = "oci://ghcr.io/kagent-dev/kagent/helm"
  chart            = "kagent-crds"
  version          = "0.9.9"
  namespace        = var.kagent_namespace
  create_namespace = true
  cleanup_on_fail  = true # LOW-05

  wait    = true
  timeout = 120
}

# ── 2. API key secret ─────────────────────────────────────────────────────────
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

  depends_on = [helm_release.kagent_crds]
}

# ── 2. Main chart ─────────────────────────────────────────────────────────────

resource "helm_release" "kagent" {
  name            = "kagent"
  repository      = "oci://ghcr.io/kagent-dev/kagent/helm"
  chart           = "kagent"
  version         = "0.9.9"
  namespace       = var.kagent_namespace
  cleanup_on_fail = true # LOW-05

  wait    = true
  timeout = 300

  values = [
    yamlencode({
      providers = {
        # Use llama-server via its OpenAI-compatible API.
        # llama-server exposes /v1/chat/completions, /v1/models, and /health
        # on port 8080. The model name matches the --alias arg passed to
        # llama-server (qwen3-30b by default).
        default = "openAI"

        openAI = {
          provider = "OpenAI"
          model    = var.llm_model
          # apiKey is required by the kagent schema but llama-server does not
          # enforce authentication unless --api-key is passed at startup.
          # A placeholder value satisfies the validation without exposing a secret.
          apiKeySecretRef = "kagent-openai"
          apiKeySecretKey = "OPENAI_API_KEY"
          config = {
            baseUrl = var.llm_base_url
          }
        }
      }

      database = {
        postgres = {
          bundled = {
            storageClassName = "ebs-gp3"
          }
        }
      }

      # Explicit nodeSelector keeps kagent pods on CPU system nodes even if
      # the GPU taint is removed in future.
      nodeSelector = {
        role = "system"
      }

      # LOW-07: Resource requests let the scheduler make informed placement
      # decisions. Limits prevent a misbehaving agent from starving CoreDNS.
      resources = {
        requests = { cpu = "250m", memory = "256Mi" }
        limits   = { cpu = "1", memory = "1Gi" }
      }
    })
  ]

  depends_on = [helm_release.kagent_crds, kubernetes_secret_v1.kagent_openai]
}

# ── 3. kagent UI Ingress ──────────────────────────────────────────────────────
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
