#!/usr/bin/env bash
set -euo pipefail

# Sets up AWS for one GitHub repository:
#   1. the S3 bucket for Terraform state
#   2. the GitHub OIDC provider and the CI role, with a state policy and the project's policies
# Both keep their Terraform state in the bucket, under bootstrap/.
#
# Values come from .env.aws-bootstrap in the project, or the command line. The command line wins.
#   ./bootstrap.sh ~/path/to/project
#   GITHUB_BRANCH=main ./bootstrap.sh ~/path/to/project
#
# The script starts at main, at the bottom.

# ----- Settings -----

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUCKET_DIR="$ROOT/state-bucket"
OIDC_DIR="$ROOT/github-oidc"

# Temporary file that keeps step 1's state local on the first run
OVERRIDE="$BUCKET_DIR/local_override.tf"

# The bucket's state key. CI can't read bootstrap/.
BUCKET_KEY="bootstrap/state-bucket/terraform.tfstate"

# Config file in the project folder. Git-ignored there, because it holds the AWS account ID.
CONFIG_NAME=".env.aws-bootstrap"

# Keys the config file must set
REQUIRED=(AWS_REGION AWS_ACCOUNT_ID STATE_BUCKET_NAME STATE_PREFIX ENVIRONMENT
  GITHUB_PARAMETER_PREFIX GITHUB_REPO GITHUB_REPO_ID GITHUB_BRANCH POLICY_DIR)

# Set by the checks
PROJECT=""      # project folder, absolute
GITHUB_OWNER="" # GitHub account, from Parameter Store

# ----- Helpers -----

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

# Lineage and serial of the state JSON on stdin
state_id() {
  jq -r '"\(.lineage) \(.serial)"'
}

# Copy the local state in <dir> to <key>. Delete the local files only if S3 has the same state.
move_state() {
  local dir="$1" key="$2" id
  shift 2
  id=$(state_id <"$dir/terraform.tfstate")
  init_s3 "$dir" "$key" -migrate-state "$@"
  [[ "$(terraform -chdir="$dir" state pull | state_id)" == "$id" ]] ||
    fail "the state in S3 doesn't match $dir/terraform.tfstate. The local file is kept."
  rm -f "$dir/terraform.tfstate" "$dir/terraform.tfstate.backup"
}

# ----- Checks -----

check_tools() {
  local tool
  for tool in aws terraform jq; do
    command -v "$tool" >/dev/null || fail "$tool not found"
  done
}

# The project must be a git repo with a git-ignored config file
find_project() {
  [[ -d "$1" ]] || fail "project folder not found: $1"
  PROJECT="$(cd "$1" && pwd)"
  git -C "$PROJECT" rev-parse --is-inside-work-tree >/dev/null 2>&1 || fail "$PROJECT is not a git repository"
  [[ -r "$PROJECT/$CONFIG_NAME" ]] ||
    fail "$PROJECT/$CONFIG_NAME not found. Copy config/example.env there and fill it in."
  git -C "$PROJECT" check-ignore -q "$CONFIG_NAME" ||
    fail "$CONFIG_NAME isn't git-ignored in $PROJECT. It holds the AWS account ID."
}

# Read KEY=value lines without running the file as code
load_config() {
  local config="$PROJECT/$CONFIG_NAME" line key value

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
}

# Every key needs a value
check_values() {
  local key missing=()
  for key in "${REQUIRED[@]}"; do
    [[ -n "${!key:-}" ]] || missing+=("$key")
  done
  ((${#missing[@]} == 0)) || fail "missing values: ${missing[*]}"
}

# POLICY_DIR can start with ~ or be relative to the project
check_policies() {
  local dir policy
  # A literal ~/ on purpose
  # shellcheck disable=SC2088
  [[ "$POLICY_DIR" == "~/"* ]] && POLICY_DIR="$HOME/${POLICY_DIR:2}"
  [[ "$POLICY_DIR" == /* ]] || POLICY_DIR="$PROJECT/$POLICY_DIR"
  dir="$(cd "$POLICY_DIR" 2>/dev/null && pwd)" || fail "policy folder not found: $POLICY_DIR"
  POLICY_DIR="$dir"
  for policy in github-actions-policy.json github-actions-ansible-policy.json; do
    [[ -r "$POLICY_DIR/$policy" ]] || fail "policy file not found: $POLICY_DIR/$policy"
  done
}

# Right AWS account, and the GitHub parameters are in Parameter Store
check_aws() {
  local account parameter name output
  account=$(aws sts get-caller-identity --query Account --output text)
  [[ "$account" == "$AWS_ACCOUNT_ID" ]] || fail "your AWS credentials are for account $account, not $AWS_ACCOUNT_ID"

  for parameter in username account-id; do
    name="$GITHUB_PARAMETER_PREFIX/$parameter"
    output=$(aws ssm get-parameter --name "$name" --region "$AWS_REGION" \
      --query Parameter.Value --output text 2>&1) ||
      fail "cannot read $name in $AWS_REGION. Store it with store-parameters.sh first.
$output"
    if [[ "$parameter" == username ]]; then GITHUB_OWNER="$output"; fi
  done
}

# The project's origin must be the repo in the config. Then you type its name.
confirm_project() {
  local origin repo answer
  origin=$(git -C "$PROJECT" remote get-url origin 2>/dev/null) || fail "$PROJECT has no origin remote"
  # git@github.com:OWNER/REPO.git or https://github.com/OWNER/REPO, as OWNER/REPO
  repo="${origin%.git}"
  repo="${repo#*github.com[:/]}"
  [[ "${repo,,}" == "${GITHUB_OWNER,,}/${GITHUB_REPO,,}" ]] ||
    fail "the origin of $PROJECT is $origin, but $CONFIG_NAME is for $GITHUB_OWNER/$GITHUB_REPO"

  cat <<EOF

Set up AWS for this project?
  Project:  $PROJECT
  GitHub:   $GITHUB_OWNER/$GITHUB_REPO, branch $GITHUB_BRANCH
  AWS:      account $AWS_ACCOUNT_ID, $AWS_REGION
  Bucket:   $STATE_BUCKET_NAME

EOF
  read -r -p "Type the repository name to continue: " answer || true
  [[ "$answer" == "$GITHUB_REPO" ]] || fail "'$answer' is not $GITHUB_REPO. Nothing was changed."
}

# Values for both folders. Each reads only the ones it declares.
export_tf_vars() {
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
}

# ----- Step 1: state bucket -----

setup_state_bucket() {
  local have_bucket=false
  # Left over if a run was killed
  rm -f "$OVERRIDE"
  bucket_exists && have_bucket=true

  if $have_bucket && state_exists "$BUCKET_KEY"; then
    init_s3 "$BUCKET_DIR" "$BUCKET_KEY" -reconfigure
    # Shows the plan and asks before changing anything
    terraform -chdir="$BUCKET_DIR" apply
  else
    first_bucket_run "$have_bucket"
  fi
}

# The bucket can't hold the state yet, so start local, then move it to the bucket
first_bucket_run() {
  local have_bucket="$1" managed=""
  trap 'rm -f "$OVERRIDE"' EXIT
  printf 'terraform {\n  backend "local" {}\n}\n' >"$OVERRIDE"
  terraform -chdir="$BUCKET_DIR" init -reconfigure

  # Import a bucket made before Terraform. Apply rewrites its settings.
  [[ -f "$BUCKET_DIR/terraform.tfstate" ]] && managed=$(terraform -chdir="$BUCKET_DIR" state list)
  if $have_bucket && ! grep -qx aws_s3_bucket.state <<<"$managed"; then
    terraform -chdir="$BUCKET_DIR" import aws_s3_bucket.state "$STATE_BUCKET_NAME"
  fi

  # Shows the plan and asks before changing anything
  terraform -chdir="$BUCKET_DIR" apply

  # Stop if someone else saved the bucket's state during this run
  state_exists "$BUCKET_KEY" &&
    fail "s3://$STATE_BUCKET_NAME/$BUCKET_KEY appeared during this run. The local state is kept."

  # Nothing is at the key yet, so copy without asking
  echo "Moving the bucket's state to s3://$STATE_BUCKET_NAME/$BUCKET_KEY"
  rm "$OVERRIDE"
  move_state "$BUCKET_DIR" "$BUCKET_KEY" -force-copy
}

# ----- Step 2: GitHub OIDC role -----

setup_github_role() {
  # One state file per repository
  local key="bootstrap/github-oidc/$GITHUB_REPO/terraform.tfstate"

  if [[ -f "$OIDC_DIR/terraform.tfstate" ]]; then
    # Old local state. Copy it to S3 once. Terraform asks first.
    echo "Copying the local state to s3://$STATE_BUCKET_NAME/$key"
    move_state "$OIDC_DIR" "$key"
  else
    init_s3 "$OIDC_DIR" "$key" -reconfigure
  fi

  # Shows the plan and asks before changing anything
  terraform -chdir="$OIDC_DIR" apply
}

# Role ARN and the commands for the repository secrets
print_summary() {
  local role_arn subject owner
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
}

# ----- Start -----

main() {
  [[ $# -eq 1 ]] || fail "usage: $0 <project-folder>"

  check_tools
  find_project "$1"
  load_config
  check_values
  check_policies
  check_aws
  confirm_project
  export_tf_vars

  echo "== 1. State bucket"
  setup_state_bucket

  echo "== 2. GitHub OIDC role"
  setup_github_role

  print_summary
}

main "$@"
