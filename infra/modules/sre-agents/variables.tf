variable "kagent_namespace" {
  description = "Namespace where kagent runs. All SRE agent resources are created here."
  type        = string
  default     = "kagent"
}

variable "bridge_image_uri" {
  description = <<-EOT
    Full ECR URI including tag for the am-kagent-bridge container.
    Example: 123456789012.dkr.ecr.us-east-1.amazonaws.com/am-kagent-bridge:0.1.1
    Derived from module.ecr.image_uri in main.tf — do not hardcode.
  EOT
  type        = string
}

variable "system_namespace_blacklist" {
  description = <<-EOT
    Namespaces the SRE agents must never autonomously modify. Enforced via
    system prompt. Injected literally into the agent instructions ConfigMap.
  EOT
  type        = list(string)
  default = [
    "kube-system",
    "kube-public",
    "kube-node-lease",
    "kagent",
    "ate-system",
    "podcertificate-controller-system",
    "llama-server",
    "cert-manager",
    "aws-load-balancer-controller",
    "cluster-autoscaler",
    "gpu-addons",
  ]
}

variable "prometheus_url" {
  description = <<-EOT
    In-cluster Prometheus API base URL. The kagent-tools prometheus provider
    takes the server URL as a tool argument per call and defaults to
    localhost:9090, which does not resolve inside the tool-server pod — the
    system prompt instructs the agent to always pass this URL.
    Wired from module.monitoring.prometheus_url.
  EOT
  type        = string
}

variable "cron_schedule" {
  description = "Cron schedule for the sre-optimizer periodic job (UTC). Default runs every 30 minutes (:00 and :30) — demo cadence."
  type        = string
  default     = "*/30 * * * *"
}
