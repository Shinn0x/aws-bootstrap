#!/usr/bin/env bash
set -euo pipefail

# Sets up AWS for one GitHub repository, in order:
#   1. the S3 bucket for Terraform state
#   2. the GitHub OIDC provider and the CI role, with a state policy and the project's policies
#
# Values come from a config file, the command line, or both. The command line wins.
#   ./bootstrap.sh config/my-project.env
#   GITHUB_BRANCH=main ./bootstrap.sh config/my-project.env

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TF_DIR="$ROOT/github-oidc"
REQUIRED=(AWS_REGION AWS_ACCOUNT_ID STATE_BUCKET_NAME STATE_PREFIX ENVIRONMENT
  GITHUB_PARAMETER_PREFIX GITHUB_REPO GITHUB_REPO_ID GITHUB_BRANCH POLICY_DIR)

fail() {
  echo "Error: $*" >&2
  exit 1
}

[[ $# -le 1 ]] || fail "usage: $0 [config-file]"
config="${1:-}"

# Read KEY=value lines without running the file as code
if [[ -n "$config" ]]; then
  [[ -r "$config" ]] || fail "cannot read $config"
  config_dir="$(cd "$(dirname "$config")" && pwd)"
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    [[ "$line" =~ ^([A-Z_]+)=(.*)$ ]] || fail "bad line in $config: $line"
    key="${BASH_REMATCH[1]}"
    value="${BASH_REMATCH[2]}"
    value="${value%\"}"
    value="${value#\"}"
    [[ " ${REQUIRED[*]} " == *" $key "* ]] || fail "unknown key in $config: $key"
    # Keep a value already given on the command line
    [[ -n "${!key:-}" ]] || export "$key=$value"
  done <"$config"
fi

missing=()
for key in "${REQUIRED[@]}"; do
  [[ -n "${!key:-}" ]] || missing+=("$key")
done
((${#missing[@]} == 0)) || fail "missing values: ${missing[*]}"

# POLICY_DIR can start with ~ or be relative to the config file
[[ "$POLICY_DIR" == "~/"* ]] && POLICY_DIR="$HOME/${POLICY_DIR:2}"
[[ "$POLICY_DIR" == /* || -z "$config" ]] || POLICY_DIR="$config_dir/$POLICY_DIR"
POLICY_DIR="$(cd "$POLICY_DIR" 2>/dev/null && pwd)" || fail "policy folder not found: $POLICY_DIR"
for policy in github-actions-policy.json github-actions-ansible-policy.json; do
  [[ -r "$POLICY_DIR/$policy" ]] || fail "policy file not found: $POLICY_DIR/$policy"
done

# Stop early if the credentials are for another account
account=$(aws sts get-caller-identity --query Account --output text)
[[ "$account" == "$AWS_ACCOUNT_ID" ]] || fail "your AWS credentials are for account $account, not $AWS_ACCOUNT_ID"

# The GitHub account comes from Parameter Store. Check it before creating anything.
for parameter in username account-id; do
  name="$GITHUB_PARAMETER_PREFIX/$parameter"
  output=$(aws ssm get-parameter --name "$name" --region "$AWS_REGION" 2>&1) ||
    fail "cannot read $name in $AWS_REGION. Store it with store-parameters.sh first.
$output"
done

echo "== 1. State bucket"
"$ROOT/state-bucket/create-state-bucket.sh" "$STATE_BUCKET_NAME" "$AWS_REGION"

echo "== 2. GitHub OIDC role"
export TF_VAR_aws_region="$AWS_REGION"
export TF_VAR_aws_account_id="$AWS_ACCOUNT_ID"
export TF_VAR_environment="$ENVIRONMENT"
export TF_VAR_github_parameter_prefix="$GITHUB_PARAMETER_PREFIX"
export TF_VAR_github_repo="$GITHUB_REPO"
export TF_VAR_github_repo_id="$GITHUB_REPO_ID"
export TF_VAR_github_branch="$GITHUB_BRANCH"
export TF_VAR_state_bucket_name="$STATE_BUCKET_NAME"
export TF_VAR_state_prefix="$STATE_PREFIX"
export TF_VAR_policy_dir="$POLICY_DIR"

# One state file per repository, outside the projects' own state folders
state_key="bootstrap/$GITHUB_REPO/terraform.tfstate"
backend=(
  -backend-config="bucket=$STATE_BUCKET_NAME"
  -backend-config="key=$state_key"
  -backend-config="region=$AWS_REGION"
  -backend-config="use_lockfile=true"
  -backend-config="encrypt=true"
)

if [[ -f "$TF_DIR/terraform.tfstate" ]]; then
  # A local state file is left from before the S3 backend. Copy it once.
  echo "Copying the local state to s3://$STATE_BUCKET_NAME/$state_key"
  terraform -chdir="$TF_DIR" init -migrate-state "${backend[@]}"
  [[ -n "$(terraform -chdir="$TF_DIR" state list)" ]] ||
    fail "the state in S3 is empty after the copy. The local file is kept."
  mv "$TF_DIR/terraform.tfstate" "$TF_DIR/terraform.tfstate.migrated"
else
  terraform -chdir="$TF_DIR" init -reconfigure "${backend[@]}"
fi

# Shows the plan and asks before changing anything
terraform -chdir="$TF_DIR" apply

role_arn=$(terraform -chdir="$TF_DIR" output -raw github_actions_role_arn)
subject=$(terraform -chdir="$TF_DIR" output -raw github_oidc_subject)
owner=$(terraform -chdir="$TF_DIR" output -raw github_owner)
cat <<EOF

Done.
  Role:    $role_arn
  Trusts:  $subject

Set the repository secrets if they changed:
  gh secret set AWS_ROLE_ARN --repo $owner/$GITHUB_REPO --body "$role_arn"
  gh secret set AWS_ACCOUNT_ID --repo $owner/$GITHUB_REPO --body "$AWS_ACCOUNT_ID"
EOF
