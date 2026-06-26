output "release_name" {
  description = "Helm release name for the Node Termination Handler."
  value       = helm_release.node_termination_handler.name
}
