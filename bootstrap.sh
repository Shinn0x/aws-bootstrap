#!/usr/bin/env bash
set -euo pipefail

# Sets up AWS for one GitHub repository, in order:
#   1. the S3 bucket for Terraform state
#   2. the GitHub OIDC provider and the CI role, with a state policy and the project's policies
#
# Both keep their Terraform state in the bucket, under bootstrap/.
#
# Values come from a config file, the command line, or both. The command line wins.
#   ./bootstrap.sh config/my-project.env
#   GITHUB_BRANCH=main ./bootstrap.sh config/my-project.env

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUCKET_DIR="$ROOT/state-bucket"
OIDC_DIR="$ROOT/github-oidc"
REQUIRED=(AWS_REGION AWS_ACCOUNT_ID STATE_BUCKET_NAME STATE_PREFIX ENVIRONMENT
  GITHUB_PARAMETER_PREFIX GITHUB_REPO GITHUB_REPO_ID GITHUB_BRANCH POLICY_DIR)

# State keys in the bucket. CI can't read bootstrap/.
BUCKET_KEY="bootstrap/state-bucket/terraform.tfstate"
OIDC_KEY="bootstrap/github-oidc/terraform.tfstate"

fail() {
  echo "Error: $*" >&2
  exit 1
}

# terraform init with the state at <key> in the bucket
init_s3() {
  local dir="$1" key="$2"
  shift 2
  terraform -chdir="$dir" init "$@" \
    -backend-config="bucket=$STATE_BUCKET_NAME" \
    -backend-config="key=$key" \
    -backend-config="region=$AWS_REGION" \
    -backend-config="use_lockfile=true" \
    -backend-config="encrypt=true"
}

# True if the bucket exists, false if not. Stops on any other error.
bucket_exists() {
  local output
  output=$(aws s3api head-bucket --bucket "$STATE_BUCKET_NAME" --region "$AWS_REGION" 2>&1) && return 0
  grep -q "(404)" <<<"$output" && return 1
  # 403 means another account owns the name, or you lack access
  fail "cannot use bucket $STATE_BUCKET_NAME:
$output"
}

# True if <key> is in the bucket, false if not. Stops on any other error.
state_exists() {
  local output
  output=$(aws s3api head-object --bucket "$STATE_BUCKET_NAME" --key "$1" --region "$AWS_REGION" 2>&1) && return 0
  grep -q "(404)" <<<"$output" && return 1
  fail "cannot check s3://$STATE_BUCKET_NAME/$1:
$output"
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

# Values for both folders. Each reads only the ones it declares.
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

echo "== 1. State bucket"
if bucket_exists; then have_bucket=true; else have_bucket=false; fi

if $have_bucket && state_exists "$BUCKET_KEY"; then
  init_s3 "$BUCKET_DIR" "$BUCKET_KEY" -reconfigure
  # Shows the plan and asks before changing anything
  terraform -chdir="$BUCKET_DIR" apply
else
  # First run: the bucket can't hold the state yet, so start local
  override="$BUCKET_DIR/local_override.tf"
  trap 'rm -f "$override"' EXIT
  printf 'terraform {\n  backend "local" {}\n}\n' >"$override"
  terraform -chdir="$BUCKET_DIR" init -reconfigure

  # Import a bucket made before Terraform. Skip what's already imported.
  if $have_bucket; then
    managed=""
    [[ -f "$BUCKET_DIR/terraform.tfstate" ]] && managed=$(terraform -chdir="$BUCKET_DIR" state list)
    for type in aws_s3_bucket aws_s3_bucket_versioning aws_s3_bucket_server_side_encryption_configuration \
      aws_s3_bucket_public_access_block aws_s3_bucket_ownership_controls aws_s3_bucket_lifecycle_configuration; do
      grep -qx "$type.state" <<<"$managed" ||
        terraform -chdir="$BUCKET_DIR" import "$type.state" "$STATE_BUCKET_NAME"
    done
  fi

  # Shows the plan and asks before changing anything
  terraform -chdir="$BUCKET_DIR" apply

  # Move the state to S3. It's from this run, so don't ask.
  echo "Moving the bucket's state to s3://$STATE_BUCKET_NAME/$BUCKET_KEY"
  rm "$override"
  init_s3 "$BUCKET_DIR" "$BUCKET_KEY" -migrate-state -force-copy
  [[ -n "$(terraform -chdir="$BUCKET_DIR" state list)" ]] ||
    fail "the state in S3 is empty after the copy. The local file is kept."
  rm -f "$BUCKET_DIR/terraform.tfstate" "$BUCKET_DIR/terraform.tfstate.backup"
fi

echo "== 2. GitHub OIDC role"
if [[ -f "$OIDC_DIR/terraform.tfstate" ]]; then
  # Old local state. Copy it to S3 once. Terraform asks first.
  echo "Copying the local state to s3://$STATE_BUCKET_NAME/$OIDC_KEY"
  init_s3 "$OIDC_DIR" "$OIDC_KEY" -migrate-state
  [[ -n "$(terraform -chdir="$OIDC_DIR" state list)" ]] ||
    fail "the state in S3 is empty after the copy. The local file is kept."
  rm -f "$OIDC_DIR/terraform.tfstate" "$OIDC_DIR/terraform.tfstate.backup"
else
  init_s3 "$OIDC_DIR" "$OIDC_KEY" -reconfigure
fi

# Shows the plan and asks before changing anything
terraform -chdir="$OIDC_DIR" apply

role_arn=$(terraform -chdir="$OIDC_DIR" output -raw github_actions_role_arn)
subject=$(terraform -chdir="$OIDC_DIR" output -raw github_oidc_subject)
owner=$(terraform -chdir="$OIDC_DIR" output -raw github_owner)
cat <<EOF

Done.
  Role:    $role_arn
  Trusts:  $subject

Set the repository secrets if they changed:
  gh secret set AWS_ROLE_ARN --repo $owner/$GITHUB_REPO --body "$role_arn"
  gh secret set AWS_ACCOUNT_ID --repo $owner/$GITHUB_REPO --body "$AWS_ACCOUNT_ID"
EOF
