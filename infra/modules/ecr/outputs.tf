output "repository_url" {
  description = "Full ECR repository URI (without tag). Pass to sre-agents module as bridge_image_repo."
  value       = aws_ecr_repository.am_kagent_bridge.repository_url
}

output "image_uri" {
  description = "Full ECR image URI including default tag. Override bridge_image_tag in sre-agents if needed."
  value       = "${aws_ecr_repository.am_kagent_bridge.repository_url}:0.1.1"
}
