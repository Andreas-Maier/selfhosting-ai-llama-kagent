variable "chart_version" {
  type        = string
  description = "CloudNativePG Helm chart version."
  default     = "0.22.1"
}

variable "namespace" {
  type        = string
  description = "Namespace into which the CNPG operator is installed."
  default     = "cnpg-system"
}
