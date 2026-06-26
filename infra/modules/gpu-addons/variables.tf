# LOW-10: Using yamlencode for tolerations instead of fragile index-based
# set{} blocks, which don't merge correctly with chart defaults.

variable "chart_version" {
  description = "NVIDIA Device Plugin Helm chart version."
  type        = string
  default     = "0.19.2"
}
