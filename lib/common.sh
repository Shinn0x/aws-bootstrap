# shellcheck shell=bash
# The scripts that source this file use its settings, and ENVIRONMENTS comes from the config file.
# shellcheck disable=SC2034,SC2153

# Shared by bootstrap.sh and destroy.sh: settings, helpers and the checks before any change.

# ----- Settings -----

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUCKET_DIR="$ROOT/state-bucket"
PROVIDER_DIR="$ROOT/github-provider"
OIDC_DIR="$ROOT/github-oidc"

# Temporary file that keeps step 1's state local on the first run
OVERRIDE="$BUCKET_DIR/local_override.tf"

# The environment that keeps the plain names. Every other one adds -<environment>
# to its bucket, role and policies, like my-state-bucket-dev.
MAIN_ENVIRONMENT="prod"

# State keys in an environment's bucket. CI can't read bootstrap/.
BUCKET_KEY="bootstrap/state-bucket/terraform.tfstate"
PROVIDER_KEY="bootstrap/github-provider/terraform.tfstate"

# GitHub's OIDC issuer. AWS allows one provider for it per account.
PROVIDER_HOST="token.actions.githubusercontent.com"

# Config file in the project folder. Git-ignored there, because it holds the AWS account ID.
CONFIG_NAME=".env.aws-bootstrap"

# Keys the config file must set
REQUIRED=(AWS_REGION AWS_ACCOUNT_ID STATE_BUCKET_NAME STATE_PREFIX ENVIRONMENTS
  GITHUB_PARAMETER_PREFIX GITHUB_REPO GITHUB_REPO_ID GITHUB_BRANCH POLICY_DIR)

# Set by the checks
PROJECT=""         # project folder, absolute
ENVIRONMENT=""     # from the command line, one of ENVIRONMENTS
NAME_SUFFIX=""     # empty for prod, -<environment> for the others
BUCKET=""          # the environment's state bucket
ROLE_KEY=""        # state key of the environment's CI role, in BUCKET
PROVIDER_BUCKET="" # bucket with the GitHub OIDC provider's state
GITHUB_OWNER=""    # GitHub account, from Parameter Store
FROM_SHELL=""      # keys your shell set before the config file was read

# A local state set aside while it's copied to S3
MOVING=""

# Held while a run uses the Terraform folders, so two runs can't mix their states
LOCK="$ROOT/.run-lock"
LOCKED=false

# ----- Helpers -----

fail() {
  echo "Error: $*" >&2
  exit 1
}

# Runs on every exit, also on Ctrl-C
cleanup() {
  # Another run's files are left alone
  $LOCKED || return 0
  rm -f "$OVERRIDE"
  # Put back a local state that wasn't copied yet
  if [[ -n "$MOVING" && -f "$MOVING.to-s3" ]]; then mv "$MOVING.to-s3" "$MOVING"; fi
  rm -rf "$LOCK"
}

# One run at a time from this folder. A lock whose run is gone is taken over.
take_lock() {
  local pid
  if ! mkdir "$LOCK" 2>/dev/null; then
    pid=$(cat "$LOCK/pid" 2>/dev/null) || pid=""
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      fail "another bootstrap.sh or destroy.sh is running from $ROOT (process $pid). Wait for it to finish."
    fi
    rm -rf "$LOCK"
    mkdir "$LOCK" || fail "cannot create $LOCK"
  fi
  echo $$ >"$LOCK/pid"
  LOCKED=true
}

# Ctrl-C and kill exit too, so cleanup runs
set_traps() {
  trap cleanup EXIT
  trap 'exit 1' INT TERM HUP
}

# Lowercase. Works on the bash 3.2 that macOS ships.
lower() {
  tr '[:upper:]' '[:lower:]' <<<"$1"
}

# Name suffix of <environment>: empty for prod, -<environment> for the others
# printf, not echo: echo would read -e or -n as an option and print nothing.
suffix_for() {
  if [[ "$1" != "$MAIN_ENVIRONMENT" ]]; then printf '%s\n' "-$1"; fi
}

# State bucket of <environment>
bucket_for() {
  printf '%s\n' "$STATE_BUCKET_NAME$(suffix_for "$1")"
}

# True if ENVIRONMENTS has prod. Without it, prod's bucket name isn't checked at all.
has_main() {
  [[ " $ENVIRONMENTS " == *" $MAIN_ENVIRONMENT "* ]]
}

# terraform init with the state at <key> in <bucket>
init_s3() {
  local dir="$1" bucket="$2" key="$3"
  shift 3
  terraform -chdir="$dir" init "$@" \
    -backend-config="bucket=$bucket" \
    -backend-config="key=$key" \
    -backend-config="region=$AWS_REGION" \
    -backend-config="use_lockfile=true" \
    -backend-config="encrypt=true"
}

# True if <bucket> exists, false if not. Stops on any other error.
bucket_exists() {
  local output
  output=$(aws s3api head-bucket --bucket "$1" --region "$AWS_REGION" 2>&1) && return 0
  grep -q "(404)" <<<"$output" && return 1
  # 403 means another account owns the name, or you lack access
  fail "cannot use bucket $1:
$output"
}

# True if <key> is in <bucket>, false if not. Stops on any other error.
state_exists() {
  local output
  output=$(aws s3api head-object --bucket "$1" --key "$2" --region "$AWS_REGION" 2>&1) && return 0
  grep -q "(404)" <<<"$output" && return 1
  fail "cannot check s3://$1/$2:
$output"
}

# Sets PROVIDER_BUCKET to the bucket that has the provider's state, or to "" if none has.
# One provider serves every environment, so its state is in one of their buckets.
find_provider_bucket() {
  local env bucket
  PROVIDER_BUCKET=""
  for env in $ENVIRONMENTS; do
    bucket=$(bucket_for "$env")
    if bucket_exists "$bucket" && state_exists "$bucket" "$PROVIDER_KEY"; then
      PROVIDER_BUCKET="$bucket"
      return 0
    fi
  done
}

# Stops if a state file under <prefix> in <bucket> still lists resources.
# Files under <skip>, if given, aren't checked.
#   check_no_resources <bucket> <prefix> <what to do> [skip]
check_no_resources() {
  local bucket="$1" prefix="$2" todo="$3" skip="${4:-}" keys key body count
  keys=$(aws s3api list-objects-v2 --bucket "$bucket" --prefix "$prefix" --region "$AWS_REGION" \
    --query 'Contents[].Key' --output json | jq -r '.[]?')

  while IFS= read -r key; do
    [[ "$key" == *.tfstate ]] || continue
    [[ -n "$skip" && "$key" == "$skip"* ]] && continue
    body=$(aws s3 cp "s3://$bucket/$key" - --region "$AWS_REGION")
    count=$(jq -e '[.resources[]? | select(.mode == "managed")] | length' <<<"$body" 2>/dev/null) ||
      fail "s3://$bucket/$key is empty or not a Terraform state. Check it, and move it out of $prefix if it's not needed."
    [[ "$count" == 0 ]] || fail "s3://$bucket/$key still has $count resources. $todo"
  done <<<"$keys"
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
    [[ " ${REQUIRED[*]} " == *" $key "* ]] ||
      fail "unknown key in $config: $key. See Upgrading in README.md if it's ENVIRONMENT."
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

# Every listed environment must make valid names, and the one given must be listed,
# so a typo can't make a new bucket or role
check_environment() {
  local env bucket
  for env in $ENVIRONMENTS; do
    [[ "$env" =~ ^[a-z][a-z0-9-]*$ ]] ||
      fail "'$env' in ENVIRONMENTS must be lowercase letters, numbers or hyphens, starting with a letter"
    bucket=$(bucket_for "$env")
    [[ "$bucket" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] ||
      fail "$bucket, the bucket for $env, isn't a valid bucket name. It must be 3 to 63 lowercase letters, numbers, dots or hyphens."
  done
  [[ " $ENVIRONMENTS " == *" $1 "* ]] ||
    fail "'$1' isn't one of the environments in $CONFIG_NAME: $ENVIRONMENTS"
  ENVIRONMENT="$1"
  NAME_SUFFIX=$(suffix_for "$ENVIRONMENT")
  BUCKET=$(bucket_for "$ENVIRONMENT")
  # One role state per repository in each environment's bucket
  ROLE_KEY="bootstrap/github-oidc/$GITHUB_REPO/terraform.tfstate"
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

# The project's origin must be the repo in the config. Then you type <answer> to go on.
#   confirm_project <question> <what to type, in words> <answer>
confirm_project() {
  local question="$1" label="$2" expected="$3" origin repo name answer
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

$question
  Project:      $PROJECT
  GitHub:       $GITHUB_OWNER/$GITHUB_REPO, branch $GITHUB_BRANCH
  Environment:  $ENVIRONMENT
  AWS:          account $AWS_ACCOUNT_ID, $AWS_REGION
  Bucket:       $BUCKET
EOF
  [[ -z "$FROM_SHELL" ]] || echo "  From your shell, not $CONFIG_NAME:$FROM_SHELL"
  echo
  read -r -p "Type $label to continue: " answer || true
  [[ "$answer" == "$expected" ]] || fail "'$answer' is not $expected. Nothing was changed."
}

# Values for every folder. Each reads only the ones it declares.
export_tf_vars() {
  export TF_VAR_aws_region="$AWS_REGION"
  export TF_VAR_aws_account_id="$AWS_ACCOUNT_ID"
  export TF_VAR_environment="$ENVIRONMENT"
  export TF_VAR_main_environment="$MAIN_ENVIRONMENT"
  export TF_VAR_name_suffix="$NAME_SUFFIX"
  export TF_VAR_github_parameter_prefix="$GITHUB_PARAMETER_PREFIX"
  export TF_VAR_github_repo="$GITHUB_REPO"
  export TF_VAR_github_repo_id="$GITHUB_REPO_ID"
  export TF_VAR_github_branch="$GITHUB_BRANCH"
  export TF_VAR_state_bucket_name="$BUCKET"
  export TF_VAR_state_prefix="$STATE_PREFIX"
  export TF_VAR_policy_dir="$POLICY_DIR"
}
