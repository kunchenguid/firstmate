#!/usr/bin/env bash
# Acquire or inspect the per-home firstmate session lock.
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
# and left byte-identical when it already names that id. A same-session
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
# Each acquisition also records the owner's process start time in
# state/.lock-start, so a pid the OS has handed to another process (after a
# reboot, say) reads as gone, both to the reclaim verdict and to the ownership
# test; bin/fm-session-lock-lib.sh (fm_session_lock_pid_reused) owns that
# record's format, the order it is written in relative to line 1, and its
# verdict. A same-session confirmation records only a line 1 in this session's
# harness ancestry, never a live pid it owns through the trusted id alone.
#
# Usage: fm-lock.sh           acquire; exit 1 unless ownership is verified
#        fm-lock.sh status    print holder and liveness; always exits 0.
#                             A held lock is not proof the holder is consuming
#                             wakes. Machine-readable lock fields live on
#                             fm-inbox.sh ready, from the same inspect helper.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
LOCK="$STATE/.lock"
LOCK_SESSION="$STATE/.lock-session"
# The owner's start time beside line 1 (fm_session_lock_pid_reused in
# bin/fm-session-lock-lib.sh), so a pid reused after a reboot reads as gone.
LOCK_START="$STATE/.lock-start"
mkdir -p "$STATE" 2>/dev/null || {
  echo "error: cannot create session-lock state directory $STATE; operate read-only until resolved" >&2
  exit 1
}

# Harness identity (FM_HARNESS_RE, ancestry walk, holder liveness, trusted
# session id, anchor pid) is owned by the shared session-lock lib so the Claude
# Stop auto-arm applies the exact same identity contract.
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# The wake library supplies fm_pid_start_time, which the reused-pid verdict
# needs; status loads it too, so it reports the lock as acquisition judges it.
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

if [ "${1:-}" = "status" ]; then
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
# PHASE 0: committed/none. 1: sidecar mutated, line 1 not written. 2: line 1 written, not verified.
# KIND 0: no backup. 1: restore $LOCK_SESSION_PREV. 2: sidecar was absent.
LOCK_SESSION_PHASE=0
LOCK_SESSION_KIND=0
LOCK_SESSION_PREV="$STATE/.lock-session.prev"
LOCK_LINE_PRE=
# The previous .lock-start, kept while the staged record (stage_lock_start)
# stands beside a line 1 that is not yet written.
LOCK_START_PREV="$STATE/.lock-start.prev"
# 0: nothing staged. 1: staged over the copy in $LOCK_START_PREV. 2: staged
# where there was no record.
LOCK_START_STAGED=0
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
# True when line 1 is still exactly what it was before this acquisition wrote
# it: the copy in $LOCK_LINE_PRE, or absent when there was none.
lock_line_unchanged() {
  if [ -n "$LOCK_LINE_PRE" ]; then
    cmp -s "$LOCK_LINE_PRE" "$LOCK"
  else
    [ ! -e "$LOCK" ] && [ ! -L "$LOCK" ]
  fi
}
# Put the previous .lock-start back when a failed write left line 1 as it was,
# so no line for this pid outlives the attempt; once line 1 has changed the
# staged record is the one that names it, and the copy is dropped. A kill that
# skips this leaves the staged record, which is still true of either line 1.
restore_uncommitted_lock_start() {
  case "$LOCK_START_STAGED" in
    1|2)
      if lock_line_unchanged; then
        if [ "$LOCK_START_STAGED" -eq 1 ]; then
          mv -f "$LOCK_START_PREV" "$LOCK_START" 2>/dev/null || true
        else
          rm -f "$LOCK_START" 2>/dev/null || true
        fi
      fi
      rm -f "$LOCK_START_PREV" 2>/dev/null || true
      ;;
  esac
  LOCK_START_STAGED=0
}
commit_lock_session() {
  LOCK_SESSION_PHASE=0
  LOCK_SESSION_KIND=0
  rm -f "$LOCK_SESSION_PREV" 2>/dev/null || true
}
on_lock_exit() {
  restore_uncommitted_lock_session
  restore_uncommitted_lock_start
  [ -n "$LOCK_LINE_PRE" ] && rm -f "$LOCK_LINE_PRE"
  release_autoarm_lock
  release_lease_lock
  release_claim_lock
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

# Record the trusted session id beside the lock, or remove a sidecar that no
# trusted id backs. Called only while the claim lock is held. A sidecar already
# naming this id is left untouched, so a same-session confirmation keeps it
# byte-identical.
publish_lock_session() {
  local trusted recorded tmp
  if trusted=$(fm_session_lock_trusted_session_id); then
    if recorded=$(fm_session_lock_recorded_session_id "$STATE") && [ "$recorded" = "$trusted" ]; then
      return 0
    fi
    remember_lock_session || return 1
    tmp=$(mktemp "$STATE/.lock-session.XXXXXX" 2>/dev/null) || return 1
    if ! { printf '%s\n' "$trusted" > "$tmp" && mv -f "$tmp" "$LOCK_SESSION"; } 2>/dev/null; then
      rm -f "$tmp" 2>/dev/null
      return 1
    fi
    return 0
  fi
  if [ -e "$LOCK_SESSION" ] || [ -L "$LOCK_SESSION" ]; then
    remember_lock_session || return 1
    rm -f "$LOCK_SESSION" 2>/dev/null || return 1
  fi
  return 0
}

publish_lock_session_or_die() {
  publish_lock_session && return 0
  echo "error: cannot record the session identity beside the lock; operate read-only until resolved" >&2
  exit 1
}

# True when lock line $1 is this session's anchor pid and state/.lock-start does
# not show that pid reused: a stale record of a previous owner with the same
# number is not this session's lock.
lock_names_me() {  # <line-1>
  [ "$1" = "$me" ] && ! fm_session_lock_pid_reused "$STATE" "$1"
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
confirm_own_lock() {  # <recorded-pid>
  local recorded pids waited=0 in_ancestry
  if [ "$CLAIM_LOCK_HELD" -ne 1 ]; then
    fm_lock_acquire_wait "$CLAIM_LOCK" --refuse-unreapable || exit 1
    CLAIM_LOCK_HELD=1
    waited=1
  fi
  recorded=$(cat "$LOCK" 2>/dev/null || true)
  if lock_names_me "$recorded" || fm_session_lock_owned_by_self "$STATE"; then
    in_ancestry=0
    if [ "$recorded" = "$me" ]; then
      in_ancestry=1
    elif pids=$(fm_harness_ancestry_pids); then
      if fm_harness_pid_listed "$recorded" "$pids"; then
        in_ancestry=1
      elif fm_lock_acquire_wait_max "$LEASE_LOCK" "$LEASE_LOCK_WAIT"; then
        LEASE_LOCK_HELD=1
        REANCHOR=$recorded
        return 0
      fi
    fi
    publish_lock_session_or_die
    commit_lock_session
    # Only a pid in this session's ancestry is known to be this session's
    # process; a live pid owned through the trusted id alone may be another.
    [ "$in_ancestry" -eq 1 ] && record_lock_start "$recorded"
    release_claim_lock
    echo "lock acquired: harness pid $recorded"
    exit 0
  fi
  if [ "$waited" -eq 1 ]; then
    release_claim_lock
  fi
  return 1
}

# Record pid $1's start time in $LOCK_START, unless it already holds exactly
# that. Called only while the claim lock is held. A start time that cannot be
# read or written leaves no record, so the pid alone is judged, as before.
record_lock_start() {  # <pid>
  local start tmp
  if ! start=$(fm_pid_start_time "$1"); then
    rm -f "$LOCK_START" 2>/dev/null || true
    return 0
  fi
  [ "$(cat "$LOCK_START" 2>/dev/null)" = "$1 $start" ] && return 0
  tmp=$(mktemp "$STATE/.lock-start.XXXXXX" 2>/dev/null) || { rm -f "$LOCK_START" 2>/dev/null; return 0; }
  if ! { printf '%s %s\n' "$1" "$start" > "$tmp" && mv -f "$tmp" "$LOCK_START"; } 2>/dev/null; then
    rm -f "$tmp" "$LOCK_START" 2>/dev/null
  fi
  return 0
}

# Before line 1 is written: publish a record holding this session's own line
# beside the line of pid $1, the outgoing line 1, when that is another pid, so
# line 1 has its record before and after the write. Called only while the claim
# lock is held. A record that cannot be staged is removed, never left to call
# this session's pid reused; this pid is then judged alone, as before.
stage_lock_start() {  # <outgoing-pid>
  local outgoing=$1 rec start keep='' tmp
  if [ -e "$LOCK_START" ] || [ -L "$LOCK_START" ]; then
    rm -f "$LOCK_START_PREV" 2>/dev/null || true
    if cp -P "$LOCK_START" "$LOCK_START_PREV" 2>/dev/null; then
      LOCK_START_STAGED=1
    else
      LOCK_START_STAGED=0
    fi
    if [ -n "$outgoing" ] && [ "$outgoing" != "$me" ] && [ -f "$LOCK_START" ] && [ ! -L "$LOCK_START" ]; then
      while IFS= read -r rec || [ -n "$rec" ]; do
        [ "${rec%% *}" = "$outgoing" ] && keep="$keep$rec"$'\n'
      done < "$LOCK_START" 2>/dev/null
    fi
  else
    LOCK_START_STAGED=2
  fi
  if start=$(fm_pid_start_time "$me"); then
    keep="$keep$me $start"$'\n'
  fi
  if [ -z "$keep" ]; then
    rm -f "$LOCK_START" 2>/dev/null || true
    return 0
  fi
  if ! tmp=$(mktemp "$STATE/.lock-start.XXXXXX" 2>/dev/null) \
    || ! { printf '%s' "$keep" > "$tmp" && mv -f "$tmp" "$LOCK_START"; } 2>/dev/null; then
    rm -f "${tmp:-}" "$LOCK_START" 2>/dev/null || true
  fi
  return 0
}

refuse_live_owner() {  # <recorded-pid>
  local recorded
  if recorded=$(fm_session_lock_recorded_session_id "$STATE"); then
    echo "error: another live firstmate session holds the lock (pid $1, session $recorded); operate read-only until resolved" >&2
  else
    echo "error: another live firstmate session holds the lock (pid $1); operate read-only until resolved" >&2
  fi
  exit 1
}

if [ -f "$LOCK" ] && [ ! -L "$LOCK" ]; then
  old=$(cat "$LOCK" 2>/dev/null || true)
  if lock_names_me "$old" || fm_session_lock_owned_by_self "$STATE"; then
    confirm_own_lock "$old"
    old=$(cat "$LOCK" 2>/dev/null || true)
  fi
  if [ -z "$REANCHOR" ] && fm_session_lock_pid_blocks_reclaim "$old" "$STATE"; then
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
  if [ -z "$REANCHOR" ] && [ "$old" != "$me" ] && fm_session_lock_pid_blocks_reclaim "$old" "$STATE"; then
    fm_session_lock_owned_by_self "$STATE" && confirm_own_lock "$old"
    old=$(cat "$LOCK" 2>/dev/null || true)
    if [ -z "$REANCHOR" ] && [ "$old" != "$me" ] && fm_session_lock_pid_blocks_reclaim "$old" "$STATE"; then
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
publish_lock_session_or_die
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
# This session's start time is recorded before line 1 names it, beside the
# outgoing owner's, so no interruption leaves line 1 without its record.
stage_lock_start "$( { [ -f "$LOCK" ] && [ ! -L "$LOCK" ] && cat "$LOCK"; } 2>/dev/null || true)"
if ! { printf '%s\n' "$me" > "$LOCK"; } 2>/dev/null; then
  if lock_line_unchanged; then
    if [ "$LOCK_SESSION_KIND" -ne 0 ]; then
      LOCK_SESSION_PHASE=1
    else
      LOCK_SESSION_PHASE=0
    fi
  fi
  echo "error: cannot write session lock; operate read-only until resolved" >&2
  exit 1
fi
# Line 1 now names this session, so the previous record is not restored; the
# outgoing owner's line is dropped by record_lock_start below.
rm -f "$LOCK_START_PREV" 2>/dev/null || true
LOCK_START_STAGED=0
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
record_lock_start "$me"
release_lease_lock
release_claim_lock
echo "lock acquired: harness pid $me"
