locals {
  oidc_issuer = replace(var.cluster_oidc_issuer_url, "https://", "")
}

# ── IAM role (IRSA) for Cluster Autoscaler ────────────────────────────────────
# CA needs permissions to describe and set the desired capacity on Auto Scaling
# groups, and to describe EC2 resources for instance-type selection.

data "aws_iam_policy_document" "ca_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [var.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_issuer}:sub"
      values   = ["system:serviceaccount:kube-system:cluster-autoscaler"]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_issuer}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "ca" {
  name               = "${var.cluster_name}-cluster-autoscaler"
  assume_role_policy = data.aws_iam_policy_document.ca_assume_role.json
}

data "aws_iam_policy_document" "ca" {
  statement {
    effect = "Allow"
    actions = [
      "autoscaling:DescribeAutoScalingGroups",
      "autoscaling:DescribeAutoScalingInstances",
      "autoscaling:DescribeLaunchConfigurations",
      "autoscaling:DescribeScalingActivities",
      "autoscaling:DescribeTags",
      "ec2:DescribeImages",
      "ec2:DescribeInstanceTypes",
      "ec2:DescribeLaunchTemplateVersions",
      "ec2:GetInstanceTypesFromInstanceRequirements",
      "eks:DescribeNodegroup",
    ]
    resources = ["*"]
  }

  statement {
    effect = "Allow"
    actions = [
      "autoscaling:SetDesiredCapacity",
      "autoscaling:TerminateInstanceInAutoScalingGroup",
    ]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "autoscaling:ResourceTag/k8s.io/cluster-autoscaler/${var.cluster_name}"
      values   = ["owned"]
    }
  }
}

resource "aws_iam_policy" "ca" {
  name   = "${var.cluster_name}-cluster-autoscaler"
  policy = data.aws_iam_policy_document.ca.json
}

resource "aws_iam_role_policy_attachment" "ca" {
  role       = aws_iam_role.ca.name
  policy_arn = aws_iam_policy.ca.arn
}

# ── Kubernetes ServiceAccount annotated with IRSA role ARN ───────────────────

resource "kubernetes_service_account_v1" "ca" {
  metadata {
    name      = "cluster-autoscaler"
    namespace = "kube-system"
    annotations = {
      "eks.amazonaws.com/role-arn" = aws_iam_role.ca.arn
    }
  }

  depends_on = [aws_iam_role_policy_attachment.ca]
}

# ── Cluster Autoscaler Helm release ───────────────────────────────────────────
# Uses autodiscovery mode — it finds node groups by the tags applied in
# modules/eks:
#   k8s.io/cluster-autoscaler/enabled        = "true"
#   k8s.io/cluster-autoscaler/<cluster-name> = "owned"

resource "helm_release" "cluster_autoscaler" {
  name            = "cluster-autoscaler"
  repository      = "https://kubernetes.github.io/autoscaler"
  chart           = "cluster-autoscaler"
  version         = var.chart_version
  namespace       = "kube-system"
  cleanup_on_fail = true
  wait            = true
  timeout         = 300

  values = [
    yamlencode({
      autoDiscovery = {
        clusterName = var.cluster_name
      }

      awsRegion = var.region

      rbac = {
        serviceAccount = {
          create = false
          name   = kubernetes_service_account_v1.ca.metadata[0].name
        }
      }

      # Expand-only node groups (like the on-demand GPU fallback) are not
      # scaled back down — CA skips scale-down for groups where
      # scale-down is disabled via annotation on the node group.
      extraArgs = {
        balance-similar-node-groups = true
        skip-nodes-with-system-pods = false
        # Give Ollama pods 10 min to complete before evicting on scale-down.
        scale-down-delay-after-add = "10m"
        scale-down-unneeded-time   = "10m"
      }

      resources = {
        requests = { cpu = "100m", memory = "128Mi" }
        limits   = { cpu = "500m", memory = "512Mi" }
      }
    })
  ]

  depends_on = [kubernetes_service_account_v1.ca]
}
