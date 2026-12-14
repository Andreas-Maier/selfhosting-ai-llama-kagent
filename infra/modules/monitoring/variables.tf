variable "monitoring_namespace" {
  description = "Kubernetes namespace for kube-prometheus-stack."
  type        = string
  default     = "monitoring"
}

variable "chart_version" {
  description = <<-EOT
    kube-prometheus-stack Helm chart version.
    Check https://github.com/prometheus-community/helm-charts/releases for the
    latest. Pin to a specific version to ensure reproducible applies.
  EOT
  type        = string
  default     = "65.3.1"
}

variable "bridge_webhook_url" {
  description = <<-EOT
    Full URL that Alertmanager uses to POST alert groups to the am-kagent-bridge.
    Default assumes the bridge runs in the kagent namespace and is reachable via
    cluster-internal DNS.
  EOT
  type        = string
  default     = "http://am-kagent-bridge.kagent.svc.cluster.local:8080/alert"
}
