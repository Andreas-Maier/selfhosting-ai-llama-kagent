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
  description = "EKS Kubernetes version."
  type        = string
  default     = "1.33"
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

# ── GPU Spot node group ───────────────────────────────────────────────────────

# MED-10: Spot and on-demand GPU groups use separate variables so the Spot
# group can carry a diverse instance list (more chances to find capacity)
# while on-demand stays narrow for cost predictability.

variable "gpu_spot_instance_types" {
  description = <<-EOT
    Instance types for the Spot GPU node group, listed in preference order.
    A diverse list improves Spot availability.
  EOT
  type        = list(string)
  default     = ["g5.2xlarge", "g5.4xlarge", "g5.xlarge", "g4dn.2xlarge"]
}

variable "gpu_ondemand_instance_types" {
  description = <<-EOT
    Instance types for the on-demand GPU fallback node group.
    Kept narrow (single preferred type) for cost predictability.
  EOT
  type        = list(string)
  default     = ["g5.2xlarge"]
}

variable "gpu_min_size" {
  description = "Minimum GPU nodes. 0 allows scale-to-zero when idle."
  type        = number
  default     = 0
}

variable "gpu_max_size" {
  description = "Maximum GPU nodes per node group."
  type        = number
  default     = 5
}

variable "gpu_desired_size" {
  description = "Initial GPU node count on cluster creation (Spot group)."
  type        = number
  default     = 1
}

