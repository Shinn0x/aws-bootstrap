#!/usr/bin/env bash
set -euo pipefail

# Sets up AWS for one environment of a GitHub repository:
#   1. the S3 bucket for Terraform state, once per account
#   2. the GitHub OIDC provider, once per account
#   3. the environment's CI role, with a state policy and the project's policies
# Each keeps its Terraform state in the bucket, under bootstrap/.
#
# Values come from .env.aws-bootstrap in the project, or the command line. The command line wins.
#   ./bootstrap.sh ~/path/to/project dev
#   AWS_REGION=ap-southeast-1 ./bootstrap.sh ~/path/to/project dev
#
# destroy.sh removes an environment's role. Code both use is in lib/common.sh.
# The script starts at main, at the bottom.

# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

# What an existing bucket can already have. Each is imported by the bucket name.
BUCKET_RESOURCES=(aws_s3_bucket.state aws_s3_bucket_versioning.state
  aws_s3_bucket_server_side_encryption_configuration.state aws_s3_bucket_public_access_block.state
  aws_s3_bucket_ownership_controls.state aws_s3_bucket_lifecycle_configuration.state)

# ----- Helpers -----

# True if the bucket exists, false if not. Stops on any other error.
bucket_exists() {
  local output
  output=$(aws s3api head-bucket --bucket "$STATE_BUCKET_NAME" --region "$AWS_REGION" 2>&1) && return 0
  grep -q "(404)" <<<"$output" && return 1
  # 403 means another account owns the name, or you lack access
  fail "cannot use bucket $STATE_BUCKET_NAME:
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

# True if the state JSON on stdin is a CI role state for this account and repository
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

# Move a CI role state from a key an older version used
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

# Import <resource> by <id> into <dir>'s state, unless <managed> already lists it.
# Something that doesn't exist yet is left for apply to create.
import_if_exists() {
  local dir="$1" resource="$2" id="$3" managed="$4" output
  grep -qxF "$resource" <<<"$managed" && return 0
  echo "Importing $resource"
  if ! output=$(terraform -chdir="$dir" import "$resource" "$id" 2>&1); then
    grep -q "non-existent remote object" <<<"$output" || fail "cannot import $resource:
$output"
    echo "  It doesn't exist yet. Apply creates it."
  fi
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
  local managed="" resource
  # Some may be imported already, by a run that stopped
  [[ -s "$BUCKET_DIR/terraform.tfstate" ]] && managed=$(terraform -chdir="$BUCKET_DIR" state list)
  for resource in "${BUCKET_RESOURCES[@]}"; do
    import_if_exists "$BUCKET_DIR" "$resource" "$STATE_BUCKET_NAME" "$managed"
  done
}

# ----- Step 2: GitHub OIDC provider -----

# One per account. An existing one, made by an older version or by hand, is imported.
setup_github_provider() {
  local managed=""
  init_s3 "$PROVIDER_DIR" "$PROVIDER_KEY" -reconfigure
  if state_exists "$PROVIDER_KEY"; then managed=$(terraform -chdir="$PROVIDER_DIR" state list); fi
  import_if_exists "$PROVIDER_DIR" aws_iam_openid_connect_provider.github \
    "arn:aws:iam::$AWS_ACCOUNT_ID:oidc-provider/$PROVIDER_HOST" "$managed"

  # Shows the plan and asks before changing anything
  terraform -chdir="$PROVIDER_DIR" apply
}

# ----- Step 3: CI role for the environment -----

setup_github_role() {
  local file="$OIDC_DIR/terraform.tfstate" old_key
  # Keys older versions used, with one role for every environment
  local old_keys=("bootstrap/$GITHUB_REPO/terraform.tfstate" "bootstrap/github-oidc/$GITHUB_REPO/terraform.tfstate")

  if [[ -f "$file" ]]; then
    # Old local state. Copy it to S3 once, if it's this project's.
    local_state_id "$file" >/dev/null
    is_this_project <"$file" ||
      fail "$file isn't the state for $GITHUB_REPO in account $AWS_ACCOUNT_ID. Move it away and run again."
    move_state "$OIDC_DIR" "$ROLE_KEY"
  else
    # An old shared role state moves into the first environment that runs
    if ! state_exists "$ROLE_KEY"; then
      for old_key in "${old_keys[@]}"; do
        # A repository named like a shared step must not take its state
        [[ "$old_key" == "$BUCKET_KEY" || "$old_key" == "$PROVIDER_KEY" ]] && continue
        if state_exists "$old_key"; then
          move_old_key "$old_key" "$ROLE_KEY"
          break
        fi
      done
    fi
    init_s3 "$OIDC_DIR" "$ROLE_KEY" -reconfigure
  fi

  # Shows the plan and asks before changing anything
  terraform -chdir="$OIDC_DIR" apply
}

# Role ARN and the commands for the secrets
print_summary() {
  local role_arn subject owner
  role_arn=$(terraform -chdir="$OIDC_DIR" output -raw github_actions_role_arn)
  subject=$(terraform -chdir="$OIDC_DIR" output -raw github_oidc_subject)
  owner=$(terraform -chdir="$OIDC_DIR" output -raw github_owner)
  cat <<EOF

Done.
  Role:    $role_arn
  Trusts:  $subject

Set the secrets if they changed. AWS_ROLE_ARN belongs to the $ENVIRONMENT environment in GitHub:
  gh secret set AWS_ROLE_ARN --env $ENVIRONMENT --repo $owner/$GITHUB_REPO --body "$role_arn"
  gh secret set AWS_ACCOUNT_ID --repo $owner/$GITHUB_REPO --body "$AWS_ACCOUNT_ID"
EOF
}

# ----- Start -----

main() {
  [[ $# -eq 2 ]] || fail "usage: $0 <project-folder> <environment>"
  set_traps

  check_tools
  find_project "$1"
  load_config
  check_values
  check_environment "$2"
  check_policies
  check_aws
  confirm_project "Set up AWS for this environment?" "the repository name" "$GITHUB_REPO"
  export_tf_vars

  echo "== 1. State bucket"
  setup_state_bucket

  echo "== 2. GitHub OIDC provider"
  setup_github_provider

  echo "== 3. CI role for $ENVIRONMENT"
  setup_github_role

  print_summary
}

main "$@"
