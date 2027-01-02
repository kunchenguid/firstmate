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
# Before the host stops the running agent, this parent pushes its inherited
# material to the home exactly as a remote launch does
# (bin/fm-remote-inherit-push.sh), so a newly added or removed per-secondmate
# exclusion takes effect at relaunch. A refused exclusion file or a failed push
# refuses the relaunch while the agent keeps running, with a reread left owed
# (bin/fm-secondmate-nudge-lib.sh) until a relaunch or reread succeeds.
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

INHERIT_LOCK=$(fm_remote_inherit_transaction_lock_path "$STATE" "$ID") \
  || die "remote secondmate $ID inheritance transaction lock path is invalid"
fm_lock_acquire_wait "$INHERIT_LOCK" \
  || die "remote secondmate $ID inheritance transaction could not be locked"
INHERIT_GENERATION=$(fm_remote_inherit_generation_next "$STATE" "$ID" 2>/dev/null) || {
  fm_lock_release "$INHERIT_LOCK" || true
  die "remote secondmate $ID inheritance generation could not be published"
}
# Write-ahead owed reread, as bin/fm-config-push.sh records it: a push that
# applies some items and then fails leaves the running agent on old rules, and
# later pushes report those items unchanged. The record stays owed until the
# host relaunch below succeeds, or a later convergence delivers the reread.
if ! fm_secondmate_nudge_write "$STATE" "$ID" "$(fm_meta_get "$META" home)" "" remote \
  "$FM_REMOTE_SECOND_MATE_NUDGE_MESSAGE" 1 1; then
  fm_lock_release "$INHERIT_LOCK" || true
  die "remote secondmate $ID reread retry marker could not be recorded; relaunch refused and the agent left running"
fi
INHERIT_RC=0
"$SCRIPT_DIR/fm-remote-inherit-push.sh" "$ID" "$INHERIT_GENERATION" >/dev/null || INHERIT_RC=$?
if [ "$INHERIT_RC" -ne 0 ]; then
  fm_lock_release "$INHERIT_LOCK" || true
  printf 'error: remote secondmate %s inheritance failed; relaunch refused and the agent left running\n' "$ID" >&2
  exit "$INHERIT_RC"
fi

RELAUNCH_OUT=$("$SCRIPT_DIR/fm-on.sh" "$ID" fm-remote-secondmate-control.sh \
  relaunch "$ID" "$HARNESS" "$MODEL" "$EFFORT" </dev/null 2>&1) || {
  rc=$?
  fm_lock_release "$INHERIT_LOCK" || true
  printf '%s\n' "$RELAUNCH_OUT" >&2
  exit "$rc"
}
# The relaunched agent starts on the pushed material, so the reread is paid.
rm -f -- "$(fm_secondmate_nudge_marker_path "$STATE" "$ID")"
fm_lock_release "$INHERIT_LOCK" || true
printf '%s\n' "$RELAUNCH_OUT"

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
