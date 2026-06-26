output "cluster_name" {
  description = "EKS cluster name."
  value       = module.eks.cluster_name
}

output "cluster_endpoint" {
  description = "EKS API server endpoint."
  value       = module.eks.cluster_endpoint
}

# HIGH-06: marked sensitive — the CA cert authenticates TLS to the API server
# and must not appear in CI logs or tofu output dumps.
output "cluster_certificate_authority_data" {
  description = "Base64-encoded certificate authority data for the cluster."
  value       = module.eks.cluster_certificate_authority_data
  sensitive   = true
}

output "cluster_oidc_issuer_url" {
  description = "OIDC issuer URL — used to build IRSA trust policies."
  value       = module.eks.cluster_oidc_issuer_url
}

output "oidc_provider_arn" {
  description = "ARN of the IAM OIDC provider — used in IRSA assume-role policies."
  value       = module.eks.oidc_provider_arn
}

output "gpu_node_group_name" {
  description = "Name of the Spot GPU managed node group."
  value       = "gpu"
}
