locals {
  oidc_issuer = replace(var.cluster_oidc_issuer_url, "https://", "")
}

# ── IAM role for the EBS CSI controller ───────────────────────────────────────

data "aws_iam_policy_document" "ebs_csi_assume_role" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    effect  = "Allow"

    principals {
      type        = "Federated"
      identifiers = [var.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_issuer}:sub"
      values   = ["system:serviceaccount:kube-system:ebs-csi-controller-sa"]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_issuer}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "ebs_csi" {
  name               = "${var.cluster_name}-ebs-csi"
  assume_role_policy = data.aws_iam_policy_document.ebs_csi_assume_role.json
}

resource "aws_iam_role_policy_attachment" "ebs_csi" {
  role       = aws_iam_role.ebs_csi.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}

# ── EBS CSI driver — EKS managed addon ────────────────────────────────────────

resource "aws_eks_addon" "ebs_csi" {
  cluster_name                = var.cluster_name
  addon_name                  = "aws-ebs-csi-driver"
  addon_version               = "v1.68.0-eksbuild.1" # latest build on the EKS 1.37 compatibility list
  resolve_conflicts_on_create = "OVERWRITE"          # MED-06
  resolve_conflicts_on_update = "OVERWRITE"

  service_account_role_arn = aws_iam_role.ebs_csi.arn

  depends_on = [aws_iam_role_policy_attachment.ebs_csi]
}

# ── Default gp3 StorageClass (workloads without an explicit storageClassName) ──
#
# WaitForFirstConsumer delays EBS volume creation until the pod is scheduled,
# guaranteeing the volume lands in the same AZ as the GPU node.
# reclaim_policy = Delete is intentional for ephemeral / re-creatable data.
# Ollama model weights use a separate Retain-policy class (see below).

resource "kubernetes_storage_class_v1" "ebs_gp3" {
  metadata {
    name = "ebs-gp3"
    annotations = {
      "storageclass.kubernetes.io/is-default-class" = "true"
    }
  }

  storage_provisioner    = "ebs.csi.aws.com"
  volume_binding_mode    = "WaitForFirstConsumer"
  reclaim_policy         = "Delete"
  allow_volume_expansion = true

  parameters = {
    type       = "gp3"
    iops       = "3000"
    throughput = "125"
    encrypted  = "true"
  }

  depends_on = [aws_eks_addon.ebs_csi]
}

# ── MED-09: Retain-policy StorageClass for Ollama model weights ───────────────
#
# Deleting the Ollama Helm release (upgrade gone wrong, tofu destroy partial
# run) would destroy the default-class PVC and its EBS volume, requiring a
# full re-download of potentially 40–100 GB of model weights.
#
# With reclaim_policy = Retain, deleting the PVC leaves the EBS volume intact.
# The volume can be re-attached to a new PVC via spec.volumeName.

resource "kubernetes_storage_class_v1" "ebs_gp3_retain" {
  metadata {
    name = "ebs-gp3-retain"
  }

  storage_provisioner    = "ebs.csi.aws.com"
  volume_binding_mode    = "WaitForFirstConsumer"
  reclaim_policy         = "Retain"
  allow_volume_expansion = true

  parameters = {
    type       = "gp3"
    iops       = "3000"
    throughput = "125"
    encrypted  = "true"
  }

  depends_on = [aws_eks_addon.ebs_csi]
}
