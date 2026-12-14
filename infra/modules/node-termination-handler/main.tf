# AWS Node Termination Handler (NTH)
#
# Runs as a DaemonSet on every node and watches the EC2 instance metadata
# service for Spot interruption notices and scheduled maintenance events.
# When a 2-minute Spot termination notice arrives, NTH:
#   1. Cordons the node (prevents new pods being scheduled)
#   2. Drains the node (gracefully evicts running pods)
#   3. Allows Kubernetes to reschedule on remaining nodes
#
# This gives Ollama a clean shutdown window instead of a hard kill.
# NTH runs in IMDS mode (no SQS queue needed) which is sufficient for
# Spot interruption handling on EKS managed node groups.

resource "helm_release" "node_termination_handler" {
  name            = "aws-node-termination-handler"
  repository      = "https://aws.github.io/eks-charts"
  chart           = "aws-node-termination-handler"
  version         = var.chart_version
  namespace       = "kube-system"
  cleanup_on_fail = true
  wait            = true
  timeout         = 180

  values = [
    yamlencode({
      enableSpotInterruptionDraining = true
      enableScheduledEventDraining   = true
      enableRebalanceMonitoring      = true
      enableRebalanceDraining        = false # rebalance = cordon only, not drain

      # NTH must run on GPU nodes to handle ASG lifecycle events and
      # scheduled maintenance (Spot draining stays enabled in case Spot
      # capacity is ever reintroduced).
      # It tolerates the nvidia.com/gpu:NoSchedule taint.
      tolerations = [
        {
          key      = "nvidia.com/gpu"
          operator = "Equal"
          value    = "true"
          effect   = "NoSchedule"
        }
      ]

      resources = {
        requests = { cpu = "50m", memory = "64Mi" }
        limits   = { cpu = "100m", memory = "128Mi" }
      }
    })
  ]
}
