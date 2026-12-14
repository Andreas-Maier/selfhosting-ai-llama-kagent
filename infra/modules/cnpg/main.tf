# cnpg -- CloudNativePG operator
#
# Installs the CloudNativePG operator via Helm. The operator provides the
# `postgresql.cnpg.io/v1` Cluster CRD consumed by the Alerta Helm chart
# (alerta/charts/alerta/templates/postgres-cluster.yaml).
#
# No database clusters are created here -- that is the chart's responsibility.
# This module only ensures the operator + CRDs are present before any Cluster
# resource is applied.

resource "helm_release" "cnpg" {
  name             = "cnpg"
  repository       = "https://cloudnative-pg.github.io/charts"
  chart            = "cloudnative-pg"
  version          = var.chart_version
  namespace        = var.namespace
  create_namespace = true
  cleanup_on_fail  = true

  # Wait for CRDs + operator pod before any Cluster resource is applied.
  wait    = true
  timeout = 600
}
