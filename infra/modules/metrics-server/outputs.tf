output "release_name" {
  description = "Helm release name for metrics-server."
  value       = helm_release.metrics_server.name
}
