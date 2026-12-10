# R2 state backend

Every root keeps its OpenTofu state in Cloudflare R2: one bucket per project, `<project>-tfstate`,
in the EU jurisdiction of the Cloudflare account that already serves the project. OpenTofu reaches
it through the `s3` backend, locks it with a lock object next to the state (`use_lockfile`) and
encrypts state and plan files with a passphrase. Plans and applies run on a workstation through
[`tofu-local`](#tofu-local), which takes every credential from 1Password; CI only formats,
validates and tests, with no credential. A root writes the values a deploy reads as GitHub
Actions variables ([Deploy variables](#deploy-variables)).

[`examples/r2-root`](../examples/r2-root) holds the blocks below and is checked by CI the way an
infrastructure repository's CI checks its roots (`tofu fmt -check -recursive`, then
`tofu init -backend=false`, `tofu validate` and `tofu test`). Names use placeholders:
`<project>`, `<root>`, `<account id>` (the Cloudflare account ID), `<owner>/<repo>`.

Docs checked on 2026-12-10 are listed under [Sources](#sources).

## Credentials

| Credential                                  | Scope                                                       | Used by                        |
|---------------------------------------------|-------------------------------------------------------------|--------------------------------|
| R2 "Object Read & Write" token              | the project's state bucket                                  | `tofu-local apply` (Marc)      |
| R2 "Object Read only" token                 | the project's state bucket                                  | `tofu-local plan`, drift check |
| State passphrase                            | the project's roots                                         | both                           |
| Provider write tokens (Hetzner, Cloudflare) | the project                                                 | `tofu-local apply`             |
| Provider read tokens (Hetzner, Cloudflare)  | the project                                                 | `tofu-local plan`, drift check |
| GitHub fine-grained write token             | per owner: Environments and Variables write                 | `tofu-local apply`             |
| GitHub fine-grained read token              | per owner: Metadata, Contents, Environments, Variables read | `tofu-local plan`, drift check |

Marc creates every value straight into 1Password; the agent receives only `op://` references,
through the repository's [`.tofu-local.env`](#tofu-localenv), and never reads a value.

**One read token per project, not per account.** R2 lets an "Object Read only" or "Object Read &
Write" token be scoped to a set of buckets when it is created. Cloudflare documents no way to
change that set on an existing token, and the Secret Access Key is shown once, at creation. A
token per Cloudflare account covering every state bucket would therefore need replacing, with its
1Password item and every copy of it, each time a project is added. Each project gets its own read
token and passphrase instead. If the dashboard turns out to edit an existing token's buckets while
its Access Key ID and secret stay valid (confirmed by a `tofu-local plan` on a root in every
bucket it covers), the read tokens can be folded into one per account.

**GitHub tokens.** A fine-grained personal access token has one resource owner, so each owner
(user or organisation) whose repositories receive deploy variables gets its own read and write
token, limited to the repositories involved. Environment variables fall under the "Environments"
repository permission and repository variables under "Variables"; "Metadata" read is always
granted.

## New project (Marc, in the dashboards)

1. **Bucket.** Cloudflare dashboard of the project's account > R2 object storage > Create
   bucket: name `<project>-tfstate`, Location > Specify jurisdiction > European Union. The
   jurisdiction cannot be changed after creation.
2. **Read & write token.** R2 object storage > Account Details > API Tokens > Manage > Create
   Account API token: permission "Object Read & Write", applied to the `<project>-tfstate`
   bucket only. Save the Access Key ID and Secret Access Key to a new 1Password item at once;
   the secret is not shown again.
3. **Read-only token.** The same, with permission "Object Read only", in its own item.
4. **Passphrase.** A generated 1Password password of 32 characters or more (pbkdf2 requires at
   least 16), in its own item. Losing it loses the state: there is no other copy of the key.
5. **Provider tokens.** Hetzner and Cloudflare read and write tokens for the project, and the
   owner's GitHub read and write tokens if they do not exist yet, each in its own item.
6. Give the agent the `op://` references (vault, item, field), never the values. The agent
   writes them into the repository's `.tofu-local.env`.

## Backend block

```hcl
terraform {
  backend "s3" {
    bucket = "<project>-tfstate"
    key    = "<root>/terraform.tfstate"
    region = "auto"
    endpoints = {
      s3 = "https://<account id>.eu.r2.cloudflarestorage.com"
    }
    use_lockfile                = true
    use_path_style              = true
    skip_credentials_validation = true
    skip_region_validation      = true
    skip_requesting_account_id  = true
    skip_metadata_api_check     = true
    skip_s3_checksum            = true
  }
}
```

- `endpoints.s3`: a bucket created in a jurisdiction is reachable only through that
  jurisdiction's endpoint; for the EU it is `https://<account id>.eu.r2.cloudflarestorage.com`.
- `region = "auto"`: R2's region for the S3 API (`us-east-1` and an empty value alias to it).
- `use_lockfile`: OpenTofu writes `<key>.tflock` next to the state with a conditional
  `PutObject` (`If-None-Match: *`), which R2 evaluates atomically, so two applies cannot hold the
  lock at once. It is also the object `tofu-local plan` looks for to report an apply in progress.
- `use_path_style`: keeps the bucket in the URL path, the form `tofu-local` uses for its lock
  check.
- `skip_credentials_validation`, `skip_region_validation`, `skip_requesting_account_id`: skip
  the AWS STS and region checks R2 does not answer; Cloudflare's own example sets the three.
- `skip_metadata_api_check`: credentials come from the environment only, never from an EC2
  metadata endpoint.
- `skip_s3_checksum`: OpenTofu's docs give it for S3 APIs that do not validate AWS checksums.

The backend reads `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` from the environment, which
`tofu-local` fills from the block it runs with. R2 has no object versioning
(`PutBucketVersioning` is not implemented), so the bucket keeps no state history: a state lost
to a bad apply is rebuilt with `import` blocks.

## State encryption

```hcl
terraform {
  encryption {
    key_provider "pbkdf2" "state" {
      passphrase = var.state_passphrase
    }

    method "aes_gcm" "state" {
      keys = key_provider.pbkdf2.state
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

variable "state_passphrase" {
  description = "State and plan encryption passphrase, from TF_VAR_state_passphrase (16 characters or more)"
  type        = string
  sensitive   = true
}
```

`TF_VAR_state_passphrase` feeds the passphrase. OpenTofu allows variables in the encryption block
when their value is known at `tofu init`; `tofu init` with the backend fails without it ("Unable
to compute static value"), while `tofu init -backend=false` and `tofu validate` need no value, so
CI runs without one. Checked with OpenTofu 1.11.8 against a local S3 server: the state it wrote
held only `encrypted_data`. No `TF_ENCRYPTION` override is needed.

`enforced = true` refuses to write an unencrypted state or plan, so a missing or removed method
fails loudly instead of leaking.

### Tests

`tofu test` keeps state in memory and ignores the backend, but evaluates the encryption block, so
it needs the variable; without it every run fails. Each test file sets a dummy of 16 characters
or more:

```hcl
variables {
  state_passphrase = "dummy-passphrase-for-tofu-test"
}
```

A test that mocks a provider cannot plan `import` blocks against it: OpenTofu 1.13.11 crashes
with "Importing is not supported in testing context", so the import list is a variable the tests
set to `[]` ([Deploy variables](#deploy-variables)).

### Encrypting a plaintext state

A state that already exists unencrypted (pushed by hand, or moved from another backend) is
encrypted in two pull requests, each applied before the next:

1. Add the encryption block with an `unencrypted` fallback and **without** `enforced` (OpenTofu
   refuses "to use unencrypted method since the enforced flag is set"):

   ```hcl
   method "unencrypted" "migrate" {}

   state {
     method = method.aes_gcm.state
     fallback {
       method = method.unencrypted.migrate
     }
   }
   ```

   with the same for `plan`. Run `tofu-local apply`: OpenTofu reads the plaintext state through
   the fallback and writes it back encrypted. With nothing to change, answer "yes" to "Rewrite
   the state?": applying a plan without changes still writes the state.
2. Remove the `unencrypted` method and both `fallback` blocks, set `enforced = true`, and confirm
   with `tofu-local plan` that the root reads its state.

## tofu-local

```sh
nix run github:marcortola/tofu-modules/<tag>#tofu-local -- plan <root dir>
nix run github:marcortola/tofu-modules/<tag>#tofu-local -- apply <root dir>
nix run github:marcortola/tofu-modules/<tag>#tofu-local -- push-errored <root dir>
nix run github:marcortola/tofu-modules/<tag>#tofu-local -- unlock <root dir> <lock id>
```

`tofu` and `op` come from the caller's `PATH` (the infrastructure repository's devShell pins
`tofu`); the flake app brings `git`, `jq` and `curl`. Each run reads the repository's
`.tofu-local.env`, resolves one block through `op run --env-file`, runs `tofu init` in the root
and then:

| Mode           | Block     | Does                                                                                                                       |
|----------------|-----------|----------------------------------------------------------------------------------------------------------------------------|
| `plan`         | `[plan]`  | `tofu plan -lock=false`; prints `apply in progress` and exits 3 instead when the root's `.tflock` exists                   |
| `apply`        | `[apply]` | on a clean checkout whose `HEAD` is the fetched default branch: saves a plan, shows it, applies that plan file after "yes" |
| `push-errored` | `[apply]` | `tofu state push errored.tfstate` after "yes", then deletes the file                                                       |
| `unlock`       | `[apply]` | `tofu force-unlock` of the given lock ID after "yes"                                                                       |

Exit status: 0 done, 1 refused or failed, 2 usage, 3 apply in progress. An `apply` whose plan has
no changes asks "Rewrite the state?" instead; anything but "yes" exits 0 with nothing applied.

`apply` refuses uncommitted changes, a `HEAD` behind, ahead of or diverged from `origin`'s
default branch (fetched first), and a root holding `errored.tfstate`. A root whose lock file names
the `integrations/github` provider is refused when its block maps no `GITHUB_TOKEN`;
`GH_CONFIG_DIR` points at an empty temporary directory and any inherited `GITHUB_TOKEN` or
`GH_TOKEN` is cleared, so the provider never falls back to the `gh` login. Only the default
workspace is supported. `tofu-local` refuses to run under `set -x`; no value reaches an argument,
a file or its own output, and `op` masks any value a child prints.

`plan` checks the lock with a signed `HEAD` request on `<key>.tflock`, the credentials passed to
`curl` on standard input. If the check cannot tell (no lock settings in the backend, a network
error), it warns and plans anyway: with `-lock=false` a plan never waits on, or blocks, an apply.

### .tofu-local.env

Committed at the top of the infrastructure repository. It holds references, never values:

```ini
# 1Password account (sign-in address or account ID) holding every reference below.
account=my.1password.eu

[plan]
AWS_ACCESS_KEY_ID="op://Infrastructure/<project> R2 read/access key id"
AWS_SECRET_ACCESS_KEY="op://Infrastructure/<project> R2 read/secret access key"
TF_VAR_state_passphrase="op://Infrastructure/<project> state passphrase/password"
HCLOUD_TOKEN="op://Infrastructure/<project> Hetzner read/credential"
CLOUDFLARE_API_TOKEN="op://Infrastructure/<project> Cloudflare read/credential"
GITHUB_TOKEN="op://Infrastructure/<owner> GitHub read/token"

[apply]
AWS_ACCESS_KEY_ID="op://Infrastructure/<project> R2 read-write/access key id"
AWS_SECRET_ACCESS_KEY="op://Infrastructure/<project> R2 read-write/secret access key"
TF_VAR_state_passphrase="op://Infrastructure/<project> state passphrase/password"
HCLOUD_TOKEN="op://Infrastructure/<project> Hetzner write/credential"
CLOUDFLARE_API_TOKEN="op://Infrastructure/<project> Cloudflare write/credential"
GITHUB_TOKEN="op://Infrastructure/<owner> GitHub write/token"
```

Blank lines and `#` comments are ignored. `account=` comes first; every other line is
`NAME=op://...`, quoted when the reference holds spaces, and may not contain `$`, a backslash or a
backtick, so `op` never interpolates. Anything else is refused with its line number, never its
content. One file serves every root of the repository; a root that needs other credentials lives
in another repository.

## Deploy variables

A root writes each value a deploy reads (addresses, zone IDs, `KNOWN_HOSTS`) as a GitHub Actions
variable of the deploying repository, which ci-deploy exports with `vars: ${{ toJSON(vars) }}`.
Each repository, environment and name belongs to exactly one root; two roots writing the same
variable undo each other's applies.

```hcl
terraform {
  required_providers {
    github = {
      source  = "integrations/github"
      version = "~> 6.13"
    }
  }
}

provider "github" {
  owner = "<owner>"
}

locals {
  # `ssh-keyscan -p 937 -t ed25519 <address>` from a trusted network after first boot,
  # checked against the server's console.
  host_public_keys = {
    "192.0.2.10" = "ssh-ed25519 AAAA..."
  }

  deploy_variables = {
    WEB_SERVER_IPS = join(",", module.web.server_ips)
    KNOWN_HOSTS = join("\n", [
      for ip in module.web.server_ips : "[${ip}]:937 ${lookup(local.host_public_keys, ip, "")}"
    ])
  }
}

resource "github_actions_environment_variable" "deploy" {
  for_each = local.deploy_variables

  repository    = "<repo>"
  environment   = "<environment>"
  variable_name = each.key
  value         = each.value

  lifecycle {
    precondition {
      condition     = alltrue([for ip in module.web.server_ips : contains(keys(local.host_public_keys), ip)])
      error_message = "Every address needs its host public key in local.host_public_keys."
    }
  }
}
```

- **Lists** are joined with `,`, as ci-deploy wrote them before; ci-deploy's host reader accepts
  commas and whitespace.
- **`KNOWN_HOSTS`** is built from a committed map of host public keys, one `[address]:port key`
  line per host, never from a scan at plan time. The `precondition` fails the plan when a server
  has no key in the map, so a new server cannot ship a `KNOWN_HOSTS` that refuses it.
- **No environment.** A repository without environments (a private repository on GitHub Free)
  uses `github_actions_variable` with `repository`, `variable_name` and `value`.
- **Variables set before the root owned them** are imported, not recreated:

  ```hcl
  variable "imported_variables" {
    type    = set(string)
    default = ["WEB_SERVER_IPS"]
  }

  import {
    for_each = var.imported_variables
    to       = github_actions_environment_variable.deploy[each.key]
    id       = "<repo>:<environment>:${each.key}"
  }
  ```

  The import ID is `<repository>:<environment>:<variable>` for an environment variable (a `:` in
  the environment name is written `??`) and `<repository>:<variable>` for a
  `github_actions_variable`. Tests set `imported_variables = []` ([Tests](#tests)); empty the
  default once the import has been applied.

## When something goes wrong

**An apply could not save its state.** OpenTofu writes what it could not upload to
`errored.tfstate` in the root, encrypted like the state, and `tofu-local apply` refuses to run
while that file exists. Push it with `tofu-local push-errored <root>`, which runs
`tofu state push errored.tfstate` and deletes the file once the push succeeds. `state push`
refuses a state with another lineage or an older serial; if it does, stop and work out which
state is right before anything else runs against the root.

**A stale lock.** An apply killed mid-run leaves `<key>.tflock`: `tofu-local plan` keeps printing
`apply in progress`, and an apply fails to take the lock, printing its ID. Only Marc removes it,
and only after confirming no apply runs anywhere: `tofu-local unlock <root> <lock id>`. The agent
never unlocks.

## Weekly drift check

The workstation's weekly infrastructure audit plans listed roots with `-lock=false` and the
read-only credentials and reports drift. To add a root, see the workstation's infra-audit docs.

## Moving a root to OpenTofu

From v1.15.0 every module in this repository targets OpenTofu only, and the repository is
`marcortola/tofu-modules` (formerly `marcortola/terraform-modules`; GitHub redirects the old
URL, so older tags keep resolving, as long as no repository named
`marcortola/terraform-modules` is created again). A root still on Terraform switches tool in
the pull request that pins v1.15.0 or later. Besides running `tofu` wherever it ran
`terraform` (ci-deploy's `tofu-check` defaults to OpenTofu 1.13.11), that pull request:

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


## Sources

Checked on 2026-12-10.

- OpenTofu S3 backend (`endpoints`, `use_path_style`, `use_lockfile`, the `skip_*` arguments):
  <https://opentofu.org/docs/language/settings/backends/s3/>
- OpenTofu source, lock object `<key>.tflock` written with `If-None-Match`:
  <https://github.com/opentofu/opentofu/blob/main/internal/backend/remote-state/s3/client.go>
- OpenTofu state encryption (variables in the block, the pbkdf2 16-character minimum, `enforced`,
  `fallback`, the `unencrypted` migration): <https://opentofu.org/docs/language/state/encryption/>
- OpenTofu environment variables (`TF_VAR_name`, `TF_ENCRYPTION`):
  <https://opentofu.org/docs/cli/config/environment-variables/>
- OpenTofu `tofu test` (test file `variables`, mock providers):
  <https://opentofu.org/docs/cli/commands/test/>
- OpenTofu source, `errored.tfstate` written through the root's encryption:
  <https://github.com/opentofu/opentofu/blob/main/internal/backend/local/backend_apply.go>
- OpenTofu state locking and `force-unlock`: <https://opentofu.org/docs/language/state/locking/>,
  <https://opentofu.org/docs/cli/commands/force-unlock/>
- OpenTofu `tofu providers lock`, one `-platform` per platform:
  <https://opentofu.org/docs/cli/commands/providers/lock/>
- Cloudflare R2 API tokens (permissions, bucket scope at creation, secret shown once,
  jurisdiction endpoints): <https://developers.cloudflare.com/r2/api/tokens/>
- Cloudflare R2 data location (jurisdictions, fixed after creation):
  <https://developers.cloudflare.com/r2/reference/data-location/>
- Cloudflare R2 S3 API compatibility (region `auto`, conditional `PutObject`, no
  `PutBucketVersioning`): <https://developers.cloudflare.com/r2/api/s3/api/>
- Cloudflare R2 with the Terraform AWS provider (the three `skip_*` settings):
  <https://developers.cloudflare.com/r2/examples/terraform-aws/>
- integrations/github provider: authentication order (app, `token` or `GITHUB_TOKEN`,
  `gh auth token`, anonymous), `github_actions_environment_variable` and `github_actions_variable`
  import IDs: <https://github.com/integrations/terraform-provider-github/tree/main/docs>
- GitHub fine-grained token permissions (environment variables under "Environments",
  repository variables under "Variables"):
  <https://docs.github.com/en/rest/authentication/permissions-required-for-fine-grained-personal-access-tokens>
- 1Password CLI `op run` (`--env-file`, masking, global `--account`):
  <https://www.1password.dev/cli/reference/commands/run>
- Dependabot supported ecosystems, `opentofu` (version updates, no security updates):
  <https://docs.github.com/en/code-security/reference/supply-chain-security/supported-ecosystems-and-repositories>
