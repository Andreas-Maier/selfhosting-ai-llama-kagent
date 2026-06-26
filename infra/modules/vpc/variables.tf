variable "cluster_name" {
  description = "EKS cluster name — used as a prefix on all VPC resources."
  type        = string
  validation {
    condition     = length(var.cluster_name) > 0 && length(var.cluster_name) <= 40
    error_message = "cluster_name must be between 1 and 40 characters."
  }
}

variable "vpc_cidr" {
  description = "IPv4 CIDR block for the VPC (e.g. \"10.0.0.0/16\")."
  type        = string
  validation {
    condition     = can(cidrnetmask(var.vpc_cidr))
    error_message = "vpc_cidr must be a valid CIDR block."
  }
}

variable "availability_zones" {
  description = "List of AZ names to deploy subnets into. Exactly 3 required."
  type        = list(string)
  validation {
    condition     = length(var.availability_zones) == 3
    error_message = "Exactly 3 availability zones must be provided."
  }
}
