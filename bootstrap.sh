#!/usr/bin/env bash
set -euo pipefail

# Sets up AWS for one environment of a GitHub repository:
#   1. the environment's S3 bucket for Terraform state
#   2. the environment's CI role, with a state policy and the project's policies
# prod keeps the plain names. Other environments add -<environment>, like my-state-bucket-dev.
# Each step keeps its Terraform state in the environment's bucket, under bootstrap/.
# The GitHub OIDC provider is made once per account by hand (README: Usage). The script only checks it.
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

# Copy the local state in <dir> to <key> in <bucket>, then delete the local files.
# Terraform never sees the local file, so it can't ask about it or empty it.
move_state() {
  local dir="$1" bucket="$2" key="$3" file="$1/terraform.tfstate" body
  local_state_id "$file" >/dev/null || exit 1
  body=$(state_body <"$file")
  state_exists "$bucket" "$key" &&
    fail "s3://$bucket/$key already has a state, so $file isn't copied. Compare the two, keep one, and run again."

  echo "Copying $file to s3://$bucket/$key"
  mv "$file" "$file.to-s3"
  MOVING="$file"
  init_s3 "$dir" "$bucket" "$key" -reconfigure
  terraform -chdir="$dir" state push "$file.to-s3"
  [[ "$(terraform -chdir="$dir" state pull | state_body)" == "$body" ]] ||
    fail "the state in S3 doesn't match $file. The local file is kept."
  rm -f "$file.to-s3" "$dir/terraform.tfstate.backup"
  MOVING=""
}

# Move a CI role state in <bucket> from a key an older version used
move_old_key() {
  local from="s3://$1/$2" to="s3://$1/$3" state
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

# ----- Checks -----

# Older versions kept every environment's project state in one bucket, now prod's.
# Only prod's folder may still hold resources there. Destroy the rest first, while the old role still reaches them.
check_moved_environments() {
  has_main && bucket_exists "$STATE_BUCKET_NAME" || return 0
  check_no_resources "$STATE_BUCKET_NAME" "$STATE_PREFIX/" \
    "Only $STATE_PREFIX/$MAIN_ENVIRONMENT/ belongs in $STATE_BUCKET_NAME now. Destroy what this state manages first, with the project's destroy workflow, while the old role still reaches it. See Upgrading in README.md." \
    "$STATE_PREFIX/$MAIN_ENVIRONMENT/"
}

# The old role's state on disk belongs to prod, which keeps the old names
check_local_role_state() {
  [[ ! -e "$OIDC_DIR/terraform.tfstate" || "$ENVIRONMENT" == "$MAIN_ENVIRONMENT" ]] ||
    fail "$OIDC_DIR/terraform.tfstate is the old CI role, which $MAIN_ENVIRONMENT takes over. Run bootstrap.sh for $MAIN_ENVIRONMENT first."
}

# The account's GitHub OIDC provider, which every role trusts. Made once by hand, so no
# project's state tracks it and no project can change or delete it.
check_github_provider() {
  local arn="arn:aws:iam::$AWS_ACCOUNT_ID:oidc-provider/$PROVIDER_HOST" output
  if ! output=$(aws iam get-open-id-connect-provider --open-id-connect-provider-arn "$arn" \
    --query ClientIDList --output text 2>&1); then
    grep -q NoSuchEntity <<<"$output" || fail "cannot check the GitHub OIDC provider:
$output"
    fail "the account has no GitHub OIDC provider. Create it once per account, then run again:
  aws iam create-open-id-connect-provider --url https://$PROVIDER_HOST --client-id-list sts.amazonaws.com"
  fi
  # The roles trust tokens for this audience only
  tr -s '[:space:]' '\n' <<<"$output" | grep -qxF sts.amazonaws.com ||
    fail "the GitHub OIDC provider doesn't have the client ID sts.amazonaws.com, so no role could use it. Add it:
  aws iam add-client-id-to-open-id-connect-provider --open-id-connect-provider-arn $arn --client-id sts.amazonaws.com"
}

# ----- Step 1: state bucket -----

setup_state_bucket() {
  local have_bucket=false local_bucket=""
  # Left over if a run was killed
  rm -f "$OVERRIDE"

  # Every environment's first run uses the same local file. It must be this bucket's.
  if [[ -s "$BUCKET_DIR/terraform.tfstate" ]]; then
    local_bucket=$(jq -r '[.resources[]? | select(.type == "aws_s3_bucket") | .instances[]?.attributes.bucket][0] // empty' \
      "$BUCKET_DIR/terraform.tfstate" 2>/dev/null) || local_bucket=""
    [[ -z "$local_bucket" || "$local_bucket" == "$BUCKET" ]] ||
      fail "$BUCKET_DIR/terraform.tfstate is the state of bucket $local_bucket, not $BUCKET. Finish that environment's run first: it copies the file to S3."
  fi

  bucket_exists "$BUCKET" && have_bucket=true

  if $have_bucket && state_exists "$BUCKET" "$BUCKET_KEY"; then
    # Terraform would offer to copy a local state over the bucket's
    [[ ! -e "$BUCKET_DIR/terraform.tfstate" ]] ||
      fail "the bucket's state is in S3, but $BUCKET_DIR/terraform.tfstate is left from an earlier run. Move it away and run again."
    init_s3 "$BUCKET_DIR" "$BUCKET" "$BUCKET_KEY" -reconfigure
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
  move_state "$BUCKET_DIR" "$BUCKET" "$BUCKET_KEY"
}

# Import a bucket made before Terraform, with its settings, so the plan shows what changes
import_bucket() {
  local managed="" resource
  # Some may be imported already, by a run that stopped
  [[ -s "$BUCKET_DIR/terraform.tfstate" ]] && managed=$(terraform -chdir="$BUCKET_DIR" state list)
  for resource in "${BUCKET_RESOURCES[@]}"; do
    import_if_exists "$BUCKET_DIR" "$resource" "$BUCKET" "$managed"
  done
}

# ----- Step 2: CI role for the environment -----

setup_github_role() {
  local file="$OIDC_DIR/terraform.tfstate"
  # Where the first version kept the role state
  local old_key="bootstrap/$GITHUB_REPO/terraform.tfstate"

  if [[ -f "$file" ]]; then
    # The old role, with its state on disk. Only prod gets here: check_local_role_state.
    local_state_id "$file" >/dev/null
    is_this_project <"$file" ||
      fail "$file isn't the state for $GITHUB_REPO in account $AWS_ACCOUNT_ID. Move it away and run again."
    move_state "$OIDC_DIR" "$BUCKET" "$ROLE_KEY"
  else
    # The old role in S3 is prod's too. A repository named like step 1 must not take its state.
    if [[ "$ENVIRONMENT" == "$MAIN_ENVIRONMENT" && "$old_key" != "$BUCKET_KEY" ]] &&
      ! state_exists "$BUCKET" "$ROLE_KEY" && state_exists "$BUCKET" "$old_key"; then
      move_old_key "$BUCKET" "$old_key" "$ROLE_KEY"
    fi
    init_s3 "$OIDC_DIR" "$BUCKET" "$ROLE_KEY" -reconfigure
  fi

  # Shows the plan and asks before changing anything
  terraform -chdir="$OIDC_DIR" apply
}

# Role ARN, the project's backend and the commands for the secrets
print_summary() {
  local role_arn subject owner
  role_arn=$(terraform -chdir="$OIDC_DIR" output -raw github_actions_role_arn)
  subject=$(terraform -chdir="$OIDC_DIR" output -raw github_oidc_subject)
  owner=$(terraform -chdir="$OIDC_DIR" output -raw github_owner)
  cat <<EOF

Done.
  Role:    $role_arn
  Trusts:  $subject, on $GITHUB_BRANCH
  State:   s3://$BUCKET/$STATE_PREFIX/$ENVIRONMENT/  (the bucket and key for the project's $ENVIRONMENT backend)

GitHub secrets, needed only after an environment's first run. The ARN comes from the account and
the role's name, so later runs don't change it, even after destroy.sh. AWS_ROLE_ARN belongs to the
$ENVIRONMENT environment in GitHub, which must exist first (README: GitHub environments):
  gh secret set AWS_ROLE_ARN --env $ENVIRONMENT --repo $owner/$GITHUB_REPO --body "$role_arn"
  gh secret set AWS_ACCOUNT_ID --repo $owner/$GITHUB_REPO --body "$AWS_ACCOUNT_ID"
EOF
}

# ----- Start -----

main() {
  [[ $# -eq 2 ]] || fail "usage: $0 <project-folder> <environment>"
  set_traps
  take_lock

  check_tools
  find_project "$1"
  load_config
  check_values
  check_environment "$2"
  check_policies
  check_aws
  check_github_provider
  check_local_role_state
  check_moved_environments
  confirm_project "Set up AWS for this environment?" "the repository name" "$GITHUB_REPO"
  export_tf_vars

  echo "== 1. State bucket for $ENVIRONMENT"
  setup_state_bucket

  echo "== 2. CI role for $ENVIRONMENT"
  setup_github_role

  print_summary
}

main "$@"
