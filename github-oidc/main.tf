# Get the current AWS Account ID
data "aws_caller_identity" "current" {

}

# Register GitHub as an OIDC identity provider in AWS
resource "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"

  client_id_list = [
    "sts.amazonaws.com"
  ]
}

# GitHub account name and ID, stored in Parameter Store with store-parameters.sh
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

  # GitHub's immutable subject format:
  # repo:OWNER@OWNER_ID/REPO@REPO_ID:ref:refs/heads/BRANCH
  github_oidc_subject = "repo:${local.github_owner}@${local.github_owner_id}/${var.github_repo}@${var.github_repo_id}:ref:refs/heads/${var.github_branch}"
}

# Define which GitHub workflow identity can assume the role
data "aws_iam_policy_document" "github_assume_role" {
  statement {
    effect = "Allow"

    actions = [
      "sts:AssumeRoleWithWebIdentity"
    ]

    principals {
      type = "Federated"

      identifiers = [
        aws_iam_openid_connect_provider.github.arn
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
        local.github_oidc_subject
      ]
    }
  }
}

# Create the IAM role for GitHub Actions
resource "aws_iam_role" "github_actions" {
  name               = "github-actions-terraform-role"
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

# Same for every project: the identity check and the project's own state.
# Only files under state_prefix/, so CI can't reach the bootstrap state under bootstrap/.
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
    resources = ["arn:aws:s3:::${var.state_bucket_name}/${var.state_prefix}/*"]
  }
}

resource "aws_iam_policy" "github_actions_state" {
  name        = "github-actions-state-policy"
  description = "Identity check and Terraform state access for GitHub Actions"
  policy      = data.aws_iam_policy_document.github_actions_state.json
}

resource "aws_iam_role_policy_attachment" "github_actions_state" {
  role       = aws_iam_role.github_actions.name
  policy_arn = aws_iam_policy.github_actions_state.arn
}

# The project's Terraform policy, from the JSON file in the project
resource "aws_iam_policy" "github_actions" {
  name = "github-actions-terraform-policy"
  # Changing the description would force Terraform to replace the policy
  description = "Permissions for GitHub Actions Terraform state access"

  # Account ID comes from the config file, so it is never committed
  policy = templatefile("${var.policy_dir}/github-actions-policy.json", {
    aws_region = var.aws_region
    account_id = var.aws_account_id
  })
}

# Attach the policy to the GitHub Actions role
resource "aws_iam_role_policy_attachment" "github_actions" {
  role       = aws_iam_role.github_actions.name
  policy_arn = aws_iam_policy.github_actions.arn
}

# Ansible bucket and SSM sessions. Separate because the first policy is near the size limit
resource "aws_iam_policy" "github_actions_ansible" {
  name        = "github-actions-ansible-policy"
  description = "Permissions for GitHub Actions to run Ansible over SSM"

  policy = templatefile("${var.policy_dir}/github-actions-ansible-policy.json", {
    aws_region = var.aws_region
    account_id = var.aws_account_id
  })
}

resource "aws_iam_role_policy_attachment" "github_actions_ansible" {
  role       = aws_iam_role.github_actions.name
  policy_arn = aws_iam_policy.github_actions_ansible.arn
}
