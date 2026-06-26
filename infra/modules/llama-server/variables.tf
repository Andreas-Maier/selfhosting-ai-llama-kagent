variable "image" {
  description = "llama-server container image. Pin to a specific build for reproducibility."
  type        = string
  default     = "ghcr.io/ggml-org/llama.cpp:server-cuda13-b9717"
}

variable "model_url" {
  description = "Direct download URL for the GGUF model file from HuggingFace."
  type        = string
  default     = "https://huggingface.co/Qwen/Qwen3-30B-A3B-GGUF/resolve/main/Qwen3-30B-A3B-Q4_K_M.gguf"
}

variable "model_filename" {
  description = "Filename of the GGUF model on the PVC. Must match the downloaded file."
  type        = string
  default     = "Qwen3-30B-A3B-Q4_K_M.gguf"
}

variable "context_size" {
  description = <<-EOT
    Context window in tokens (-c arg). At 32768 with 1 parallel slot on
    Qwen3-30B-A3B-Q4_K_M (MoE — small KV cache):
      model VRAM  ~ 18.6 GB
      KV cache    ~  0.6 GB
      runtime     ~  0.5 GB
      total       ~ 19.7 GB — fits in 23 GB with 3.3 GB headroom
  EOT
  type        = number
  default     = 32768
}

variable "gpu_layers" {
  description = "Number of model layers to offload to GPU (-ngl arg). 99 forces all layers onto GPU."
  type        = number
  default     = 99
}

variable "parallel" {
  description = <<-EOT
    Number of concurrent request slots (--parallel arg).
    1 gives each conversation the full context window.
    Increase only if you need multiple simultaneous users.
  EOT
  type        = number
  default     = 1
}

variable "reasoning_budget" {
  description = <<-EOT
    Maximum tokens the model may spend in thinking mode before responding
    (--reasoning-budget arg). Caps Qwen3's internal chain-of-thought to
    control time-to-first-token. 512 is a good balance for agent tool
    calling — enough reasoning for structured decisions, not so much that
    latency becomes noticeable. Set to 0 to disable thinking entirely.
  EOT
  type        = number
  default     = 512
}

variable "pvc_size" {
  description = "EBS volume size for GGUF model storage. Qwen3-30B-A3B-Q4_K_M.gguf is 18.6 GB."
  type        = string
  default     = "50Gi"
}
