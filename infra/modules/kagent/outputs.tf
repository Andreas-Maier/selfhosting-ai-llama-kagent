output "kagent_ui_hostname" {
  description = <<-EOT
    ALB DNS hostname for the kagent UI (~60 s after apply for AWS to provision).
    Open http://<hostname> in a browser.
  EOT
  value = try(
    kubernetes_ingress_v1.kagent_ui.status[0].load_balancer[0].ingress[0].hostname,
    "ALB not yet provisioned — retry: kubectl get ingress -n ${var.kagent_namespace} kagent-ui -o jsonpath='{.status.loadBalancer.ingress[0].hostname}'"
  )
}
