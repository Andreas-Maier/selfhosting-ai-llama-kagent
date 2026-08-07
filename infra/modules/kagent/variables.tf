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
    passed to llama-server (default: qwen3.8-27b). Wired from
    module.llama_server.model_alias in infra/main.tf.
  EOT
  type        = string
  default     = "qwen3.8-27b"
}

variable "kagent_namespace" {
  description = "Kubernetes namespace kagent is installed into."
  type        = string
  default     = "kagent"
}

variable "cluster_oidc_issuer_url" {
  description = <<-EOT
    OIDC issuer URL of the EKS cluster. Used in the ate-api-authentication
    ConfigMap so the Agent Substrate API server accepts Kubernetes
    ServiceAccount tokens from this cluster's issuer. Wired from
    module.eks.cluster_oidc_issuer_url.
  EOT
  type        = string
}

variable "podcert_namespace" {
  description = <<-EOT
    Reference to the root-level podcertificate-controller-system namespace
    resource. Passed as a resource reference (not a string) so the substrate
    PodCertificate chart release orders after the namespace exists.
  EOT
  type        = any
}
