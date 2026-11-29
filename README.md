# aws-bootstrap

Sets up AWS for a GitHub repository that deploys with Terraform. Run it once from your machine, before the repository's first deploy.

| Step | Folder | Creates |
|---|---|---|
| 1 | `state-bucket/` | S3 bucket for Terraform state, with versioning, encryption, no public access and lifecycle rules |
| 2 | `github-oidc/` | GitHub OIDC provider and the CI role, with a state policy and the project's two policies |

Both steps are Terraform and are safe to run again. Each shows its plan and asks before changing anything.

## Requirements

- Terraform 1.10 or newer, for the S3 lock file
- AWS CLI, with credentials for the account that can manage S3 and IAM
- jq, to check the state after copying it to S3

## Usage

The GitHub account name and ID come from Parameter Store. Store them once per AWS account with [`store-parameters.sh`](https://github.com/Shinn0x/devops-scripts/tree/main/aws):

```bash
cp config/example-github-account.txt config/github-account.txt   # fill in the values
store-parameters.sh config/github-account.txt
```

Then, for each repository:

```bash
cp config/example.env config/my-repo.env   # fill in the values
./bootstrap.sh config/my-repo.env
```

Any value can also come from the command line, and the command line wins over the file:

```bash
GITHUB_BRANCH=main ./bootstrap.sh config/my-repo.env
```

When it finishes, it prints the role ARN and the `gh secret set` commands for `AWS_ROLE_ARN` and `AWS_ACCOUNT_ID`.

## Values

Nothing has a default. The script stops if a value is missing, a key is misspelled, or the GitHub parameters can't be read.

| Key | Used for |
|---|---|
| `AWS_REGION` | Bucket region and Terraform provider |
| `AWS_ACCOUNT_ID` | The script stops if your credentials are for another account |
| `STATE_BUCKET_NAME` | Created in step 1, or taken over if it exists. Holds the state of both steps. Allowed in the state policy in step 2 |
| `STATE_PREFIX` | Folder in the bucket with the project's state, for example `environments`. CI may read and write only here. It can't be `bootstrap`. |
| `ENVIRONMENT` | `Environment` tag on the role and policies |
| `GITHUB_PARAMETER_PREFIX` | Where Terraform reads `<prefix>/username` and `<prefix>/account-id` for the trust policy |
| `GITHUB_REPO` | Trust policy, and the folder of step 2's state |
| `GITHUB_BRANCH` | Trust policy |
| `GITHUB_REPO_ID` | Trust policy, in GitHub's immutable format |
| `POLICY_DIR` | Folder in the project with `github-actions-policy.json` and `github-actions-ansible-policy.json` |

Files in `config/` are git-ignored because they hold the account and GitHub IDs. Only the two examples are committed.

The parameters must be `String` parameters in `AWS_REGION`. Terraform checks that the account ID is a number and the username is a valid GitHub name before it changes the trust policy.

## Policies

The role gets three policies:

| Policy | From | Allows |
|---|---|---|
| `github-actions-state-policy` | `github-oidc/main.tf` | `sts:GetCallerIdentity`, listing the state bucket, and reading and writing files under `STATE_PREFIX/` |
| `github-actions-terraform-policy` | `POLICY_DIR/github-actions-policy.json` | The project's Terraform resources |
| `github-actions-ansible-policy` | `POLICY_DIR/github-actions-ansible-policy.json` | The project's Ansible bucket and SSM sessions |

The state policy is the same for every project, so it lives here. The other two name the project's own resources, so they live in the project repository. Change one there, then run `./bootstrap.sh` again to apply it.

Listing the bucket shows the names of all files in it, but CI can read only the files under `STATE_PREFIX/`. Terraform needs the list to find workspaces.

## State

Both steps keep their state in the state bucket, with an S3 lock file. Nothing is kept on disk.

```
s3://<STATE_BUCKET_NAME>/
  bootstrap/state-bucket/terraform.tfstate                step 1, one for the bucket
  bootstrap/github-oidc/<GITHUB_REPO>/terraform.tfstate   step 2, one per repository
  <STATE_PREFIX>/...                                      the project's state, written by CI
```

CI can't read or change `bootstrap/`. The state policy only covers `STATE_PREFIX/`.

**First run of step 1.** The bucket can't hold its own state before it exists, so step 1:

1. Starts with local state, using a temporary `state-bucket/local_override.tf`.
2. Imports the bucket if it already exists, for example one made by the old script. The plan then shows its five settings as new, because Terraform writes them again.
3. Shows the plan and applies.
4. Copies the state to S3. It stops if another run saved the state there first.
5. Deletes the local files, once the state in S3 matches them.

If the run stops part way, run it again. It continues from the local state.

**Local state in step 2.** If `github-oidc/terraform.tfstate` exists, step 2 copies it to S3. Terraform asks before copying. The local files are deleted only when the state in S3 matches them, so answering no keeps them.

Old versions of each state file stay in the bucket. The newest 5 are always kept. Older ones are deleted after 90 days.

**Teams.** A teammate needs the config file and AWS credentials for the account. The state comes from the bucket, and the lock file stops two runs from changing it at once.

## Bucket

The bucket settings are in `state-bucket/main.tf`. Change them there, then run `./bootstrap.sh` again.

Every repository shares the bucket, so its tags are fixed: `Purpose=terraform-state` and `ManagedBy=Terraform`.

The bucket has `prevent_destroy`, so Terraform won't delete it. It holds every project's state.

## Limits

- **One OIDC provider per account.** AWS allows one provider for `token.actions.githubusercontent.com`, and step 2 creates it. A second repository in the same account needs the provider moved to its own step first.
- **Fixed names.** The role and policies are named `github-actions-terraform-role`, `github-actions-state-policy`, `github-actions-terraform-policy` and `github-actions-ansible-policy`. A second repository needs its own names.
