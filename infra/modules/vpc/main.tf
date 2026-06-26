locals {
  # LOW-02: Private subnets use /20 (4 096 IPs each) — plenty of room for
  # EKS pods which consume secondary ENI IPs from the node's subnet.
  # Public subnets use /24 (256 IPs) — only NAT gateways and ALBs land here,
  # so a large block is wasteful.
  # Using non-contiguous offsets keeps private and public address space clearly
  # separated and leaves room for future subnet additions.
  private_cidrs = [for i in range(3) : cidrsubnet(var.vpc_cidr, 4, i)]       # /20 each
  public_cidrs  = [for i in range(3) : cidrsubnet(var.vpc_cidr, 8, i + 100)] # /24 each
}

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 6.0"

  name = var.cluster_name
  cidr = var.vpc_cidr

  azs             = var.availability_zones
  private_subnets = local.private_cidrs
  public_subnets  = local.public_cidrs

  enable_nat_gateway   = true
  single_nat_gateway   = true # swap to one_nat_gateway_per_az for HA
  enable_dns_hostnames = true
  enable_dns_support   = true

  # ── EKS subnet tags ────────────────────────────────────────────────────────
  # The AWS Load Balancer Controller reads these to discover where to place
  # ALBs. Missing tags cause Ingress objects to stay in a pending state.

  private_subnet_tags = {
    "kubernetes.io/cluster/${var.cluster_name}" = "shared"
    "kubernetes.io/role/internal-elb"           = "1"
  }

  public_subnet_tags = {
    "kubernetes.io/cluster/${var.cluster_name}" = "shared"
    "kubernetes.io/role/elb"                    = "1"
  }
}
