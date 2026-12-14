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

  gpu_instance_types = var.gpu_instance_types
  gpu_max_size       = var.gpu_max_size
}

module "storage" {
  source = "./modules/storage"

  cluster_name            = var.cluster_name
  cluster_oidc_issuer_url = module.eks.cluster_oidc_issuer_url
  oidc_provider_arn       = module.eks.oidc_provider_arn

  depends_on = [module.eks]
}

# ── Shared namespaces ─────────────────────────────────────────────────────────
#
# Created at the root so module.kagent_db (CNPG cluster + secret bootstrap)
# and module.kagent (charts + agents) can share them without a module
# dependency cycle.
#
# The kagent namespace carries the ate.dev/api-access=true label so the
# kagent controller can reach the Agent Substrate API server through its
# default-deny NetworkPolicy. Without the label the controller fails at
# startup with `context deadline exceeded`.

resource "kubernetes_namespace_v1" "kagent" {
  metadata {
    name = "kagent"
    labels = {
      "ate.dev/api-access" = "true"
    }
  }
}

resource "kubernetes_namespace_v1" "ate_system" {
  metadata {
    name = "ate-system"
  }
}

resource "kubernetes_namespace_v1" "podcert_system" {
  metadata {
    name = "podcertificate-controller-system"
  }
}

# ── CloudNativePG operator ─────────────────────────────────────────────────────
#
# Installs the CNPG operator (postgresql.cnpg.io/v1 Cluster CRD). Consumed by
# the Alerta Helm chart (alerta/charts/alerta) which defines its own Cluster
# resource. Must land after EKS + storage (ebs-gp3 StorageClass) so the first
# CNPG Cluster can bind a PVC immediately. No Alerta resources are created here
# -- the chart is `helm install`ed manually.

module "cnpg" {
  source = "./modules/cnpg"

  depends_on = [module.eks, module.storage]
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

module "kagent_db" {
  source = "./modules/kagent-db"

  cluster_name     = var.cluster_name
  kagent_namespace = kubernetes_namespace_v1.kagent.metadata[0].name

  # CNPG operator must be running; ebs-gp3 StorageClass must exist.
  depends_on = [module.cnpg, module.storage, kubernetes_namespace_v1.kagent]
}

module "kagent" {
  source = "./modules/kagent"

  llm_base_url            = module.llama_server.service_url
  llm_model               = module.llama_server.model_alias
  cluster_oidc_issuer_url = module.eks.cluster_oidc_issuer_url
  podcert_namespace       = kubernetes_namespace_v1.podcert_system

  # kagent 1.0 + Agent Substrate read their PostgreSQL connection strings
  # from the Secrets module.kagent_db's bootstrap Job creates. Namespaces
  # are root-level resources.
  depends_on = [
    module.ingress,
    module.storage,
    module.llama_server,
    module.kagent_db,
    kubernetes_namespace_v1.kagent,
    kubernetes_namespace_v1.ate_system,
  ]
}

# ── Monitoring stack (kube-prometheus-stack) ──────────────────────────────────
#
# Installs Prometheus, Alertmanager, node-exporter, kube-state-metrics.
# Must land after EKS (for storage classes) and before sre-agents.
# Grafana is disabled — kagent 1.0 dropped the grafana-mcp subchart and the
# SRE agents query Prometheus directly through kagent-tool-server.

module "monitoring" {
  source = "./modules/monitoring"

  depends_on = [module.eks, module.storage]
}

# ── ECR repository for am-kagent-bridge ───────────────────────────────────────
#
# Creates the repository. You must build + push the image before applying
# module.sre_agents. See bridge/am-kagent-bridge/README.md.

module "ecr" {
  source = "./modules/ecr"

  depends_on = [module.eks]
}

# ── SRE Agents (Loop A + Loop B) ─────────────────────────────────────────────
#
# Deploys the shared Harness, both AgentTemplates, both Agents, the
# am-kagent-bridge, and the nightly CronJob.
# Depends on: kagent (api.kagent.dev CRDs + controller + substrate must be
# running), monitoring (Prometheus URL in the agent prompts), and ecr (image
# must exist before the bridge Deployment starts).

module "sre_agents" {
  source = "./modules/sre-agents"

  bridge_image_uri = module.ecr.image_uri
  prometheus_url   = module.monitoring.prometheus_url

  depends_on = [module.kagent, module.monitoring, module.ecr]
}
