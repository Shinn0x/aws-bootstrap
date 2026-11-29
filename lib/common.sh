# shellcheck shell=bash
# The scripts that source this file use its settings.
# shellcheck disable=SC2034

# Shared by bootstrap.sh and destroy.sh: settings, helpers and the checks before any change.

# ----- Settings -----

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUCKET_DIR="$ROOT/state-bucket"
PROVIDER_DIR="$ROOT/github-provider"
OIDC_DIR="$ROOT/github-oidc"

# Temporary file that keeps step 1's state local on the first run
OVERRIDE="$BUCKET_DIR/local_override.tf"

# State keys shared by every repository. CI can't read bootstrap/.
BUCKET_KEY="bootstrap/state-bucket/terraform.tfstate"
PROVIDER_KEY="bootstrap/github-provider/terraform.tfstate"

# GitHub's OIDC issuer. AWS allows one provider for it per account.
PROVIDER_HOST="token.actions.githubusercontent.com"

# Config file in the project folder. Git-ignored there, because it holds the AWS account ID.
CONFIG_NAME=".env.aws-bootstrap"

# Keys the config file must set
REQUIRED=(AWS_REGION AWS_ACCOUNT_ID STATE_BUCKET_NAME STATE_PREFIX ENVIRONMENTS
  GITHUB_PARAMETER_PREFIX GITHUB_REPO GITHUB_REPO_ID POLICY_DIR)

# Set by the checks
PROJECT=""      # project folder, absolute
ENVIRONMENT=""  # from the command line, one of ENVIRONMENTS
ROLE_KEY=""     # state key of the environment's CI role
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

# Ctrl-C and kill exit too, so cleanup runs
set_traps() {
  trap cleanup EXIT
  trap 'exit 1' INT TERM HUP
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

# True if <key> is in the bucket, false if not. Stops on any other error.
state_exists() {
  local output
  output=$(aws s3api head-object --bucket "$STATE_BUCKET_NAME" --key "$1" --region "$AWS_REGION" 2>&1) && return 0
  grep -q "(404)" <<<"$output" && return 1
  fail "cannot check s3://$STATE_BUCKET_NAME/$1:
$output"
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
      fail "unknown key in $config: $key. See Upgrading in README.md if it's ENVIRONMENT or GITHUB_BRANCH."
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

# The environment must be one the config lists, so a typo can't make a new role
check_environment() {
  # ENVIRONMENTS comes from the config file
  # shellcheck disable=SC2153
  [[ "$1" =~ ^[a-z][a-z0-9-]*$ && " $ENVIRONMENTS " == *" $1 "* ]] ||
    fail "'$1' isn't one of the environments in $CONFIG_NAME: $ENVIRONMENTS"
  ENVIRONMENT="$1"
  # One state file per repository and environment
  ROLE_KEY="bootstrap/github-oidc/$GITHUB_REPO/$ENVIRONMENT/terraform.tfstate"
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
  GitHub:       $GITHUB_OWNER/$GITHUB_REPO
  Environment:  $ENVIRONMENT
  AWS:          account $AWS_ACCOUNT_ID, $AWS_REGION
  Bucket:       $STATE_BUCKET_NAME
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
  export TF_VAR_github_parameter_prefix="$GITHUB_PARAMETER_PREFIX"
  export TF_VAR_github_repo="$GITHUB_REPO"
  export TF_VAR_github_repo_id="$GITHUB_REPO_ID"
  export TF_VAR_state_bucket_name="$STATE_BUCKET_NAME"
  export TF_VAR_state_prefix="$STATE_PREFIX"
  export TF_VAR_policy_dir="$POLICY_DIR"
}
