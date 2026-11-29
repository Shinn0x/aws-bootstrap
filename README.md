# aws-bootstrap

Sets up AWS for any GitHub repository that deploys with Terraform. Run it from your machine, before the repository's first deploy. Each project keeps its own settings, and this repository holds only the tool.

| Step | Folder | Creates |
|---|---|---|
| 1 | `state-bucket/` | S3 bucket for Terraform state, with versioning, encryption, no public access and lifecycle rules |
| 2 | `github-oidc/` | GitHub OIDC provider and the CI role, with a state policy and the project's two policies |

Both steps are Terraform and are safe to run again. Each shows its plan and asks before changing anything.

## Requirements

- Terraform 1.10 or newer, for the S3 lock file
- AWS CLI, with credentials for the account that can manage S3 and IAM
- jq, to check the state after copying it to S3
- git, to check the project's `origin` remote

## Usage

The GitHub account name and ID come from Parameter Store. Store them once per AWS account, in the region you'll use as `AWS_REGION`:

```bash
aws ssm put-parameter --region ap-southeast-1 --type String --name /github/username --value my-github-user
aws ssm put-parameter --region ap-southeast-1 --type String --name /github/account-id \
  --value "$(gh api users/my-github-user --jq .id)"
```

Then, for each project, create `.env.aws-bootstrap` at the root of the project and run the script on the project folder:

```bash
cp example.env ~/path/to/my-repo/.env.aws-bootstrap   # fill in the values
./bootstrap.sh ~/path/to/my-repo
```

The file holds the AWS account ID, so the project's `.gitignore` must ignore it. A `.env.*` rule covers it. The script stops if it doesn't. `.git/info/exclude` isn't enough, because it covers only your own clone.

Any value can also come from the command line, and the command line wins over the file:

```bash
GITHUB_BRANCH=main ./bootstrap.sh ~/path/to/my-repo
```

When it finishes, it prints the role ARN and the `gh secret set` commands for `AWS_ROLE_ARN` and `AWS_ACCOUNT_ID`.

## Confirmation

Before it changes anything, the script makes sure it has the right project:

1. The project's `origin` remote must end in `<GitHub account>/<GITHUB_REPO>`, over SSH or HTTPS, with any host alias. The account comes from Parameter Store. A config file copied from another project stops here.
2. It shows the project folder, repository, branch, AWS account and bucket, and you type the repository name to continue. Anything else stops it, and nothing is changed. Values that came from your shell are listed, because they win over the file.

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
| `POLICY_DIR` | Folder with `github-actions-policy.json` and `github-actions-ansible-policy.json`, relative to the project. For example `ci-policies` |

Nothing for a project or an account is kept here. The GitHub account is in Parameter Store, and the project's values are in its `.env.aws-bootstrap`.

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
2. Imports the bucket and its five settings if the bucket already exists, for example one made by the old script. The plan then shows what changes. A setting the bucket doesn't have yet shows as new.
3. Shows the plan and applies.
4. Copies the state to S3 with `terraform state push`. It stops if the key already has a state, for example from another run.
5. Deletes the local files, once the state in S3 matches them.

If the run stops part way, run it again. It continues from the local state. Once the bucket's state is in S3, a leftover `state-bucket/terraform.tfstate` stops the script, so an old copy can't replace the shared state.

**Local state in step 2.** If `github-oidc/terraform.tfstate` exists, step 2 copies it to S3 once, the same way. First it checks that the file is this project's: its account and repository must match the config. It also stops if the file is empty, or if S3 already has a state at the key. If an earlier Terraform run left the file empty, `terraform.tfstate.backup` may have the state.

While the state is being copied, the local file is renamed to `terraform.tfstate.to-s3`, so Terraform can't ask about it or empty it. If the copy fails or you stop the script, the file is put back.

**State from the first version.** The first version of this script kept step 2's state at `bootstrap/<GITHUB_REPO>/terraform.tfstate`. If only that key exists, step 2 checks that it's this project's state and moves it to the new key.

Old versions of each state file stay in the bucket. The newest 5 are always kept. Older ones are deleted after 90 days.

**Teams.** A teammate needs the project's `.env.aws-bootstrap` and AWS credentials for the account. The state comes from the bucket, and the lock file stops two runs from changing it at once.

## Bucket

The bucket settings are in `state-bucket/main.tf`. Change them there, then run `./bootstrap.sh` again.

Every repository shares the bucket, so its tags are fixed: `Purpose=terraform-state` and `ManagedBy=Terraform`.

The bucket has `prevent_destroy`, so Terraform won't delete it. It holds every project's state.

## Limits

- **One OIDC provider per account.** AWS allows one provider for `token.actions.githubusercontent.com`, and step 2 creates it. A second repository in the same account needs the provider moved to its own step first.
- **Fixed names.** The role and policies are named `github-actions-terraform-role`, `github-actions-state-policy`, `github-actions-terraform-policy` and `github-actions-ansible-policy`. A second repository needs its own names.
