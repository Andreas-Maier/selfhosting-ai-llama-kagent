output "lbc_role_arn" {
  description = "ARN of the AWS Load Balancer Controller IAM role."
  value       = aws_iam_role.lbc.arn
}
