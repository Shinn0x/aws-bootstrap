# aws-bootstrap

Sets up AWS for any GitHub repository that deploys with Terraform. Each environment, like dev and prod, gets its own state bucket and its own CI role. Run it from your machine, before the repository's first deploy. When an environment is finished, `destroy.sh` removes its role. Each project keeps its own settings, and this repository holds only the tool.

| Step | Folder | Creates | Scope |
|---|---|---|---|
| 1 | `state-bucket/` | S3 bucket for the environment's Terraform state, with versioning, encryption, no public access and lifecycle rules | One per environment |
| 2 | `github-oidc/` | CI role for the environment, with a state policy and the project's two policies | One per repository and environment |

Every step is Terraform and is safe to run again. Each shows its plan and asks before changing anything.

The GitHub OIDC provider, which every role trusts, isn't made by the script. AWS allows one per account and every project shares it, so you create it once by hand. See [Usage](#usage).

## Names

prod keeps the plain names. Every other environment adds `-<environment>`, so you can tell them apart in the AWS console.

| | dev | prod |
|---|---|---|
| State bucket | `<STATE_BUCKET_NAME>-dev` | `<STATE_BUCKET_NAME>` |
| CI role | `github-actions-terraform-role-dev` | `github-actions-terraform-role` |
| Policies | `github-actions-*-policy-dev` | `github-actions-*-policy` |
| `Environment` tag | `dev` | `prod` |

The GitHub OIDC provider isn't in this table. There's one per account, made by hand, and every role uses it.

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

Create the GitHub OIDC provider once per account too:

```bash
aws iam create-open-id-connect-provider \
  --url https://token.actions.githubusercontent.com \
  --client-id-list sts.amazonaws.com
```

No Terraform state tracks it, so no project can change it or delete it, and two projects in the account can't disagree about it. `bootstrap.sh` checks it exists and has the `sts.amazonaws.com` client ID, and stops before changing anything if not, with the command to run. AWS checks GitHub's certificate itself, so it needs no thumbprint.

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

When it finishes, it prints:
- the role ARN;
- the bucket and folder for the project's backend in that environment;
- the `gh secret set` commands: `AWS_ROLE_ARN` for the GitHub environment, and `AWS_ACCOUNT_ID` for the repository. Create the GitHub environment first (see [GitHub environments](#github-environments)), because GitHub won't set a secret on an environment that doesn't exist. You need them only after an environment's first run. The ARN comes from the account and the role's name, so later runs don't change it, even after `destroy.sh`.

## Trust

Each role trusts a job only if its GitHub token matches all of these:

| Claim | Must be |
|---|---|
| `repository_owner_id`, `repository_id` | Your GitHub account and repository, by ID, so a rename can't take them over |
| `environment` | The role's GitHub environment, like `dev` |
| `ref` | `refs/heads/<GITHUB_BRANCH>`, like `refs/heads/main` |
| `sub` | `repo:OWNER@OWNER_ID/REPO@REPO_ID:environment:<name>` or `repo:OWNER/REPO:environment:<name>` |

AWS STS has checked these GitHub claims since January 2026. A dev job can't get prod's role, and a job on another branch can't get either.

`sub` accepts both forms, because GitHub documents the environment form and the immutable ID form but not the two together. The ID claims pin the repository either way. If a job gets `AccessDenied`, compare its token with the `github_oidc_subject` and `github_oidc_claims` outputs.

## GitHub environments

In the project repository:

1. Create the environments, named as in `ENVIRONMENTS`: **Settings → Environments**.
2. Set **Deployment branches** to `main` on each. AWS checks the branch too, but this rule stops a job from another branch before it starts.
3. Give each job that uses AWS `environment: <name>`, and set `AWS_ROLE_ARN` as a secret of that environment. The script prints the command.

For prod you can also add required reviewers, so a deploy waits for approval.

## Confirmation

Before it changes anything, the script makes sure it has the right project:

1. The project's `origin` remote must end in `<GitHub account>/<GITHUB_REPO>`, over SSH or HTTPS, with any host alias. The account comes from Parameter Store. A config file copied from another project stops here.
2. It shows the project folder, repository and branch, environment, AWS account and the environment's bucket, and you type the repository name to continue. `destroy.sh` asks for `<repository>/<environment>` instead. Anything else stops it, and nothing is changed. Values that came from your shell are listed, because they win over the file.

## Values

Nothing has a default. The script stops if a value is missing, a key is misspelled, the environment isn't listed, a listed environment makes an invalid name, or the GitHub parameters can't be read.

| Key | Used for |
|---|---|
| `AWS_REGION` | Bucket region and Terraform provider |
| `AWS_ACCOUNT_ID` | The script stops if your credentials are for another account |
| `STATE_BUCKET_NAME` | prod's state bucket. Every other environment gets `<STATE_BUCKET_NAME>-<environment>`. Created in step 1, or taken over if it exists |
| `STATE_PREFIX` | Folder in each bucket with the project's state, for example `environments`. Each role may read and write only `<STATE_PREFIX>/<environment>/` in its bucket. It can't be `bootstrap`. |
| `ENVIRONMENTS` | The project's environments, for example `dev prod`. The command line picks one. A name that isn't listed stops the script, so a typo can't make a new bucket or role. Names are lowercase letters, numbers and hyphens, and each bucket name must fit in 63 characters. |
| `GITHUB_PARAMETER_PREFIX` | Where Terraform reads `<prefix>/username` and `<prefix>/account-id` for the trust policy |
| `GITHUB_REPO` | Trust policy, and the folder of step 2's state |
| `GITHUB_REPO_ID` | Trust policy, in GitHub's immutable format |
| `GITHUB_BRANCH` | Trust policy: the branch every environment deploys from, for example `main` |
| `POLICY_DIR` | Folder with `github-actions-policy.json` and `github-actions-ansible-policy.json`, relative to the project. For example `ci-policies` |

Nothing for a project or an account is kept here. The GitHub account is in Parameter Store, and the project's values are in its `.env.aws-bootstrap`.

The parameters must be `String` parameters in `AWS_REGION`. Terraform checks that the account ID is a number and the username is a valid GitHub name before it changes the trust policy.

## Policies

Each role gets three policies, named like the role (see [Names](#names)):

| Policy | From | Allows |
|---|---|---|
| `github-actions-state-policy` | `github-oidc/main.tf` | `sts:GetCallerIdentity`, listing the environment's bucket, and reading and writing files under `STATE_PREFIX/<environment>/` in it |
| `github-actions-terraform-policy` | `POLICY_DIR/github-actions-policy.json` | The project's Terraform resources |
| `github-actions-ansible-policy` | `POLICY_DIR/github-actions-ansible-policy.json` | The project's Ansible bucket and SSM sessions |

The state policy is the same for every project, so it lives here. The other two name the project's own resources, so they live in the project repository. Change one there, then run `./bootstrap.sh` again for each environment to apply it.

The two JSON files are templates. They get `${aws_region}`, `${account_id}`, `${environment}` and `${name_suffix}`, so each role can be limited to its own environment's resources. `${name_suffix}` is the same suffix the role's own names get (see [Names](#names)): empty for prod, `-<environment>` for the others. For example, `arn:aws:s3:::my-app-assets${name_suffix}` is `my-app-assets-dev` for dev's role and `my-app-assets` for prod's.

- **Exact names only.** Use `${name_suffix}` in a whole name, like `my-app-assets${name_suffix}` or `my-app-assets${name_suffix}/*`. Never put `*` right after it. prod's suffix is empty, so `my-app${name_suffix}*` becomes `my-app*` for prod, which also covers dev's `my-app-dev`. dev's `my-app-dev*` would also cover an environment named `devops`.
- **Size.** Each `${name_suffix}` makes another environment's policy a little longer than prod's. A policy close to AWS's limit of 6,144 characters can fit for prod and fail for dev. The error shows at apply, not at plan.
- **Version.** Templates that use `${name_suffix}` need this version of aws-bootstrap. An older copy fails with `vars map does not contain key "name_suffix"`, so teammates pull first.

Listing the bucket shows the names of all files in it, but the role can read only the files under `STATE_PREFIX/<environment>/`. Terraform needs the list to find workspaces.

## State

Each environment's bucket holds that environment's state, with an S3 lock file. Nothing is kept on disk. dev's bucket, for example:

```
s3://<STATE_BUCKET_NAME>-dev/
  bootstrap/state-bucket/terraform.tfstate                 step 1, the bucket itself
  bootstrap/github-oidc/<GITHUB_REPO>/terraform.tfstate    step 2, dev's role
  <STATE_PREFIX>/dev/...                                   the project's dev state, written by CI
```

prod's bucket, `<STATE_BUCKET_NAME>`, has the same layout for prod.

CI can't read or change `bootstrap/`, or another environment's bucket.

**First run of step 1.** The bucket can't hold its own state before it exists, so step 1:

1. Starts with local state, using a temporary `state-bucket/local_override.tf`.
2. Imports the bucket and its five settings if the bucket already exists, for example one made by the old script. The plan then shows what changes. A setting the bucket doesn't have yet shows as new.
3. Shows the plan and applies.
4. Copies the state to S3 with `terraform state push`. It stops if the key already has a state, for example from another run.
5. Deletes the local files, once the state in S3 matches them.

If the run stops part way, run it again. It continues from the local state. Once the bucket's state is in S3, a leftover `state-bucket/terraform.tfstate` stops the script, so an old copy can't replace the bucket's state.

**The provider in older states.** The first versions kept the GitHub provider in the role's state. The prod run removes it from that state without deleting it. A version that had a separate provider step kept its state at `bootstrap/github-provider/terraform.tfstate` in one of the buckets. Nothing reads that file any more. Delete it, and the provider stays.

**Older state for the role.** Older versions had one role, `github-actions-terraform-role`, for every environment. prod keeps that name, so prod takes the old state over:
- **On disk** (`github-oidc/terraform.tfstate`): the prod run copies it to prod's bucket. A dev run stops until prod has done that.
- **At the first version's key** (`bootstrap/<GITHUB_REPO>/terraform.tfstate`): the prod run moves it to the role key.

First the script checks that the state's account and repository match the config. A local file must also not be empty, and S3 must not already have a state at the key. If an earlier Terraform run left the local file empty, `terraform.tfstate.backup` may have the state.

While a local state is being copied, it's renamed to `terraform.tfstate.to-s3`, so Terraform can't ask about it or empty it. If the copy fails or you stop the script, the file is put back.

Old versions of each state file stay in the bucket. The newest 5 are always kept. Older ones are deleted after 90 days.

**Teams.** A teammate needs the project's `.env.aws-bootstrap` and AWS credentials for the account. The state comes from the buckets, and the lock file stops two runs from changing it at once.

**One run at a time.** Each Terraform folder here keeps one working setup, so a dev run and a prod run from the same copy of this repository would mix their states. A run holds `.run-lock/` while it works, and a second run stops. A lock left by a run that was killed is taken over.

## Destroy

When an environment is finished:

```bash
./destroy.sh ~/path/to/my-repo dev
```

1. **Destroy the environment's own resources first,** with the project's destroy workflow. CI needs the role to do that. `destroy.sh` stops if any state file under `STATE_PREFIX/<environment>/` in the environment's bucket still lists resources.
2. **The role.** `destroy.sh` deletes the environment's role and its three policies. Terraform shows the plan and asks.

**What stays:** the environment's bucket and every state file in it, including the emptied ones, for reference. Versioning keeps their history. To bring an environment back, run `./bootstrap.sh` for it again.

The GitHub OIDC provider stays too. It belongs to the account, and other projects may use it. When no role in the account trusts it any more, you can delete it by hand:

```bash
aws iam delete-open-id-connect-provider \
  --open-id-connect-provider-arn arn:aws:iam::<account-id>:oidc-provider/token.actions.githubusercontent.com
```

**Guards:**
- You type `<repository>/<environment>` to continue.
- The script stops if the environment has no bucket or no role state.
- It stops if the role's state still has the provider. That happens with prod's old state before `bootstrap.sh` has applied it. `terraform destroy` would delete the shared provider, so run `bootstrap.sh` for prod first, which removes it from the state without deleting it.

## Upgrading

From a version with one bucket and one role for every environment. Your existing bucket and role become prod's, and dev gets new ones.

1. In `.env.aws-bootstrap`, replace `ENVIRONMENT=...` with `ENVIRONMENTS=dev prod`. Keep `GITHUB_BRANCH`. The script stops on the old key.
2. **Destroy dev** with the project's current destroy workflow, while the old role still reaches it. dev's state is in prod's bucket, and its new role can't read that bucket. Both `./bootstrap.sh` runs stop while any state under `<STATE_PREFIX>/` in prod's bucket, outside `<STATE_PREFIX>/prod/`, still lists resources. The emptied state file stays.
3. Run `./bootstrap.sh <project> dev`. It creates `<STATE_BUCKET_NAME>-dev` and the `-dev` role. The old version made the GitHub provider, so it's already there. If the old role's state is still on disk at `github-oidc/terraform.tfstate`, run prod first: that state is prod's, and the dev run stops until prod has moved it.
4. Run `./bootstrap.sh <project> prod`. It updates the existing bucket and role in place:
   - The role's trust adds the `prod` environment and the repository IDs to the `main` branch.
   - Its state access changes to `<STATE_PREFIX>/prod/`.
   - The bucket and role get `Environment=prod`.
   - The provider leaves the role's state without being deleted.
5. In the project:
   - Point dev's backend at `<STATE_BUCKET_NAME>-dev`.
   - Set up the GitHub environments (see [GitHub environments](#github-environments)).
   - Set `AWS_ROLE_ARN` on each environment. The old repository secret `AWS_ROLE_ARN` can go.

   Until the workflows use the environments, CI can't log in to AWS. Then redeploy dev.

## Bucket

The bucket settings are in `state-bucket/main.tf`. They're the same for every environment. Change them there, then run `./bootstrap.sh` again for each environment.

Its tags are `Purpose=terraform-state`, `Environment=<environment>` and `ManagedBy=Terraform`. They name no project, because every repository with the same `STATE_BUCKET_NAME` shares the bucket.

Each bucket has `prevent_destroy`, so Terraform won't delete it, and `destroy.sh` never touches it.

## Limits

- **Fixed role names.** Roles and policies are named after the environment only, like `github-actions-terraform-role-dev`. A second repository in the same account with the same environment names needs its own names.
- **prod is the main environment.** The environment named `prod` keeps the plain names. That's set by `MAIN_ENVIRONMENT` in `lib/common.sh`. If `ENVIRONMENTS` has no `prod`, the plain bucket name isn't used or checked.
- **One branch.** Every environment deploys from `GITHUB_BRANCH`.
