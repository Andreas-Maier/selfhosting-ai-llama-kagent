output "reactive_agent_name" {
  description = "Name of the sre-reactive-agent Agent CR."
  value       = "sre-reactive-agent"
}

output "optimizer_agent_name" {
  description = "Name of the sre-optimizer-agent Agent CR."
  value       = "sre-optimizer-agent"
}

output "bridge_service_name" {
  description = "Name of the am-kagent-bridge Kubernetes Service."
  value       = kubernetes_service_v1.am_bridge.metadata[0].name
}

output "bridge_service_url" {
  description = "In-cluster URL Alertmanager should POST to."
  value       = "http://am-kagent-bridge.${var.kagent_namespace}.svc.cluster.local:8080/alert"
}
