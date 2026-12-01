#!/usr/bin/env bash
# Recipe create step: clone the authenticated, stopped Multipass template for
# this workspace, sync the source commit, provision tools, start the Orca server
# and print exactly one recipe-result JSON object on stdout.
# shellcheck disable=SC2016 # Remote snippets are single-quoted so the VM expands them.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
# shellcheck source=scripts/orca-vm/multipass-lib.sh
. "$ROOT/scripts/orca-vm/multipass-lib.sh"
orca_vm_require_host
orca_vm_assert_result_schema

source_name="$(orca_vm_json_value snapshotId)"
auth_source="$(orca_vm_json_value authSourceSnapshotId)"
base_name="$(orca_vm_value ORCA_MULTIPASS_BASE_NAME baseName orca-firstmate-base)"
auth_name="$(orca_vm_value ORCA_MULTIPASS_AUTH_NAME authName "${base_name}-auth")"
push_url="$(orca_vm_value ORCA_MULTIPASS_REPO_URL repoUrl https://github.com/Lakescape/firstmate.git)"
project_root="$(orca_vm_value ORCA_MULTIPASS_PROJECT_ROOT projectRoot /home/ubuntu/firstmate)"
port="$(orca_vm_value ORCA_MULTIPASS_PORT port 7331)"
name="$(orca_vm_name "${ORCA_VM_INSTANCE_ID:-}")"

# ORCA_REPO_URL and ORCA_REPO_REF are a matched fetch pair from Orca. The pinned
# commit is authoritative when Orca supplies it; the doctor's --provision self
# test supplies no repo context, so fall back to state for that path only.
repo_url="${ORCA_REPO_URL:-}"
[ -n "$repo_url" ] || repo_url="$push_url"
repo_ref="${ORCA_REPO_REF:-}"
[ -n "$repo_ref" ] || repo_ref="$(orca_vm_value ORCA_MULTIPASS_REPO_REF repoRef)"
repo_branch="${ORCA_REPO_BRANCH:-$repo_ref}"
repo_head="${ORCA_REPO_REF_HEAD:-}"

if [ -z "$source_name" ] || [ "$source_name" != "$auth_name" ] || [ -z "$auth_source" ] || ! orca_vm_exists "$source_name"; then
  printf 'No authenticated Multipass template exists; run scripts/orca-vm/multipass-base-snapshot.sh and then multipass-base-auth.sh.\n' >&2
  exit 1
fi
if [ "$(orca_vm_state "$source_name")" != "Stopped" ]; then
  printf 'Authenticated template %s must be stopped before cloning.\n' "$source_name" >&2
  exit 1
fi
[ -n "$repo_url" ] || { printf 'No repository URL: set ORCA_MULTIPASS_REPO_URL or state repoUrl.\n' >&2; exit 1; }
[ -n "$repo_ref" ] || { printf 'No repository ref: set ORCA_MULTIPASS_REPO_REF or state repoRef.\n' >&2; exit 1; }
case "$project_root" in
  /*) ;;
  *) printf 'projectRoot must be an absolute path in the VM, got: %s\n' "$project_root" >&2; exit 1 ;;
esac

cleanup_on_error() {
  local status=$?
  trap - EXIT
  if [ "$status" -ne 0 ]; then
    printf 'create failed; removing VM %s\n' "$name" >&2
    orca_vm_delete "$name" >&2 || true
  fi
  exit "$status"
}
trap cleanup_on_error EXIT

# Idempotent per ORCA_VM_INSTANCE_ID: a retried create reuses the VM it already
# cloned instead of leaking a second one.
if ! orca_vm_exists "$name"; then
  multipass clone "$source_name" --name "$name" >&2
  multipass start "$name" >&2
else
  case "$(orca_vm_state "$name")" in
    Running) ;;
    Deleted) printf 'VM %s is deleted; Orca should allocate a new instance id.\n' "$name" >&2; exit 1 ;;
    *) multipass start "$name" >&2 ;;
  esac
fi

# One host token, used only for this create: the sync helper and the server env.
token="$(orca_vm_git_token)"

remote_sync='set -euo pipefail
cd "$project_root"
git remote set-url origin "$push_url"
if [ "$repo_url" != "$push_url" ]; then
  if git remote get-url upstream >/dev/null 2>&1; then
    git remote set-url upstream "$repo_url"
  else
    git remote add upstream "$repo_url"
  fi
fi
git fetch "$repo_url" "$repo_ref"
if [ -n "$repo_head" ]; then
  git cat-file -e "${repo_head}^{commit}" || {
    printf "Pinned source commit %s is not reachable from %s %s.\n" "$repo_head" "$repo_url" "$repo_ref" >&2
    exit 1
  }
  git checkout -B "$repo_branch" "$repo_head"
else
  printf "No pinned source commit supplied; checking out %s from %s.\n" "$repo_ref" "$repo_url" >&2
  git checkout -B "$repo_branch" FETCH_HEAD
fi
git status --short'
remote_command="$(printf 'project_root=%q push_url=%q repo_url=%q repo_ref=%q repo_branch=%q repo_head=%q bash -c %q' "$project_root" "$push_url" "$repo_url" "$repo_ref" "$repo_branch" "$repo_head" "$remote_sync")"
# The auth template has no askpass helper yet, so the private fork fetch uses the
# ephemeral /tmp helper and the same token the server environment will get.
orca_vm_with_git_askpass "$name" "$remote_command" "$token" >&2

# Run this recipe's setup script from /tmp so the workspace checkout stays
# pristine for Orca's own linked worktree.
multipass transfer "$ROOT/scripts/setup.sh" "$name:/tmp/orca-setup.sh" >&2
remote_setup="$(printf 'project_root=%q bash -c %q' "$project_root" 'chmod 755 /tmp/orca-setup.sh && exec bash /tmp/orca-setup.sh "$project_root"')"
multipass exec "$name" -- bash -lc "$remote_setup" >&2

if ! multipass exec "$name" -- bash -lc 'export PATH="/usr/local/bin:$HOME/.local/bin:$PATH"; claude auth status >/dev/null 2>&1'; then
  printf 'Claude is not authenticated in %s; re-run scripts/orca-vm/multipass-base-auth.sh.\n' "$name" >&2
  exit 1
fi

orca_vm_start_server "$name" "$project_root" "$port" "$token"
trap - EXIT
