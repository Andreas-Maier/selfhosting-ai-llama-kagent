output "service_url" {
  description = "In-cluster OpenAI-compatible base URL for llama-server. Pass as llm_base_url to the kagent module."
  value       = "http://llama-server.${kubernetes_namespace_v1.this.metadata[0].name}.svc.cluster.local:8080/v1"
}

output "model_alias" {
  description = "Model name served by llama-server (--alias). Pass as llm_model to the kagent module so the two never drift."
  value       = var.model_alias
}
