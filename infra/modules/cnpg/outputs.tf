output "namespace" {
  value       = var.namespace
  description = "Namespace where the CNPG operator runs."
}

output "chart_version" {
  value       = var.chart_version
  description = "Installed CNPG chart version."
}
