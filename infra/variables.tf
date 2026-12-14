variable "cluster_name" {
  description = "Name used as a prefix for all AWS and Kubernetes resources."
  type        = string
  default     = "kagent"
  validation {
    condition     = length(var.cluster_name) > 0 && length(var.cluster_name) <= 40
    error_message = "cluster_name must be between 1 and 40 characters."
  }
}

variable "region" {
  description = "AWS region to deploy into."
  type        = string
  default     = "us-east-1"
}

variable "environment" {
  description = "Deployment environment label applied to all AWS resource tags."
  type        = string
  default     = "production"
  validation {
    condition     = contains(["production", "staging", "dev"], var.environment)
    error_message = "environment must be one of: production, staging, dev."
  }
}

variable "kubernetes_version" {
  description = "EKS Kubernetes version. kagent 1.0 requires 1.37+ (PodCertificateRequest and ClusterTrustBundle GA)."
  type        = string
  default     = "1.37"
}

# ── Network ───────────────────────────────────────────────────────────────────

variable "vpc_cidr" {
  description = "CIDR block for the VPC."
  type        = string
  default     = "10.0.0.0/16"
  validation {
    condition     = can(cidrnetmask(var.vpc_cidr))
    error_message = "vpc_cidr must be a valid CIDR block."
  }
}

# CRIT-01: Restrict the EKS public API endpoint to known egress IPs.
# Set this to your laptop or CI/CD runner NAT IP, e.g. ["203.0.113.42/32"].
# Defaults to 0.0.0.0/0 for ease of first setup — restrict before team use.
variable "allowed_public_access_cidrs" {
  description = "CIDR blocks allowed to reach the EKS public API endpoint."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

# ── System node group ─────────────────────────────────────────────────────────

variable "system_instance_types" {
  description = "Instance types for the CPU-only system node group."
  type        = list(string)
  default     = ["m5.large"]
}

variable "system_min_size" {
  description = "Minimum number of system nodes."
  type        = number
  default     = 2
}

variable "system_max_size" {
  description = "Maximum number of system nodes."
  type        = number
  default     = 4
}

# ── GPU node group (on-demand) ────────────────────────────────────────────────

variable "gpu_instance_types" {
  description = <<-EOT
    Instance types for the (on-demand) GPU node group. Kept narrow (single
    preferred type) for cost predictability.
  EOT
  type        = list(string)
  default     = ["g5.2xlarge"]
}

variable "gpu_max_size" {
  description = "Maximum GPU nodes in the node group (Cluster Autoscaler scale-up headroom)."
  type        = number
  default     = 5
}

