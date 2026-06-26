variable "cluster_name" {
  description = "EKS cluster name — used as a prefix for all resources created by this module."
  type        = string
  validation {
    condition     = length(var.cluster_name) > 0 && length(var.cluster_name) <= 40
    error_message = "cluster_name must be between 1 and 40 characters."
  }
}

variable "kubernetes_version" {
  description = "EKS Kubernetes version (e.g. \"1.33\")."
  type        = string
}

variable "vpc_id" {
  description = "ID of the VPC the cluster is deployed into."
  type        = string
}

variable "private_subnet_ids" {
  description = "List of private subnet IDs for node groups."
  type        = list(string)
}

variable "allowed_public_access_cidrs" {
  description = <<-EOT
    CIDR blocks permitted to reach the EKS public API endpoint.
    Set to your laptop/office egress IP (e.g. ["203.0.113.42/32"]).
    Defaults to 0.0.0.0/0 — restrict this before sharing the cluster.
  EOT
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

# ── System node group ─────────────────────────────────────────────────────────

variable "system_instance_types" {
  description = "Instance types for the CPU-only system node group."
  type        = list(string)
}

variable "system_min_size" {
  description = "Minimum number of system nodes."
  type        = number
}

variable "system_max_size" {
  description = "Maximum number of system nodes."
  type        = number
}

# ── GPU Spot node group ───────────────────────────────────────────────────────

variable "gpu_spot_instance_types" {
  description = <<-EOT
    Instance types for the Spot GPU node group, listed in preference order.
    A diverse list improves Spot availability — EKS picks from whichever
    type has capacity at the time.
  EOT
  type        = list(string)
}

variable "gpu_min_size" {
  description = "Minimum GPU nodes across both Spot and on-demand groups."
  type        = number
}

variable "gpu_max_size" {
  description = "Maximum GPU nodes per node group."
  type        = number
}

variable "gpu_desired_size" {
  description = "Initial GPU node count on cluster creation (Spot group only)."
  type        = number
}

# ── GPU on-demand fallback node group ─────────────────────────────────────────

variable "gpu_ondemand_instance_types" {
  description = <<-EOT
    Instance types for the on-demand GPU fallback group.
    Kept narrow (single preferred type) for cost predictability.
    Cluster Autoscaler scales this up when Spot capacity is exhausted.
  EOT
  type        = list(string)
}
