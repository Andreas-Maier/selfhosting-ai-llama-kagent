variable "image" {
  description = <<-EOT
    llama-server container image. Pin to a specific build for reproducibility.
    Must be >= b10896: Qwen3.8-27B uses the qwen3_5 architecture (hybrid
    linear/full attention + MTP layers), first supported in llama.cpp b10896.
    Older builds fail to load the GGUF.
  EOT
  type        = string
  default     = "ghcr.io/ggml-org/llama.cpp:server-cuda13-b11028"
}

variable "model_url" {
  description = "Direct download URL for the GGUF model file from HuggingFace."
  type        = string
  default     = "https://huggingface.co/bartowski/Qwen3.8-27B-GGUF/resolve/main/Qwen3.8-27B-Q4_K_L.gguf"
}

variable "model_filename" {
  description = "Filename of the GGUF model on the PVC. Must match the downloaded file."
  type        = string
  default     = "Qwen3.8-27B-Q4_K_L.gguf"
}

variable "model_alias" {
  description = <<-EOT
    Model name returned by llama-server /v1/models (--alias arg). kagent's
    ModelConfig must request exactly this name. Exported as module output and
    wired into module.kagent.llm_model so the two can never drift.
  EOT
  type        = string
  default     = "qwen3.8-27b"
}

variable "context_size" {
  description = <<-EOT
    Context window in tokens (-c arg). At 65536 with 1 parallel slot on
    Qwen3.8-27B Q4_K_L (hybrid attention — only 16 of 64 layers hold a KV
    entry, ~32 KB/token at q8_0):
      model VRAM  ~ 18.8 GB (Q4_K_L weights, imatrix)
      KV cache    ~  2.1 GB (q8_0, 65536 tokens)
      runtime     ~  1.0 GB (CUDA context + compute buffers)
      total       ~ 21.9 GB — fits the ~23.5 GB usable on an A10G (g5)
    If the pod OOMs at load, drop to 49152 (KV ~1.6 GB).
    64k covers a full SRE agent run: ~1k system prompt + up to ~14k tool
    schemas + alert/task payload + 8-12 turns of reasoning and tool results.
  EOT
  type        = number
  default     = 65536
}

variable "kv_cache_type" {
  description = <<-EOT
    KV cache quantization (--cache-type-k/--cache-type-v). q8_0 halves KV
    VRAM vs f16 with negligible quality loss, and the Qwen3.8-27B KV is
    already small thanks to hybrid attention. Requires Flash Attention,
    which is always enabled (-fa on).
  EOT
  type        = string
  default     = "q8_0"
}

variable "speculative_decoding" {
  description = <<-EOT
    Enable MTP speculative decoding (--spec-type draft-mtp). Qwen3.8-27B has
    built-in MTP layers acting as a draft model (~2x decode speed). Disabled
    by default: speculative decoding combined with --jinja tool calling is
    newer code paths — enable only after verifying agent tool calls still
    parse correctly.
  EOT
  type        = bool
  default     = false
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
  description = "EBS volume size for GGUF model storage. Qwen3.8-27B-Q4_K_L.gguf is 18.8 GB."
  type        = string
  default     = "50Gi"
}
