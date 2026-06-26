# CRIT-03: Partial backend configuration.
#
# The bucket and DynamoDB table names are NOT stored here — keeping
# environment-specific values out of version control.
# Pass them at init time via backend.hcl (see backend.hcl.example):
#
#   tofu init -backend-config=backend.hcl
#
# Bootstrap (one-time, before first `tofu init`):
#   aws s3api create-bucket \
#     --bucket <tf_state_bucket> \
#     --region us-east-1
#
#   aws s3api put-bucket-versioning \
#     --bucket <tf_state_bucket> \
#     --versioning-configuration Status=Enabled
#
#   aws dynamodb create-table \
#     --table-name <tf_lock_table> \
#     --attribute-definitions AttributeName=LockID,AttributeType=S \
#     --key-schema AttributeName=LockID,KeyType=HASH \
#     --billing-mode PAY_PER_REQUEST \
#     --region us-east-1

terraform {
  backend "s3" {
    key     = "kagent/terraform.tfstate"
    region  = "us-east-1"
    encrypt = true
  }
}
