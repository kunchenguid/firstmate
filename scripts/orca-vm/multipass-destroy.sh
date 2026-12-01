#!/usr/bin/env bash
# Recipe destroy step: delete the workspace VM. Idempotent, and silent on stdout.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
# shellcheck source=scripts/orca-vm/multipass-lib.sh
. "$ROOT/scripts/orca-vm/multipass-lib.sh"
orca_vm_require_host

payload="$(cat)"
name="$(orca_vm_resource_id "$payload")"
orca_vm_delete "$name"
