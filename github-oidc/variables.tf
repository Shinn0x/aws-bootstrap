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

# The GitHub environment the role trusts, like dev or prod. Also the Environment tag.
variable "environment" {
  description = "Environment this role is for"
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]*$", var.environment))
    error_message = "environment must be lowercase letters, numbers or hyphens, starting with a letter (example: dev)."
  }
}

# The environment with the plain names: MAIN_ENVIRONMENT in lib/common.sh. bootstrap.sh sets it.
variable "main_environment" {
  description = "Environment whose names get no suffix, e.g. prod"
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]*$", var.main_environment))
    error_message = "main_environment must be lowercase letters, numbers or hyphens, starting with a letter (example: prod)."
  }
}

# Added to every name, and passed to the policy templates, where it picks the environment's
# resources: empty for prod, -<environment> for the others. bootstrap.sh sets it.
variable "name_suffix" {
  description = "Suffix for the role and policy names, e.g. -dev. Also passed to the policy templates."
  type        = string

  validation {
    condition     = can(regex("^(-[a-z][a-z0-9-]*)?$", var.name_suffix))
    error_message = "name_suffix must be empty or a hyphen and the environment name (example: -dev)."
  }

  # A suffix for the wrong environment would give the role that environment's resources.
  # Same rule as suffix_for in lib/common.sh.
  validation {
    condition     = var.name_suffix == (var.environment == var.main_environment ? "" : "-${var.environment}")
    error_message = "name_suffix must be empty for main_environment and -<environment> for the others. bootstrap.sh sets it."
  }
}

# Parameter Store path with the GitHub account: <prefix>/username and <prefix>/account-id
variable "github_parameter_prefix" {
  description = "Parameter Store path for the GitHub account, e.g. /github"
  type        = string

  validation {
    condition     = can(regex("^(/[A-Za-z0-9_.-]+)+$", var.github_parameter_prefix))
    error_message = "github_parameter_prefix must start with / and not end with / (example: /github)."
  }
}

# GitHub repository and branch allowed to assume the role

variable "github_repo" {
  description = "GitHub repository name"
  type        = string
}

variable "github_branch" {
  description = "Branch the role trusts, together with the environment"
  type        = string
}

variable "github_repo_id" {
  description = "Immutable GitHub repository ID"
  type        = string

  validation {
    condition     = can(regex("^[0-9]+$", var.github_repo_id))
    error_message = "github_repo_id must be the numeric GitHub repository ID (gh api repos/OWNER/REPO --jq .id)."
  }
}

# The environment's state bucket. The role may read and write only <prefix>/<environment>/ in it.
variable "state_bucket_name" {
  description = "S3 bucket that stores the environment's Terraform state"
  type        = string
}

# Folder in the state bucket with the project's state. CI may read and write only <prefix>/<environment>/.
variable "state_prefix" {
  description = "Key prefix of the project's state files, e.g. environments"
  type        = string

  validation {
    condition     = can(regex("^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$", var.state_prefix))
    error_message = "state_prefix must not start or end with / (example: environments)."
  }

  # The bootstrap state is under bootstrap/
  validation {
    condition     = var.state_prefix != "bootstrap" && !startswith(var.state_prefix, "bootstrap/")
    error_message = "state_prefix can't be bootstrap or under it. That is where the bootstrap state is kept."
  }
}

# The policies stay in the project repository
variable "policy_dir" {
  description = "Folder with github-actions-policy.json and github-actions-ansible-policy.json"
  type        = string
}
