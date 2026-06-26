output "iam_role_arn" {
  description = "ARN of the Cluster Autoscaler IAM role."
  value       = aws_iam_role.ca.arn
}
