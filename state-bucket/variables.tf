# No defaults. bootstrap.sh sets every value from the config file or the command line.

variable "aws_region" {
  description = "AWS region for the provider and the bucket"
  type        = string
}

variable "aws_account_id" {
  description = "AWS account this configuration may run against"
  type        = string

  validation {
    condition     = can(regex("^[0-9]{12}$", var.aws_account_id))
    error_message = "aws_account_id must be a 12-digit AWS account ID (aws sts get-caller-identity --query Account --output text)."
  }
}

# The environment this bucket is for. Also the Environment tag.
variable "environment" {
  description = "Environment this bucket is for"
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]*$", var.environment))
    error_message = "environment must be lowercase letters, numbers or hyphens, starting with a letter (example: dev)."
  }
}

# STATE_BUCKET_NAME for prod, STATE_BUCKET_NAME-<environment> for the others
variable "state_bucket_name" {
  description = "S3 bucket that stores the environment's Terraform state"
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", var.state_bucket_name))
    error_message = "state_bucket_name must be 3-63 lowercase letters, numbers, dots or hyphens, and start and end with a letter or number."
  }
}
