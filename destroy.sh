#!/usr/bin/env bash
set -euo pipefail

# Removes what bootstrap.sh made for one environment:
#   1. the environment's CI role and its policies
#   2. the GitHub OIDC provider, once no role in the account trusts it
# The environment's state bucket and every state file stay, for reference.
#
#   ./destroy.sh ~/path/to/project dev
#
# The script starts at main, at the bottom.

# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

# ----- Checks -----

# The environment's own resources must be gone first. CI needs this role to destroy them.
check_environment_empty() {
  bucket_exists "$BUCKET" || fail "nothing to destroy: bucket $BUCKET doesn't exist"
  check_no_resources "$BUCKET" "$STATE_PREFIX/$ENVIRONMENT/" \
    "Destroy $ENVIRONMENT first with the project's destroy workflow. CI needs this role to do it."
}

# There must be a role to destroy, and no local state that init would offer to copy
check_role_state() {
  local managed
  [[ ! -e "$OIDC_DIR/terraform.tfstate" ]] ||
    fail "$OIDC_DIR/terraform.tfstate is a local state. Run bootstrap.sh for $MAIN_ENVIRONMENT first, which moves it to S3."
  state_exists "$BUCKET" "$ROLE_KEY" ||
    fail "nothing to destroy: there's no state at s3://$BUCKET/$ROLE_KEY"

  # An old state that bootstrap.sh hasn't applied yet still has the shared provider.
  # terraform destroy ignores the removed block, so it would delete it.
  init_s3 "$OIDC_DIR" "$BUCKET" "$ROLE_KEY" -reconfigure
  managed=$(terraform -chdir="$OIDC_DIR" state list)
  ! grep -qxF aws_iam_openid_connect_provider.github <<<"$managed" ||
    fail "the $ENVIRONMENT state still has the GitHub OIDC provider. Run bootstrap.sh for $ENVIRONMENT first, so step 2 takes it over."
}

# ----- Step 1: CI role -----

destroy_github_role() {
  # Shows the plan and asks before deleting anything
  terraform -chdir="$OIDC_DIR" destroy
}

# ----- Step 2: GitHub OIDC provider -----

# Deleted only when no role in the account trusts it, from this repository or any other
destroy_github_provider() {
  local roles role
  # IAM can still list the role just deleted for a moment, so it's left out
  roles=$(aws iam list-roles --output json \
    --query "Roles[?contains(to_string(AssumeRolePolicyDocument), '$PROVIDER_HOST')].RoleName" |
    jq -r --arg deleted "github-actions-terraform-role$NAME_SUFFIX" '.[]? | select(. != $deleted)')

  if [[ -n "$roles" ]]; then
    echo "The provider stays. These roles still trust it:"
    while IFS= read -r role; do echo "  $role"; done <<<"$roles"
    return 0
  fi
  find_provider_bucket
  if [[ -z "$PROVIDER_BUCKET" ]]; then
    echo "The provider isn't managed by aws-bootstrap. Nothing to delete."
    return 0
  fi

  init_s3 "$PROVIDER_DIR" "$PROVIDER_BUCKET" "$PROVIDER_KEY" -reconfigure
  # Shows the plan and asks before deleting anything
  terraform -chdir="$PROVIDER_DIR" destroy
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
  check_environment_empty
  check_role_state
  confirm_project "Destroy the CI role for this environment?" "<repository>/<environment>" "$GITHUB_REPO/$ENVIRONMENT"
  export_tf_vars

  echo "== 1. CI role for $ENVIRONMENT"
  destroy_github_role

  echo "== 2. GitHub OIDC provider"
  destroy_github_provider

  echo
  echo "Done. The state bucket $BUCKET and its state files stay."
}

main "$@"
