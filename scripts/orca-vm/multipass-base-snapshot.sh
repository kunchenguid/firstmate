#!/usr/bin/env bash
# Hand-run once: build the base Ubuntu LTS template that per-workspace VMs clone.
# Multipass has no separate image snapshot verb, so the stopped base VM itself is
# the template. Never run `orca serve` on this VM: the runtime's user-data would be
# cloned into every workspace and share one pairing identity.
#
# The recipe gives opt-in, per-workspace Orca isolation only: each workspace VM
# is disposable and separate from other workspace VMs, but nothing here isolates
# the host or workspaces that do not use the recipe. This base holds no Claude
# login; multipass-base-auth.sh adds one to a clone of it, and every workspace VM
# cloned from that authenticated template intentionally inherits the credential.
# shellcheck disable=SC2016 # Remote snippets are single-quoted so the VM expands them.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
# shellcheck source=scripts/orca-vm/multipass-lib.sh
. "$ROOT/scripts/orca-vm/multipass-lib.sh"
orca_vm_require_host

base_name="$(orca_vm_value ORCA_MULTIPASS_BASE_NAME baseName orca-firstmate-base)"
auth_name="$(orca_vm_value ORCA_MULTIPASS_AUTH_NAME authName "${base_name}-auth")"
repo_url="$(orca_vm_value ORCA_MULTIPASS_REPO_URL repoUrl "${ORCA_REPO_URL:-}")"
repo_ref="$(orca_vm_value ORCA_MULTIPASS_REPO_REF repoRef main)"
project_root="$(orca_vm_value ORCA_MULTIPASS_PROJECT_ROOT projectRoot /home/ubuntu/firstmate)"
cpus="$(orca_vm_value ORCA_MULTIPASS_CPUS cpus 2)"
memory="$(orca_vm_value ORCA_MULTIPASS_MEMORY memory 4G)"
disk="$(orca_vm_value ORCA_MULTIPASS_DISK disk 30G)"
port="$(orca_vm_value ORCA_MULTIPASS_PORT port 7331)"

orca_vm_require_github_url "$repo_url"

if orca_vm_exists "$base_name"; then
  printf 'Base VM %s already exists; choose another ORCA_MULTIPASS_BASE_NAME or remove it explicitly.\n' "$base_name" >&2
  exit 1
fi

cleanup_on_error() {
  local status=$?
  trap - EXIT
  if [ "$status" -ne 0 ]; then
    printf 'Base snapshot failed; removing VM %s\n' "$base_name" >&2
    orca_vm_delete "$base_name" >&2 || true
  fi
  exit "$status"
}
trap cleanup_on_error EXIT

multipass launch --name "$base_name" --cpus "$cpus" --memory "$memory" --disk "$disk" --timeout 900 lts >&2
multipass exec "$base_name" -- cloud-init status --wait >&2 || true

token="$(orca_vm_git_token)"
remote_sync='set -euo pipefail
mkdir -p "$(dirname "$project_root")"
if [ ! -d "$project_root/.git" ]; then git clone "$repo_url" "$project_root"; fi
cd "$project_root"
git fetch "$repo_url" "$repo_ref"
git checkout -B "$repo_ref" FETCH_HEAD'
remote_command="$(printf 'project_root=%q repo_url=%q repo_ref=%q bash -c %q' "$project_root" "$repo_url" "$repo_ref" "$remote_sync")"
orca_vm_with_git_credentials "$base_name" "$remote_command" "$token" >&2

# Run the recipe's setup copy from /tmp so the cloned checkout stays pristine.
multipass transfer "$ROOT/scripts/setup.sh" "$base_name:/tmp/orca-setup.sh" >&2
remote_setup="$(printf 'ORCA_VM_SETUP=1 project_root=%q bash -c %q' "$project_root" 'chmod 755 /tmp/orca-setup.sh && exec bash /tmp/orca-setup.sh "$project_root"')"
multipass exec "$base_name" -- bash -lc "$remote_setup" >&2

remote_smoke='set -euo pipefail
export PATH="/usr/local/bin:$HOME/.local/bin:$PATH"
missing=""
for tool in git gh claude orca; do
  if ! command -v "$tool" >/dev/null 2>&1; then missing="$missing $tool"; fi
done
if [ -n "$missing" ]; then printf "Missing required tools in the base VM:%s\n" "$missing" >&2; exit 1; fi
if ! command -v shellcheck >/dev/null 2>&1; then printf "shellcheck is not installed in the base VM; workspace linting will be unavailable.\n" >&2; fi
claude --version
orca --version'
multipass exec "$base_name" -- bash -c "$remote_smoke" >&2

# Delete the Orca runtime user-data if anything created it, so no workspace clone
# inherits this build box's pairing keypair, device tokens or terminal history.
remote_purge='set -euo pipefail
path="${ORCA_USER_DATA_PATH:-${XDG_CONFIG_HOME:-$HOME/.config}/orca}"
case "$path" in /*) ;; *) printf "Refusing relative Orca user-data path: %s\n" "$path" >&2; exit 1 ;; esac
resolved="$(readlink -f -- "$path" 2>/dev/null || true)"
[ -n "$resolved" ] || resolved="$path"
if [ "$resolved" = "/" ] || [ "$resolved" = "$HOME" ]; then
  printf "Refusing to delete Orca user-data at %s\n" "$resolved" >&2; exit 1
fi
case "$HOME/" in
  "$resolved"/*) printf "Refusing to delete an ancestor of HOME: %s\n" "$resolved" >&2; exit 1 ;;
esac
if [ -d "$resolved" ]; then
  rm -rf -- "$resolved"
  printf "Removed Orca runtime user-data at %s\n" "$resolved" >&2
fi'
multipass exec "$base_name" -- bash -c "$remote_purge" >&2

multipass stop "$base_name" >&2
orca_vm_update_state \
  baseName "$base_name" \
  authName "$auth_name" \
  snapshotId "$base_name" \
  authSourceSnapshotId "" \
  repoUrl "$repo_url" \
  repoRef "$repo_ref" \
  projectRoot "$project_root" \
  cpus "$cpus" \
  memory "$memory" \
  disk "$disk" \
  port "$port"
trap - EXIT
orca_vm_print_state
