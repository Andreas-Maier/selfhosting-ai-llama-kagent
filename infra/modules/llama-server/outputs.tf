output "service_url" {
  description = "In-cluster OpenAI-compatible base URL for llama-server. Pass as llm_base_url to the kagent module."
  value       = "http://llama-server.${kubernetes_namespace_v1.this.metadata[0].name}.svc.cluster.local:8080/v1"
}
