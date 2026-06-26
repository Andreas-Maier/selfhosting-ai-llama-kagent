variable "ollama_models" {
  description = <<-EOT
    Models to pull at container startup via the Ollama Helm chart's
    ollama.models.pull list. The chart runs an init container that pulls
    each model before the server accepts traffic. Larger models add minutes
    to the first startup — subsequent restarts skip the pull if the EBS
    volume already holds the model files.
    Note: Ollama does not publish a qwen3:27b tag — qwen3:32b-q4_K_M is
    the closest dense model at that parameter scale (20 GB on disk).
  EOT
  type        = list(string)
  default     = ["qwen3:32b-q4_K_M"]
  validation {
    condition     = length(var.ollama_models) > 0
    error_message = "At least one model must be specified."
  }
}

variable "pvc_size" {
  description = <<-EOT
    EBS volume size for Ollama model storage (ebs-gp3-retain StorageClass).
      3B  Q4  ~  2 GB
      8B  Q4  ~  5 GB
      14B Q4  ~  9 GB
      32B Q4  ~ 20 GB  ← qwen3:32b-q4_K_M
      70B Q4  ~ 40 GB
    50Gi covers qwen3:32b-q4_K_M with room for working files.
  EOT
  type        = string
  default     = "50Gi"
}
