variable "cluster_name" {
  description = "EKS cluster name — used to scope the NTH IAM role and chart values."
  type        = string
}

variable "chart_version" {
  description = "AWS Node Termination Handler Helm chart version."
  type        = string
  default     = "0.21.0"
}
