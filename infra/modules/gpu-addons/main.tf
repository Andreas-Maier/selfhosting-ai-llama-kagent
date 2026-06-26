# LOW-10: Tolerations expressed via yamlencode values block instead of
# fragile index-based set{} blocks, which don't merge with chart defaults.

resource "helm_release" "nvidia_device_plugin" {
  name             = "nvdp"
  repository       = "https://nvidia.github.io/k8s-device-plugin"
  chart            = "nvidia-device-plugin"
  version          = var.chart_version
  namespace        = "nvidia-device-plugin"
  create_namespace = true
  cleanup_on_fail  = true # LOW-05

  wait    = true
  timeout = 300

  values = [
    yamlencode({
      # GPU Feature Discovery auto-labels nodes with hardware details, e.g.:
      #   nvidia.com/gpu.product = A10G
      #   nvidia.com/gpu.memory  = 24576 (reported in MiB since v0.18)
      # Affinity rules can then target specific GPU models without hard-coding
      # instance types.
      gfd = {
        enabled = true
      }

      # v0.19: NodeFeature API is enabled by default in GFD. Disable it here
      # because we do not install NFD (Node Feature Discovery) CRDs — leaving
      # it enabled causes CRD-not-found errors in the GFD pod.
      nfd = {
        nodefeature = {
          enabled = false
        }

        # Fix NFD worker toleration to match our taint value.
        # The chart default is value="present" but our taint is value="true".
        # Without this fix the NFD worker never lands on GPU nodes, GFD never
        # runs, and the device plugin DaemonSet stays at DESIRED=0 forever
        # because none of its required affinity labels get set.
        worker = {
          tolerations = [
            {
              key      = "nvidia.com/gpu"
              operator = "Equal"
              value    = "true"
              effect   = "NoSchedule"
            }
          ]
        }
      }

      # Override the device plugin affinity to add a fallback term that matches
      # the node group label we apply via IaC (nvidia.com/gpu=true).
      #
      # nodeSelectorTerms entries are ORed — any one matching is sufficient.
      # The first three terms are the chart defaults; they require NFD/GFD labels
      # that only exist after the device plugin has already run (circular).
      # The fourth term breaks the bootstrap circle: nvidia.com/gpu=true is
      # applied by the EKS node group before the node boots, so the device
      # plugin schedules immediately, GFD runs, and the full nvidia.com/gpu.*
      # label set is applied — after which the first three terms also match.
      affinity = {
        nodeAffinity = {
          requiredDuringSchedulingIgnoredDuringExecution = {
            nodeSelectorTerms = [
              # NFD: discrete GPU detected via PCI vendor ID (NVIDIA = 10de)
              {
                matchExpressions = [{
                  key      = "feature.node.kubernetes.io/pci-10de.present"
                  operator = "In"
                  values   = ["true"]
                }]
              },
              # NFD: Tegra-based systems where CPU vendor is reported as NVIDIA
              {
                matchExpressions = [{
                  key      = "feature.node.kubernetes.io/cpu-model.vendor_id"
                  operator = "In"
                  values   = ["NVIDIA"]
                }]
              },
              # GFD: GPU presence confirmed by a prior device plugin run
              {
                matchExpressions = [{
                  key      = "nvidia.com/gpu.present"
                  operator = "In"
                  values   = ["true"]
                }]
              },
              # IaC label: set by EKS node group config before the node boots.
              # Breaks the NFD/GFD bootstrap circle on first node creation.
              {
                matchExpressions = [{
                  key      = "nvidia.com/gpu"
                  operator = "In"
                  values   = ["true"]
                }]
              },
            ]
          }
        }
      }

      # The DaemonSet must tolerate the GPU node taint to reach GPU nodes.
      tolerations = [
        {
          key      = "nvidia.com/gpu"
          operator = "Equal"
          value    = "true"
          effect   = "NoSchedule"
        }
      ]
    })
  ]
}
