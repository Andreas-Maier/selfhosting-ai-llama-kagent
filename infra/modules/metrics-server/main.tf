# metrics-server — Kubernetes Metrics API
#
# Provides the metrics.k8s.io API used by:
#   kubectl top nodes / kubectl top pods
#   Horizontal Pod Autoscaler (HPA)
#
# Note: Prometheus scrapes metrics via its own pipeline and does not use
# this API. metrics-server and Prometheus serve different consumers.
#
# --kubelet-insecure-tls is required on EKS. Kubelets use self-signed
# certificates that metrics-server cannot verify without this flag.
# This is standard practice on EKS and documented by AWS.

resource "helm_release" "metrics_server" {
  name            = "metrics-server"
  repository      = "https://kubernetes-sigs.github.io/metrics-server"
  chart           = "metrics-server"
  version         = var.chart_version
  namespace       = "kube-system"
  cleanup_on_fail = true
  wait            = true
  timeout         = 120

  values = [
    yamlencode({
      args = ["--kubelet-insecure-tls"]

      resources = {
        requests = { cpu = "50m", memory = "64Mi" }
        limits   = { cpu = "100m", memory = "128Mi" }
      }
    })
  ]
}
