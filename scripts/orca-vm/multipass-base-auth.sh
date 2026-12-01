#!/usr/bin/env bash
# Hand-run once, after the base snapshot: clone the base template, authenticate
# the agent inside it, verify, and record the stopped auth template that every
# per-workspace VM clones.
#
# `claude setup-token` mints a long-lived token but does not install it; the
# token must be stored in the VM's Claude settings so the snapshot carries it.
# This script cannot drive that interactive step, so it prints the exact
# commands and exits 75 until `claude auth status` succeeds in the VM.
# shellcheck disable=SC2016 # Remote snippets are single-quoted so the VM expands them.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
# shellcheck source=scripts/orca-vm/multipass-lib.sh
. "$ROOT/scripts/orca-vm/multipass-lib.sh"
orca_vm_require_host

base_name="$(orca_vm_value ORCA_MULTIPASS_BASE_NAME baseName orca-firstmate-base)"
auth_name="$(orca_vm_value ORCA_MULTIPASS_AUTH_NAME authName "${base_name}-auth")"
source_name="$(orca_vm_json_value snapshotId)"
auth_source="$(orca_vm_json_value authSourceSnapshotId)"

# Recorded state.snapshotId is the auth template once it exists; the base it was
# cloned from stays in authSourceSnapshotId. Re-running this script re-verifies
# the existing auth template, so an expired token can be replaced in place.
if [ "$source_name" = "$auth_name" ]; then
  template_base="$auth_source"
  [ -n "$template_base" ] || template_base="$base_name"
else
  template_base="$source_name"
fi
if [ "$template_base" = "$auth_name" ]; then template_base="$base_name"; fi

if [ -z "$template_base" ] || ! orca_vm_exists "$template_base"; then
  printf 'No base template exists; run scripts/orca-vm/multipass-base-snapshot.sh first.\n' >&2
  exit 1
fi
if [ "$(orca_vm_state "$template_base")" != "Stopped" ]; then
  printf 'Base template %s must be stopped before cloning.\n' "$template_base" >&2
  exit 1
fi

if ! orca_vm_exists "$auth_name"; then
  building=1
  cleanup_on_error() {
    local status=$?
    trap - EXIT
    if [ "$status" -ne 0 ] && [ "${building:-0}" -eq 1 ]; then
      printf 'Auth template build failed; removing VM %s\n' "$auth_name" >&2
      orca_vm_delete "$auth_name" >&2 || true
    fi
    exit "$status"
  }
  trap cleanup_on_error EXIT
  multipass clone "$template_base" --name "$auth_name" >&2
  multipass start "$auth_name" >&2
  building=0
  trap - EXIT
elif [ "$(orca_vm_state "$auth_name")" != "Running" ]; then
  multipass start "$auth_name" >&2
fi

if ! multipass exec "$auth_name" -- bash -lc 'export PATH="/usr/local/bin:$HOME/.local/bin:$PATH"; claude auth status >/dev/null 2>&1'; then
  cat >&2 <<EOF
Claude is not authenticated in the auth template yet. Run this in your own terminal:

  1. Open a shell in the template:
     multipass shell $auth_name

  2. Mint a long-lived token and finish the browser step on the host:
     export PATH="/usr/local/bin:\$HOME/.local/bin:\$PATH"
     claude setup-token
     (leave it running until it prints the token, then copy the token)

  3. Store the token for the agent (nothing is echoed or kept in history):
     IFS= read -rsp 'Paste the Claude token: ' CLAUDE_CODE_OAUTH_TOKEN; echo
     export CLAUDE_CODE_OAUTH_TOKEN
     node -e 'const fs=require("fs"),path=require("path"),home=process.env.HOME,file=path.join(home,".claude","settings.json");fs.mkdirSync(path.dirname(file),{recursive:true,mode:0o700});let settings={};try{settings=JSON.parse(fs.readFileSync(file,"utf8"));}catch{}settings.env=Object.assign({},settings.env,{CLAUDE_CODE_OAUTH_TOKEN:process.env.CLAUDE_CODE_OAUTH_TOKEN});fs.writeFileSync(file,JSON.stringify(settings,null,2)+"\n",{mode:0o600});fs.chmodSync(file,0o600);'
     unset CLAUDE_CODE_OAUTH_TOKEN
     exit

  4. Rerun this script to verify, stop and record the template.
EOF
  exit 75
fi

# No workspace clone may inherit this template's Orca runtime state.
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
multipass exec "$auth_name" -- bash -c "$remote_purge" >&2

# The auth template is the snapshot for Multipass: keep it stopped, do not delete.
multipass stop "$auth_name" >&2
orca_vm_update_state snapshotId "$auth_name" authSourceSnapshotId "$template_base"
orca_vm_print_state
