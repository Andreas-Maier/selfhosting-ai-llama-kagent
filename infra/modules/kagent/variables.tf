variable "llm_base_url" {
  description = <<-EOT
    OpenAI-compatible base URL for the LLM backend.
    Derived from module.llama_server.service_url — do not hardcode.
    Example: http://llama-server.llama-server.svc.cluster.local:8080/v1
  EOT
  type        = string
}

variable "llm_model" {
  description = <<-EOT
    Model name passed to kagent's ModelConfig. Must match the --alias arg
    passed to llama-server (default: qwen3-30b).
  EOT
  type        = string
  default     = "qwen3-30b"
}

variable "kagent_namespace" {
  description = "Kubernetes namespace kagent is installed into."
  type        = string
  default     = "kagent"
}
