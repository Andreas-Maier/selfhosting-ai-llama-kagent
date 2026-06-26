variable "cluster_name" {
  description = "EKS cluster name — used for IAM role naming and CA autodiscovery tag."
  type        = string
}

variable "region" {
  description = "AWS region the cluster is deployed in."
  type        = string
}

variable "oidc_provider_arn" {
  description = "ARN of the cluster OIDC provider — used to build the IRSA trust policy."
  type        = string
}

variable "cluster_oidc_issuer_url" {
  description = "OIDC issuer URL of the cluster (without trailing slash)."
  type        = string
}

variable "chart_version" {
  description = "Cluster Autoscaler Helm chart version."
  type        = string
  default     = "9.58.0"
}
