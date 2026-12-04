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
# Usage: fm-lock.sh           acquire; exit 1 unless ownership is verified
#        fm-lock.sh status    print holder and liveness; always exits 0.
#                             A held lock is not proof the holder is consuming
#                             wakes. Machine-readable lock fields live on
#                             fm-inbox.sh ready, from the same inspect helper.
#        fm-lock.sh attend NAME
#                             register this session as the waiting helm named
#                             NAME and wait until the helm is its, or until
#                             the holder parks. Then print the session-start
#                             command to run next.
#        fm-lock.sh handover --to NAME
#                             holder only: stop this home's supervision and
#                             retarget the lock at the session waiting as NAME.
#        fm-lock.sh handover --park
#                             holder only: stop this home's supervision and
#                             park so the next different session's acquire,
#                             including session start, takes the helm.
#
# Live handover keeps a single lock line. attend NAME records this session's
# anchor pid, trusted session id (or "-"), and fm_session_pid_identity under
# state/.lock-attend/NAME. handover --to NAME runs only for the recorded
# holder. It refuses a missing, dead, reused, or self registration and leaves
# the lock untouched. On acceptance it stops supervision with
# bin/fm-watch-arm.sh --stop, then writes the waiter's anchor on line 1 and
# the waiter's session id into the sidecar, and moves task leases onto that
# pid the same way a same-session re-anchor does. This process stays open.
# Its later acquire is the ordinary live-owner refusal.
#
# handover --park also runs only for the recorded holder. It stops
# supervision, then publishes state/.lock-yield in the form
# fm_session_lock_yield_active reads, leaving line 1 on this session. An
# active yield is not ownership, so this session's later acquire is refused
# and supervision stands down, while a different session's ordinary acquire
# replaces line 1 and removes the yield. A dead line 1 is still reclaimed by
# that same acquire with no yield special case, and a live harness that has
# not parked is still refused.
#
# A refusal changes nothing. An interruption before the new line 1 or the
# yield file is published leaves the current holder. A named hand that
# published the waiter's pid has exactly that waiter as holder. A park that
# published the yield has exactly the parking pid on line 1 until a different
# session takes it. This script does not read or write the durable wake queue.
# NAME is 1 to 64 characters: a letter or digit, then letters, digits, dots,
# underscores, or dashes.
# The /handover skill is the session-facing procedure for these commands.
#
# Every operational result prints `home: <path>` for the home it acts on.
# That path is FM_HOME when set, otherwise this script's checkout. A linked
# worktree is not an operational home: with FM_HOME and FM_STATE_OVERRIDE
# both unset the command refuses and creates nothing. A secondmate home
# marked with .fm-secondmate-home remains an operational home.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME_SET=0
[ -n "${FM_HOME:-}" ] && FM_HOME_SET=1
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
LOCK="$STATE/.lock"
LOCK_SESSION="$STATE/.lock-session"
YIELD="$STATE/.lock-yield"
ATTEND_DIR="$STATE/.lock-attend"

# Usage exits before any home is created. A linked worktree is refused below,
# still before the state directory exists.
case "${1:-}" in
  -h|--help)
    sed -n '2,/^set -u$/p' "$0" | sed 's/^# \{0,1\}//; $d'
    exit 0
    ;;
  ''|status|attend|handover) ;;
  *)
    echo "error: unknown fm-lock argument: $1" >&2
    echo "usage: fm-lock.sh [status | attend NAME | handover --to NAME | handover --park]" >&2
    exit 2
    ;;
esac

# Harness identity (FM_HARNESS_RE, ancestry walk, holder liveness, trusted
# session id, anchor pid) is owned by the shared session-lock lib so the Claude
# Stop auto-arm applies the exact same identity contract.
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"

if [ "$FM_HOME_SET" -eq 0 ] && [ -z "${FM_STATE_OVERRIDE:-}" ] \
  && fm_session_lock_implicit_worktree "${FM_ROOT_OVERRIDE:-$FM_ROOT}"; then
  echo "error: FM_HOME is unset, so this command would use ${FM_ROOT_OVERRIDE:-$FM_ROOT}, which is a linked worktree and not an operational home. Set FM_HOME to the home this session serves." >&2
  exit 1
fi
mkdir -p "$STATE" 2>/dev/null || {
  echo "error: cannot create session-lock state directory $STATE; operate read-only until resolved" >&2
  exit 1
}

note_home() {
  printf 'home: %s\n' "$FM_HOME"
}

if [ "${1:-}" = "status" ]; then
  note_home
  fm_session_lock_inspect "$STATE"
  case "$FM_LOCK_INSPECT_STATE" in
    free) echo "lock: free" ;;
    unreadable) echo "lock: unreadable" ;;
    held) echo "lock: held by live harness pid $FM_LOCK_INSPECT_PID" ;;
    *) echo "lock: stale (pid $FM_LOCK_INSPECT_PID dead or not a harness)" ;;
  esac
  exit 0
fi

LOCK_MODE=acquire
ATTEND_NAME=
HANDOVER_TARGET=
case "${1:-}" in
  '') LOCK_MODE=acquire ;;
  attend)
    LOCK_MODE=attend
    ATTEND_NAME=${2:-}
    if [ "$#" -ne 2 ]; then
      echo "usage: fm-lock.sh attend NAME" >&2
      exit 2
    fi
    ;;
  handover)
    LOCK_MODE=handover
    case "${2:-}" in
      --to)
        HANDOVER_TARGET=${3:-}
        if [ "$#" -ne 3 ]; then
          echo "usage: fm-lock.sh handover --to NAME" >&2
          exit 2
        fi
        ;;
      --park)
        if [ "$#" -ne 2 ]; then
          echo "usage: fm-lock.sh handover --park" >&2
          exit 2
        fi
        ;;
      *)
        echo "usage: fm-lock.sh handover --to NAME | fm-lock.sh handover --park" >&2
        exit 2
        ;;
    esac
    ;;
  -h|--help)
    sed -n '2,/^set -u$/p' "$0" | sed 's/^# \{0,1\}//; $d'
    exit 0
    ;;
  *)
    echo "error: unknown fm-lock argument: $1" >&2
    echo "usage: fm-lock.sh [status | attend NAME | handover --to NAME | handover --park]" >&2
    exit 2
    ;;
esac

me=$(fm_session_lock_anchor_pid) || {
  note_home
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
note_home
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
# Live holder replaced because it had parked. Lease rekey source, or empty.
TAKEOVER_FROM=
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
  restore_uncommitted_lock_session
  [ -n "$LOCK_LINE_PRE" ] && rm -f "$LOCK_LINE_PRE"
  if [ "$HANDOVER_NEEDS_REARM" -eq 1 ]; then
    echo "error: supervision stopped and the helm did not change; re-arm with bin/fm-watch-arm.sh" >&2
  fi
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

# True when the active yield names this session, by anchor pid or trusted id.
parked_self() {  # <lock-pid>
  local ysession trusted
  fm_session_lock_yield_active "$STATE" "$1" || return 1
  [ "$1" = "$me" ] && return 0
  ysession=$(fm_session_lock_yield_session "$STATE" 2>/dev/null) || return 1
  [ "$ysession" != "-" ] || return 1
  trusted=$(fm_session_lock_trusted_session_id 2>/dev/null) || return 1
  [ "$trusted" = "$ysession" ]
}

# True when a different session may replace a parked live holder.
takeover_allowed() {  # <lock-pid>
  fm_session_lock_yield_active "$STATE" "$1" || return 1
  parked_self "$1" && return 1
  return 0
}

refuse_parked_self() {
  echo "error: this session parked the helm; another session's session start must take it" >&2
  exit 1
}

holder_may_hand() {
  local old
  [ -f "$LOCK" ] && [ ! -L "$LOCK" ] || return 1
  old=$(cat "$LOCK" 2>/dev/null) || return 1
  fm_session_pid_valid "$old" || return 1
  if fm_session_lock_yield_active "$STATE" "$old"; then
    parked_self "$old"
    return
  fi
  [ "$old" = "$me" ] && return 0
  fm_session_lock_owned_by_self "$STATE"
}

stop_home_supervision() {
  local out rc=0
  out=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-watch-arm.sh" --stop 2>&1) || rc=$?
  [ -z "$out" ] || printf '%s\n' "$out"
  [ "$rc" -eq 0 ]
}

publish_yield() {
  local identity session tmp
  identity=$(fm_session_pid_identity "$me") || return 1
  session=$(fm_session_lock_trusted_session_id 2>/dev/null || true)
  [ -n "$session" ] || session=-
  case "$identity" in *$'\n'*|*$'\r'*) return 1 ;; esac
  case "$session" in *$'\n'*|*$'\r'*) return 1 ;; esac
  if [ -L "$YIELD" ] || { [ -e "$YIELD" ] && [ ! -f "$YIELD" ]; }; then
    return 1
  fi
  tmp=$(mktemp "$STATE/.lock-yield.XXXXXX") || return 1
  if ! {
    printf 'pid=%s\n' "$me"
    printf 'session=%s\n' "$session"
    printf 'identity=%s\n' "$identity"
  } > "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  mv -f "$tmp" "$YIELD"
}

# Record session id $1 beside the lock, or remove the sidecar when $1 is "-".
# Caller holds the claim lock. Uses the same phase restore as acquire.
publish_successor_session() {  # <id>
  local id=$1 recorded tmp
  if [ "$id" = "-" ] || [ -z "$id" ]; then
    if [ -e "$LOCK_SESSION" ] || [ -L "$LOCK_SESSION" ]; then
      remember_lock_session || return 1
      rm -f "$LOCK_SESSION" 2>/dev/null || return 1
    fi
    return 0
  fi
  case "$id" in *$'\n'*|*$'\r'*|*' '*) return 1 ;; esac
  if recorded=$(fm_session_lock_recorded_session_id "$STATE") && [ "$recorded" = "$id" ]; then
    return 0
  fi
  remember_lock_session || return 1
  tmp=$(mktemp "$STATE/.lock-session.XXXXXX" 2>/dev/null) || return 1
  if ! { printf '%s\n' "$id" > "$tmp" && mv -f "$tmp" "$LOCK_SESSION"; } 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null
    return 1
  fi
  return 0
}

write_verified_lock_pid() {  # <pid>
  local pid=$1 written
  if ! printf '%s\n' "$pid" > "$LOCK" 2>/dev/null; then
    return 1
  fi
  written=$(cat "$LOCK" 2>/dev/null) || return 1
  [ -f "$LOCK" ] && [ ! -L "$LOCK" ] && [ "$written" = "$pid" ]
}

rekey_leases_from() {  # <old-pid> <new-pid>
  if fm_lock_acquire_wait_max "$LEASE_LOCK" "$LEASE_LOCK_WAIT"; then
    LEASE_LOCK_HELD=1
    if ! fm_lease_rekey_holder "$1" "$2"; then
      echo "warning: a task lease recorded against pid $1 could not be moved to pid $2, so it reads as stale" >&2
    fi
  else
    echo "warning: a task lease recorded against pid $1 could not be moved to pid $2, so it reads as stale" >&2
  fi
  release_lease_lock
}

abort_handover_for_test() {
  if [ "${FM_TEST_SEAM:-}" = 1 ] && [ "${FM_LOCK_HANDOVER_ABORT:-}" = after-stop ]; then
    echo "error: handover aborted before the helm changed" >&2
    exit 1
  fi
}

# ATTEND_PID, ATTEND_SESSION, and ATTEND_IDENTITY are the waiting registration.
ATTEND_PID=
ATTEND_SESSION=
ATTEND_IDENTITY=
read_attend() {  # <name>
  local file=$ATTEND_DIR/$1 line key val
  ATTEND_PID=
  ATTEND_SESSION=
  ATTEND_IDENTITY=
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    key=${line%%=*}
    val=${line#*=}
    case "$key" in
      pid) ATTEND_PID=$val ;;
      session) ATTEND_SESSION=$val ;;
      identity) ATTEND_IDENTITY=$val ;;
    esac
  done < "$file"
  [ -n "$ATTEND_PID" ] && [ -n "$ATTEND_SESSION" ] && [ -n "$ATTEND_IDENTITY" ]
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
  [ "$current" = "$ATTEND_IDENTITY" ]
}

# Return 0 when written, 2 when another live harness already holds the name.
write_attend() {  # <name>
  local name=$1 identity session file tmp epid
  identity=$(fm_session_pid_identity "$me") || return 1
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
  if [ -f "$file" ]; then
    epid=$(sed -n 's/^pid=//p' "$file" | head -n 1)
    if [ -n "$epid" ] && [ "$epid" != "$me" ] && fm_harness_pid_alive "$epid"; then
      return 2
    fi
  fi
  tmp=$(mktemp "$ATTEND_DIR/.tmp.XXXXXX") || return 1
  if ! {
    printf 'pid=%s\n' "$me"
    printf 'session=%s\n' "$session"
    printf 'identity=%s\n' "$identity"
  } > "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  mv -f "$tmp" "$file"
}

do_attend() {
  local old rc spins=0
  attend_name_ok "$ATTEND_NAME" || {
    echo "error: invalid attend name" >&2
    exit 2
  }
  if [ -f "$LOCK" ] && [ ! -L "$LOCK" ]; then
    old=$(cat "$LOCK" 2>/dev/null || true)
    if [ "$old" = "$me" ] || parked_self "$old"; then
      if fm_session_lock_yield_active "$STATE" "$old"; then
        refuse_parked_self
      fi
      echo "error: this session already holds the helm" >&2
      exit 1
    fi
  fi
  hold_claim
  write_attend "$ATTEND_NAME"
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
    if fm_session_lock_owned_by_self "$STATE"; then
      echo "helm is yours (pid $me); run bin/fm-session-start.sh"
      exit 0
    fi
    if [ ! -e "$LOCK" ] && [ ! -L "$LOCK" ]; then
      echo "helm is free; run bin/fm-session-start.sh"
      exit 0
    fi
    old=$(cat "$LOCK" 2>/dev/null || true)
    if fm_session_lock_yield_active "$STATE" "$old" && ! parked_self "$old"; then
      echo "helm is parked; run bin/fm-session-start.sh"
      exit 0
    fi
    spins=$((spins + 1))
    if [ $((spins % 10)) -eq 0 ]; then
      if ! read_attend "$ATTEND_NAME" || [ "$ATTEND_PID" != "$me" ]; then
        echo "error: that name is no longer this session" >&2
        exit 1
      fi
    fi
    sleep 0.2
  done
}

do_handover_park() {
  hold_claim
  if ! holder_may_hand; then
    echo "error: this session does not hold the helm" >&2
    exit 1
  fi
  if ! stop_home_supervision; then
    exit 1
  fi
  HANDOVER_NEEDS_REARM=1
  abort_handover_for_test
  if ! publish_yield; then
    echo "error: cannot park the helm; the lock is unchanged" >&2
    exit 1
  fi
  HANDOVER_NEEDS_REARM=0
  release_claim_lock
  echo "parked: next session start may take the helm (pid $me)"
  exit 0
}

do_handover_to() {  # <name>
  local name=$1 old
  attend_name_ok "$name" || {
    echo "error: invalid attend name" >&2
    exit 2
  }
  hold_claim
  if ! holder_may_hand; then
    echo "error: this session does not hold the helm" >&2
    exit 1
  fi
  old=$(cat "$LOCK" 2>/dev/null || true)
  if ! read_attend "$name"; then
    echo "error: no session is waiting under that name" >&2
    exit 1
  fi
  if ! waiter_ok; then
    echo "error: the session waiting under that name is not a live harness this hand can target" >&2
    exit 1
  fi
  if ! stop_home_supervision; then
    exit 1
  fi
  HANDOVER_NEEDS_REARM=1
  abort_handover_for_test
  if ! publish_successor_session "$ATTEND_SESSION"; then
    echo "error: cannot record the waiting session beside the lock; the helm is unchanged" >&2
    exit 1
  fi
  LOCK_SESSION_PHASE=2
  if ! write_verified_lock_pid "$ATTEND_PID"; then
    if [ "$LOCK_SESSION_KIND" -ne 0 ]; then
      LOCK_SESSION_PHASE=1
    else
      LOCK_SESSION_PHASE=0
    fi
    echo "error: cannot write session lock; operate read-only until resolved" >&2
    exit 1
  fi
  HANDOVER_NEEDS_REARM=0
  if [ -f "$YIELD" ] && [ ! -L "$YIELD" ]; then
    rm -f "$YIELD" 2>/dev/null || true
  fi
  rm -f "$ATTEND_DIR/$name" 2>/dev/null || true
  rekey_leases_from "$old" "$ATTEND_PID"
  commit_lock_session
  release_claim_lock
  echo "handed helm to $name pid $ATTEND_PID"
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
# An active yield is not ownership, so confirmation leaves it for the parked
# refusal or the takeover below. A yield that is no longer active is removed
# here, and a symlink or other non-file is refused rather than followed.
confirm_own_lock() {  # <recorded-pid>
  local recorded pids waited=0
  if [ "$CLAIM_LOCK_HELD" -ne 1 ]; then
    fm_lock_acquire_wait "$CLAIM_LOCK" --refuse-unreapable || exit 1
    CLAIM_LOCK_HELD=1
    waited=1
  fi
  recorded=$(cat "$LOCK" 2>/dev/null || true)
  if fm_session_lock_yield_active "$STATE" "$recorded"; then
    if [ "$waited" -eq 1 ]; then
      release_claim_lock
    fi
    return 1
  fi
  if [ "$recorded" = "$me" ] || fm_session_lock_owned_by_self "$STATE"; then
    if [ "$recorded" != "$me" ] && pids=$(fm_harness_ancestry_pids) \
      && ! fm_harness_pid_listed "$recorded" "$pids" \
      && fm_lock_acquire_wait_max "$LEASE_LOCK" "$LEASE_LOCK_WAIT"; then
      LEASE_LOCK_HELD=1
      REANCHOR=$recorded
      return 0
    fi
    clear_yield_record
    publish_lock_session_or_die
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

# Remove state/.lock-yield when it is a regular file. A symlink or other
# non-file stops the command: removing it could follow the link.
clear_yield_record() {
  if [ ! -e "$YIELD" ] && [ ! -L "$YIELD" ]; then
    return 0
  fi
  if [ -L "$YIELD" ] || [ ! -f "$YIELD" ]; then
    echo "error: helm yield record is not a regular file; operate read-only until resolved" >&2
    exit 1
  fi
  rm -f "$YIELD" 2>/dev/null || {
    echo "error: cannot clear the parked helm record; operate read-only until resolved" >&2
    exit 1
  }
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

case "$LOCK_MODE" in
  attend) do_attend ;;
  handover)
    if [ -n "$HANDOVER_TARGET" ]; then
      do_handover_to "$HANDOVER_TARGET"
    else
      do_handover_park
    fi
    ;;
esac

if [ -f "$LOCK" ] && [ ! -L "$LOCK" ]; then
  old=$(cat "$LOCK" 2>/dev/null || true)
  if parked_self "$old"; then
    refuse_parked_self
  fi
  # A parked helm is taken only under the claim lock, after a fresh read.
  if ! takeover_allowed "$old"; then
    if [ "$old" = "$me" ] || fm_session_lock_owned_by_self "$STATE"; then
      confirm_own_lock "$old"
      old=$(cat "$LOCK" 2>/dev/null || true)
    fi
    if [ -z "$REANCHOR" ] && fm_session_lock_pid_blocks_reclaim "$old"; then
      refuse_live_owner "$old"
    fi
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
  # A parked self is refused even when line 1 is this session's own anchor:
  # rewriting it would clear the park and put this session back at the helm.
  if [ -z "$REANCHOR" ]; then
    if parked_self "$old"; then
      refuse_parked_self
    fi
    if takeover_allowed "$old"; then
      TAKEOVER_FROM=$old
    elif [ "$old" != "$me" ] && fm_session_lock_pid_blocks_reclaim "$old"; then
      fm_session_lock_owned_by_self "$STATE" && confirm_own_lock "$old"
      old=$(cat "$LOCK" 2>/dev/null || true)
      if parked_self "$old"; then
        refuse_parked_self
      fi
      if [ -z "$REANCHOR" ] && takeover_allowed "$old"; then
        TAKEOVER_FROM=$old
      elif [ -z "$REANCHOR" ] && [ "$old" != "$me" ] && fm_session_lock_pid_blocks_reclaim "$old"; then
        refuse_live_owner "$old"
      fi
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
if [ -n "$TAKEOVER_FROM" ] || [ -e "$YIELD" ] || [ -L "$YIELD" ]; then
  clear_yield_record
fi
if [ -n "$TAKEOVER_FROM" ]; then
  rekey_leases_from "$TAKEOVER_FROM" "$me"
fi
commit_lock_session
release_lease_lock
release_claim_lock
echo "lock acquired: harness pid $me"
