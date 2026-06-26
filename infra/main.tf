provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project     = var.cluster_name
      ManagedBy   = "opentofu"
      Environment = var.environment # MED-02: no longer hardcoded
    }
  }
}

# ── Data sources ───────────────────────────────────────────────────────────────

data "aws_availability_zones" "available" {
  state = "available"
  # Exclude local zones and wavelength zones — EKS managed node groups
  # do not support them.
  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

# ── Provider wiring ────────────────────────────────────────────────────────────
# MED-11: exec-based auth fetches a fresh token on every API call, avoiding
# the 15-minute expiry of aws_eks_cluster_auth that can break long applies
# (GPU node startup + model download can exceed 15 minutes).

provider "kubernetes" {
  host                   = module.eks.cluster_endpoint
  cluster_ca_certificate = base64decode(module.eks.cluster_certificate_authority_data)

  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = ["eks", "get-token", "--cluster-name", module.eks.cluster_name, "--region", var.region]
  }
}

provider "helm" {
  kubernetes {
    host                   = module.eks.cluster_endpoint
    cluster_ca_certificate = base64decode(module.eks.cluster_certificate_authority_data)

    exec {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--cluster-name", module.eks.cluster_name, "--region", var.region]
    }
  }
}

# ── Modules ───────────────────────────────────────────────────────────────────

module "vpc" {
  source = "./modules/vpc"

  cluster_name       = var.cluster_name
  vpc_cidr           = var.vpc_cidr
  availability_zones = slice(data.aws_availability_zones.available.names, 0, 3)
}

module "eks" {
  source = "./modules/eks"

  cluster_name                = var.cluster_name
  kubernetes_version          = var.kubernetes_version
  vpc_id                      = module.vpc.vpc_id
  private_subnet_ids          = module.vpc.private_subnet_ids
  allowed_public_access_cidrs = var.allowed_public_access_cidrs

  system_instance_types = var.system_instance_types
  system_min_size       = var.system_min_size
  system_max_size       = var.system_max_size

  gpu_spot_instance_types     = var.gpu_spot_instance_types
  gpu_ondemand_instance_types = var.gpu_ondemand_instance_types
  gpu_min_size                = var.gpu_min_size
  gpu_max_size                = var.gpu_max_size
  gpu_desired_size            = var.gpu_desired_size
}

module "storage" {
  source = "./modules/storage"

  cluster_name            = var.cluster_name
  cluster_oidc_issuer_url = module.eks.cluster_oidc_issuer_url
  oidc_provider_arn       = module.eks.oidc_provider_arn

  depends_on = [module.eks]
}

module "metrics_server" {
  source = "./modules/metrics-server"

  depends_on = [module.eks]
}

module "gpu_addons" {
  source = "./modules/gpu-addons"

  depends_on = [module.eks, module.storage]
}

module "node_termination_handler" {
  source = "./modules/node-termination-handler"

  cluster_name = var.cluster_name

  # HIGH-04: must run after the cluster and GPU nodes are ready.
  depends_on = [module.eks]
}

module "cluster_autoscaler" {
  source = "./modules/cluster-autoscaler"

  cluster_name            = var.cluster_name
  region                  = var.region
  oidc_provider_arn       = module.eks.oidc_provider_arn
  cluster_oidc_issuer_url = module.eks.cluster_oidc_issuer_url

  # HIGH-07: must run after the cluster; node group CA tags are set at
  # cluster creation time in modules/eks so no additional depends_on needed.
  depends_on = [module.eks]
}

module "ingress" {
  source = "./modules/ingress"

  cluster_name            = var.cluster_name
  region                  = var.region
  vpc_id                  = module.vpc.vpc_id
  cluster_oidc_issuer_url = module.eks.cluster_oidc_issuer_url
  oidc_provider_arn       = module.eks.oidc_provider_arn

  depends_on = [module.eks]
}

module "llama_server" {
  source = "./modules/llama-server"

  # Device plugin must be running before llama-server can claim nvidia.com/gpu.
  # ebs-gp3-retain StorageClass must exist before the PVC can bind.
  depends_on = [module.gpu_addons, module.storage]
}

module "kagent" {
  source = "./modules/kagent"

  llm_base_url = module.llama_server.service_url
  llm_model    = "qwen3-30b"

  depends_on = [module.ingress, module.storage, module.llama_server]
}
