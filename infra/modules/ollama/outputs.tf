output "service_url" {
  description = "In-cluster URL for the Ollama API, derived from the Helm release namespace."
  value       = "http://ollama.${helm_release.ollama.namespace}.svc.cluster.local:11434"
}
