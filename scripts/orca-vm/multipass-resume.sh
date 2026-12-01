#!/usr/bin/env bash
# Recipe resume step: start the VM again and re-emit fresh recipe JSON, because
# the pairing code can change on every server start.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
# shellcheck source=scripts/orca-vm/multipass-lib.sh
. "$ROOT/scripts/orca-vm/multipass-lib.sh"
orca_vm_require_host
orca_vm_assert_result_schema

payload="$(cat)"
name="$(orca_vm_resource_id "$payload")"
project_root="$(node -e 'const data=JSON.parse(process.argv[1]); process.stdout.write(data.recipeResult?.projectRoot ?? "");' "$payload" 2>/dev/null || true)"
if [ -z "$project_root" ]; then project_root="$(orca_vm_json_value projectRoot)"; fi
[ -n "$project_root" ] || { printf 'No projectRoot in the lifecycle payload or recipe state.\n' >&2; exit 1; }
port="$(orca_vm_value ORCA_MULTIPASS_PORT port 7331)"
token="$(orca_vm_git_token)"

if ! orca_vm_exists "$name"; then
  printf 'VM %s no longer exists; delete the workspace and create a new one.\n' "$name" >&2
  exit 1
fi
case "$(orca_vm_state "$name")" in
  Deleted) printf 'VM %s is deleted and cannot be resumed.\n' "$name" >&2; exit 1 ;;
  Running) ;;
  *) multipass start "$name" >&2 ;;
esac

orca_vm_start_server "$name" "$project_root" "$port" "$token"
