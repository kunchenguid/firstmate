#!/usr/bin/env bash
# tests/fm-session-lock-reused-pid.test.sh - a session-lock pid reused by
# another process reads as gone (bin/fm-session-lock-lib.sh,
# fm_session_lock_pid_reused; bin/fm-lock.sh, state/.lock-start).
#
# Line 1 of state/.lock is a bare pid. After a reboot the previous boot's owner
# pid is handed to whatever the new boot starts, often a process of the new
# session's own startup, and judged by the pid alone that process held the
# home's lock against the new session. These cases run real processes named
# claude, so the pid in the lock is genuinely live and harness-shaped, and only
# the recorded start time can tell it is not the process that took the lock.
# shellcheck disable=SC2016 # single quotes are deliberate: the expressions expand inside the fixture child
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-session-lock-reused-pid)

FAKEBIN=$(fm_fakebin "$TMP_ROOT/harness-bin")
ln -s /bin/bash "$FAKEBIN/claude"
CLAUDE_BIN="$FAKEBIN/claude"

STANDINS=()
reap_standins() {
  local pid
  for pid in ${STANDINS[@]+"${STANDINS[@]}"}; do
    # The stand-in's sleep is its child and outlives it unless killed too.
    pkill -P "$pid" 2>/dev/null || true
    kill "$pid" 2>/dev/null || true
  done
}
trap reap_standins EXIT

# A live process whose command name is claude, as a reused pid's would be when
# the new boot's session took it. Its trailing command keeps bash from exec'ing
# sleep in its place, which would rename it.
# Sets STANDIN; called in this shell, never in a command substitution, whose
# read would wait on the stand-in's inherited stdout.
STANDIN=
start_standin() {
  "$CLAUDE_BIN" -c 'sleep 600; exit 0' </dev/null >/dev/null 2>&1 &
  STANDIN=$!
  STANDINS+=("$STANDIN")
}

# Run one library expression with the wake library's start-time reader, as
# bin/fm-inbox.sh ready and bin/fm-lock.sh have it, in a scrubbed environment.
# NO_PROC=1 points every /proc reader at an empty tree, as on a host where
# /proc is unreadable to both the recorder and the checker, so fm_pid_start_time
# falls back to ps lstart.
NO_PROC=
lib_eval() {  # <home> <expression>
  local home=$1 expr=$2 proc_root=
  [ -z "$NO_PROC" ] || { proc_root="$TMP_ROOT/no-proc"; mkdir -p "$proc_root"; }
  env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID FM_HOME="$home" STATE="$home/state" \
    ${proc_root:+FM_PROC_ROOT_OVERRIDE="$proc_root"} \
    FM_ROOT_OVERRIDE="$home" bash -c "
    . \"\$0/bin/fm-wake-lib.sh\"
    . \"\$0/bin/fm-session-lock-lib.sh\"
    $expr
  " "$ROOT"
}

new_home() {  # <name> -> home
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state"
  printf '%s\n' "$home"
}

start_time_of() {  # <home> <pid>
  lib_eval "$1" "fm_pid_start_time $2"
}

# A proc-starttime value for pid $2 that is not its own, as the previous boot's
# owner of a reused pid would have recorded. Fails where this host reads no
# proc-starttime for pid $2: only that form is compared, so a reused pid cannot
# be told from its owner there.
earlier_start_time_of() {  # <home> <pid>
  local live
  live=$(start_time_of "$1" "$2") || return 1
  case "$live" in
    proc-starttime=1) printf '%s\n' 'proc-starttime=2' ;;
    proc-starttime=?*) printf '%s\n' 'proc-starttime=1' ;;
    *) return 1 ;;
  esac
}

# True when this host reads a proc-starttime for a live process; the cases that
# need a reused pid to be detected run only there.
host_has_proc_start_time() {
  case "$(start_time_of "$TMP_ROOT" "$$")" in proc-starttime=?*) return 0 ;; esac
  return 1
}

inspect() {  # <home> -> "<state> <live-harness>"
  lib_eval "$1" 'fm_session_lock_inspect "$STATE"; printf "%s %s\n" "$FM_LOCK_INSPECT_STATE" "$FM_LOCK_INSPECT_LIVE_HARNESS"'
}

blocks() {  # <home> <pid> [state] -> yes|no
  local with=
  [ "${3:-}" = state ] && with=' "$STATE"'
  lib_eval "$1" "if fm_session_lock_pid_blocks_reclaim $2$with; then echo yes; else echo no; fi"
}

test_a_lock_without_a_start_time_is_judged_by_its_pid_as_before() {
  local home pid
  home=$(new_home no-start)
  start_standin; pid=$STANDIN
  printf '%s\n' "$pid" > "$home/state/.lock"
  [ "$(inspect "$home")" = "held true" ] || fail "no-start: inspect said $(inspect "$home")"
  [ "$(blocks "$home" "$pid" state)" = yes ] || fail "no-start: a live harness pid was reclaimable"
  pass "session-lock: a lock with no recorded start time is judged by its pid alone"
}

test_the_owner_with_its_own_start_time_holds_the_lock() {
  local home pid start
  home=$(new_home own-start)
  start_standin; pid=$STANDIN
  start=$(start_time_of "$home" "$pid") || fail "own-start: cannot read the stand-in's start time"
  printf '%s\n' "$pid" > "$home/state/.lock"
  printf '%s %s\n' "$pid" "$start" > "$home/state/.lock-start"
  [ "$(inspect "$home")" = "held true" ] || fail "own-start: inspect said $(inspect "$home")"
  [ "$(blocks "$home" "$pid" state)" = yes ] || fail "own-start: the recorded owner was reclaimable"
  pass "session-lock: the process the start time records holds the lock"
}

test_a_reused_pid_reads_as_stale_and_is_reclaimable() {
  local home pid earlier
  if ! host_has_proc_start_time; then
    pass "session-lock: a reused pid reads as stale (skipped where /proc gives no start time)"
    return 0
  fi
  home=$(new_home reused)
  start_standin; pid=$STANDIN
  earlier=$(earlier_start_time_of "$home" "$pid") || fail "reused: cannot read the stand-in's start time"
  printf '%s\n' "$pid" > "$home/state/.lock"
  # The previous boot's owner had this pid but started at another time.
  printf '%s %s\n' "$pid" "$earlier" > "$home/state/.lock-start"
  [ "$(inspect "$home")" = "stale false" ] || fail "reused: inspect said $(inspect "$home")"
  [ "$(blocks "$home" "$pid" state)" = no ] || fail "reused: a reused pid still blocked reclaim"
  [ "$(blocks "$home" "$pid")" = yes ] || fail "reused: without the state dir the verdict changed"
  pass "session-lock: a live pid with another start time reads as stale and is reclaimable"
}

test_a_start_time_for_another_pid_is_ignored() {
  local home pid
  home=$(new_home other-pid)
  start_standin; pid=$STANDIN
  printf '%s\n' "$pid" > "$home/state/.lock"
  printf '%s %s\n' "$((pid + 1))" 'proc-starttime=1' > "$home/state/.lock-start"
  [ "$(inspect "$home")" = "held true" ] || fail "other-pid: inspect said $(inspect "$home")"
  pass "session-lock: a start time recorded for another pid says nothing of this one"
}

# Without a readable /proc, fm_pid_start_time falls back to ps lstart, a
# wall-clock date that a clock adjustment can change for the same live process.
# Two different lstart values for one pid are not compared: the pid alone
# decides, and the live owner keeps its lock.
test_two_lstart_values_for_one_pid_are_not_compared() {
  local home pid live other
  home=$(new_home lstart-pair)
  start_standin; pid=$STANDIN
  NO_PROC=1
  live=$(start_time_of "$home" "$pid") || fail "lstart-pair: cannot read the stand-in's start time"
  case "$live" in
    proc-starttime=*) fail "lstart-pair: an empty /proc still gave '$live'" ;;
    'Thu Jan  1 00:00:01 1970') other='Thu Jan  1 00:00:02 1970' ;;
    *) other='Thu Jan  1 00:00:01 1970' ;;
  esac
  printf '%s\n' "$pid" > "$home/state/.lock"
  # The owner recorded its own lstart; the clock has since moved it.
  printf '%s %s\n' "$pid" "$other" > "$home/state/.lock-start"
  [ "$(inspect "$home")" = "held true" ] || fail "lstart-pair: inspect said $(inspect "$home")"
  [ "$(blocks "$home" "$pid" state)" = yes ] || fail "lstart-pair: a live owner read as a reused pid"
  NO_PROC=
  pass "session-lock: two lstart values for one pid are not compared, so the pid alone decides"
}

# A recorder and a checker with different views of /proc (hidepid, another
# user) can hold the same live owner's start time in two forms. A mixed pair is
# not compared either.
test_a_start_time_in_the_other_format_is_not_compared() {
  local home pid
  home=$(new_home mixed-format)
  start_standin; pid=$STANDIN
  printf '%s\n' "$pid" > "$home/state/.lock"
  if host_has_proc_start_time; then
    printf '%s %s\n' "$pid" 'Thu Jan  1 00:00:01 1970' > "$home/state/.lock-start"
    [ "$(inspect "$home")" = "held true" ] || fail "mixed-format: inspect said $(inspect "$home") for an lstart record"
    [ "$(blocks "$home" "$pid" state)" = yes ] || fail "mixed-format: a live owner with an lstart record read as reused"
  fi
  # A proc-starttime record checked where the live value is an lstart date.
  printf '%s %s\n' "$pid" 'proc-starttime=1' > "$home/state/.lock-start"
  NO_PROC=1
  [ "$(inspect "$home")" = "held true" ] || fail "mixed-format: inspect said $(inspect "$home") without /proc"
  [ "$(blocks "$home" "$pid" state)" = yes ] || fail "mixed-format: a live owner read as reused without /proc"
  NO_PROC=
  pass "session-lock: a start time in the other format is not compared, so the pid alone decides"
}

# The 2026-11-29 reboot: state/.lock still named the previous boot's owner, and
# a live claude-named process had that pid in the new boot. A new session's
# fm-lock.sh takes the lock over it and records its own start time.
test_fm_lock_takes_the_lock_over_a_reused_pid_and_records_its_start() {
  local home pid out rc session_pid earlier
  if ! host_has_proc_start_time; then
    pass "fm-lock: takes the lock over a reused pid (skipped where /proc gives no start time)"
    return 0
  fi
  home=$(new_home fm-lock)
  start_standin; pid=$STANDIN
  printf '%s\n' "$pid" > "$home/state/.lock"
  printf '%s\n' S-old > "$home/state/.lock-session"
  earlier=$(earlier_start_time_of "$home" "$pid") || fail "fm-lock: cannot read the stand-in's start time"
  printf '%s %s\n' "$pid" "$earlier" > "$home/state/.lock-start"
  out=$(env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    "$CLAUDE_BIN" -c 'printf "%s\n" "$$" > "$FM_HOME/session-pid"
CLAUDE_CODE_SESSION_ID=S-new CLAUDE_PID=$$ "$0" 2>&1; rc=$?; exit $rc' "$ROOT/bin/fm-lock.sh")
  rc=$?
  session_pid=$(cat "$home/session-pid")
  [ "$rc" -eq 0 ] || fail "fm-lock: refused a reused pid ($rc): $out"
  [ "$(cat "$home/state/.lock")" = "$session_pid" ] || fail "fm-lock: line 1 is $(cat "$home/state/.lock"), not $session_pid"
  [ "$(cat "$home/state/.lock-session")" = S-new ] || fail "fm-lock: sidecar is $(cat "$home/state/.lock-session")"
  case "$(cat "$home/state/.lock-start")" in
    "$session_pid "?*) ;;
    *) fail "fm-lock: .lock-start is '$(cat "$home/state/.lock-start")', not the new owner's" ;;
  esac

  # Without the start time the same live pid is refused, as before the record.
  home=$(new_home fm-lock-no-start)
  printf '%s\n' "$pid" > "$home/state/.lock"
  out=$(env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    "$CLAUDE_BIN" -c 'CLAUDE_CODE_SESSION_ID=S-new CLAUDE_PID=$$ "$0" 2>&1; rc=$?; exit $rc' "$ROOT/bin/fm-lock.sh")
  rc=$?
  [ "$rc" -eq 1 ] || fail "fm-lock-no-start: took a lock a live harness pid holds ($rc): $out"
  case "$out" in *"another live firstmate session holds the lock (pid $pid)"*) ;; *) fail "fm-lock-no-start: $out" ;; esac
  pass "fm-lock: takes the lock over a reused pid and records its own start time"
}

# Acquisition stages its own start time in .lock-start before it writes line 1.
# When that write fails and leaves .lock as it was, the previous record is put
# back exactly: the reused pid in line 1 stays reclaimable once the write is
# possible again, and no line for the failed session is left behind. A
# read-only .lock in a writable state dir is that failure.
test_fm_lock_keeps_the_start_time_when_it_cannot_write_the_lock() {
  local home pid out rc record earlier
  if ! host_has_proc_start_time; then
    pass "fm-lock: a failed write keeps the previous start time (skipped where /proc gives no start time)"
    return 0
  fi
  home=$(new_home write-fails)
  if [ "$(id -u)" = 0 ]; then
    pass "fm-lock: a failed write keeps the previous start time (skipped as root)"
    return 0
  fi
  start_standin; pid=$STANDIN
  printf '%s\n' "$pid" > "$home/state/.lock"
  printf '%s\n' S-old > "$home/state/.lock-session"
  earlier=$(earlier_start_time_of "$home" "$pid") || fail "write-fails: cannot read the stand-in's start time"
  record="$pid $earlier"
  printf '%s\n' "$record" > "$home/state/.lock-start"
  chmod 444 "$home/state/.lock"
  out=$(env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    "$CLAUDE_BIN" -c 'CLAUDE_CODE_SESSION_ID=S-new CLAUDE_PID=$$ "$0" 2>&1; rc=$?; exit $rc' "$ROOT/bin/fm-lock.sh")
  rc=$?
  chmod 644 "$home/state/.lock"
  [ "$rc" -eq 1 ] || fail "write-fails: wrote a read-only lock ($rc): $out"
  case "$out" in *"cannot write session lock"*) ;; *) fail "write-fails: $out" ;; esac
  [ "$(cat "$home/state/.lock")" = "$pid" ] || fail "write-fails: line 1 is $(cat "$home/state/.lock")"
  [ "$(cat "$home/state/.lock-start" 2>/dev/null)" = "$record" ] \
    || fail "write-fails: .lock-start is '$(cat "$home/state/.lock-start" 2>/dev/null)', not '$record'"
  [ "$(cat "$home/state/.lock-session")" = S-old ] || fail "write-fails: sidecar is $(cat "$home/state/.lock-session")"
  set -- "$home/state"/.lock-start.*
  [ ! -e "$1" ] || fail "write-fails: left $*"

  # With the write possible again, the reused pid is still reclaimable.
  out=$(env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    "$CLAUDE_BIN" -c 'CLAUDE_CODE_SESSION_ID=S-new CLAUDE_PID=$$ "$0" 2>&1; rc=$?; exit $rc' "$ROOT/bin/fm-lock.sh")
  rc=$?
  [ "$rc" -eq 0 ] || fail "write-fixed: refused the reused pid after the write failure ($rc): $out"
  pass "fm-lock: a failed write keeps the previous start time, so the reused pid stays reclaimable"
}

# fm-lock.sh status reads the lock through the same verdict as acquisition, so
# a reused pid that acquisition would reclaim is reported stale, not held.
test_fm_lock_status_reports_a_reused_pid_as_stale() {
  local home pid start out earlier
  if ! host_has_proc_start_time; then
    pass "fm-lock status: reports a reused pid as stale (skipped where /proc gives no start time)"
    return 0
  fi
  home=$(new_home status-reused)
  start_standin; pid=$STANDIN
  printf '%s\n' "$pid" > "$home/state/.lock"
  earlier=$(earlier_start_time_of "$home" "$pid") || fail "status-reused: cannot read the stand-in's start time"
  printf '%s %s\n' "$pid" "$earlier" > "$home/state/.lock-start"
  out=$(env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    "$ROOT/bin/fm-lock.sh" status 2>&1)
  [ "$out" = "lock: stale (pid $pid dead, reused, or not a harness)" ] || fail "status-reused: $out"

  # The recorded owner itself still reads as held.
  start=$(start_time_of "$home" "$pid") || fail "status-reused: cannot read the stand-in's start time"
  printf '%s %s\n' "$pid" "$start" > "$home/state/.lock-start"
  out=$(env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    "$ROOT/bin/fm-lock.sh" status 2>&1)
  [ "$out" = "lock: held by live harness pid $pid" ] || fail "status-owner: $out"
  pass "fm-lock status: reports a reused pid as stale and the recorded owner as held"
}

# After a reboot the new session's own harness can be handed the previous
# owner's pid. Line 1 then lists a pid in this session's ancestry, but the
# record shows it is not the process that took the lock, so the session does
# not read the lock as already its own (the Stop auto-arm and turn-end guards
# ask exactly this), and fm-lock.sh takes it over, recording its own start time.
test_a_stale_record_of_this_sessions_own_pid_is_not_its_lock() {
  local home out rc session_pid
  if ! host_has_proc_start_time; then
    pass "session-lock: a stale record of this session's own pid is not its lock (skipped where /proc gives no start time)"
    return 0
  fi
  home=$(new_home own-pid-reused)
  printf '%s\n' S-old > "$home/state/.lock-session"
  out=$(env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID FM_HOME="$home" STATE="$home/state" \
    FM_STATE_OVERRIDE="$home/state" FM_ROOT_OVERRIDE="$home" \
    "$CLAUDE_BIN" -c '
      . "$0/bin/fm-wake-lib.sh"
      printf "%s\n" "$$" > "$FM_HOME/session-pid"
      fm_pid_start_time "$$" > "$FM_HOME/session-start"
      case "$(cat "$FM_HOME/session-start")" in proc-starttime=1) earlier=2 ;; *) earlier=1 ;; esac
      printf "%s\n" "$$" > "$STATE/.lock"
      printf "%s proc-starttime=%s\n" "$$" "$earlier" > "$STATE/.lock-start"
      if bash -c ". \"\$0/bin/fm-wake-lib.sh\"; . \"\$0/bin/fm-session-lock-lib.sh\"; fm_session_lock_owned_by_self \"\$STATE\"" "$0"; then
        echo owned
      else
        echo not-owned
      fi
      "$0/bin/fm-lock.sh" > "$FM_HOME/lock.out" 2>&1
      printf "%s\n" "$?" > "$FM_HOME/lock.rc"
      exit 0' "$ROOT")
  rc=$(cat "$home/lock.rc")
  session_pid=$(cat "$home/session-pid")
  [ "$out" = not-owned ] || fail "own-pid-reused: the session read a stale owner's record of its own pid as its lock ($out)"
  [ "$rc" -eq 0 ] || fail "own-pid-reused: fm-lock refused ($rc): $(cat "$home/lock.out")"
  [ "$(cat "$home/state/.lock")" = "$session_pid" ] || fail "own-pid-reused: line 1 is $(cat "$home/state/.lock")"
  [ "$(cat "$home/state/.lock-start")" = "$session_pid $(cat "$home/session-start")" ] \
    || fail "own-pid-reused: .lock-start is '$(cat "$home/state/.lock-start")'"
  pass "session-lock: a stale record of this session's own pid is not its lock, and fm-lock takes it over"
}

# An acquisition killed after it wrote line 1 must not leave line 1 without
# its start record, or that one lock is judged by its pid alone and a reboot
# that reuses the pid pins it again. A same-session re-anchor waits for the
# Claude auto-arm lock after line 1 is written, so holding that lock stops the
# acquisition there to be killed, as a crash or an OOM kill would.
test_fm_lock_killed_after_line_1_leaves_line_1_its_start_record() {
  local home holder front out model_pid lock_pid i=0 start
  if ! host_has_proc_start_time; then
    pass "fm-lock: a killed acquisition leaves line 1 its start record (skipped where /proc gives no start time)"
    return 0
  fi
  home=$(new_home killed)
  start_standin; front=$STANDIN
  printf '%s\n' "$front" > "$home/state/.lock"
  printf 'S1\n' > "$home/state/.lock-session"
  printf '%s %s\n' "$front" "$(start_time_of "$home" "$front")" > "$home/state/.lock-start"
  printf 'epoch=7 owner_pid=1 outcome=rewake updated_at=1 session_pid=%s recovery_generation=g1\nidentity-1\n' \
    "$front" > "$home/state/.claude-autoarm-epoch"
  FM_HOME="$home" STATE="$home/state" bash -c '
    . "$0/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$STATE/.claude-autoarm.lock" || exit 1
    : > "$STATE/autoarm-held"
    while [ ! -e "$STATE/stop" ] && [ "$SECONDS" -lt 120 ]; do sleep 0.05; done
    fm_lock_release "$STATE/.claude-autoarm.lock"' "$ROOT" </dev/null >/dev/null 2>&1 &
  holder=$!
  STANDINS+=("$holder")
  while [ ! -e "$home/state/autoarm-held" ] && [ "$i" -lt 200 ]; do sleep 0.05; i=$((i + 1)); done
  [ -e "$home/state/autoarm-held" ] || fail "killed: the auto-arm lock holder never took the lock"
  env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    "$CLAUDE_BIN" -c '
      printf "%s\n" "$$" > "$FM_HOME/model-pid"
      CLAUDE_CODE_SESSION_ID=S1 CLAUDE_PID=$$ "$0" > "$FM_HOME/lock.out" 2>&1 &
      printf "%s\n" "$!" > "$FM_HOME/lock-pid"
      while [ ! -e "$FM_HOME/state/stop" ] && [ "$SECONDS" -lt 120 ]; do sleep 0.05; done
      exit 0' "$ROOT/bin/fm-lock.sh" </dev/null >/dev/null 2>&1 &
  STANDINS+=("$!")
  i=0
  while { [ ! -s "$home/lock-pid" ] || [ ! -s "$home/model-pid" ]; } && [ "$i" -lt 200 ]; do sleep 0.05; i=$((i + 1)); done
  model_pid=$(cat "$home/model-pid")
  lock_pid=$(cat "$home/lock-pid")
  i=0
  while [ "$(cat "$home/state/.lock" 2>/dev/null)" != "$model_pid" ] && [ "$i" -lt 80 ]; do sleep 0.05; i=$((i + 1)); done
  [ "$(cat "$home/state/.lock")" = "$model_pid" ] \
    || fail "killed: fm-lock never wrote line 1 (line 1 $(cat "$home/state/.lock")): $(cat "$home/lock.out")"
  kill -9 "$lock_pid" 2>/dev/null || fail "killed: fm-lock had already exited, so it was not stopped after line 1: $(cat "$home/lock.out")"
  out=$(cat "$home/state/.lock-start" 2>/dev/null)
  # Read before stop: the session process exits once it sees that file.
  start=$(start_time_of "$home" "$model_pid") || fail "killed: cannot read the session's start time"
  : > "$home/state/stop"
  case $'\n'"$out"$'\n' in
    *$'\n'"$model_pid $start"$'\n'*) ;;
    *) fail "killed: line 1 names $model_pid but .lock-start is '$out'" ;;
  esac
  pass "fm-lock: an acquisition killed after line 1 leaves line 1 its start record"
}

fm_test_run \
  test_a_lock_without_a_start_time_is_judged_by_its_pid_as_before \
  test_the_owner_with_its_own_start_time_holds_the_lock \
  test_a_reused_pid_reads_as_stale_and_is_reclaimable \
  test_a_start_time_for_another_pid_is_ignored \
  test_two_lstart_values_for_one_pid_are_not_compared \
  test_a_start_time_in_the_other_format_is_not_compared \
  test_fm_lock_takes_the_lock_over_a_reused_pid_and_records_its_start \
  test_fm_lock_keeps_the_start_time_when_it_cannot_write_the_lock \
  test_fm_lock_status_reports_a_reused_pid_as_stale \
  test_a_stale_record_of_this_sessions_own_pid_is_not_its_lock \
  test_fm_lock_killed_after_line_1_leaves_line_1_its_start_record
