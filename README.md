# aws-bootstrap

Sets up AWS for any GitHub repository that deploys with Terraform, with a CI role for each environment, like dev and prod. Run it from your machine, before the repository's first deploy. When an environment is finished, `destroy.sh` removes its role. Each project keeps its own settings, and this repository holds only the tool.

| Step | Folder | Creates | Scope |
|---|---|---|---|
| 1 | `state-bucket/` | S3 bucket for Terraform state, with versioning, encryption, no public access and lifecycle rules | One per account |
| 2 | `github-provider/` | GitHub OIDC provider | One per account, shared by every role |
| 3 | `github-oidc/` | CI role for one environment, with a state policy and the project's two policies | One per repository and environment |

Every step is Terraform and is safe to run again. Each shows its plan and asks before changing anything.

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

Then, for each project, create `.env.aws-bootstrap` at the root of the project, and run the script once for each environment:

```bash
cp example.env ~/path/to/my-repo/.env.aws-bootstrap   # fill in the values
./bootstrap.sh ~/path/to/my-repo dev
./bootstrap.sh ~/path/to/my-repo prod
```

The file holds the AWS account ID, so the project's `.gitignore` must ignore it. A `.env.*` rule covers it. The script stops if it doesn't. `.git/info/exclude` isn't enough, because it covers only your own clone.

Any value can also come from the command line, and the command line wins over the file:

```bash
AWS_REGION=ap-southeast-1 ./bootstrap.sh ~/path/to/my-repo dev
```

When it finishes, it prints the role ARN and the `gh secret set` commands: `AWS_ROLE_ARN` for the GitHub environment, and `AWS_ACCOUNT_ID` for the repository.

## GitHub environments

Each role trusts only jobs that use its GitHub environment, so a dev job can't get prod's role. In the project repository:

1. Create the environments, named as in `ENVIRONMENTS`: **Settings → Environments**.
2. Set **Deployment branches** to `main` on each. The trust policy names the environment, not the branch, so this rule is what keeps other branches out.
3. Give each job that uses AWS `environment: <name>`, and set `AWS_ROLE_ARN` as a secret of that environment. The script prints the command.

For prod you can also add required reviewers, so a deploy waits for approval.

The role trusts the subject `repo:OWNER@OWNER_ID/REPO@REPO_ID:environment:<name>`. GitHub documents the environment form and the immutable ID form, but not the two together. If a job gets `AccessDenied`, compare its token's `sub` with the `github_oidc_subject` output.

## Confirmation

Before it changes anything, the script makes sure it has the right project:

1. The project's `origin` remote must end in `<GitHub account>/<GITHUB_REPO>`, over SSH or HTTPS, with any host alias. The account comes from Parameter Store. A config file copied from another project stops here.
2. It shows the project folder, repository, environment, AWS account and bucket, and you type the repository name to continue. `destroy.sh` asks for `<repository>/<environment>` instead. Anything else stops it, and nothing is changed. Values that came from your shell are listed, because they win over the file.

## Values

Nothing has a default. The script stops if a value is missing, a key is misspelled, the environment isn't listed, or the GitHub parameters can't be read.

| Key | Used for |
|---|---|
| `AWS_REGION` | Bucket region and Terraform provider |
| `AWS_ACCOUNT_ID` | The script stops if your credentials are for another account |
| `STATE_BUCKET_NAME` | Created in step 1, or taken over if it exists. Holds the state of every step |
| `STATE_PREFIX` | Folder in the bucket with the project's state, for example `environments`. Each environment's role may read and write only `<STATE_PREFIX>/<environment>/`. It can't be `bootstrap`. |
| `ENVIRONMENTS` | The project's environments, for example `dev prod`. The command line picks one. A name that isn't listed stops the script, so a typo can't make a new role. |
| `GITHUB_PARAMETER_PREFIX` | Where Terraform reads `<prefix>/username` and `<prefix>/account-id` for the trust policy |
| `GITHUB_REPO` | Trust policy, and the folder of step 3's state |
| `GITHUB_REPO_ID` | Trust policy, in GitHub's immutable format |
| `POLICY_DIR` | Folder with `github-actions-policy.json` and `github-actions-ansible-policy.json`, relative to the project. For example `ci-policies` |

Nothing for a project or an account is kept here. The GitHub account is in Parameter Store, and the project's values are in its `.env.aws-bootstrap`.

The parameters must be `String` parameters in `AWS_REGION`. Terraform checks that the account ID is a number and the username is a valid GitHub name before it changes the trust policy.

## Policies

Each environment gets the role `github-actions-terraform-role-<environment>`, with three policies:

| Policy | From | Allows |
|---|---|---|
| `github-actions-state-policy-<environment>` | `github-oidc/main.tf` | `sts:GetCallerIdentity`, listing the state bucket, and reading and writing files under `STATE_PREFIX/<environment>/` |
| `github-actions-terraform-policy-<environment>` | `POLICY_DIR/github-actions-policy.json` | The project's Terraform resources |
| `github-actions-ansible-policy-<environment>` | `POLICY_DIR/github-actions-ansible-policy.json` | The project's Ansible bucket and SSM sessions |

The state policy is the same for every project, so it lives here. The other two name the project's own resources, so they live in the project repository. Change one there, then run `./bootstrap.sh` again for each environment to apply it.

The two JSON files are templates. They get `${aws_region}`, `${account_id}` and `${environment}`, so each role can be limited to its own environment's resources, for example `arn:aws:s3:::my-app-${environment}-*`.

Listing the bucket shows the names of all files in it, but each role can read only the files under `STATE_PREFIX/<environment>/`. Terraform needs the list to find workspaces.

## State

Every step keeps its state in the state bucket, with an S3 lock file. Nothing is kept on disk.

```
s3://<STATE_BUCKET_NAME>/
  bootstrap/state-bucket/terraform.tfstate                              step 1
  bootstrap/github-provider/terraform.tfstate                           step 2
  bootstrap/github-oidc/<GITHUB_REPO>/<environment>/terraform.tfstate   step 3
  <STATE_PREFIX>/<environment>/...                                      the project's state, written by CI
```

CI can't read or change `bootstrap/`, or another environment's folder.

**First run of step 1.** The bucket can't hold its own state before it exists, so step 1:

1. Starts with local state, using a temporary `state-bucket/local_override.tf`.
2. Imports the bucket and its five settings if the bucket already exists, for example one made by the old script. The plan then shows what changes. A setting the bucket doesn't have yet shows as new.
3. Shows the plan and applies.
4. Copies the state to S3 with `terraform state push`. It stops if the key already has a state, for example from another run.
5. Deletes the local files, once the state in S3 matches them.

If the run stops part way, run it again. It continues from the local state. Once the bucket's state is in S3, a leftover `state-bucket/terraform.tfstate` stops the script, so an old copy can't replace the shared state.

**Step 2.** If the account already has the GitHub provider, for example from an older version of this script, step 2 imports it.

**Older state for the role.** Older versions had one role for every environment. Its state is in `github-oidc/terraform.tfstate` on disk, or at `bootstrap/<GITHUB_REPO>/terraform.tfstate` or `bootstrap/github-oidc/<GITHUB_REPO>/terraform.tfstate`. The first environment you run takes that state over, once. First the script checks that the state's account and repository match the config. A local file must also not be empty, and S3 must not already have a state for the environment. If an earlier Terraform run left the local file empty, `terraform.tfstate.backup` may have the state.

While a local state is being copied, it's renamed to `terraform.tfstate.to-s3`, so Terraform can't ask about it or empty it. If the copy fails or you stop the script, the file is put back.

Old versions of each state file stay in the bucket. The newest 5 are always kept. Older ones are deleted after 90 days.

**Teams.** A teammate needs the project's `.env.aws-bootstrap` and AWS credentials for the account. The state comes from the bucket, and the lock file stops two runs from changing it at once.

## Destroy

When an environment is finished:

```bash
./destroy.sh ~/path/to/my-repo dev
```

1. **Destroy the environment's own resources first,** with the project's destroy workflow. CI needs the role to do that. `destroy.sh` stops if any state file under `STATE_PREFIX/<environment>/` still lists resources.
2. **The role.** `destroy.sh` deletes the environment's role and its three policies. Terraform shows the plan and asks.
3. **The GitHub OIDC provider.** It's deleted only if no role in the account trusts it any more, from this repository or any other. Otherwise it stays, and the script lists the roles that use it. Terraform asks again before deleting it.

**What stays:** the state bucket and every state file, including the emptied ones, for reference. Versioning keeps their history. To bring an environment back, run `./bootstrap.sh` for it again.

**Guards:**
- You type `<repository>/<environment>` to continue.
- The script stops if the environment has no role state.
- It stops if the role's state still has the provider. That happens with an older state that `bootstrap.sh` hasn't applied yet. `terraform destroy` would delete the shared provider, so run `bootstrap.sh` for that environment first.

## Upgrading

From a version with one role for every environment:

1. In `.env.aws-bootstrap`, replace `ENVIRONMENT=...` with `ENVIRONMENTS=dev prod`, and remove `GITHUB_BRANCH`. The script stops on the old keys.
2. Run `./bootstrap.sh <project> dev`. Step 2 imports the provider. Step 3 takes over the old state, and the plan replaces `github-actions-terraform-role` and its policies with the `-dev` ones.
3. Run `./bootstrap.sh <project> prod`. It starts with an empty state and creates the `-prod` role.
4. Set up the GitHub environments, and set `AWS_ROLE_ARN` on each. Until the workflows use them, CI can't log in to AWS. The old repository secret `AWS_ROLE_ARN` can go.

## Bucket

The bucket settings are in `state-bucket/main.tf`. Change them there, then run `./bootstrap.sh` again.

Every repository shares the bucket, so its tags are fixed: `Purpose=terraform-state` and `ManagedBy=Terraform`.

The bucket has `prevent_destroy`, so Terraform won't delete it, and `destroy.sh` never touches it. It holds every project's state.

## Limits

- **Fixed names.** Roles and policies are named with the environment, like `github-actions-terraform-role-dev`. A second repository in the same account with the same environment names needs its own names.
