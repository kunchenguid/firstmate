#!/usr/bin/env bash
# Relaunch a REMOTE secondmate onto a new harness, model, or effort, then
# republish this parent's own route record to match what the host confirmed.
#
# Usage: fm-remote-secondmate-relaunch.sh <id> <harness> <model|default|-> <effort|default|->
#
# bin/fm-remote-secondmate-control.sh's relaunch verb runs entirely on the
# secondmate's own host and can only rewrite that host's own endpoint record;
# this parent's route record (state/<id>.meta here, marked remote_host=... to
# a different machine) is a separate file that verb has no access to. Running
# the relaunch alone therefore leaves this file naming the runtime the mate
# used to run, not the one it runs now.
#
# This wrapper is the missing other half. It runs the host-local relaunch
# through bin/fm-on.sh exactly as secondmate-provisioning documents, then reads
# the confirmed harness, model, and effort back out of the endpoint's own
# route report - the same read-back-from-the-endpoint shape bin/fm-spawn.sh
# already uses when it first records a remote route - and republishes this
# home's own metadata to match. A failed or refused relaunch leaves this
# parent's record untouched.
#
# The host-local relaunch skips its own inheritance leg because the parent owns
# it, so before the relaunch this wrapper pushes this home's current inherited
# local material through bin/fm-remote-inherit-push.sh, the same push script
# and copy policy a fresh bin/fm-spawn.sh launch uses, in live mode like a local
# relaunch. A failed or unknown push is reported as a warning carrying the
# push's exit status, printed after the relaunch's own output, and the relaunch
# still runs on the host's current copy, because a mate left with no agent is
# worse than one on stale material; the exit status follows the relaunch alone.
#
# The push can change files the still-running agent reads, so it follows the
# write-ahead reread record of bin/fm-secondmate-nudge-lib.sh: the reread is
# recorded as owed before the push, a successful relaunch clears it because the
# replacement agent reads the fresh files at launch, and a failed relaunch
# leaves it owed whenever the push changed the home or its outcome is unknown.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-secondmate-nudge-lib.sh
. "$SCRIPT_DIR/fm-secondmate-nudge-lib.sh"

die() { printf 'error: %s\n' "$1" >&2; exit 1; }
usage() { sed -n '2,4p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

[ "$#" -eq 4 ] || usage
ID=$1
HARNESS=$2
MODEL=$3
EFFORT=$4
case "$ID" in ''|*[!A-Za-z0-9._-]*) die "invalid secondmate id: $ID" ;; esac

META="$STATE/$ID.meta"
[ -f "$META" ] && [ ! -L "$META" ] || die "no metadata for $ID at $META"
REMOTE_HOST=$(fm_meta_get "$META" remote_host)
[ -n "$REMOTE_HOST" ] \
  || die "task $ID is not a remotely placed secondmate; use bin/fm-control.sh $ID relaunch instead"

INHERIT_RC=0
INHERIT_ERR=
REREAD_MARKER=
REREAD_OWED=0
REMOTE_HOME=$(fm_meta_get "$META" home)
INHERIT_LOCK=$(fm_remote_inherit_transaction_lock_path "$STATE" "$ID") \
  || die "inheritance transaction lock path is invalid for $ID"
if ! fm_lock_acquire_wait "$INHERIT_LOCK"; then
  INHERIT_LOCK=
  INHERIT_RC=1
  INHERIT_ERR="error: the inheritance transaction could not be locked"
elif ! GENERATION=$(fm_remote_inherit_generation_next "$STATE" "$ID" 2>/dev/null); then
  INHERIT_RC=1
  INHERIT_ERR="error: the inheritance generation could not be published"
else
  if fm_secondmate_remote_nudge_owed "$STATE" "$ID"; then REREAD_OWED=1; fi
  # Write-ahead: the reread is owed before the push can change the home, so
  # a kill at any point leaves it owed (bin/fm-secondmate-nudge-lib.sh).
  if ! fm_secondmate_nudge_write "$STATE" "$ID" "$REMOTE_HOME" "" remote \
    "$FM_REMOTE_SECOND_MATE_NUDGE_MESSAGE" 1 1; then
    INHERIT_RC=1
    INHERIT_ERR="error: the reread marker could not be written, so nothing was pushed"
  else
    REREAD_MARKER=$(fm_secondmate_nudge_marker_path "$STATE" "$ID")
    # Live, like a local relaunch's own inheritance: the host relaunch hands the new
    # agent no fresh trace-context decision, so session-scoped items stay as they are.
    INHERIT_OUT=$(FM_CONFIG_INHERIT_LIVE=1 "$SCRIPT_DIR/fm-remote-inherit-push.sh" \
      "$ID" "$GENERATION" </dev/null 2>&1) || INHERIT_RC=$?
    if [ "$INHERIT_RC" -eq 255 ] || printf '%s\n' "$INHERIT_OUT" | grep -Eq '^(pushed|removed):'; then
      REREAD_OWED=1
    fi
    [ "$INHERIT_RC" -eq 0 ] || INHERIT_ERR=$INHERIT_OUT
  fi
fi
# Printed after the relaunch's own output, so the first line a caller reads from
# a failed relaunch is the relaunch's error and not this warning.
warn_failed_push() {
  [ "$INHERIT_RC" -ne 0 ] || return 0
  printf "warning: remote secondmate %s inheritance push failed (exit %s); the relaunch used the host's current copy\n" \
    "$ID" "$INHERIT_RC" >&2
  [ -z "$INHERIT_ERR" ] || printf '%s\n' "$INHERIT_ERR" >&2
}

RELAUNCH_OUT=$("$SCRIPT_DIR/fm-on.sh" "$ID" fm-remote-secondmate-control.sh \
  relaunch "$ID" "$HARNESS" "$MODEL" "$EFFORT" </dev/null 2>&1) || {
  rc=$?
  printf '%s\n' "$RELAUNCH_OUT" >&2
  # The old agent may still be running on whatever the push changed.
  if [ -n "$REREAD_MARKER" ] && [ "$REREAD_OWED" -eq 0 ]; then
    if [ "$INHERIT_RC" -eq 0 ]; then
      rm -f -- "$REREAD_MARKER"
    else
      fm_secondmate_nudge_write "$STATE" "$ID" "$REMOTE_HOME" "" remote \
        "$FM_REMOTE_SECOND_MATE_NUDGE_MESSAGE" 1 0 \
        || printf 'warning: remote secondmate %s reread marker could not be updated\n' "$ID" >&2
    fi
  fi
  [ -z "$INHERIT_LOCK" ] || fm_lock_release "$INHERIT_LOCK"
  warn_failed_push
  exit "$rc"
}
[ -z "$REREAD_MARKER" ] || rm -f -- "$REREAD_MARKER"
[ -z "$INHERIT_LOCK" ] || fm_lock_release "$INHERIT_LOCK"
printf '%s\n' "$RELAUNCH_OUT"
warn_failed_push

# The confirmed identity comes from the route block the host prints after a
# successful relaunch, never from the human-readable "relaunched ..." summary
# line: a relaunch onto "default" prints that literal word there, while the
# endpoint's own record - and this parent's, to match it - store an empty
# field for "no explicit pin".
[ "$(printf '%s\n' "$RELAUNCH_OUT" | sed -n 's/^schema=//p' | tail -1)" \
  = fm-remote-secondmate-control.v1 ] \
  || die "the host relaunched $ID but reported no route confirmation to record"
NEW_HARNESS=$(printf '%s\n' "$RELAUNCH_OUT" | sed -n 's/^harness=//p' | tail -1)
NEW_MODEL=$(printf '%s\n' "$RELAUNCH_OUT" | sed -n 's/^model=//p' | tail -1)
NEW_EFFORT=$(printf '%s\n' "$RELAUNCH_OUT" | sed -n 's/^effort=//p' | tail -1)
[ -n "$NEW_HARNESS" ] || die "the host's route confirmation carried no harness to record"

META_LOCK=$(fm_meta_lock_path "$META") || die "metadata lock path is invalid for $ID"
fm_lock_acquire_wait "$META_LOCK"
META_TMP=$(mktemp "$STATE/.fm-remote-relaunch-meta.XXXXXX") || {
  fm_lock_release "$META_LOCK"
  die "cannot stage the updated record"
}
{
  printf 'harness=%s\n' "$NEW_HARNESS"
  printf 'model=%s\n' "$NEW_MODEL"
  printf 'effort=%s\n' "$NEW_EFFORT"
} >> "$META_TMP"
# Every other line is preserved in its original relative order after the
# refreshed harness/model/effort. A pr= line's own identity region (pr_head=
# and the control_relaunch_tx/x_* lifecycle and relay fields
# fm_pr_metadata_identity_parse allows after it) must stay LAST in the record:
# that parser rejects any other key following pr=, so writing
# harness/model/effort after it would break PR movement monitoring on a task
# that already had one armed.
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in
    harness=*|model=*|effort=*) ;;
    *) printf '%s\n' "$line" >> "$META_TMP" ;;
  esac
done < "$META"
chmod 0600 "$META_TMP"
mv -f -- "$META_TMP" "$META"
fm_lock_release "$META_LOCK"
