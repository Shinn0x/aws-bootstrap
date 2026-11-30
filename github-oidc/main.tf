# Get the current AWS Account ID
data "aws_caller_identity" "current" {

}

# The account's GitHub OIDC provider, made once by hand (README: Usage). Every role trusts it.
data "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"
}

# Older states had the provider here. Forget it without deleting it.
removed {
  from = aws_iam_openid_connect_provider.github

  lifecycle {
    destroy = false
  }
}

# GitHub account name and ID, stored in Parameter Store once per AWS account
data "aws_ssm_parameter" "github_owner" {
  name = "${var.github_parameter_prefix}/username"
}

data "aws_ssm_parameter" "github_owner_id" {
  name = "${var.github_parameter_prefix}/account-id"
}

locals {
  # String parameters. insecure_value keeps them readable in plans and outputs.
  github_owner    = data.aws_ssm_parameter.github_owner.insecure_value
  github_owner_id = data.aws_ssm_parameter.github_owner_id.insecure_value

  # The sub claim of a job that uses a GitHub environment, in GitHub's immutable and name forms:
  #   repo:OWNER@OWNER_ID/REPO@REPO_ID:environment:ENVIRONMENT
  #   repo:OWNER/REPO:environment:ENVIRONMENT
  # Either is accepted. The ID claims below pin the repository either way.
  github_oidc_subject         = "repo:${local.github_owner}@${local.github_owner_id}/${var.github_repo}@${var.github_repo_id}:environment:${var.environment}"
  github_oidc_subject_by_name = "repo:${local.github_owner}/${var.github_repo}:environment:${var.environment}"

  # Claims every token must match. AWS STS checks these GitHub claims since January 2026.
  github_claims = {
    repository_owner_id = local.github_owner_id
    repository_id       = var.github_repo_id
    environment         = var.environment
    ref                 = "refs/heads/${var.github_branch}"
  }
}

# Only jobs in this repository, in this GitHub environment and on this branch, can assume the role
data "aws_iam_policy_document" "github_assume_role" {
  statement {
    effect = "Allow"

    actions = [
      "sts:AssumeRoleWithWebIdentity"
    ]

    principals {
      type = "Federated"

      identifiers = [
        data.aws_iam_openid_connect_provider.github.arn
      ]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"

      values = [
        "sts.amazonaws.com"
      ]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"

      values = [
        local.github_oidc_subject,
        local.github_oidc_subject_by_name
      ]
    }

    dynamic "condition" {
      for_each = local.github_claims

      content {
        test     = "StringEquals"
        variable = "token.actions.githubusercontent.com:${condition.key}"
        values   = [condition.value]
      }
    }
  }
}

# The CI role for one environment
resource "aws_iam_role" "github_actions" {
  name               = "github-actions-terraform-role${var.name_suffix}"
  assume_role_policy = data.aws_iam_policy_document.github_assume_role.json

  # Stop before changing the trust policy if a parameter holds the wrong thing
  lifecycle {
    precondition {
      condition     = can(regex("^[0-9]+$", local.github_owner_id))
      error_message = "${var.github_parameter_prefix}/account-id must be the numeric GitHub account ID (gh api users/OWNER --jq .id)."
    }
    precondition {
      condition     = can(regex("^[A-Za-z0-9]([A-Za-z0-9-]{0,37}[A-Za-z0-9])?$", local.github_owner))
      error_message = "${var.github_parameter_prefix}/username must be a GitHub username."
    }
  }
}

# Same for every project: the identity check and the environment's own state.
# Only files under state_prefix/<environment>/, so CI can't reach another environment
# or the bootstrap state under bootstrap/.
data "aws_iam_policy_document" "github_actions_state" {
  statement {
    sid       = "AllowIdentityCheck"
    actions   = ["sts:GetCallerIdentity"]
    resources = ["*"]
  }

  statement {
    sid       = "TerraformStateBucketAccess"
    actions   = ["s3:ListBucket", "s3:GetBucketVersioning"]
    resources = ["arn:aws:s3:::${var.state_bucket_name}"]
  }

  statement {
    sid       = "TerraformStateObjectAccess"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = ["arn:aws:s3:::${var.state_bucket_name}/${var.state_prefix}/${var.environment}/*"]
  }
}

resource "aws_iam_policy" "github_actions_state" {
  name        = "github-actions-state-policy${var.name_suffix}"
  description = "Identity check and Terraform state access for GitHub Actions"
  policy      = data.aws_iam_policy_document.github_actions_state.json
}

resource "aws_iam_role_policy_attachment" "github_actions_state" {
  role       = aws_iam_role.github_actions.name
  policy_arn = aws_iam_policy.github_actions_state.arn
}

# The project's Terraform policy, from the JSON file in the project
resource "aws_iam_policy" "github_actions" {
  name = "github-actions-terraform-policy${var.name_suffix}"
  # Out of date: github-actions-state-policy gives state access, this one the project's resources.
  # Kept, because changing the description would force Terraform to replace the policy.
  description = "Permissions for GitHub Actions Terraform state access"

  # Account ID comes from the config file, so it is never committed.
  # environment and name_suffix let the JSON name each environment's own resources.
  policy = templatefile("${var.policy_dir}/github-actions-policy.json", {
    aws_region  = var.aws_region
    account_id  = var.aws_account_id
    environment = var.environment
    name_suffix = var.name_suffix
  })
}

# Attach the policy to the GitHub Actions role
resource "aws_iam_role_policy_attachment" "github_actions" {
  role       = aws_iam_role.github_actions.name
  policy_arn = aws_iam_policy.github_actions.arn
}

# Ansible bucket and SSM sessions. Separate because the first policy is near the size limit
resource "aws_iam_policy" "github_actions_ansible" {
  name        = "github-actions-ansible-policy${var.name_suffix}"
  description = "Permissions for GitHub Actions to run Ansible over SSM"

  policy = templatefile("${var.policy_dir}/github-actions-ansible-policy.json", {
    aws_region  = var.aws_region
    account_id  = var.aws_account_id
    environment = var.environment
    name_suffix = var.name_suffix
  })
}

resource "aws_iam_role_policy_attachment" "github_actions_ansible" {
  role       = aws_iam_role.github_actions.name
  policy_arn = aws_iam_policy.github_actions_ansible.arn
}
