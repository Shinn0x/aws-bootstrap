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

# What an existing bucket can already have. Each is imported by the bucket name.
BUCKET_RESOURCES=(aws_s3_bucket.state aws_s3_bucket_versioning.state
  aws_s3_bucket_server_side_encryption_configuration.state aws_s3_bucket_public_access_block.state
  aws_s3_bucket_ownership_controls.state aws_s3_bucket_lifecycle_configuration.state)

# Config file in the project folder. Git-ignored there, because it holds the AWS account ID.
CONFIG_NAME=".env.aws-bootstrap"

# Keys the config file must set
REQUIRED=(AWS_REGION AWS_ACCOUNT_ID STATE_BUCKET_NAME STATE_PREFIX ENVIRONMENT
  GITHUB_PARAMETER_PREFIX GITHUB_REPO GITHUB_REPO_ID GITHUB_BRANCH POLICY_DIR)

# Set by the checks
PROJECT=""      # project folder, absolute
GITHUB_OWNER="" # GitHub account, from Parameter Store
FROM_SHELL=""   # keys your shell set before the config file was read

# A local state set aside while it's copied to S3
MOVING=""

# ----- Helpers -----

fail() {
  echo "Error: $*" >&2
  exit 1
}

# Runs on every exit, also on Ctrl-C
cleanup() {
  rm -f "$OVERRIDE"
  # Put back a local state that wasn't copied yet
  if [[ -n "$MOVING" && -f "$MOVING.to-s3" ]]; then mv "$MOVING.to-s3" "$MOVING"; fi
}

# Lowercase. Works on the bash 3.2 that macOS ships.
lower() {
  tr '[:upper:]' '[:lower:]' <<<"$1"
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

# Lineage and serial of a local state file. Stops if it's empty or not a state.
local_state_id() {
  local id
  id=$(state_id <"$1" 2>/dev/null) || id=""
  [[ "$id" =~ ^[0-9a-f-]+\ [0-9]+$ ]] ||
    fail "$1 is empty or not a Terraform state. If terraform.tfstate.backup next to it has the state, rename it to terraform.tfstate and run again."
  echo "$id"
}

# The state JSON on stdin without lineage and serial, with keys and check results sorted.
# terraform state push to an empty key gives the copy a new lineage and serial 1,
# and Terraform writes check_results in a different order each time,
# so a copy is checked by everything else, in a fixed order.
state_body() {
  jq -S 'del(.lineage, .serial)
    | if .check_results then
        .check_results |= (map(if .objects then .objects |= sort_by(.object_addr) else . end)
                           | sort_by(.config_addr))
      else . end'
}

# True if the state JSON on stdin is step 2's state for this account and repository
is_this_project() {
  jq -e --arg account "$AWS_ACCOUNT_ID" --arg repo "/$GITHUB_REPO@$GITHUB_REPO_ID:" \
    '.outputs.aws_account_id.value == $account and (.outputs.github_oidc_subject.value // "" | contains($repo))' \
    >/dev/null 2>&1
}

# Copy the local state in <dir> to <key>, then delete the local files.
# Terraform never sees the local file, so it can't ask about it or empty it.
move_state() {
  local dir="$1" key="$2" file="$1/terraform.tfstate" body
  local_state_id "$file" >/dev/null || exit 1
  body=$(state_body <"$file")
  state_exists "$key" &&
    fail "s3://$STATE_BUCKET_NAME/$key already has a state, so $file isn't copied. Compare the two, keep one, and run again."

  echo "Copying $file to s3://$STATE_BUCKET_NAME/$key"
  mv "$file" "$file.to-s3"
  MOVING="$file"
  init_s3 "$dir" "$key" -reconfigure
  terraform -chdir="$dir" state push "$file.to-s3"
  [[ "$(terraform -chdir="$dir" state pull | state_body)" == "$body" ]] ||
    fail "the state in S3 doesn't match $file. The local file is kept."
  rm -f "$file.to-s3" "$dir/terraform.tfstate.backup"
  MOVING=""
}

# Move step 2's state from the key the first version of this script used
move_old_key() {
  local from="s3://$STATE_BUCKET_NAME/$1" to="s3://$STATE_BUCKET_NAME/$2" state
  state=$(aws s3 cp "$from" - --region "$AWS_REGION")
  is_this_project <<<"$state" || fail "$from isn't the state for $GITHUB_REPO in $AWS_ACCOUNT_ID. Nothing was moved."

  echo "Moving $from to $to"
  aws s3 cp "$from" "$to" --region "$AWS_REGION" --only-show-errors
  [[ "$(aws s3 cp "$to" - --region "$AWS_REGION" | state_id)" == "$(state_id <<<"$state")" ]] ||
    fail "the copy at $to doesn't match $from. $from is kept."
  aws s3 rm "$from" --region "$AWS_REGION" --only-show-errors
}

# ----- Checks -----

check_tools() {
  local tool
  for tool in aws terraform jq git; do
    command -v "$tool" >/dev/null || fail "$tool not found"
  done
}

# The project must be a git repo, and its .gitignore must ignore the config file
find_project() {
  local rule
  [[ -d "$1" ]] || fail "project folder not found: $1"
  PROJECT="$(cd "$1" && pwd)"
  git -C "$PROJECT" rev-parse --is-inside-work-tree >/dev/null 2>&1 || fail "$PROJECT is not a git repository"
  [[ -r "$PROJECT/$CONFIG_NAME" ]] ||
    fail "$PROJECT/$CONFIG_NAME not found. Copy example.env there and fill it in."

  # Ignored, and by a .gitignore, so every clone ignores it. Not only .git/info/exclude.
  rule=$(git -C "$PROJECT" check-ignore -v "$CONFIG_NAME") || rule=""
  rule="${rule%%:*}"
  git -C "$PROJECT" check-ignore -q "$CONFIG_NAME" && [[ "${rule##*/}" == .gitignore ]] ||
    fail "the project's .gitignore must ignore $CONFIG_NAME, because it holds the AWS account ID. Add .env.* or $CONFIG_NAME to it."
}

# Read KEY=value lines without running the file as code
load_config() {
  local config="$PROJECT/$CONFIG_NAME" line key value

  # Values your shell already set. They win over the file.
  for key in "${REQUIRED[@]}"; do
    [[ -z "${!key:-}" ]] || FROM_SHELL+=" $key"
  done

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
  local account parameter name value
  account=$(aws sts get-caller-identity --query Account --output text)
  [[ "$account" == "$AWS_ACCOUNT_ID" ]] || fail "your AWS credentials are for account $account, not $AWS_ACCOUNT_ID"

  for parameter in username account-id; do
    name="$GITHUB_PARAMETER_PREFIX/$parameter"
    # AWS errors and warnings go to the screen, not into the value
    value=$(aws ssm get-parameter --name "$name" --region "$AWS_REGION" \
      --query Parameter.Value --output text) ||
      fail "cannot read $name in $AWS_REGION. Store it first, as shown under Usage in README.md."
    if [[ "$parameter" == username ]]; then GITHUB_OWNER="$value"; fi
  done
}

# The project's origin must be the repo in the config. Then you type its name.
confirm_project() {
  local origin repo name answer
  origin=$(git -C "$PROJECT" remote get-url origin 2>/dev/null) || fail "$PROJECT has no origin remote"
  # The last two parts of the URL are OWNER/REPO, whatever the host or SSH alias
  repo="${origin%/}"
  repo="${repo%.git}"
  name="${repo##*/}"
  repo="${repo%/*}"
  repo="${repo##*[:/]}/$name"
  [[ "$(lower "$repo")" == "$(lower "$GITHUB_OWNER/$GITHUB_REPO")" ]] ||
    fail "the origin of $PROJECT is $origin, but $CONFIG_NAME is for $GITHUB_OWNER/$GITHUB_REPO"

  cat <<EOF

Set up AWS for this project?
  Project:  $PROJECT
  GitHub:   $GITHUB_OWNER/$GITHUB_REPO, branch $GITHUB_BRANCH
  AWS:      account $AWS_ACCOUNT_ID, $AWS_REGION
  Bucket:   $STATE_BUCKET_NAME
EOF
  [[ -z "$FROM_SHELL" ]] || echo "  From your shell, not $CONFIG_NAME:$FROM_SHELL"
  echo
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
    # Terraform would offer to copy a local state over the shared one
    [[ ! -e "$BUCKET_DIR/terraform.tfstate" ]] ||
      fail "the bucket's state is in S3, but $BUCKET_DIR/terraform.tfstate is left from an earlier run. Move it away and run again."
    init_s3 "$BUCKET_DIR" "$BUCKET_KEY" -reconfigure
    # Shows the plan and asks before changing anything
    terraform -chdir="$BUCKET_DIR" apply
  else
    first_bucket_run "$have_bucket"
  fi
}

# The bucket can't hold the state yet, so start local, then move it to the bucket
first_bucket_run() {
  local have_bucket="$1"
  printf 'terraform {\n  backend "local" {}\n}\n' >"$OVERRIDE"
  terraform -chdir="$BUCKET_DIR" init -reconfigure

  if $have_bucket; then import_bucket; fi

  # Shows the plan and asks before changing anything
  terraform -chdir="$BUCKET_DIR" apply

  rm "$OVERRIDE"
  move_state "$BUCKET_DIR" "$BUCKET_KEY"
}

# Import a bucket made before Terraform, with its settings, so the plan shows what changes
import_bucket() {
  local managed="" resource output
  [[ -s "$BUCKET_DIR/terraform.tfstate" ]] && managed=$(terraform -chdir="$BUCKET_DIR" state list)

  for resource in "${BUCKET_RESOURCES[@]}"; do
    # Already imported by a run that stopped
    grep -qxF "$resource" <<<"$managed" && continue
    echo "Importing $resource"
    if ! output=$(terraform -chdir="$BUCKET_DIR" import "$resource" "$STATE_BUCKET_NAME" 2>&1); then
      grep -q "non-existent remote object" <<<"$output" || fail "cannot import $resource:
$output"
      echo "  The bucket doesn't have it yet. Apply creates it."
    fi
  done
}

# ----- Step 2: GitHub OIDC role -----

setup_github_role() {
  # One state file per repository
  local key="bootstrap/github-oidc/$GITHUB_REPO/terraform.tfstate"
  # Where the first version of this script kept it
  local old_key="bootstrap/$GITHUB_REPO/terraform.tfstate"
  local file="$OIDC_DIR/terraform.tfstate"

  if [[ -f "$file" ]]; then
    # Old local state. Copy it to S3 once, if it's this project's.
    local_state_id "$file" >/dev/null
    is_this_project <"$file" ||
      fail "$file isn't the state for $GITHUB_REPO in account $AWS_ACCOUNT_ID. Move it away and run again."
    move_state "$OIDC_DIR" "$key"
  else
    if ! state_exists "$key" && state_exists "$old_key"; then move_old_key "$old_key" "$key"; fi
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
  # Ctrl-C and kill exit too, so cleanup runs
  trap cleanup EXIT
  trap 'exit 1' INT TERM HUP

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
