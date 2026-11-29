# No defaults. bootstrap.sh sets every value from the config file or the command line.

variable "aws_region" {
  description = "AWS region for the provider"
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
