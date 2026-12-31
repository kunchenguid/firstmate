#!/usr/bin/env bash
# fm-secondmate-move.sh - move a LOCAL persistent second mate onto another
# runtime backend, keeping its records and backlog exactly as they are.
#
# Usage: fm-secondmate-move.sh <secondmate-id> --backend <name>
#
# A second mate's home holds its state, backlog, charter, and projects; this
# home's state/<id>.meta only names the endpoint its agent runs in. A move
# therefore leaves the home as it is, except that a move off t3code removes
# the T3 environment that launch wrote into it (step 3). It stops the agent,
# closes the old endpoint, and respawns the mate through the one owner every
# recovery already uses - `bin/fm-spawn.sh <id> --secondmate` - with the
# target backend passed explicitly. The record that spawn republishes IS the
# move; nothing is hand-edited.
#
# The whole sequence runs under the mate's liveness lock
# (bin/fm-secondmate-liveness-lib.sh), so neither the session-start sweep nor
# the watcher's liveness tick can respawn the mate on its old backend between
# the stop and the new launch:
#   1. the recorded endpoint is probed;
#   2. an alive agent is stopped with `bin/fm-control.sh <id> exit`, which
#      proves the stop or refuses (a pending composer, an endpoint it cannot
#      prove absent, a backend with no recovery-grade classifier), and the
#      mate is probed again;
#   3. only a dead or confidently missing endpoint proceeds: a dead one is
#      closed (a t3code thread must read back archived, and its T3
#      environment is then removed from the home so the replacement does not
#      follow the archived thread), and the respawn lands on the target
#      backend through fm_secondmate_liveness_relaunch with that backend
#      named, which records the attempt and its outcome in the ordinary
#      relaunch ledger.
# An ambiguous, unreadable, or unverified endpoint refuses before anything is
# stopped, as does a relaunch ledger that cannot be read and written. A mate
# recorded with no endpoint at all is simply launched on the target backend.
# A remote mate is refused before any lock or probe: its backend belongs to its
# host (docs/remote-secondmates.md).
#
# The target must be a spawn-capable backend that hosts second mates
# (bin/fm-backend.sh's fm_backend_capability) and must be ready to launch one:
# its own CLI and toolchain present, and for hc and rex its core or server
# reachable, through the same adapter checks fm-spawn runs. All of that is
# checked before anything is stopped. Recovery keeps a local mate on its
# recorded backend (PR #8082), so a completed move needs no config/backend
# change to last. The record is snapshotted before the launch; a launch that
# fails after the stop has its previous record put back under the record's
# meta lock, so the next liveness recovery respawns the mate on its previous,
# recorded backend; a different record found in place by then is left alone.
# The failure says which of those happened.
#
# Prints `moved <id> from=<old-backend> to=<new-backend>` followed by the
# spawn's own `spawned ...` line. Exit status: 0 moved; 1 refused or failed,
# with the message naming the state the mate was left in; 2 invalid use.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

usage() {
  sed -n '2,/^set -u/{/^#/{s/^# \{0,1\}//;p;};}' "$0"
}

die() {  # <message>
  echo "error: $1" >&2
  exit 1
}

ID=
TARGET=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --backend)
      [ "$#" -ge 2 ] || { echo "error: --backend requires a value" >&2; exit 2; }
      TARGET=$2
      shift 2
      ;;
    -*)
      echo "error: unexpected argument '$1'" >&2
      usage >&2
      exit 2
      ;;
    *)
      [ -z "$ID" ] || { echo "error: exactly one second mate id is expected" >&2; exit 2; }
      ID=${1#fm-}
      shift
      ;;
  esac
done
[ -n "$ID" ] && [ -n "$TARGET" ] || { usage >&2; exit 2; }
case "$ID" in ''|*[!A-Za-z0-9._-]*) echo "error: invalid second mate id: $ID" >&2; exit 2 ;; esac
[ -d "$STATE" ] || die "state dir '$STATE' is missing; fm-secondmate-move cannot resolve second mates for FM_HOME '$FM_HOME'"

# shellcheck source=bin/fm-secondmate-liveness-lib.sh
. "$SCRIPT_DIR/fm-secondmate-liveness-lib.sh"

META="$STATE/$ID.meta"
[ -f "$META" ] && [ ! -L "$META" ] || die "no task record for $ID in $STATE; a move needs the mate's own record"
[ "$(fm_meta_get "$META" kind)" = secondmate ] || die "task $ID is not a second mate; fm-secondmate-move moves kind=secondmate records only"
REMOTE_HOST=$(fm_meta_get "$META" remote_host)
[ -z "$REMOTE_HOST" ] || die "second mate $ID is placed on remote host $REMOTE_HOST, whose backend is its own; a local move is refused and nothing was stopped or moved"

OLD_BACKEND=$(fm_backend_of_meta "$META")
[ "$OLD_BACKEND" != "$TARGET" ] || die "second mate $ID is already recorded on backend=$TARGET; to restart it in place use bin/fm-control.sh $ID relaunch"

# The harness the respawn launches comes from the same durable pin recovery
# resolves (bin/fm-harness.sh secondmate), so it is checked against the target
# here, where a refusal costs nothing: the launch owner's own check would only
# refuse it after the agent had been stopped. That owner's rule
# (fm_backend_validate_harness) is reused, not restated.
HARNESS=$("$SCRIPT_DIR/fm-harness.sh" secondmate "$ID") \
  || die "the configured second-mate harness for $ID cannot be resolved; nothing was stopped or moved"
fm_backend_validate_harness "$TARGET" "$HARNESS" \
  || die "backend=$TARGET cannot launch second mate $ID's configured harness '$HARNESS'; nothing was stopped or moved"

# Every target check runs before the agent is stopped, so an impossible move
# costs nothing.
fm_backend_validate_spawn "$TARGET" || exit 1
fm_backend_capable "$TARGET" secondmate \
  || die "backend=$TARGET does not support --secondmate spawns yet"
fm_backend_runtime_check "$TARGET" || exit 1
# The target's own tools (bin/fm-backend.sh's per-backend set, minus
# treehouse: a second mate launches in its home, never a leased worktree),
# then the reachability check fm-spawn runs before it opens an endpoint.
for TOOL in $(fm_backend_required_tools "$TARGET"); do
  [ "$TOOL" = treehouse ] || fm_backend_required_tool_available "$TARGET" "$TOOL" \
    || die "backend=$TARGET needs '$TOOL', which is not available here; nothing was stopped or moved"
done
case "$TARGET" in
  hc) FM_HC_KEEP_TASKS=0 fm_backend_hc_container_ensure >/dev/null || die "backend=hc is not ready to launch second mate $ID; nothing was stopped or moved" ;;
  rex) fm_backend_rex_local_server_ensure || die "backend=rex is not ready to launch second mate $ID; nothing was stopped or moved" ;;
esac

first_line() {  # <text>
  local line
  line=$(printf '%s\n' "$1" | sed -n '/^error: /{p;q;}')
  [ -n "$line" ] || line=$1
  printf '%s\n' "$line" | sed -n '/./{s/^error: //;s/[[:space:]]\{1,\}/ /g;p;q;}'
}

# A relaunch (bin/fm-control.sh) takes the task's control lock rather than the
# liveness lock, so the move holds that lock too, across the probe, the stop,
# the close, and the launch: no relaunch can start an agent in an endpoint this
# move read as dead. The stop below runs as this process's child, and fm-control
# accepts the lock from its parent the way fm-spawn --relaunch does; a fresh
# --secondmate spawn never takes it.
fm_sm_live_require_locks || die "the lock helpers could not be loaded; nothing was stopped or moved"
CONTROL_LOCK="$STATE/.control-$ID.lock"
fm_lock_try_acquire "$CONTROL_LOCK" \
  || die "another lifecycle action is already running for second mate $ID; retry once it finishes"
CONTROL_LOCK_HELD=1
LIVENESS_LOCK_HELD=0
SNAPSHOT=
# shellcheck disable=SC2329 # Registered by the EXIT trap below.
move_cleanup() {
  [ -z "$SNAPSHOT" ] || rm -f "$SNAPSHOT"
  [ "$LIVENESS_LOCK_HELD" != 1 ] || fm_secondmate_liveness_unlock "$ID"
  [ "$CONTROL_LOCK_HELD" != 1 ] || fm_lock_release "$CONTROL_LOCK" 2>/dev/null || true
}
trap move_cleanup EXIT
fm_secondmate_liveness_lock "$ID" \
  || die "another liveness check or recovery is in progress for second mate $ID; retry once it finishes"
LIVENESS_LOCK_HELD=1

# Ask the same spawn path that will replace the mate to resolve and validate
# its launch profile before the move can stop an agent or close an endpoint.
if ! PREFLIGHT_OUT=$("$FM_ROOT/bin/fm-spawn.sh" \
    "$ID" --secondmate --backend "$TARGET" --check-secondmate-launch 2>&1); then
  die "backend=$TARGET cannot launch second mate $ID; nothing was stopped or moved: $(first_line "$PREFLIGHT_OUT")"
fi

# The relaunch refuses without its ledger, so that is checked before the stop.
LEDGER="$STATE/.secondmate-relaunch-$ID"
if ! fm_secondmate_liveness_recent_attempts "$ID" 0 >/dev/null || { [ -e "$LEDGER" ] && [ ! -w "$LEDGER" ]; }; then
  die "relaunch ledger $LEDGER cannot be read and written, so second mate $ID could not be relaunched; nothing was stopped or moved"
fi

STOPPED=0
fm_secondmate_liveness_probe "$META" "$ID" poll
case "$FM_SM_LIVE_STATUS" in
  silent)
    # No endpoint recorded: nothing to stop or close, only the launch below.
    ;;
  alive)
    # A direct child, not a command substitution: fm-control recognizes the
    # handed-down control lock by its parent pid, which a substitution's
    # subshell would hide.
    EXIT_OUT_FILE="$STATE/.$ID.move-exit.$$"
    if ! FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-control.sh" "$ID" exit >"$EXIT_OUT_FILE" 2>&1; then
      EXIT_OUT=$(cat "$EXIT_OUT_FILE" 2>/dev/null || true)
      rm -f "$EXIT_OUT_FILE"
      die "second mate $ID's agent on $OLD_BACKEND could not be proven stopped, so nothing was moved and its record is unchanged: $(first_line "$EXIT_OUT")"
    fi
    rm -f "$EXIT_OUT_FILE"
    STOPPED=1
    fm_secondmate_liveness_probe "$META" "$ID" poll
    [ "$FM_SM_LIVE_STATUS" = relaunchable ] \
      || die "after the stop, second mate $ID's endpoint reads '$FM_SM_LIVE_STATE' rather than agent-free, so the move stops here with its record unchanged and no replacement launched"
    ;;
  relaunchable)
    ;;
  *)
    die "second mate $ID's endpoint cannot be classified ($FM_SM_LIVE_REASON); nothing was stopped or moved"
    ;;
esac

# A fresh spawn that fails rolls its record back, which removes this mate's
# existing one; the snapshot puts it back so liveness recovery still finds it.
SNAPSHOT="$STATE/.$ID.meta.move.$$"
cp -p "$META" "$SNAPSHOT" || die "could not snapshot second mate $ID's record before the launch; nothing was moved and its record is unchanged"
if fm_secondmate_liveness_relaunch "$META" "$ID" "" "$TARGET"; then
  printf 'moved %s from=%s to=%s\n' "$ID" "$OLD_BACKEND" "$TARGET"
  printf '%s\n' "$FM_SM_LIVE_OUT" | grep '^spawned ' || true
  exit 0
fi
# The restore runs under the record's meta lock, the one every record writer
# (fm-spawn, fm-control) publishes under, and only fills the gap the failed
# fresh spawn's rollback left: a record present by then was published by
# another writer, so it is left exactly as it is.
if ! META_LOCK=$(fm_meta_lock_path "$META") || ! fm_lock_acquire_wait "$META_LOCK"; then
  KEEP=$SNAPSHOT
  SNAPSHOT=
  die "second mate $ID could not be launched on $TARGET and its record lock could not be taken to put the previous record back; restore it from $KEEP: $(first_line "$FM_SM_LIVE_OUT")"
fi
if [ ! -e "$META" ] && [ ! -L "$META" ]; then
  if ! cp -p "$SNAPSHOT" "$META.move.$$" || ! mv -f "$META.move.$$" "$META"; then
    fm_lock_release "$META_LOCK" || true
    KEEP=$SNAPSHOT
    SNAPSHOT=
    die "second mate $ID could not be launched on $TARGET and its previous record could not be put back; restore it from $KEEP: $(first_line "$FM_SM_LIVE_OUT")"
  fi
elif ! cmp -s "$SNAPSHOT" "$META"; then
  fm_lock_release "$META_LOCK" || true
  die "second mate $ID could not be launched on $TARGET after its $OLD_BACKEND agent was stopped, and a different record for it is now in place (published by another writer since, or left by the launch's own incomplete cleanup); that record was left as it is and the previous one was not put back: $(first_line "$FM_SM_LIVE_OUT")"
fi
fm_lock_release "$META_LOCK" || true
if [ "$FM_SM_LIVE_STATUS" = skipped ]; then
  if [ "$STOPPED" != 1 ]; then
    [ "$OLD_BACKEND" != t3code ] || die "second mate $ID was not moved to $TARGET; nothing was launched and its record is unchanged, but its T3 thread may have been archived and the T3 environment in its home partly removed: $FM_SM_LIVE_REASON"
    die "second mate $ID was not moved to $TARGET; nothing was stopped or launched and its record is unchanged: $FM_SM_LIVE_REASON"
  fi
  die "second mate $ID was not moved to $TARGET: its $OLD_BACKEND agent was stopped, nothing was launched, and its previous record (backend=$OLD_BACKEND) is unchanged, so the next liveness recovery respawns it on its recorded backend: $FM_SM_LIVE_REASON"
fi
HOME_NOTE="its home is unchanged"
[ "$OLD_BACKEND" != t3code ] || HOME_NOTE="the T3 environment was removed from its home (a t3code respawn writes it again)"
die "second mate $ID could not be launched on $TARGET after its $OLD_BACKEND agent was stopped; $HOME_NOTE and its previous record (backend=$OLD_BACKEND) is in place, so the next liveness recovery respawns it on $OLD_BACKEND: $(first_line "$FM_SM_LIVE_OUT")"
