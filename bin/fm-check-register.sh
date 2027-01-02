#!/usr/bin/env bash
# Bind an intentional custom watcher check to its current bytes.
# Usage: fm-check-register.sh <id> [--run-once]
# --run-once then runs the registered check once from the same verified private
# snapshot the watcher executes, bounded by FM_CHECK_TIMEOUT (whole seconds, default 30).
# It shows the check's output, prints "exit code: <n>", and exits with that code.
# The code is 124 when the bound was hit, except with BusyBox timeout, used only
# without perl: it gives 143, which a check ended by TERM or exiting 143 also gives.
# If the check never started, it prints an error and no exit code, and exits 1.
# The check stays registered whatever it returns.
# On return or timeout it ends children still in the check's process group. A child
# that moved to another group is left running, and so is every child if the check
# kills the process leading its group, since ownership can then not be proved.
# Retire with fm-check-unregister.sh <id>; do not hand-compose an rm.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-check-lib.sh
. "$SCRIPT_DIR/fm-check-lib.sh"

RUN_ONCE=0
if [ "$#" -eq 2 ] && [ "$2" = --run-once ]; then
  RUN_ONCE=1
  set -- "$1"
fi
if [ "$#" -ne 1 ] || ! fm_pr_task_id_valid "$1"; then
  echo "error: invalid custom check registration" >&2
  exit 2
fi

ID=$1
CHECK="$STATE/$ID.check.sh"
TRUST="$STATE/$ID.check-trust"
[ -d "$STATE" ] && [ ! -L "$STATE" ] || { echo "error: state directory is unavailable" >&2; exit 1; }
[ -f "$CHECK" ] && [ ! -L "$CHECK" ] || { echo "error: custom check is unavailable" >&2; exit 1; }
STATE_DEVICE=$(fm_pr_file_device "$STATE") || exit 1
fm_pr_private_file_valid "$CHECK" 700 "$STATE_DEVICE" \
  || { echo "error: custom check is unavailable" >&2; exit 1; }
fm_pr_regular_destination_on_device_or_absent "$TRUST" "$STATE_DEVICE" \
  || { echo "error: custom check trust path is unavailable" >&2; exit 1; }
HASH=$(fm_custom_check_sha256 "$CHECK") || { echo "error: custom check hash is unavailable" >&2; exit 1; }
CALLER_UMASK=$(umask)
umask 077
TMP=$(mktemp "$STATE/.fm-custom-check-trust.XXXXXX") || exit 1
trap '[ -z "$TMP" ] || rm -f -- "$TMP"; fm_custom_check_snapshot_cleanup' EXIT HUP INT TERM
printf '%s\n%s\n' fm-custom-check-v1 "$HASH" > "$TMP" || exit 1
chmod 0600 "$TMP" || exit 1
fm_pr_regular_destination_on_device_or_absent "$TRUST" "$STATE_DEVICE" || exit 1
mv -f -- "$TMP" "$TRUST" || exit 1
TMP=
fm_custom_check_registered "$STATE" "$ID" || { rm -f -- "$TRUST"; exit 1; }
printf 'registered: state/%s.check.sh\n' "$ID"
[ "$RUN_ONCE" -eq 1 ] || exit 0

# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
fm_custom_check_snapshot_prepare "$STATE" "$ID" \
  || { echo "error: registered check could not be prepared to run" >&2; exit 1; }
# The leader runs the check in a process group numbered by its own process ID.
# Only the leader's descendants start in such a group, and the number cannot be
# reused while the leader lives, so it proves that before the check starts and
# then ends the group from inside. That KILL takes the leader too, so the exit
# code travels on descriptor 3, after a mark that the check was started.
# shellcheck disable=SC2016 # The leader expands its own variables.
LEADER='
  stopped=
  trap "stopped=1" HUP INT TERM
  group=$(ps -o pgid= -p "$$" | tr -d "[:space:]")
  [ "$group" = "$$" ] || { echo "error: process group could not be proved" >&2; exit 1; }
  printf "started " >&3
  bash "$1" 3>&- 4>&-
  rc=$?
  trap "" HUP INT TERM
  [ -n "$stopped" ] || printf "%s" "$rc" >&3
  kill -TERM -- "-$$"
  sleep 0.2
  kill -KILL -- "-$$"
'
# The supervisor stays outside that group, so the bound can still report 124 after
# the group is gone. Bash resolves %1 to the group it created for the job. Its
# one-second wait must stay below the grace given to fm_exec_timed.
# shellcheck disable=SC2016 # The supervisor expands its own variables.
SUPERVISOR='
  owned() { [ -n "$(jobs -pr)$(jobs -ps)" ]; }
  stop() {
    trap "" HUP INT TERM
    ! owned || kill -TERM %1
    i=0
    while owned && [ "$i" -lt 20 ]; do sleep 0.05; i=$((i + 1)); done
    ! owned || kill -KILL %1
    exit "$1"
  }
  trap "stop 129" HUP
  trap "stop 130" INT
  trap "stop 143" TERM
  set -m
  bash -c "$1" _ "$2" &
  set +m
  # Bash would announce the leader ending itself.
  wait "$!" 2>/dev/null
  # A leader that stopped before set +m also ends the wait, and is still alive.
  stop "$?"
'
STATUS=0
# </dev/null: reading a terminal from a background group would stop the check.
{ RC=$( ( umask "$CALLER_UMASK"
  fm_exec_timed "${FM_CHECK_TIMEOUT:-30}" 3 \
    bash -c "$SUPERVISOR" _ "$LEADER" "$FM_CUSTOM_CHECK_SNAPSHOT" </dev/null 3>&1 >&4 ) ) || STATUS=$?; } 4>&1
[ -n "$RC" ] || { echo "error: check not run" >&2; exit 1; }
RC=${RC#started }
RC=${RC:-$STATUS}
# The leading newline keeps this line whole when the output has no final newline.
printf '\nexit code: %s\n' "$RC"
exit "$RC"
