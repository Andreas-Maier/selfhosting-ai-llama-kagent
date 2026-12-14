output "prometheus_url" {
  description = "In-cluster Prometheus API base URL. Passed to the sre-agents module for the kagent-tool-server prometheus tools."
  value       = "http://kube-prometheus-stack-prometheus.${var.monitoring_namespace}.svc.cluster.local:9090"
}

output "alertmanager_url" {
  description = "In-cluster Alertmanager API base URL."
  value       = "http://kube-prometheus-stack-alertmanager.${var.monitoring_namespace}.svc.cluster.local:9093"
}
