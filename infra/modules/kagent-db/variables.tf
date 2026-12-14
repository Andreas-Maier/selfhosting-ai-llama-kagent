variable "cluster_name" {
  description = "Prefix for the CNPG Cluster resource and derived names (hostnames, pod selectors)."
  type        = string
}

variable "kagent_namespace" {
  description = "Namespace for the CNPG Cluster, the kagent connection Secrets, and the bootstrap Job."
  type        = string
  default     = "kagent"
}
