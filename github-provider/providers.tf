# Terraform and AWS provider versions
terraform {
  # 1.10 or newer for the S3 lock file
  required_version = ">= 1.10.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }

  # bootstrap.sh fills in the bucket, key and region
  backend "s3" {}
}

# Fixed tags. Every repository in the account shares the provider.
locals {
  common_tags = {
    Purpose   = "github-oidc"
    ManagedBy = "Terraform"
  }
}

# Configure the AWS provider
provider "aws" {
  region = var.aws_region

  # Fail before any change if the credentials belong to a different account
  allowed_account_ids = [var.aws_account_id]

  # Add common tags to all resources
  default_tags {
    tags = local.common_tags
  }
}
