# AWS state backend

OpenTofu state for every root lives in S3 in a dedicated `iac` member account of each AWS
organisation, encrypted twice (SSE-KMS at rest and OpenTofu state encryption), locked with an
S3 lockfile, and reached from GitHub Actions through OIDC roles, with no long-lived AWS key.
Three modules build it:

| Module               | Applied in         | Creates                                                                                   |
|----------------------|--------------------|-------------------------------------------------------------------------------------------|
| `aws/iac-backend`    | `iac` account      | per project a state bucket and KMS key; one inventory and one org-state bucket            |
| `aws/github-oidc`    | `iac` account      | the GitHub OIDC provider; plan, apply and inventory reader roles                          |
| `aws/org-guardrails` | management account | the organization trail and its log bucket, two SCPs, the `iac-read` permission set        |

Each organisation has one org root, in a private repository, that instantiates the three
modules with an `aws` provider for the `iac` account and an aliased one for the management
account. Project roots then use the backend below. Names in this document use placeholders:
`<iac-account-id>`, `<project>`, `<root>`, `<owner>/<repo>`.

Docs checked on 2026-12-10 are listed under [Sources](#sources).

## Requirements

- OpenTofu 1.10.0 or later: native S3 locking (`use_lockfile`) arrived in v1.10.0. The
  modules declare `required_version = ">= 1.10.0"`; this repository's CI and the workflows
  below pin OpenTofu 1.13.11 (`tofu_version`).
- Every resource lives in `eu-central-1`; the examples use it.
- IAM Identity Center in the management account, in `eu-central-1`, with an `iac-admin`
  permission set (`AdministratorAccess`) that every org-root apply runs under (below).

## Names

| Object                       | Name                                                     | Encryption                    |
|------------------------------|----------------------------------------------------------|-------------------------------|
| Project state bucket         | `<project>-tfstate-<iac-account-id>`                     | SSE-KMS, `alias/<project>-tfstate`, no S3 Bucket Key |
| Inventory bucket             | `inventory-<iac-account-id>`, objects `<project>/<root>.json` | SSE-S3                   |
| Org-state bucket             | `org-state-<iac-account-id>`                             | SSE-KMS, `alias/org-state`    |
| Provider tokens              | SSM `/iac/<project>/<provider>-read` and `-rw`           | SecureString, `alias/<project>-tfstate` |
| Roles                        | `<repo key>-tofu-plan`, `<repo key>-tofu-apply`, `<repo key>-inventory-reader` | -   |
| Trail log bucket             | `organization-trail-<management-account-id>`             | SSE-S3                        |

Without an S3 Bucket Key every decrypt of a state object is its own KMS call, so CloudTrail
records each read with its principal.

## Administrator setup, once per organisation

The administrator does these in the console before the org root's first apply; the trail
and SCPs fail to create without them.

1. In the management account, enable IAM Identity Center in `eu-central-1` and require MFA
   at every sign-in. `aws/org-guardrails` creates `iac-read` in the instance of its
   provider's region and refuses a region without one.
2. Create the permission set `iac-admin` with `AdministratorAccess` and assign it to the
   administrator in the management and `iac` accounts. Its roles are
   `aws-reserved/sso.amazonaws.com/eu-central-1/AWSReservedSSO_iac-admin_<suffix>`; the
   default `admin_role_name_pattern` of `aws/iac-backend` matches them.
3. Create the member accounts, `iac` among them.
4. In AWS Organizations, enable trusted access for CloudTrail and enable the service control
   policy type on the root. The organisation's feature set must be `ALL`; `aws/org-guardrails`
   refuses any other.
5. Check that no organization trail exists already (an `iac-admin` session in the
   management account):

   ```sh
   aws cloudtrail describe-trails --query 'trailList[?IsOrganizationTrail].Name'
   ```

6. After the first apply, assign the `iac-read` permission set, which the module creates
   and assigns to no one, per account to whoever needs read access.

## Wiring the org root

The roles' trusts depend only on the repository inputs, and their permissions on the
backend's outputs; the key policies take the role ARNs. The graph has no cycle:

```hcl
provider "aws" {
  region  = "eu-central-1"
  profile = "<org>-iac-admin" # iac account
}

provider "aws" {
  alias   = "management"
  region  = "eu-central-1"
  profile = "<org>-management-admin"
}

module "github_oidc" {
  source = "git::https://github.com/marcortola/tofu-modules.git//modules/aws/github-oidc?ref=v1.15.0"

  infrastructure_repositories = {
    "<repo key>" = {
      project        = "<project>"
      subject_prefix = "repo:<owner>@<owner-id>/<repo>@<repo-id>"
      apply_subject  = "<read from a real token, see GitHub subjects>"
    }
  }

  projects             = module.iac_backend.projects
  inventory_bucket_arn = module.iac_backend.inventory_bucket_arn
  org_state_bucket_arn = module.iac_backend.org_state_bucket_arn

  # Roles in workload accounts, each trusting the plan or apply role ARN above.
  workload_role_arns = {
    "<repo key>" = {
      plan  = ["arn:aws:iam::<workload-account-id>:role/<read role>"]
      apply = ["arn:aws:iam::<workload-account-id>:role/<apply role>"]
    }
  }

  app_repositories = {
    "<app key>" = {
      subject_prefix       = "repo:<owner>@<owner-id>/<app repo>@<repo-id>"
      environments         = ["production"]
      inventory_object_key = "<project>/<root>.json"
    }
  }
}

module "iac_backend" {
  source = "git::https://github.com/marcortola/tofu-modules.git//modules/aws/iac-backend?ref=v1.15.0"

  projects = {
    "<project>" = {
      key_user_role_arns = [
        module.github_oidc.plan_role_arns["<repo key>"],
        module.github_oidc.apply_role_arns["<repo key>"],
      ]
    }
  }
}

module "org_guardrails" {
  source = "git::https://github.com/marcortola/tofu-modules.git//modules/aws/org-guardrails?ref=v1.15.0"

  providers = {
    aws = aws.management
  }

  iac_account_id  = "<iac-account-id>"
  iac_bucket_arns = module.iac_backend.guarded_bucket_arns
}
```

`guarded_bucket_arns` is available only once every bucket's versioning is on, so the SCP,
which denies `s3:PutBucketVersioning`, is attached after it. A new project's apply of the
org root adds its bucket ARN to the SCP.

The org root's own state lives in `org-state-<iac-account-id>` under `alias/org-state`, which
only `iac-admin` may write and use; every apply role is explicitly denied that bucket,
because that state describes every role and trust. Its first apply runs with local state,
then `tofu init -migrate-state` moves the state there.

## Backend block

Every project root uses:

```hcl
terraform {
  backend "s3" {
    bucket       = "<project>-tfstate-<iac-account-id>"
    key          = "<root>/terraform.tfstate"
    region       = "eu-central-1"
    encrypt      = true
    kms_key_id   = "arn:aws:kms:eu-central-1:<iac-account-id>:key/<key-id>"
    use_lockfile = true
  }
}
```

`kms_key_id` is the key ARN from `aws/iac-backend`'s `projects` output (`state_key_arn`).
`use_lockfile` writes `<key>.tflock` beside the state with an S3 conditional write and deletes
it on unlock, so no DynamoDB table is needed. The apply role may delete only `*.tflock`
objects, never a state object. Plans run with `-lock=false`: the plan role cannot write, so it
cannot take a lock.

## State encryption

OpenTofu also encrypts the state and plan files itself, so a plan file uploaded as an
artifact, or any copy outside S3, is ciphertext too:

```hcl
terraform {
  encryption {
    key_provider "aws_kms" "state" {
      kms_key_id = "alias/<project>-tfstate"
      region     = "eu-central-1"
      key_spec   = "AES_256"
    }

    method "aes_gcm" "state" {
      keys = key_provider.aws_kms.state
    }

    state {
      method   = method.aes_gcm.state
      enforced = true
    }

    plan {
      method   = method.aes_gcm.state
      enforced = true
    }
  }
}
```

The `aws_kms` key provider calls `kms:GenerateDataKey` on every run, plans included, so the
plan role holds it alongside `kms:Decrypt`.

### Moving a plaintext state

OpenTofu refuses to read an unencrypted state once encryption is configured, unless an
`unencrypted` method is given as a fallback. A fallback is only read: every save uses the
primary method.

1. Configure encryption with the fallback, and without `enforced`:

   ```hcl
   method "unencrypted" "migrate" {}

   state {
     method = method.aes_gcm.state
     fallback {
       method = method.unencrypted.migrate
     }
   }

   plan {
     method = method.aes_gcm.state
     fallback {
       method = method.unencrypted.migrate
     }
   }
   ```

   Then save the state once under the new method: `tofu init -migrate-state` when the state
   moves into this backend, otherwise `tofu apply` (the apply workflow runs it). An apply
   with no pending changes still writes the state, because OpenTofu saves a state it read
   through a fallback method even when nothing else changed ("Step 6: Run `tofu apply`" in
   the state encryption docs; `PersistState` in OpenTofu's `internal/states/remote/state.go`).

2. Check the stored object is ciphertext, with an `iac-admin` session. Only `true` or
   `false` is printed:

   ```sh
   aws s3 cp s3://<project>-tfstate-<iac-account-id>/<root>/terraform.tfstate - |
     jq 'has("encrypted_data") and (has("resources") | not)'
   ```

   `false` means the state was not saved under the new method: run `tofu apply` with the
   fallback still configured and check again before going on.

3. Remove the `unencrypted` method and both `fallback` blocks, and set `enforced = true` on
   `state` and `plan`.

## Moving a root to OpenTofu

From v1.15.0 every module in this repository targets OpenTofu only, and the repository is
`marcortola/tofu-modules` (formerly `marcortola/terraform-modules`; GitHub redirects the old
URL, so older tags keep resolving, as long as no repository named
`marcortola/terraform-modules` is created again). A root still on Terraform switches tool in
the pull request that pins v1.15.0 or later. Besides running `tofu` wherever it ran
`terraform` (the [workflows](#workflows) below pin OpenTofu 1.13.11), that pull request:

1. Points every module `source` at `git::https://github.com/marcortola/tofu-modules.git`,
   with a `ref` of v1.15.0 or later.

2. Locks the providers with OpenTofu for every platform CI and the team run on, and commits
   the lock file. Add one `-platform` per platform in use (`linux_amd64` covers
   GitHub-hosted Ubuntu runners; a Mac on Apple silicon needs `darwin_arm64`):

   ```sh
   rm -f .terraform.lock.hcl
   tofu init -backend=false
   tofu providers lock -platform=linux_amd64 -platform=darwin_arm64
   ```

   The lock file then records `registry.opentofu.org/...` providers only; a
   `registry.terraform.io/...` entry left in it means the old file was kept. `tofu init`
   selects the newest version each constraint allows, not the one the old file recorded:
   compare the `version` lines of both files and name every change in the pull request.

3. Moves the Dependabot entry for the root's `.tf` directories from the `terraform`
   ecosystem to `package-ecosystem: opentofu`. GitHub raises version updates for
   `opentofu`, but no security updates.

4. Leaves no old name behind: `git grep -n terraform-modules` prints nothing in the root's
   repository, docs, `CLAUDE.md`/`AGENTS.md` and workflow comments included.

## Workflows

Each infrastructure repository has a plan workflow on pull requests and pushes to `main`,
and an apply workflow, `11-tofu-apply.yml`, dispatched by hand on `main`. The role ARNs come
from repository variables (`AWS_PLAN_ROLE_ARN`, `AWS_APPLY_ROLE_ARN`), which are not
secrets. Tokens are read from SSM inside the step that uses them and masked first.

Plan:

```yaml
name: tofu-plan

on:
  pull_request:
  push:
    branches: [main]

permissions:
  contents: read
  id-token: write

jobs:
  plan:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
      - uses: opentofu/setup-opentofu@a1320f892987e89d278cc92dc5adc984fb93aca4 # v2.0.2
        with:
          tofu_version: "1.13.11"
      - uses: aws-actions/configure-aws-credentials@dc15517bef6b1d2dbba9c6871a971c61ecfbc08e # v6.3.2
        with:
          role-to-assume: ${{ vars.AWS_PLAN_ROLE_ARN }}
          aws-region: eu-central-1
      - run: tofu init -input=false
      - name: Plan
        run: |
          token=$(aws ssm get-parameter --name /iac/<project>/<provider>-read \
            --with-decryption --query Parameter.Value --output text)
          echo "::add-mask::$token"
          TF_VAR_<provider>_token=$token tofu plan -input=false -lock=false
```

Apply:

```yaml
name: tofu-apply

on:
  workflow_dispatch:

permissions:
  contents: read
  id-token: write

concurrency:
  group: tofu-apply
  cancel-in-progress: false

jobs:
  apply:
    if: github.ref == 'refs/heads/main'
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
      - uses: opentofu/setup-opentofu@a1320f892987e89d278cc92dc5adc984fb93aca4 # v2.0.2
        with:
          tofu_version: "1.13.11"
      - uses: aws-actions/configure-aws-credentials@dc15517bef6b1d2dbba9c6871a971c61ecfbc08e # v6.3.2
        with:
          role-to-assume: ${{ vars.AWS_APPLY_ROLE_ARN }}
          aws-region: eu-central-1
      - run: tofu init -input=false
      - name: Apply
        run: |
          token=$(aws ssm get-parameter --name /iac/<project>/<provider>-rw \
            --with-decryption --query Parameter.Value --output text)
          echo "::add-mask::$token"
          TF_VAR_<provider>_token=$token tofu apply -input=false -auto-approve
```

Pin each action to the commit of its latest release when the workflow is written. A deploy
job in an app repository assumes its inventory reader role the same way, from a job that
runs in one of the environments the role trusts.

## Provider tokens

Provider tokens live in SSM Parameter Store as SecureStrings encrypted with the project's
key, never in state: the modules create no parameter. Plan roles read
`/iac/<project>/*-read`, apply roles `/iac/<project>/*-rw`.

The administrator stores a token from 1Password with an `iac-admin` session for the `iac`
account:

```sh
scripts/iac-put-token <project> <provider>-rw op://<vault>/<item>/<field>
```

The script pipes `op read` into `aws ssm put-parameter --value file:///dev/stdin`, so the
value never reaches an argument, a log or the terminal, and refuses to run with `set -x` or
while the active profile has `cli_history = enabled`, since the CLI's history database
records each command's parameters, the value among them. AWS CLI 2.34 rejects a piped `--cli-input-json file:///dev/stdin` body as invalid JSON, so
the value goes through `--value` and the other fields as flags.

## GitHub subjects

Every trust is written only for immutable subjects, `repo:OWNER@OWNER-ID/REPO@REPO-ID:...`,
so a renamed or re-created repository cannot inherit it. Repositories created after
2026-07-15 use them by default; older ones opt in. Infrastructure repositories also
customise their `sub`, so the apply role can trust one workflow on one branch: customising the
claims changes the format of the whole `sub` claim. These are live steps, done per repository
before its first plan run, since a trust written for the new format rejects a token in the
old one.

1. Infrastructure repository: opt in to immutable subjects and include `repo`, `context`,
   `event_name` and `workflow_ref`:

   ```sh
   gh api --method PUT repos/<owner>/<repo>/actions/oidc/customization/sub --input - <<'EOF'
   {"use_default": false, "use_immutable_subject": true,
    "include_claim_keys": ["repo", "context", "event_name", "workflow_ref"]}
   EOF
   ```

   App repository: opt in only, keeping the default claims:

   ```sh
   gh api --method PUT repos/<owner>/<app repo>/actions/oidc/customization/sub --input - <<'EOF'
   {"use_default": true, "use_immutable_subject": true}
   EOF
   ```

2. Verify, and take `subject_prefix` from the response's `sub_claim_prefix`:

   ```sh
   gh api repos/<owner>/<repo>/actions/oidc/customization/sub
   ```

3. Read the apply subject from a real token. Add this step to `11-tofu-apply.yml` before
   `configure-aws-credentials`, dispatch it once on `main`, and remove it afterwards. The
   token is masked; only its `sub`, which is not secret, is printed:

   ```yaml
   - name: Print OIDC subject
     run: |
       token=$(curl -sS -H "Authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
         "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=sts.amazonaws.com" | jq -r .value)
       echo "::add-mask::$token"
       payload=$(printf '%s' "$token" | cut -d. -f2 | tr '_-' '/+')
       while [ $(( ${#payload} % 4 )) -ne 0 ]; do payload="$payload="; done
       printf '%s' "$payload" | base64 -d | jq -r .sub
   ```

   The expected shape is
   `<subject_prefix>:ref:refs/heads/main:event_name:workflow_dispatch:workflow_ref:<owner>/<repo>/.github/workflows/11-tofu-apply.yml@refs/heads/main`.

4. Put the printed string in the org root's `apply_subject` and re-apply the org root.

A mismatch is fixed in the trust, by correcting `apply_subject`, never by widening it to a
wildcard; the module rejects `*` and `?` there. The plan role trusts
`<subject_prefix>:pull_request:*` and `<subject_prefix>:ref:refs/heads/main:*`, where the
colon after `main` keeps a branch such as `main-x` out. A reader role trusts
`<subject_prefix>:environment:<name>` for each environment it lists, in the default form and
with a trailing `:*`, since a job that runs in an environment presents the environment
instead of its ref.

## Rotation and break-glass

- Provider tokens: create the new token, store it with `scripts/iac-put-token` (it
  overwrites the parameter), run a plan to confirm, then revoke the old token.
- KMS keys rotate their key material yearly (automatic rotation is on); nothing to do.
- OIDC roles hold no secret. A repository's roles are cut off by removing it from the org
  root's inputs and re-applying.
- Break-glass, only when CI cannot run: the administrator signs in with `aws sso login` to
  an `iac-admin` profile and runs `tofu` locally in the root with that session. The key
  policies grant `iac-admin` use of every key, and the lockfile still guards concurrent runs.
  The trail records the session like any other.
- The guardrail SCP has no exception principal. Undoing one of its denies, for example to
  delete a bucket, needs the management account to detach the SCP first; SCPs do not
  restrict the management account itself.

## Sources

Checked on 2026-12-10.

- OpenTofu S3 backend, including `use_lockfile` and `kms_key_id`:
  <https://opentofu.org/docs/language/settings/backends/s3/>
- OpenTofu state encryption, `aws_kms` key provider, `fallback` and `unencrypted`:
  <https://opentofu.org/docs/language/state/encryption/>
- OpenTofu source, a state read through a fallback is saved on the next persist:
  <https://github.com/opentofu/opentofu/blob/main/internal/states/remote/state.go>
- OpenTofu v1.10.0 release notes (native S3 locking):
  <https://github.com/opentofu/opentofu/releases/tag/v1.10.0>
- OpenTofu `tofu test` and mock providers: <https://opentofu.org/docs/cli/commands/test/>
- OpenTofu `tofu providers lock`, one `-platform` per platform:
  <https://opentofu.org/docs/cli/commands/providers/lock/>
- Dependabot supported ecosystems, `opentofu` (version updates, no security updates):
  <https://docs.github.com/en/code-security/reference/supply-chain-security/supported-ecosystems-and-repositories>
- GitHub OIDC reference, subject claims and customisation:
  <https://docs.github.com/en/actions/reference/security/oidc>
- GitHub REST API, OIDC subject customisation (`use_default`, `include_claim_keys`,
  `use_immutable_subject`): <https://docs.github.com/en/rest/actions/oidc>
- aws-actions/configure-aws-credentials v6.3.2:
  <https://github.com/aws-actions/configure-aws-credentials>
- AWS CLI `ssm put-parameter`:
  <https://docs.aws.amazon.com/cli/latest/reference/ssm/put-parameter.html>
- 1Password CLI `op read`: <https://www.1password.dev/cli/reference/commands/read>
- CloudTrail organization trails:
  <https://docs.aws.amazon.com/awscloudtrail/latest/userguide/creating-trail-organization.html>
- CloudTrail S3 bucket policy:
  <https://docs.aws.amazon.com/awscloudtrail/latest/userguide/create-s3-bucket-policy-for-cloudtrail.html>
- AWS Organizations service control policies:
  <https://docs.aws.amazon.com/organizations/latest/userguide/orgs_manage_policies_scps.html>
- AWS managed policy `ViewOnlyAccess`:
  <https://docs.aws.amazon.com/aws-managed-policy/latest/reference/ViewOnlyAccess.html>
- Terraform AWS provider 6.x resources (`aws_s3_bucket*`, `aws_kms_key`,
  `aws_iam_openid_connect_provider`, `aws_cloudtrail`, `aws_organizations_policy`,
  `aws_ssoadmin_*`): <https://registry.terraform.io/providers/hashicorp/aws/latest/docs>
