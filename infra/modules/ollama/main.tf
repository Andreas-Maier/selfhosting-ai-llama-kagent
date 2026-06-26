# Ollama — GPU-accelerated LLM server
#
# Runs on GPU nodes only. The NoSchedule taint on those nodes prevents any
# other workload landing there; Ollama tolerates the taint explicitly and
# requests exactly one nvidia.com/gpu resource so the scheduler places it
# on a GPU node.
#
# MED-09: Model weights are stored on an EBS volume with reclaim_policy=Retain
# (ebs-gp3-retain StorageClass). This prevents accidental data loss if the
# Helm release is deleted — the volume survives and can be re-attached.
#
# LOW-04: The in-cluster service URL is derived from the Helm release namespace
# and exposed as an output so the kagent module can reference it without
# hardcoding the namespace.

resource "helm_release" "ollama" {
  name             = "ollama"
  repository       = "https://otwld.github.io/ollama-helm/"
  chart            = "ollama"
  version          = "1.62.0"
  namespace        = "ollama"
  create_namespace = true
  cleanup_on_fail  = true # LOW-05

  # Wait for the Deployment to become ready before continuing. qwen3:32b-q4_K_M
  # is 20 GB — allow 30 minutes for the init container pull + server startup +
  # readiness probe on a cold EBS volume.
  wait    = true
  timeout = 1800

  values = [
    yamlencode({
      ollama = {
        gpu = {
          enabled = true
          type    = "nvidia"
          number  = 1
        }
        models = {
          pull = var.ollama_models
        }
      }

      # GPU resource request — required for the scheduler to place the pod
      # on a node that has nvidia.com/gpu extended resources registered by
      # the NVIDIA Device Plugin.
      resources = {
        limits = {
          "nvidia.com/gpu" = "1"
        }
      }

      # Pin Ollama to GPU nodes using the label applied by the EKS module.
      nodeSelector = {
        "workload-type" = "gpu-inference"
      }

      # Tolerate the NoSchedule taint that keeps non-GPU workloads off GPU nodes.
      tolerations = [
        {
          key      = "nvidia.com/gpu"
          operator = "Equal"
          value    = "true"
          effect   = "NoSchedule"
        }
      ]

      # MED-09: Use the Retain-policy StorageClass so model weights survive
      # Helm release deletion.
      persistentVolume = {
        enabled      = true
        storageClass = "ebs-gp3-retain"
        size         = var.pvc_size
        accessModes  = ["ReadWriteOnce"]
      }

      # LOW-06: Probe delays account for the init container pulling model weights
      # before the server starts. qwen3:32b-q4_K_M is 20 GB — on a cold EBS
      # volume the pull alone can take 2–3 minutes, then the server needs time
      # to mmap the GGUF file into VRAM before it accepts requests.
      livenessProbe = {
        initialDelaySeconds = 180
        failureThreshold    = 10
        periodSeconds       = 10
      }

      readinessProbe = {
        initialDelaySeconds = 180
        failureThreshold    = 10
        periodSeconds       = 10
      }
    })
  ]
}
