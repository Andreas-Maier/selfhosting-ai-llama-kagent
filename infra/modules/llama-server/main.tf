# llama-server — llama.cpp HTTP inference server
#
# Replaces Ollama. Runs the GGUF model directly with explicit GPU layer
# allocation via -ngl, Flash Attention via -fa, and exposes an
# OpenAI-compatible API on port 8080.
#
# Model loading:
#   An init container downloads the GGUF from HuggingFace on first start.
#   Subsequent restarts skip the download — the init container checks for
#   file existence before downloading. The EBS volume (ebs-gp3-retain) keeps
#   the file across pod restarts and Helm upgrades.
#
# kagent connects via provider: OpenAI with baseUrl pointing at this service.

resource "kubernetes_namespace_v1" "this" {
  metadata {
    name = "llama-server"
  }
}

# ── PVC — model weights (Retain policy survives pod/release deletion) ─────────

resource "kubernetes_persistent_volume_claim_v1" "models" {
  metadata {
    name      = "llama-server-models"
    namespace = kubernetes_namespace_v1.this.metadata[0].name
  }

  spec {
    storage_class_name = "ebs-gp3-retain"
    access_modes       = ["ReadWriteOnce"]

    resources {
      requests = {
        storage = var.pvc_size
      }
    }
  }

  # WaitForFirstConsumer is set on the StorageClass — the PVC stays Pending
  # until the Deployment schedules a pod, which pins the EBS volume to the
  # same AZ as the GPU node automatically.
  wait_until_bound = false
}

# ── Deployment ────────────────────────────────────────────────────────────────

resource "kubernetes_deployment_v1" "this" {
  metadata {
    name      = "llama-server"
    namespace = kubernetes_namespace_v1.this.metadata[0].name

    labels = {
      app = "llama-server"
    }
  }

  spec {
    replicas = 1 # GPU is an exclusive resource — single replica only

    selector {
      match_labels = {
        app = "llama-server"
      }
    }

    # Recreate rather than RollingUpdate — only one GPU node, so the old pod
    # must release the GPU before the new one can start.
    strategy {
      type = "Recreate"
    }

    template {
      metadata {
        labels = {
          app = "llama-server"
        }
      }

      spec {
        # ── Security context ───────────────────────────────────────────────
        # fsGroup: 101 instructs the kubelet to chown the mounted EBS volume
        # to GID 101 before any container starts. curlimages/curl runs as
        # UID 100 / GID 101, so it can write to /models without root access.
        # No container in this pod runs as root.
        security_context {
          fs_group = 101
        }

        # ── Scheduling ─────────────────────────────────────────────────────

        node_selector = {
          "workload-type" = "gpu-inference"
        }

        toleration {
          key      = "nvidia.com/gpu"
          operator = "Equal"
          value    = "true"
          effect   = "NoSchedule"
        }

        # ── Init container — download model if not present ─────────────────
        # Uses --continue-at - to resume interrupted downloads and
        # --retry 5 to handle transient HuggingFace errors.
        # The if-check means subsequent pod restarts are instant.

        init_container {
          name              = "download-model"
          image             = "curlimages/curl:latest"
          image_pull_policy = "IfNotPresent"

          command = ["sh", "-c"]
          args = [
            <<-EOT
              set -e
              MODEL_PATH="/models/${var.model_filename}"
              if [ -f "$MODEL_PATH" ]; then
                echo "Model already present at $MODEL_PATH, skipping download."
                exit 0
              fi
              echo "Downloading ${var.model_filename} (~18.8 GB) from HuggingFace..."
              curl -L \
                --retry 5 \
                --retry-delay 10 \
                --retry-max-time 7200 \
                --continue-at - \
                --progress-bar \
                -o "$MODEL_PATH.tmp" \
                "${var.model_url}"
              mv "$MODEL_PATH.tmp" "$MODEL_PATH"
              echo "Download complete."
            EOT
          ]

          volume_mount {
            name       = "models"
            mount_path = "/models"
          }
        }

        # ── Main container — llama-server ──────────────────────────────────

        container {
          name              = "llama-server"
          image             = var.image
          image_pull_policy = "IfNotPresent"

          args = compact([
            "-m", "/models/${var.model_filename}",
            "-c", tostring(var.context_size),
            "-ngl", tostring(var.gpu_layers),
            "-fa", "on",                         # Flash Attention — explicit value prevents parser consuming next arg
            "--cache-type-k", var.kv_cache_type, # KV quant — requires Flash Attention
            "--cache-type-v", var.kv_cache_type,
            "--jinja", # Jinja chat templates for tool/function calling
            "--parallel", tostring(var.parallel),
            "--reasoning-budget", tostring(var.reasoning_budget),    # cap thinking tokens
            "--metrics",                                             # Prometheus-compatible /metrics endpoint
            "--alias", var.model_alias,                              # model name returned by /v1/models
            var.speculative_decoding ? "--spec-type draft-mtp" : "", # MTP speculative decoding (opt-in)
          ])

          port {
            name           = "http"
            container_port = 8080
            protocol       = "TCP"
          }

          resources {
            limits = {
              "nvidia.com/gpu" = "1"
            }
          }

          # Readiness: /health returns 200 once the model is fully loaded
          # into VRAM. Loading ~18.8 GB from EBS via mmap takes 60-90 s.
          readiness_probe {
            http_get {
              path = "/health"
              port = 8080
            }

            initial_delay_seconds = 30
            period_seconds        = 10
            failure_threshold     = 30 # allow up to 5 min for model load
          }

          liveness_probe {
            http_get {
              path = "/health"
              port = 8080
            }

            initial_delay_seconds = 90
            period_seconds        = 15
            failure_threshold     = 6
          }

          volume_mount {
            name       = "models"
            mount_path = "/models"
          }
        }

        volume {
          name = "models"

          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.models.metadata[0].name
          }
        }
      }
    }
  }

  depends_on = [kubernetes_persistent_volume_claim_v1.models]
}

# ── Service — ClusterIP, port 8080 ────────────────────────────────────────────

resource "kubernetes_service_v1" "this" {
  metadata {
    name      = "llama-server"
    namespace = kubernetes_namespace_v1.this.metadata[0].name
  }

  spec {
    selector = {
      app = "llama-server"
    }

    port {
      name        = "http"
      port        = 8080
      target_port = 8080
      protocol    = "TCP"
    }

    type = "ClusterIP"
  }
}
