#!/usr/bin/env bash
# Tests for scripts/tofu-local with op, tofu and curl stubbed on PATH (stubs/) and git
# logged, running against local repositories: no 1Password, cloud or network access.
#
#   bash scripts/tests/tofu-local.sh
#
# Needs bash, git, jq and util-linux's script, which gives tofu-local the terminal its
# confirmations require. Exits non-zero when any case fails.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
script=$here/../tofu-local
stubs=$here/stubs
bash=$(command -v bash)

STUB_REAL_GIT=$(command -v git)
STUB_SECRET=stub-secret-7f3a9c
export STUB_REAL_GIT STUB_SECRET
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

failures=0
current=

fail() {
  echo "  FAIL [$current] $*" >&2
  failures=$((failures + 1))
}

assert_rc() {
  [[ $rc -eq $1 ]] || fail "exit status $rc, expected $1"
}

# assert_has <file> <fixed string>: some line of the file contains the string.
assert_has() {
  grep -qF -- "$2" "$1" 2>/dev/null || fail "$(basename "$1") lacks: $2"
}

assert_lacks() {
  ! grep -qF -- "$2" "$1" 2>/dev/null || fail "$(basename "$1") holds: $2"
}

assert_absent() {
  [[ ! -e $1 ]] || fail "$(basename "$1") exists"
}

# Every case: no stubbed value reaches the script's output or any command's arguments.
assert_no_secret() {
  local file
  for file in "$case_dir/out" "$STUB_LOG"/*.argv; do
    [[ -e $file ]] || continue
    assert_lacks "$file" "$STUB_SECRET"
  done
}

# new_case <name> [github]: a bare origin with a main branch and a clone holding the root
# infra/ and .tofu-local.env; "github" adds the integrations/github provider to the lock file
# and GITHUB_TOKEN to both blocks.
new_case() {
  current=$1
  case_dir=$(mktemp -d "$tmp/case.XXXXXX")
  STUB_LOG=$case_dir/log
  export STUB_LOG
  mkdir "$STUB_LOG"
  origin=$case_dir/origin.git
  repo=$case_dir/repo
  git init --quiet --bare --initial-branch=main "$origin"
  git init --quiet --initial-branch=main "$repo"
  git -C "$repo" remote add origin "$origin"
  mkdir "$repo/infra"
  printf '.terraform/\n*.tfstate\n' >"$repo/.gitignore"
  printf 'resource "terraform_data" "x" {}\n' >"$repo/infra/main.tf"
  printf '# lock file\n' >"$repo/infra/.terraform.lock.hcl"
  local token=
  if [[ ${2:-} == github ]]; then
    printf 'provider "registry.opentofu.org/integrations/github" {\n}\n' \
      >>"$repo/infra/.terraform.lock.hcl"
    token=yes
  fi
  write_env "$token"
  commit "initial"
  git -C "$repo" push --quiet -u origin main
}

# write_env [yes]: GITHUB_TOKEN in both blocks when the argument is "yes".
write_env() {
  {
    echo "# 1Password account"
    echo "account=my.1password.eu"
    echo
    echo "[plan]"
    echo "AWS_ACCESS_KEY_ID=op://Infra/r2-read/access-key-id"
    echo "AWS_SECRET_ACCESS_KEY=op://Infra/r2-read/secret-access-key"
    echo 'TF_VAR_state_passphrase="op://Infra/state passphrase/password"'
    echo "PLAN_ONLY=op://Infra/plan/only"
    [[ ${1:-} == yes ]] && echo "GITHUB_TOKEN=op://Infra/github-read/token"
    echo
    echo "[apply]"
    echo "AWS_ACCESS_KEY_ID=op://Infra/r2-rw/access-key-id"
    echo "AWS_SECRET_ACCESS_KEY=op://Infra/r2-rw/secret-access-key"
    echo 'TF_VAR_state_passphrase="op://Infra/state passphrase/password"'
    echo "APPLY_ONLY=op://Infra/apply/only"
    [[ ${1:-} == yes ]] && echo "GITHUB_TOKEN=op://Infra/github-write/token"
    true
  } >"$repo/.tofu-local.env"
}

commit() {
  git -C "$repo" add -A
  git -C "$repo" commit --quiet -m "$1"
}

# run_tl <input> <args>...: runs tofu-local from the clone with the stubs first on PATH, on a
# terminal (script) that receives <input> as typed lines.
run_tl() {
  local input=$1 command
  shift
  command=$(printf '%q ' "$script" "$@")
  rc=0
  (cd "$repo" && PATH="$stubs:$PATH" SHELL=$bash script -qec "$command" /dev/null) \
    <<<"$input" >"$case_dir/out" 2>&1 || rc=$?
}

# run_piped <input> <args>...: the same with <input> on a pipe instead of a terminal.
run_piped() {
  local input=$1
  shift
  rc=0
  (cd "$repo" && PATH="$stubs:$PATH" "$script" "$@") <<<"$input" >"$case_dir/out" 2>&1 || rc=$?
}

# --- plan ---

new_case plan_reads_without_lock github
# Inherited credentials and settings never reach tofu: only the env file supplies them.
# Plan runs without a terminal, as the agent and the drift check run it.
GITHUB_TOKEN=inherited-token TF_WORKSPACE=staging HCLOUD_TOKEN=inherited-token TF_VAR_x=inherited \
  TF_ENCRYPTION=inherited GITHUB_BASE_URL=inherited run_piped "" plan infra
assert_rc 0
assert_has "$STUB_LOG/tofu.argv" "init -input=false"
assert_lacks "$STUB_LOG/tofu.argv" "-lockfile=readonly"
assert_has "$STUB_LOG/tofu.argv" "plan -input=false -lock=false"
assert_has "$STUB_LOG/tofu.env" "gh_path=missing tf_workspace= hcloud_token="
assert_lacks "$STUB_LOG/tofu.env" "=set"
assert_has "$STUB_LOG/op.argv" "--account my.1password.eu run --env-file"
assert_has "$STUB_LOG/op.env" "PLAN_ONLY=op://Infra/plan/only"
assert_has "$STUB_LOG/op.env" "GITHUB_TOKEN=op://Infra/github-read/token"
assert_lacks "$STUB_LOG/op.env" "APPLY_ONLY"
assert_lacks "$STUB_LOG/tofu.env" "entries=1"
assert_lacks "$STUB_LOG/tofu.env" "gh_config_dir=unset"
assert_has "$STUB_LOG/tofu.env" "entries=0"
assert_has "$STUB_LOG/curl.argv" \
  "--config - --aws-sigv4 aws:amz:auto:s3 --silent --head --max-time 30 --output /dev/null --write-out %{http_code} https://0123.eu.r2.cloudflarestorage.com/demo-tfstate/server/terraform.tfstate.tflock"
assert_has "$STUB_LOG/curl.stdin" "$STUB_SECRET-AWS_SECRET_ACCESS_KEY"
assert_lacks "$case_dir/out" "inherited-token"
assert_no_secret

new_case plan_stops_when_apply_in_progress
STUB_LOCK_STATUS=200 run_tl "" plan infra
assert_rc 3
assert_has "$case_dir/out" "apply in progress"
assert_lacks "$STUB_LOG/tofu.argv" "plan "
assert_no_secret

# A lock file written by OpenTofu or by Terraform.
for registry in registry.opentofu.org registry.terraform.io; do
  new_case "plan_refuses_github_root_without_token ($registry)"
  printf 'provider "%s/integrations/github" {\n}\n' "$registry" \
    >>"$repo/infra/.terraform.lock.hcl"
  commit "github provider"
  # The caller's own token must not count: tofu-local unsets it before op run.
  GITHUB_TOKEN=inherited-token GH_TOKEN=inherited-token run_tl "" plan infra
  assert_rc 1
  assert_has "$case_dir/out" "GITHUB_TOKEN"
  assert_lacks "$STUB_LOG/tofu.argv" "plan "
  assert_no_secret
done

new_case plan_refuses_xtrace
rc=0
(cd "$repo" && PATH="$stubs:$PATH" bash -x "$script" plan infra) >"$case_dir/out" 2>&1 || rc=$?
assert_rc 1
assert_has "$case_dir/out" "xtrace"
assert_absent "$STUB_LOG/op.argv"

new_case env_file_refuses_a_plain_value
sed -i 's|^PLAN_ONLY=.*|PLAN_ONLY=plain-value-not-a-reference|' "$repo/.tofu-local.env"
commit "plain value"
run_tl "" plan infra
assert_rc 1
assert_has "$case_dir/out" "line 8"
assert_lacks "$case_dir/out" "plain-value-not-a-reference"
assert_absent "$STUB_LOG/op.argv"

# --- apply ---

new_case apply_refuses_dirty_tree
echo "# edit" >>"$repo/infra/main.tf"
run_tl "yes" apply infra
assert_rc 1
assert_has "$case_dir/out" "uncommitted changes"
assert_absent "$STUB_LOG/op.argv"

new_case apply_refuses_untracked_file_hidden_by_config
git -C "$repo" config status.showUntrackedFiles no
echo "notes" >"$repo/infra/notes.txt"
run_tl "yes" apply infra
assert_rc 1
assert_has "$case_dir/out" "uncommitted changes"
assert_absent "$STUB_LOG/op.argv"

# tofu loads *.auto.tfvars from the root, ignored or not.
new_case apply_refuses_ignored_variable_file
echo '*.tfvars' >>"$repo/.gitignore"
commit "ignore tfvars"
git -C "$repo" push --quiet origin main
echo 'web_count = 9' >"$repo/infra/debug.auto.tfvars"
run_tl "yes" apply infra
assert_rc 1
assert_has "$case_dir/out" "ignored configuration or variable files"
assert_absent "$STUB_LOG/op.argv"

new_case apply_refuses_piped_yes
STUB_PLAN_RC=2 run_piped "yes" apply infra
assert_rc 1
assert_has "$case_dir/out" "needs a terminal"
assert_absent "$STUB_LOG/op.argv"

new_case apply_refuses_head_behind
other=$case_dir/other
git clone --quiet "$origin" "$other"
echo "# upstream" >>"$other/infra/main.tf"
git -C "$other" commit --quiet -am "upstream change"
git -C "$other" push --quiet origin main
run_tl "yes" apply infra
assert_rc 1
assert_has "$case_dir/out" "HEAD is behind origin/main"
assert_absent "$STUB_LOG/op.argv"

new_case apply_refuses_head_ahead
echo "# local" >>"$repo/infra/main.tf"
commit "local change"
run_tl "yes" apply infra
assert_rc 1
assert_has "$case_dir/out" "HEAD is ahead of origin/main"
assert_absent "$STUB_LOG/op.argv"

new_case apply_applies_the_saved_plan_after_yes github
# Modules tofu init downloaded are ignored configuration that does not count.
mkdir -p "$repo/infra/.terraform/modules/web"
printf 'resource "terraform_data" "y" {}\n' >"$repo/infra/.terraform/modules/web/main.tf"
STUB_PLAN_RC=2 run_tl "yes" apply infra
assert_rc 0
assert_has "$STUB_LOG/tofu.argv" "init -input=false -lockfile=readonly"
assert_has "$STUB_LOG/tofu.env" "gh_path=missing"
assert_has "$STUB_LOG/tofu.argv" "plan -input=false -detailed-exitcode -out="
assert_lacks "$STUB_LOG/tofu.argv" "-lock=false"
planfile=$(sed -n "s/^plan .*-out=//p" "$STUB_LOG/tofu.argv" 2>/dev/null || true)
assert_has "$STUB_LOG/tofu.argv" "apply -input=false $planfile"
assert_has "$STUB_LOG/op.env" "APPLY_ONLY=op://Infra/apply/only"
assert_has "$STUB_LOG/op.env" "GITHUB_TOKEN=op://Infra/github-write/token"
assert_lacks "$STUB_LOG/op.env" "PLAN_ONLY"
assert_has "$STUB_LOG/git.argv" "fetch --quiet origin +refs/heads/main:refs/remotes/origin/main"
assert_no_secret

new_case apply_stops_without_yes
STUB_PLAN_RC=2 run_tl "no" apply infra
assert_rc 1
assert_has "$STUB_LOG/tofu.argv" "plan -input=false -detailed-exitcode"
assert_lacks "$STUB_LOG/tofu.argv" "apply "
assert_no_secret

new_case apply_without_changes_applies_nothing_without_yes
STUB_PLAN_RC=0 run_tl "" apply infra
assert_rc 0
assert_has "$case_dir/out" "No changes"
assert_lacks "$STUB_LOG/tofu.argv" "apply "

# The step that encrypts a plaintext state applies a plan without changes.
new_case apply_without_changes_rewrites_the_state_after_yes
STUB_PLAN_RC=0 run_tl "yes" apply infra
assert_rc 0
assert_has "$STUB_LOG/tofu.argv" "apply -input=false "
assert_no_secret

# --- recovery ---

new_case push_errored_pushes_the_decrypted_state_and_deletes_it
printf '%s\n' '{"version":4,"serial":8,"lineage":"errored-lineage"}' >"$repo/infra/errored.tfstate"
run_tl "yes" push-errored infra
assert_rc 0
assert_has "$STUB_LOG/tofu.argv" "init -input=false -lockfile=readonly"
assert_has "$STUB_LOG/tofu.argv" "state pull"
grep -qx 'state push -' "$STUB_LOG/tofu.argv" || fail "state push - not run against the root"
assert_has "$STUB_LOG/pushed" '"lineage":"errored-lineage"'
assert_absent "$repo/infra/errored.tfstate"
assert_has "$STUB_LOG/op.env" "APPLY_ONLY"
assert_no_secret

new_case push_errored_pushes_nothing_when_the_pull_fails
printf '%s\n' '{"version":4,"serial":8,"lineage":"errored-lineage"}' >"$repo/infra/errored.tfstate"
STUB_PULL_RC=1 run_tl "yes" push-errored infra
assert_rc 1
assert_lacks "$STUB_LOG/tofu.argv" "state push"
assert_has "$repo/infra/errored.tfstate" "errored-lineage"
assert_no_secret

new_case apply_refuses_while_errored_state_exists
echo '{}' >"$repo/infra/errored.tfstate"
run_tl "yes" apply infra
assert_rc 1
assert_has "$case_dir/out" "push-errored"
assert_absent "$STUB_LOG/op.argv"

new_case unlock_after_yes
run_tl "yes" unlock infra 0b7e8f9a-1c2d-4e5f-8a9b-0c1d2e3f4a5b
assert_rc 0
assert_has "$STUB_LOG/tofu.argv" "force-unlock -force 0b7e8f9a-1c2d-4e5f-8a9b-0c1d2e3f4a5b"
assert_no_secret

if [[ $failures -gt 0 ]]; then
  echo "tofu-local tests: $failures failed" >&2
  exit 1
fi
echo "tofu-local tests: all passed"
