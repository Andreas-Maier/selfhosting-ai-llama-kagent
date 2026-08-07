# ECR repository for the am-kagent-bridge container image.
#
# The image is built from bridge/am-kagent-bridge/ and pushed manually
# (or via CI) before the sre-agents module is applied. See
# bridge/am-kagent-bridge/README.md for build + push instructions.

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

resource "aws_ecr_repository" "am_kagent_bridge" {
  name                 = var.repository_name
  image_tag_mutability = "IMMUTABLE"
  force_delete         = true

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "AES256"
  }

  tags = {
    Component = "am-kagent-bridge"
  }
}

# Lifecycle policy: keep the 10 most recent tagged images, expire untagged
# images after 1 day to prevent unbounded storage growth.
resource "aws_ecr_lifecycle_policy" "am_kagent_bridge" {
  repository = aws_ecr_repository.am_kagent_bridge.name

  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Expire untagged images after 1 day"
        selection = {
          tagStatus   = "untagged"
          countType   = "sinceImagePushed"
          countUnit   = "days"
          countNumber = 1
        }
        action = { type = "expire" }
      },
      {
        rulePriority = 2
        description  = "Keep last 10 images (any tag)"
        selection = {
          tagStatus   = "any"
          countType   = "imageCountMoreThan"
          countNumber = 10
        }
        action = { type = "expire" }
      }
    ]
  })
}
