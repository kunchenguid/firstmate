#!/usr/bin/env bash
# Acquire, inspect, or hand over the per-home firstmate session lock.
#
# Line 1 of state/.lock is the owning session's anchor pid, resolved by
# fm_session_lock_anchor_pid in bin/fm-session-lock-lib.sh: the harness (agent)
# process found by walking the shell's ancestry, which lives as long as the
# firstmate session - unlike the transient subshell PID of any one tool call,
# which is dead moments after it is written. For a Claude session that proves a
# trusted session id the anchor is CLAUDE_PID, the model-loop process, so a
# shared transient daemon or a front-end that outlives the session never keeps
# a dead session's lock alive. On Windows that pid is recorded tagged, and a
# /clear re-key under the same tagged pid refreshes the sidecar as it does on
# POSIX. Line 1 keeps its whole-line pid format because every other reader
# takes the first line as the pid.
#
# Acquisition serializes through state/.lock.acquire. Both claim paths use
# fm-wake-lib.sh's stale real-directory recovery for that lock and its .steal
# mutex, and opt into fm_lock_acquire_wait's --refuse-unreapable mode. When
# recovery reports an unremovable stale directory, acquisition exits 1 naming
# the path to inspect for contents or permission problems. Live contention has no new
# deadline. tests/fm-watcher-lock.test.sh covers recovery and refusal.
#
# The trusted id itself is recorded beside the lock in state/.lock-session, a
# sidecar written only here and only under the claim lock: refreshed on every
# confirmed-own acquisition, including the early already-mine exit that waits
# for the claim lock, removed when the acquiring session proves no trusted id,
# and left byte-identical when it already names that id for the current pid.
# Handover binds the incoming trusted id to the incoming pid so readers can
# reject that id until the new lock is published. A same-session
# confirmation keeps a live line 1 that is in this session's harness ancestry,
# because bin/fm-startup-network.sh compares that pid across its deferred
# sweeps; a dead recorded pid is reclaimed and rewritten to this session's
# anchor. A live line 1 outside the ancestry, owned only through the trusted
# id, is rewritten to the anchor under the claim lock and then the
# lease-command lock, and task leases recorded against the old pid move to the
# anchor in that same section (fm_lease_rekey_holder in bin/fm-lease-lib.sh),
# as does a Claude auto-arm rewake bound to the old pid, under
# state/.claude-autoarm.lock (fm_autoarm_rekey_session in bin/fm-wake-lib.sh).
# A later /clear re-key in the same process is then still proven by ancestry
# after the id changes, a held lease stays live, and the mid-turn guard still
# accepts that rewake. A lease or rewake that cannot be moved, including when
# the auto-arm lock stays busy past LEASE_LOCK_WAIT seconds, is reported as a
# warning and the re-anchor still completes. When the lease-command
# lock stays busy past LEASE_LOCK_WAIT seconds, the confirmation only refreshes
# the sidecar, as for a line 1 in the ancestry, and a later acquisition
# re-anchors.
#
# Usage: fm-lock.sh           acquire; exit 1 unless ownership is verified
#        fm-lock.sh status    print holder and liveness; always exits 0.
#                             A held lock is not proof the holder is consuming
#                             wakes. Machine-readable lock fields live on
#                             fm-inbox.sh ready, from the same inspect helper.
#        fm-lock.sh attend NAME
#                             register a live waiter and wait for its transfer.
#        fm-lock.sh handover --to NAME
#                             stop supervision and transfer to a named waiter.
#
# Both commands require explicit FM_HOME and print the home and effective lock
# path (under FM_STATE_OVERRIDE when set). NAME is 1 to 64 letters, digits,
# dots, underscores or dashes, starting with a letter or digit. Only the
# current holder can transfer, and the named harness must still be attending
# when the transfer is committed.
# Before publishing the new holder, handover retires the Claude auto-arm claim,
# checks the recorded supervision host and active branch grant, and calls the
# watcher stop command. The durable wake queue is untouched.
# A refused or interrupted transfer before PID publication leaves the holder
# in place. Lease replacements are staged under the lease-command lock, with
# recovery copies for rollback before publication. A published transfer leaves
# the waiter as holder, even if attendance is cancelled after publication.
# tests/fm-lock-handover.test.sh covers the transfer and interruption boundaries.
# See /handover for the session procedure.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME_SET=0
[ -n "${FM_HOME:-}" ] && FM_HOME_SET=1
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
LOCK="$STATE/.lock"
LOCK_SESSION="$STATE/.lock-session"
ATTEND_DIR="$STATE/.lock-attend"

LOCK_MODE=${1:-acquire}
case "$LOCK_MODE" in
  acquire) [ "$#" -eq 0 ] || LOCK_MODE=invalid ;;
  status) [ "$#" -eq 1 ] || LOCK_MODE=invalid ;;
  attend) { [ "$#" -eq 2 ] && [ -n "$2" ]; } || LOCK_MODE=invalid ;;
  handover) { [ "$#" -eq 3 ] && [ "$2" = --to ] && [ -n "$3" ]; } || LOCK_MODE=invalid ;;
  *) LOCK_MODE=invalid ;;
esac
if [ "$LOCK_MODE" = invalid ]; then
  echo "usage: fm-lock.sh [status | attend NAME | handover --to NAME]" >&2
  exit 2
fi
if [ "$LOCK_MODE" = attend ] || [ "$LOCK_MODE" = handover ]; then
  if [ "$FM_HOME_SET" -ne 1 ]; then
    echo "error: FM_HOME is unset; set it to the home this session serves" >&2
    exit 1
  fi
  printf 'home: %s\nlock: %s\n' "$FM_HOME" "$LOCK"
fi
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"

mkdir -p "$STATE" 2>/dev/null || {
  echo "error: cannot create session-lock state directory $STATE; operate read-only until resolved" >&2
  exit 1
}
if [ "$LOCK_MODE" = status ]; then
  fm_session_lock_inspect "$STATE"
  case "$FM_LOCK_INSPECT_STATE" in
    free) echo "lock: free" ;;
    unreadable) echo "lock: unreadable" ;;
    held) echo "lock: held by live harness pid $FM_LOCK_INSPECT_PID" ;;
    *) echo "lock: stale (pid $FM_LOCK_INSPECT_PID dead or not a harness)" ;;
  esac
  exit 0
fi

me=$(fm_session_lock_anchor_pid) || {
  if fm_win_boundary_applies; then
    # Here the parent link does not reach the harness at all, so "not in the
    # ancestry" would describe the wrong problem and send the reader hunting a
    # process tree that can never contain the answer.
    echo "error: cannot identify this harness session on Windows: it publishes no session pid this build recognizes (see FM_WIN_HARNESS_PID_VARS in bin/fm-session-lock-lib.sh; CLAUDE_PID is taken only together with CLAUDE_CODE_SESSION_ID); operate read-only until resolved" >&2
  elif fm_harness_ancestry_under_omp_worker; then
    echo "error: cannot locate harness process in ancestry: this command runs under an omp daemon worker (a bash call with \`name\`), whose ancestry belongs to whichever omp started that shared worker; rerun it as an ordinary bash call without \`name\`" >&2
  else
    echo "error: cannot locate harness process in ancestry" >&2
  fi
  exit 1
}
probe=$(mktemp "$STATE/.lock-write.XXXXXX" 2>/dev/null) || {
  echo "error: cannot write session lock; operate read-only until resolved" >&2
  exit 1
}
rm -f "$probe" 2>/dev/null || {
  echo "error: cannot clean session-lock publication probe; operate read-only until resolved" >&2
  exit 1
}
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
CLAIM_LOCK="$STATE/.lock.acquire"
CLAIM_LOCK_HELD=0
LEASE_LOCK="$STATE/.fm-lease-command.lock"
LEASE_LOCK_HELD=0
LEASE_LOCK_WAIT=5
AUTOARM_LOCK="$STATE/.claude-autoarm.lock"
AUTOARM_LOCK_HELD=0
# The live line-1 pid a same-session confirmation is moving off, or empty.
REANCHOR=
# Set after supervision is stopped and cleared once the helm record changes.
HANDOVER_NEEDS_REARM=0
HANDOVER_LEASE_STAGE=
HANDOVER_PID=
HANDOVER_NAME=
HANDOVER_TMP=
ATTEND_FILE=
ATTEND_PROCESS=${BASHPID:-$$}
# PHASE 0: committed/none. 1: sidecar mutated, line 1 not written. 2: line 1 written, not verified.
# KIND 0: no backup. 1: restore $LOCK_SESSION_PREV. 2: sidecar was absent.
LOCK_SESSION_PHASE=0
LOCK_SESSION_KIND=0
LOCK_SESSION_PREV="$STATE/.lock-session.prev"
LOCK_LINE_PRE=
release_autoarm_lock() {
  if [ "$AUTOARM_LOCK_HELD" -eq 1 ]; then
    fm_lock_release "$AUTOARM_LOCK"
    AUTOARM_LOCK_HELD=0
  fi
}
release_lease_lock() {
  if [ "$LEASE_LOCK_HELD" -eq 1 ]; then
    fm_lock_release "$LEASE_LOCK"
    LEASE_LOCK_HELD=0
  fi
}
release_claim_lock() {
  if [ "$CLAIM_LOCK_HELD" -eq 1 ]; then
    fm_lock_release "$CLAIM_LOCK"
    CLAIM_LOCK_HELD=0
  fi
}
restore_uncommitted_lock_session() {
  case "$LOCK_SESSION_PHASE" in
    1)
      case "$LOCK_SESSION_KIND" in
        1) mv -f "$LOCK_SESSION_PREV" "$LOCK_SESSION" 2>/dev/null || true ;;
        2) rm -f "$LOCK_SESSION" "$LOCK_SESSION_PREV" 2>/dev/null || true ;;
      esac
      ;;
    2) rm -f "$LOCK_SESSION" "$LOCK_SESSION_PREV" 2>/dev/null || true ;;
  esac
  LOCK_SESSION_PHASE=0
  LOCK_SESSION_KIND=0
}
commit_lock_session() {
  LOCK_SESSION_PHASE=0
  LOCK_SESSION_KIND=0
  rm -f "$LOCK_SESSION_PREV" 2>/dev/null || true
}
on_lock_exit() {
  local rc=$?
  trap '' HUP INT TERM
  if finish_handover; then
    rc=0
  else
    restore_uncommitted_lock_session
    if [ -n "$HANDOVER_LEASE_STAGE" ] && ! restore_handover_leases; then
      echo "error: cannot restore task leases; recovery copies remain in $HANDOVER_LEASE_STAGE" >&2
      HANDOVER_LEASE_STAGE=
    fi
  fi
  [ -z "$HANDOVER_LEASE_STAGE" ] || rm -rf "$HANDOVER_LEASE_STAGE"
  [ -z "$HANDOVER_TMP" ] || rm -f "$HANDOVER_TMP"
  if [ -n "$ATTEND_FILE" ]; then
    rc=1
    if [ "$CLAIM_LOCK_HELD" -eq 1 ] || fm_lock_acquire_wait "$CLAIM_LOCK" --refuse-unreapable; then
      CLAIM_LOCK_HELD=1
      if read_attend "$ATTEND_NAME" && [ "$ATTEND_WAIT_PID" = "$ATTEND_PROCESS" ]; then
        rm -f "$ATTEND_FILE"
        if [ "$(cat "$LOCK" 2>/dev/null)" = "$me" ]; then
          echo "helm is yours (pid $me); run bin/fm-session-start.sh"
          rc=0
        fi
      fi
    fi
  fi
  [ -n "$LOCK_LINE_PRE" ] && rm -f "$LOCK_LINE_PRE"
  if [ "$HANDOVER_NEEDS_REARM" -eq 1 ]; then
    echo "error: supervision stopped and the helm did not change; re-arm with bin/fm-watch-arm.sh" >&2
  fi
  release_autoarm_lock
  release_lease_lock
  release_claim_lock
  exit "$rc"
}
trap on_lock_exit EXIT
trap 'exit 1' HUP INT TERM

remember_lock_session() {
  [ "$LOCK_SESSION_PHASE" -eq 0 ] || return 0
  if [ -e "$LOCK_SESSION" ] || [ -L "$LOCK_SESSION" ]; then
    rm -f "$LOCK_SESSION_PREV" 2>/dev/null || true
    cp -P "$LOCK_SESSION" "$LOCK_SESSION_PREV" 2>/dev/null || return 1
    LOCK_SESSION_KIND=1
  else
    LOCK_SESSION_KIND=2
  fi
  LOCK_SESSION_PHASE=1
}

attend_name_ok() {  # <name>
  case "$1" in
    [A-Za-z0-9]*) ;;
    *) return 1 ;;
  esac
  case "$1" in
    *[!A-Za-z0-9._-]*) return 1 ;;
  esac
  [ "${#1}" -ge 1 ] && [ "${#1}" -le 64 ]
}

hold_claim() {
  if [ "$CLAIM_LOCK_HELD" -ne 1 ]; then
    fm_lock_acquire_wait "$CLAIM_LOCK" --refuse-unreapable || exit 1
    CLAIM_LOCK_HELD=1
  fi
}

stop_home_supervision() {
  local out rc=0
  # shellcheck source=bin/fm-supervision-engine-lib.sh
  . "$SCRIPT_DIR/fm-supervision-engine-lib.sh"
  if ! fm_supervision_host_quiesce "$STATE"; then
    echo "error: supervision host or its branch grant is still active" >&2
    return 1
  fi
  out=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-watch-arm.sh" --stop 2>&1) || rc=$?
  [ -z "$out" ] || printf '%s\n' "$out"
  [ "$rc" -eq 0 ]
}

# Called with the claim lock held. An explicit id is the waiting session's
# identity and must be bound to its incoming pid.
publish_lock_session() {  # <anchor-pid> [<id>]
  local pid=$1 id=${2-} tmp record
  if [ "$#" -eq 1 ]; then
    id=$(fm_session_lock_trusted_session_id 2>/dev/null || true)
  fi
  if [ -z "$id" ] || [ "$id" = "-" ]; then
    if [ -e "$LOCK_SESSION" ] || [ -L "$LOCK_SESSION" ]; then
      remember_lock_session || return 1
      rm -f "$LOCK_SESSION" 2>/dev/null || return 1
    fi
    return 0
  fi
  record=$id
  if [ "$#" -eq 2 ]; then
    printf -v record '%s\npid=%s' "$id" "$pid"
  fi
  if [ -f "$LOCK_SESSION" ] && [ ! -L "$LOCK_SESSION" ]; then
    if [ "$#" -eq 1 ] && [ "$(fm_session_lock_recorded_session_id "$STATE" "$pid")" = "$id" ]; then
      return 0
    fi
    [ "$(cat "$LOCK_SESSION" 2>/dev/null)" != "$record" ] || return 0
  fi
  if [ -e "$LOCK_SESSION" ] && [ ! -f "$LOCK_SESSION" ] && [ ! -L "$LOCK_SESSION" ]; then
    return 1
  fi
  remember_lock_session || return 1
  tmp=$(mktemp "$STATE/.lock-session.XXXXXX" 2>/dev/null) || return 1
  if ! { printf '%s\n' "$record" > "$tmp" && mv -f "$tmp" "$LOCK_SESSION"; } 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null
    return 1
  fi
}

publish_lock_session_or_die() {
  publish_lock_session "$@" && return 0
  echo "error: cannot record the session identity beside the lock; operate read-only until resolved" >&2
  exit 1
}

ATTEND_PID=
ATTEND_SESSION=
ATTEND_IDENTITY=
ATTEND_WAIT_PID=
ATTEND_WAIT_IDENTITY=
read_attend() {  # <name>
  local file=$ATTEND_DIR/$1 line key val
  ATTEND_PID=
  ATTEND_SESSION=
  ATTEND_IDENTITY=
  ATTEND_WAIT_PID=
  ATTEND_WAIT_IDENTITY=
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    key=${line%%=*}
    val=${line#*=}
    case "$key" in
      pid) ATTEND_PID=$val ;;
      session) ATTEND_SESSION=$val ;;
      identity) ATTEND_IDENTITY=$val ;;
      wait_pid) ATTEND_WAIT_PID=$val ;;
      wait_identity) ATTEND_WAIT_IDENTITY=$val ;;
    esac
  done < "$file"
  [ -n "$ATTEND_PID" ] && [ -n "$ATTEND_SESSION" ] && [ -n "$ATTEND_IDENTITY" ]
}

waiter_running() {
  [ -n "$ATTEND_WAIT_IDENTITY" ] && fm_pid_alive "$ATTEND_WAIT_PID" \
    && [ "$(fm_pid_identity "$ATTEND_WAIT_PID" 2>/dev/null)" = "$ATTEND_WAIT_IDENTITY" ]
}

waiter_ok() {
  local current pids
  fm_session_pid_valid "$ATTEND_PID" || return 1
  [ "$ATTEND_PID" != "$me" ] || return 1
  pids=$(fm_harness_ancestry_pids) || return 1
  if fm_harness_pid_listed "$ATTEND_PID" "$pids"; then
    return 1
  fi
  fm_harness_pid_alive "$ATTEND_PID" || return 1
  current=$(fm_session_pid_identity "$ATTEND_PID" 2>/dev/null) || return 1
  [ "$current" = "$ATTEND_IDENTITY" ] && waiter_running
}

# Return 0 when written, 2 when a live wait already holds the name.
write_attend() {  # <name>
  local name=$1 identity session file tmp wait_identity
  identity=$(fm_session_pid_identity "$me") || return 1
  wait_identity=$(fm_pid_identity "$ATTEND_PROCESS") || return 1
  session=$(fm_session_lock_trusted_session_id 2>/dev/null || true)
  [ -n "$session" ] || session=-
  case "$identity" in *$'\n'*|*$'\r'*) return 1 ;; esac
  case "$session" in *$'\n'*|*$'\r'*) return 1 ;; esac
  if [ -L "$ATTEND_DIR" ]; then
    return 1
  fi
  mkdir -p "$ATTEND_DIR" || return 1
  file=$ATTEND_DIR/$name
  if [ -L "$file" ] || { [ -e "$file" ] && [ ! -f "$file" ]; }; then
    return 1
  fi
  if read_attend "$name" && waiter_running; then
    return 2
  fi
  tmp=$(mktemp "$ATTEND_DIR/.tmp.XXXXXX") || return 1
  if ! {
    printf 'pid=%s\n' "$me"
    printf 'session=%s\n' "$session"
    printf 'identity=%s\nwait_pid=%s\nwait_identity=%s\n' "$identity" "$ATTEND_PROCESS" "$wait_identity"
  } > "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  ATTEND_FILE=$file
  mv -f "$tmp" "$file"
}


do_attend() {
  local name=$1 old rc
  attend_name_ok "$name" || {
    echo "error: invalid attend name" >&2
    exit 2
  }
  hold_claim
  if fm_session_lock_owned_by_self "$STATE"; then
    echo "error: this session already holds the helm" >&2
    exit 1
  fi
  write_attend "$name"
  rc=$?
  release_claim_lock
  if [ "$rc" -eq 2 ]; then
    echo "error: that name is already a live waiting session" >&2
    exit 1
  fi
  if [ "$rc" -ne 0 ]; then
    echo "error: cannot register this session as waiting" >&2
    exit 1
  fi
  while true; do
    old=$(cat "$LOCK" 2>/dev/null || true)
    if [ "$old" = "$me" ]; then
      exit 0
    fi
    if ! fm_session_lock_pid_blocks_reclaim "$old"; then
      echo "error: no live holder to transfer the helm" >&2
      exit 1
    fi
    sleep 0.2
  done
}

finish_handover() {
  if [ -z "$HANDOVER_PID" ] || [ "$(cat "$LOCK" 2>/dev/null)" != "$HANDOVER_PID" ]; then
    return 1
  fi
  HANDOVER_NEEDS_REARM=0
  commit_lock_session
  echo "handed helm to $HANDOVER_NAME pid $HANDOVER_PID"
  return 0
}

stage_handover_leases() {
  HANDOVER_LEASE_STAGE=$(mktemp -d "$STATE/.lease-handover.XXXXXX") || return 1
  mkdir "$HANDOVER_LEASE_STAGE/new" || return 1
  fm_lease_rekey_holder "$1" "$2" "$HANDOVER_LEASE_STAGE"
}

replace_handover_leases() {
  local next
  for next in "$HANDOVER_LEASE_STAGE"/new/.lease-*; do
    [ -f "$next" ] || continue
    mv -f -- "$next" "$STATE/${next##*/}" || return 1
  done
}

restore_handover_leases() {
  local prior rc=0
  for prior in "$HANDOVER_LEASE_STAGE"/.lease-*; do
    [ -f "$prior" ] || continue
    [ -f "$HANDOVER_LEASE_STAGE/new/${prior##*/}" ] && continue
    mv -f -- "$prior" "$STATE/${prior##*/}" || rc=1
  done
  return "$rc"
}

do_handover_to() {  # <name>
  local name=$1 old
  attend_name_ok "$name" || {
    echo "error: invalid attend name" >&2
    exit 2
  }
  hold_claim
  if [ ! -f "$LOCK" ] || [ -L "$LOCK" ] || ! fm_session_lock_owned_by_self "$STATE"; then
    echo "error: this session does not hold the helm" >&2
    exit 1
  fi
  old=$(cat "$LOCK" 2>/dev/null) || exit 1
  if ! read_attend "$name"; then
    echo "error: no session is waiting under that name" >&2
    exit 1
  fi
  if [ "$ATTEND_PID" = "$old" ] || ! waiter_ok; then
    echo "error: the session waiting under that name is not a live harness with an active wait" >&2
    exit 1
  fi
  if ! fm_lock_acquire_wait_max "$AUTOARM_LOCK" "$LEASE_LOCK_WAIT"; then
    echo "error: cannot lock Claude supervision; the helm is unchanged" >&2
    exit 1
  fi
  AUTOARM_LOCK_HELD=1
  fm_autoarm_retire "$STATE" || exit 1
  HANDOVER_NEEDS_REARM=1
  if ! stop_home_supervision; then
    exit 1
  fi
  if ! fm_lock_acquire_wait_max "$LEASE_LOCK" "$LEASE_LOCK_WAIT"; then
    echo "error: cannot lock task leases; the helm is unchanged" >&2
    exit 1
  fi
  LEASE_LOCK_HELD=1
  if ! stage_handover_leases "$old" "$ATTEND_PID"; then
    echo "error: cannot stage task leases; the helm is unchanged" >&2
    exit 1
  fi
  if ! publish_lock_session "$ATTEND_PID" "$ATTEND_SESSION"; then
    echo "error: cannot record the waiting session beside the lock; the helm is unchanged" >&2
    exit 1
  fi
  HANDOVER_TMP=$(mktemp "$STATE/.lock.new.XXXXXX") || exit 1
  printf '%s\n' "$ATTEND_PID" > "$HANDOVER_TMP" || exit 1
  if ! replace_handover_leases; then
    echo "error: cannot transfer task leases; the helm is unchanged" >&2
    exit 1
  fi
  if ! read_attend "$name" || ! waiter_ok; then
    echo "error: the session is no longer waiting; the helm is unchanged" >&2
    exit 1
  fi
  HANDOVER_PID=$ATTEND_PID
  HANDOVER_NAME=$name
  if ! mv -f "$HANDOVER_TMP" "$LOCK"; then
    echo "error: cannot replace the session lock" >&2
    exit 1
  fi
  exit 0
}

# This session already holds the lock, recorded as pid $1. Line 1 stays exactly
# as recorded while that pid is alive and in this session's ancestry; only the
# sidecar is refreshed, under the claim lock, so a /clear re-key inside the same
# process replaces the old id. A live line 1 outside the ancestry is re-anchored
# as the header describes: REANCHOR records it and the caller keeps both locks
# for the guarded write below.
# A same-session confirmation waits for the claim lock so the sidecar refresh
# completes. After the wait, the lock is re-read and the sidecar is refreshed
# only when this session still owns it; otherwise the claim lock is released
# and the caller continues with the ordinary live-owner or reclaim path. The
# prior-session-sweep-is-finishing refusal is a takeover rule and does not
# apply here.
confirm_own_lock() {
  local recorded pids waited=0
  if [ "$CLAIM_LOCK_HELD" -ne 1 ]; then
    fm_lock_acquire_wait "$CLAIM_LOCK" --refuse-unreapable || exit 1
    CLAIM_LOCK_HELD=1
    waited=1
  fi
  recorded=$(cat "$LOCK" 2>/dev/null || true)
  if [ "$recorded" = "$me" ] || fm_session_lock_owned_by_self "$STATE"; then
    if [ "$recorded" != "$me" ] && pids=$(fm_harness_ancestry_pids) \
      && ! fm_harness_pid_listed "$recorded" "$pids" \
      && fm_lock_acquire_wait_max "$LEASE_LOCK" "$LEASE_LOCK_WAIT"; then
      LEASE_LOCK_HELD=1
      REANCHOR=$recorded
      return 0
    fi
    publish_lock_session_or_die "$recorded"
    commit_lock_session
    release_claim_lock
    echo "lock acquired: harness pid $recorded"
    exit 0
  fi
  if [ "$waited" -eq 1 ]; then
    release_claim_lock
  fi
  return 1
}

refuse_live_owner() {  # <recorded-pid>
  local recorded
  if recorded=$(fm_session_lock_recorded_session_id "$STATE" "$1"); then
    echo "error: another live firstmate session holds the lock (pid $1, session $recorded); operate read-only until resolved" >&2
  else
    echo "error: another live firstmate session holds the lock (pid $1); operate read-only until resolved" >&2
  fi
  exit 1
}

ATTEND_NAME=${2:-}
case "$LOCK_MODE" in
  attend) do_attend "$ATTEND_NAME" ;;
  handover) do_handover_to "$3" ;;
esac

if [ -f "$LOCK" ] && [ ! -L "$LOCK" ]; then
  old=$(cat "$LOCK" 2>/dev/null || true)
  if [ "$old" = "$me" ] || fm_session_lock_owned_by_self "$STATE"; then
    confirm_own_lock
    old=$(cat "$LOCK" 2>/dev/null || true)
  fi
  if [ -z "$REANCHOR" ] && fm_session_lock_pid_blocks_reclaim "$old"; then
    refuse_live_owner "$old"
  fi
fi

if [ "$CLAIM_LOCK_HELD" -ne 1 ]; then
  if ! fm_lock_try_acquire "$CLAIM_LOCK"; then
    sweep_pid=$(sed -n 's/^pid=//p' "$STATE/.startup-network.status" 2>/dev/null | tail -1)
    if [ -n "${FM_LOCK_HELD_PID:-}" ] && [ "$FM_LOCK_HELD_PID" = "$sweep_pid" ]; then
      echo "error: the prior session's bounded startup sweep is finishing; operate read-only until it releases the fleet lock" >&2
      exit 1
    fi
    fm_lock_acquire_wait "$CLAIM_LOCK" --refuse-unreapable || exit 1
  fi
  CLAIM_LOCK_HELD=1
fi

if [ -e "$LOCK" ] || [ -L "$LOCK" ]; then
  if [ ! -f "$LOCK" ] || [ -L "$LOCK" ]; then
    echo "error: session lock is not a regular file; operate read-only until resolved" >&2
    exit 1
  fi
  old=$(cat "$LOCK" 2>/dev/null) || {
    echo "error: session lock is unreadable; operate read-only until resolved" >&2
    exit 1
  }
  # A re-anchor decided above has held the claim lock since, so line 1 is the
  # pid it recorded and needs no second verdict.
  if [ -z "$REANCHOR" ] && [ "$old" != "$me" ] && fm_session_lock_pid_blocks_reclaim "$old"; then
    fm_session_lock_owned_by_self "$STATE" && confirm_own_lock
    if [ -z "$REANCHOR" ]; then
      refuse_live_owner "$old"
    fi
  fi
fi
# The sidecar goes first: a fresh pid beside a previous session's id would let
# that session's resume own this lock. If the sidecar changes before line 1 is
# written, a failure restores the previous sidecar. If line 1 is written but
# not yet verified, a failure removes the sidecar and leaves the lock
# ancestry-only. After line 1 verifies as this session's anchor, a later
# signal leaves the published pair in place, except on the re-anchor path:
# there a HUP, INT, or TERM during the lease move or the bounded
# .claude-autoarm.lock wait, before commit_lock_session, still runs
# restore_uncommitted_lock_session with phase 2 and removes the sidecar.
publish_lock_session_or_die "$me"
if [ -f "$LOCK" ]; then
  LOCK_LINE_PRE=$(mktemp "$STATE/.lock.pre.XXXXXX") || {
    echo "error: cannot write session lock; operate read-only until resolved" >&2
    exit 1
  }
  if ! cp "$LOCK" "$LOCK_LINE_PRE" 2>/dev/null; then
    echo "error: cannot write session lock; operate read-only until resolved" >&2
    exit 1
  fi
fi
LOCK_SESSION_PHASE=2
if ! { printf '%s\n' "$me" > "$LOCK"; } 2>/dev/null; then
  lock_unchanged=0
  if [ -n "$LOCK_LINE_PRE" ] && cmp -s "$LOCK_LINE_PRE" "$LOCK"; then
    lock_unchanged=1
  elif [ -z "$LOCK_LINE_PRE" ] && [ ! -e "$LOCK" ] && [ ! -L "$LOCK" ]; then
    lock_unchanged=1
  fi
  if [ "$lock_unchanged" -eq 1 ]; then
    if [ "$LOCK_SESSION_KIND" -ne 0 ]; then
      LOCK_SESSION_PHASE=1
    else
      LOCK_SESSION_PHASE=0
    fi
  fi
  echo "error: cannot write session lock; operate read-only until resolved" >&2
  exit 1
fi
written=$(cat "$LOCK" 2>/dev/null) || {
  echo "error: cannot verify session lock ownership; operate read-only until resolved" >&2
  exit 1
}
if [ ! -f "$LOCK" ] || [ -L "$LOCK" ] || [ "$written" != "$me" ]; then
  echo "error: session lock ownership verification failed; operate read-only until resolved" >&2
  exit 1
fi
if [ -n "$REANCHOR" ] && ! fm_lease_rekey_holder "$REANCHOR" "$me"; then
  echo "warning: a task lease recorded against pid $REANCHOR could not be moved to pid $me, so it reads as stale" >&2
fi
if [ -n "$REANCHOR" ] && fm_autoarm_ledger_read "$STATE" && [ "$FM_AUTOARM_SESSION" = "$REANCHOR" ]; then
  if fm_lock_acquire_wait_max "$AUTOARM_LOCK" "$LEASE_LOCK_WAIT"; then
    AUTOARM_LOCK_HELD=1
  fi
  if [ "$AUTOARM_LOCK_HELD" -ne 1 ] || ! fm_autoarm_rekey_session "$STATE" "$REANCHOR" "$me"; then
    echo "warning: the Claude auto-arm rewake recorded against pid $REANCHOR could not be moved to pid $me, so a mid-turn guard can report supervision off until the next Stop" >&2
  fi
  release_autoarm_lock
fi
commit_lock_session
release_lease_lock
release_claim_lock
echo "lock acquired: harness pid $me"
