#!/usr/bin/env bash
# Enroll an existing Worktrunk project clone using a matching live allocation.
# Usage: fm-worktrunk-adopt.sh <project> <checkout> <task-id>
set -euo pipefail
if [ "$#" -ne 3 ] || [ -z "${FM_HOME:-}" ]; then
  echo 'usage: FM_HOME=<owning home> fm-worktrunk-adopt.sh <project> <checkout> <task-id>' >&2
  exit 2
fi
SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname "$0")" && pwd -P)
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-worktree-allocator.sh
. "$SCRIPT_DIR/fm-worktree-allocator.sh"

project=$(CDPATH='' cd -- "$1" && pwd -P)
home=$(CDPATH='' cd -- "$FM_HOME" && pwd -P)
common=$(fm_worktrunk_common_dir "$project")
fm_worktrunk_project_is_owned "$project" "$common" "$home" || {
  echo 'REFUSED: project is not a clone inside the owning home projects directory' >&2
  exit 1
}
task_lock=$(fm_task_set_lock_path "$home/state")
fm_lock_try_acquire "$task_lock" || exit 1
custody_lock="$common/firstmate-worktrunk-backup.lock"
trap 'fm_lock_release "$task_lock"' EXIT
fm_lock_try_acquire "$custody_lock" || exit 1
trap 'fm_lock_release "$custody_lock"; fm_lock_release "$task_lock"' EXIT
fm_worktrunk_require_owner "$project" "$2" "$3" "$home" || {
  echo 'REFUSED: allocation journal and Git worktree marker do not verify this project and owner' >&2
  exit 1
}
fm_worktrunk_enroll "$project" "$common" "$home"
printf 'enrolled Worktrunk clone %s\n' "$project"
