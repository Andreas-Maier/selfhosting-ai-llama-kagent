output "cluster_name" {
  description = "EKS cluster name."
  value       = module.eks.cluster_name
}

output "cluster_endpoint" {
  description = "EKS API server endpoint."
  value       = module.eks.cluster_endpoint
}

output "kubeconfig_command" {
  description = "Run this to configure kubectl."
  value       = "aws eks update-kubeconfig --region ${var.region} --name ${module.eks.cluster_name}"
}

output "vpc_id" {
  description = "VPC ID."
  value       = module.vpc.vpc_id
}

output "gpu_node_group_name" {
  description = "Name of the Spot GPU managed node group."
  value       = module.eks.gpu_node_group_name
}

# LOW-03: real value derived from the Ingress status, not a kubectl instruction.
output "kagent_ui_hostname" {
  description = <<-EOT
    ALB DNS hostname for the kagent UI (~60 s after apply for AWS to provision).
    Open http://<hostname> in a browser.
  EOT
  value       = module.kagent.kagent_ui_hostname
}
