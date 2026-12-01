#!/usr/bin/env bash
# Recipe suspend step: stop the workspace VM. Idempotent, and silent on stdout.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
# shellcheck source=scripts/orca-vm/multipass-lib.sh
. "$ROOT/scripts/orca-vm/multipass-lib.sh"
orca_vm_require_host

payload="$(cat)"
name="$(orca_vm_resource_id "$payload")"
if ! orca_vm_exists "$name"; then exit 0; fi
case "$(orca_vm_state "$name")" in
  Running|Starting|Restarting|Suspended) multipass stop "$name" >&2 ;;
esac
