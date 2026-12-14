output "db_host" {
  description = "In-cluster rw service hostname of the CNPG cluster."
  value       = "${var.cluster_name}-db-rw.${var.kagent_namespace}.svc.cluster.local"
}

output "db_port" {
  description = "PostgreSQL port."
  value       = 5432
}

output "db_name" {
  description = "Application database name shared by kagent (schema kagent) and Agent Substrate (schema substrate)."
  value       = "kagent"
}
