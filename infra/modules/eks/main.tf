locals {
  # Labels and tags shared across both GPU node groups.
  gpu_labels = {
    "nvidia.com/gpu"  = "true"
    "workload-type"   = "gpu-inference"
    "ollama.workload" = "true"
  }

  gpu_taint = {
    gpu_only = {
      key    = "nvidia.com/gpu"
      value  = "true"
      effect = "NO_SCHEDULE"
    }
  }

  # Cluster Autoscaler node group discovery tags.
  # Both GPU groups carry these so CA can manage either.
  ca_tags = {
    "k8s.io/cluster-autoscaler/enabled"             = "true"
    "k8s.io/cluster-autoscaler/${var.cluster_name}" = "owned"
  }
}

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 21.0"

  name               = var.cluster_name
  kubernetes_version = var.kubernetes_version

  vpc_id     = var.vpc_id
  subnet_ids = var.private_subnet_ids

  # CRIT-01: Public endpoint is restricted to the CIDR list supplied at apply
  # time (default 0.0.0.0/0 — set var.allowed_public_access_cidrs to your
  # egress IP before sharing the cluster with a team).
  endpoint_public_access       = true
  endpoint_public_access_cidrs = var.allowed_public_access_cidrs
  endpoint_private_access      = true

  # Enable IRSA — required by EBS CSI, AWS LBC, Cluster Autoscaler, and any
  # pod that needs to assume an IAM role.
  enable_irsa = true

  # HIGH-01: Ship all five control-plane log streams to CloudWatch.
  # This provides an audit trail for kubectl exec, secret access, and API
  # mutations — required by most compliance frameworks.
  enabled_log_types = ["api", "audit", "authenticator", "controllerManager", "scheduler"]

  # HIGH-02: Addon versions are pinned to tested versions for EKS 1.33.
  # Update in a dedicated PR after consulting:
  # https://docs.aws.amazon.com/eks/latest/userguide/managing-add-ons.html
  # EBS CSI is managed in modules/storage to keep its IAM concerns together.
  addons = {
    # before_compute = true installs each addon before any node group boots.
    # The module routes these through aws_eks_addon.before_compute which has
    # no depends_on the node groups — guaranteeing vpc-cni, coredns, and
    # kube-proxy are present on the node filesystem before kubelet starts.
    # Without this, nodes boot in parallel with addon installation and the
    # kubelet reports "cni plugin not initialized" until the race resolves.
    coredns = {
      addon_version  = "v1.12.4-eksbuild.18"
      before_compute = true
    }
    kube-proxy = {
      addon_version  = "v1.33.10-eksbuild.13"
      before_compute = true
    }
    vpc-cni = {
      addon_version  = "v1.22.2-eksbuild.1"
      before_compute = true
    }
  }

  # ── Node groups ────────────────────────────────────────────────────────────

  eks_managed_node_groups = {

    # CPU-only nodes — run kagent, kube-system, and all non-GPU workloads.
    system = {
      name           = "system"
      ami_type       = "AL2023_x86_64_STANDARD"
      instance_types = var.system_instance_types
      capacity_type  = "ON_DEMAND"

      min_size     = var.system_min_size
      max_size     = var.system_max_size
      desired_size = var.system_min_size

      labels = {
        role = "system"
      }
    }

    # GPU Spot nodes — primary pool for Ollama inference.
    # HIGH-05: desired_size is managed by Cluster Autoscaler at runtime.
    # The EKS module v21 already ignores scaling_config[0].desired_size in its
    # internal lifecycle block, so no lifecycle passthrough is needed here.
    gpu = {
      name           = "gpu"
      ami_type       = "AL2023_x86_64_NVIDIA"
      instance_types = var.gpu_spot_instance_types
      capacity_type  = "SPOT"

      min_size     = var.gpu_min_size
      max_size     = var.gpu_max_size
      desired_size = var.gpu_desired_size

      labels = local.gpu_labels
      taints = local.gpu_taint
      tags   = local.ca_tags
    }

    # GPU on-demand fallback — active pool while Spot is unavailable.
    # Starts at desired_size = 1 so Ollama has a node to schedule on.
    # Cluster Autoscaler manages scaling from here.
    # MED-10: separate variable from the Spot group.
    gpu-ondemand = {
      name           = "gpu-ondemand"
      ami_type       = "AL2023_x86_64_NVIDIA"
      instance_types = var.gpu_ondemand_instance_types
      capacity_type  = "ON_DEMAND"

      min_size     = 0
      max_size     = var.gpu_max_size
      desired_size = 1

      labels = local.gpu_labels
      taints = local.gpu_taint
      tags   = local.ca_tags
    }
  }

  # LOW-09: enable_cluster_creator_admin_permissions grants the IAM identity
  # that runs tofu apply full cluster-admin access. This is intentional — tofu
  # must be able to create StorageClasses, Helm releases, and Ingress objects
  # in the same apply as the cluster. Replace with explicit access_entries if
  # you adopt a dedicated CD role with narrower permissions.
  enable_cluster_creator_admin_permissions = true
}
