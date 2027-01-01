#!/usr/bin/env bash
# tests/fm-watcher-lock.test.sh - watcher singleton + lock-primitive races +
# PID identity stability + watch-arm liveness + guard warnings. These are
# safety-critical process invariants (a race bug may not reproduce through an
# e2e), so they stay as focused real-process units.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

WATCH="$ROOT/bin/fm-watch.sh"
WATCH_ARM="$ROOT/bin/fm-watch-arm.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"
LIB="${FM_TEST_LOCK_LIB:-$ROOT/bin/fm-wake-lib.sh}"

# An arm only reports its typed failure after wait_for_healthy_successor has
# spent the whole confirmation budget, so cases that wait for that failure must
# outlast the largest production default (30s on MSYS, 10s elsewhere - see
# ARM_CONFIRM_DEFAULT in bin/fm-watch-arm.sh). This is a ceiling spent only when
# an arm genuinely fails to exit; a passing case returns as soon as it does.
ARM_FAIL_EXIT_POLLS=400

TMP_ROOT=$(fm_test_tmproot fm-watcher-lock-tests)

# Execute the actual disposable-checkout guard before any watcher can start.
lab="$TMP_ROOT/marked-lab"
foreign_state="$TMP_ROOT/foreign-state"
checkout="$TMP_ROOT/.no-mistakes/worktrees/guard/bin"
mkdir -p "$lab" "$foreign_state" "$checkout"
. "$ROOT/bin/fm-gate-refuse-lib.sh"
fm_gate_lab_mark "$lab" || fail "could not mark the watcher lab"
cp "$WATCH_ARM" "$ROOT/bin/fm-gate-refuse-lib.sh" "$checkout/"
if env -u FM_GATE_REFUSE_BYPASS -u FM_STATE_OVERRIDE FM_HOME="$lab" STATE="$foreign_state" \
  bash "$checkout/fm-watch-arm.sh" > "$TMP_ROOT/lab-guard.out" 2>&1; then
  fail "disposable watcher accepted an inherited state outside its lab"
fi
grep -q 'refusing to arm from a disposable validation checkout' "$TMP_ROOT/lab-guard.out" \
  || fail "disposable watcher did not reject the relocated state"
[ ! -e "$foreign_state/.watch.lock" ] || fail "disposable watcher touched outside state"
pass "disposable watcher refuses inherited state outside its marked lab"

drain_and_ack() {  # <state>
  local state=$1 err sequence generation
  err="$state/.test-drain.err"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2> "$err" || return 1
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  rm -f "$err"
  [ -n "$sequence" ] && [ -n "$generation" ] || return 1
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" \
    --recovery-generation "$generation"
}

# 'watcher: started' arrives only after the child's whole fork-heavy startup on
# a contended host, so this poll shares the failure-exit ceiling rather than the
# 8s windows below; a passing case still returns as soon as the line lands.
wait_for_started() {  # <output-file>
  local i=0
  while [ "$i" -lt "$ARM_FAIL_EXIT_POLLS" ]; do
    grep -qF 'watcher: started pid=' "$1" 2>/dev/null && return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

test_wait_deadline_reaps_a_stopped_child() {
  # A stopped TERM-resistant child cannot finish graceful cleanup. The helper waited
  # forever after its nominal deadline. An outer process-group deadline keeps
  # this regression finite even if that bug returns.
  python3 - "$ROOT/tests/wake-helpers.sh" <<'PY' || fail "bounded child cleanup regression"
import os
import signal
import subprocess
import sys

script = r'''
. "$1"
bash -c 'trap "" TERM; kill -STOP "$$"; exec sleep 300' &
pid=$!
for i in $(seq 1 100); do
  state=$(ps -p "$pid" -o stat=)
  case "$state" in *T*) break ;; esac
  sleep 0.01
done
case "$state" in *T*) ;; *) kill -KILL "$pid"; exit 23 ;; esac
wait_for_exit "$pid" 2
rc=$?
[ "$rc" = 124 ] || exit 21
! kill -0 "$pid" 2>/dev/null || exit 22
'''
p = subprocess.Popen([os.environ.get("BASH", "bash"), "-c", script, "_", sys.argv[1]],
                     start_new_session=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
try:
    out, err = p.communicate(timeout=15)
except subprocess.TimeoutExpired:
    os.killpg(p.pid, signal.SIGKILL)
    p.communicate()
    raise SystemExit("wait_for_exit hung after its deadline on a stopped child")
if p.returncode or "survived TERM; sending KILL" not in err:
    raise SystemExit(f"cleanup rc={p.returncode}, stdout={out}, stderr={err}")
PY
  pass "wait deadline diagnoses and reaps a stopped test child without hanging"
}

# Preserve the real watcher's trap diagnostics when testing its termination.
# A termination defect should fail this case promptly, not occupy a CI runner
# until the whole job times out and hides every following test.
stop_seed_watcher() {  # <owned-pid> <output-path>
  local pid=$1 out=$2 status=0
  kill -TERM "$pid" 2>/dev/null || true
  wait_for_exit "$pid" 100 || status=$?
  if [ "$status" -eq 124 ]; then
    cat "$out" >&2
    fail "seed watcher survived TERM; see bounded wait/process/trap evidence above"
  fi
  if grep -E 'unexpected EOF|syntax error' "$out" >/dev/null; then
    cat "$out" >&2
    fail "seed watcher emitted a shell parser error during termination"
  fi
}

test_singleton_start() {
  local dir state fakebin out1 out2 pid1 pid2 live i
  dir=$(make_case singleton)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out1="$dir/watch-one.out"
  out2="$dir/watch-two.out"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out1" &
  pid1=$!
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out2" &
  pid2=$!
  fm_test_track_pid "$pid1" "$pid2"
  i=0
  while [ "$i" -lt 50 ]; do
    live=0
    is_live_non_zombie "$pid1" && live=$((live + 1))
    is_live_non_zombie "$pid2" && live=$((live + 1))
    [ "$live" -eq 1 ] && break
    sleep 0.1
    i=$((i + 1))
  done
  [ "$live" -eq 1 ] || fail "expected exactly one live watcher, got $live"
  i=0
  while [ "$i" -lt 50 ] && ! grep -h 'watcher: already running pid ' "$out1" "$out2" >/dev/null 2>&1; do
    sleep 0.02
    i=$((i + 1))
  done
  grep -h 'watcher: already running pid ' "$out1" "$out2" >/dev/null || fail "second watcher did not report existing singleton"
  kill "$pid1" "$pid2" 2>/dev/null || true
  wait "$pid1" 2>/dev/null || true
  wait "$pid2" 2>/dev/null || true
  pass "simultaneous watcher starts leave exactly one live process"
}

test_stale_watch_lock_reclaimed() {
  local dir state fakebin out dead_pid pid live lock_pid i
  dir=$(make_case stale-lock)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  dead_pid=999999
  while kill -0 "$dead_pid" 2>/dev/null; do
    dead_pid=$((dead_pid + 1))
  done
  mkdir "$state/.watch.lock"
  printf '%s\n' "$dead_pid" > "$state/.watch.lock/pid"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  fm_test_track_pid "$pid"
  i=0
  live=0
  lock_pid=
  while [ "$i" -lt 50 ]; do
    live=0
    is_live_non_zombie "$pid" && live=1
    lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
    [ "$live" -eq 1 ] && [ "$lock_pid" != "$dead_pid" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  [ "$live" -eq 1 ] || fail "watcher did not reclaim stale lock and stay alive"
  [ "$lock_pid" != "$dead_pid" ] || fail "stale watch lock pid was not replaced"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  pass "killed watcher stale lock is reclaimed"
}

test_stale_watch_reclaim_rejects_unwritable_downtime_marker() {
  # Public contract: an unpublishable downtime marker is a typed startup
  # failure, not lock contention. A directory deterministically rejects the
  # marker write; an endless retry would exceed the child-exit bound.
  local dir state fakebin out dead_pid pid status=0
  dir=$(make_case stale-lock-marker-directory)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  dead_pid=$(dead_pid)
  mkdir "$state/.watch.lock" "$state/.watcher-down"
  printf '%s\n' "$dead_pid" > "$state/.watch.lock/pid"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_WATCHER_STARTUP_LOCK_BOUND=1 \
    "$WATCH" > "$out" 2>&1 &
  pid=$!
  fm_test_track_pid "$pid"
  wait_for_exit "$pid" 100 || status=$?
  [ "$status" -ne 124 ] || fail "unpublishable downtime marker hung watcher startup"
  [ "$status" -ne 0 ] || fail "unpublishable downtime marker accepted watcher startup"
  grep -F "watcher: FAILED - could not publish downtime marker $state/.watcher-down" "$out" >/dev/null \
    || fail "marker write failure lacked typed marker-path diagnostic: $(cat "$out")"
  [ ! -e "$state/.watch.lock.steal" ] && [ ! -L "$state/.watch.lock.steal" ] \
    || fail "marker write failure retained the steal lock"
  [ ! -e "$state/.watcher-down.lock" ] && [ ! -L "$state/.watcher-down.lock" ] \
    || fail "marker write failure retained the marker lock"
  pass "dead watcher reclaim fails promptly when downtime marker cannot be published"
}

test_live_stale_watch_lock_is_actionable() {
  local dir state fakebin out err status
  dir=$(make_case live-stale-lock)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  err="$dir/watch.err"
  mkdir "$state/.watch.lock"
  printf '%s\n' "$$" > "$state/.watch.lock/pid"
  touch -t 200001010000 "$state/.last-watcher-beat"
  status=0
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=1 FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2> "$err" || status=$?
  [ "$status" -ne 0 ] || fail "watcher silently no-opped behind a live stale holder"
  grep -F 'heartbeat is stale' "$err" >/dev/null || fail "watcher did not explain the stale live lock"
  pass "live watcher lock with stale heartbeat is actionable"
}

test_live_stalled_watch_lock_is_replaced_past_hard_bound() {
  # A live holder whose beacon is stale past the ordinary grace is refused, but
  # a beacon stale past the hard bound evicts that holder (identity-verified
  # TERM) and the arm starts in its place - the deadlock where every re-arm
  # died against a live-but-stalled watcher while nothing polled the home.
  local dir state fakebin out err status holder identity pid i lock_pid
  dir=$(make_case live-stalled-lock)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  err="$dir/watch.err"
  sleep 300 &
  holder=$!
  fm_test_track_pid "$holder"
  identity=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$holder") || fail "could not identify the fake holder"
  mkdir -p "$state/.watch.lock"
  printf '%s\n' "$holder" > "$state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$state/.watch.lock/fm-home"
  printf '%s\n' "$WATCH" > "$state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$state/.watch.lock/pid-identity"
  # Beacon decades old: past the grace, but a bound beyond it -> still refused.
  touch -t 200001010000 "$state/.last-watcher-beat"
  status=0
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=1 FM_WATCHER_STALL_BOUND=9999999999 FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2> "$err" || status=$?
  [ "$status" -ne 0 ] || fail "watcher replaced a holder whose beacon was under the hard bound"
  grep -F 'heartbeat is stale' "$err" >/dev/null || fail "under-bound stale holder lost its refusal"
  is_live_non_zombie "$holder" || fail "under-bound stale holder was signalled"
  # Same holder and beacon, a bound it is past -> evicted and replaced.
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=1 FM_WATCHER_STALL_BOUND=3 FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2> "$err" &
  pid=$!
  fm_test_track_pid "$pid"
  i=0
  lock_pid=
  while [ "$i" -lt 100 ]; do
    lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
    [ "$lock_pid" = "$pid" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  is_live_non_zombie "$pid" || fail "replacement watcher did not stay alive: $(cat "$err")"
  [ "$lock_pid" = "$pid" ] || fail "replacement watcher did not take the lock (holder=$lock_pid)"
  is_live_non_zombie "$holder" && fail "stalled holder survived the eviction"
  # The lock pid is written inside fm_lock_try_acquire; the replacement message
  # is echoed just after, so poll for the message rather than grep once and race
  # the acquire/echo gap.
  i=0
  while [ "$i" -lt 100 ]; do
    grep -E "^watcher: replaced stalled pid $holder \(beacon [0-9]+s past hard bound 3s\)\$" "$out" >/dev/null && break
    sleep 0.1
    i=$((i + 1))
  done
  grep -E "^watcher: replaced stalled pid $holder \(beacon [0-9]+s past hard bound 3s\)\$" "$out" >/dev/null \
    || fail "watcher did not report the replacement: $(cat "$out" "$err")"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  pass "live watcher lock with a beacon past the hard bound is replaced, under it is still refused"
}

# Issue #7801: on a /proc-less host outside UTC, a watcher started before
# fm_pid_identity pinned TZ=UTC0 recorded its lstart in local time, so after the
# update its own identity no longer recomputes. A fresh watcher must replace that
# live holder instead of standing down beside it, and the old watcher must stand
# down on its own (exit 0) without being terminated. <successor-first> 1 pauses
# the old watcher until the successor has delivered its recovery wake and exited,
# so the old watcher then finds no lock holder at all in a state directory that
# was never torn down.
run_legacy_identity_takeover() {  # <case> <successor-first>
  local case_name=$1 successor_first=$2
  local dir state fakebin no_proc old new old_out new_out legacy current i lock_pid old_rc claimed released real_sleep old_poll lock lock_state
  dir=$(make_case "$case_name")
  state="$dir/state"
  fakebin="$dir/fakebin"
  no_proc="$dir/no-proc"
  old_out="$dir/old-watch.out"
  new_out="$dir/new-watch.out"
  mkdir -p "$no_proc"
  old_poll=1
  if [ "$successor_first" -eq 1 ]; then
    # Pause at the terminal poll sleep, after startup and state-lock mutations
    # have completed. Sending STOP from the test then scanning locks races both
    # signal delivery and an in-flight lock publication by the watcher's child.
    # A distinctive poll interval keeps other sleeps and the successor untouched.
    old_poll=17
    real_sleep=$(command -v sleep)
    cat > "$fakebin/sleep" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = 17 ]; then
  kill -STOP "$PPID" || exit 1
  : > "$FM_TEST_WATCH_PAUSED"
  exit 0
fi
exec "$FM_TEST_REAL_SLEEP" "$@"
SH
    chmod +x "$fakebin/sleep"
  fi
  PATH="$fakebin:$PATH" FM_TEST_REAL_SLEEP="${real_sleep:-}" FM_TEST_WATCH_PAUSED="$dir/old.paused" FM_PROC_ROOT_OVERRIDE="$no_proc" TZ=America/Los_Angeles FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=1 FM_POLL="$old_poll" FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$old_out" 2>&1 &
  old=$!
  fm_test_track_pid "$old"
  i=0
  lock_pid=
  current=
  while [ "$i" -lt 100 ] && is_live_non_zombie "$old"; do
    lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
    current=$(cat "$state/.watch.lock/pid-identity" 2>/dev/null || true)
    [ "$lock_pid" = "$old" ] && [ -n "$current" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  [ "$lock_pid" = "$old" ] && [ -n "$current" ] || fail "first watcher did not claim the lock: $(cat "$old_out")"
  legacy=$(COLUMNS=10000 LC_ALL=C TZ=America/Los_Angeles ps -p "$old" -o lstart= -o command= 2>/dev/null | sed 's/^[[:space:]]*//')
  [ -n "$legacy" ] && [ "$legacy" != "$current" ] \
    || fail "the legacy local-time identity does not differ from the UTC identity, so this case would pass vacuously ('$legacy')"
  if [ "$successor_first" -eq 1 ]; then
    i=0
    while [ "$i" -lt 100 ] && [ ! -e "$dir/old.paused" ] && is_live_non_zombie "$old"; do
      sleep 0.1
      i=$((i + 1))
    done
    [ -e "$dir/old.paused" ] \
      || fail "old watcher never reached its lock-free poll sleep: $(cat "$old_out")"
  fi
  # A pre-pin build recorded no start time either, so drop it to leave only the
  # legacy identity as the holder's record.
  rm -f "$state/.watch.lock/pid-start"
  printf '%s\n' "$legacy" > "$state/.watch.lock/pid-identity"
  is_live_non_zombie "$old" || fail "the old holder exited before its successor started, so the replacement would not be exercised: $(cat "$old_out")"
  PATH="$fakebin:$PATH" FM_TEST_REAL_SLEEP="${real_sleep:-}" FM_PROC_ROOT_OVERRIDE="$no_proc" TZ=America/Los_Angeles FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=1 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$new_out" 2>&1 &
  new=$!
  fm_test_track_pid "$new"
  i=0
  claimed=0
  while [ "$i" -lt 100 ] && is_live_non_zombie "$new"; do
    lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
    [ "$lock_pid" = "$new" ] && { claimed=1; break; }
    sleep 0.1
    i=$((i + 1))
  done
  if [ "$successor_first" -eq 1 ]; then
    i=0
    while [ "$i" -lt 200 ] && is_live_non_zombie "$new"; do
      sleep 0.1
      i=$((i + 1))
    done
    released=$([ -e "$state/.watch.lock/pid" ] && echo no || echo yes)
    # Resume before any assertion can fail, so a failure never strands it stopped.
    kill -CONT "$old" 2>/dev/null || true
    if is_live_non_zombie "$new"; then
      # Report what the successor was stuck on: an empty new_out leaves the
      # lock records as the only evidence of the wait it never returned from.
      lock_state=
      for lock in "$state"/.*.lock "$state"/.*.lock.steal; do
        [ -e "$lock" ] || [ -L "$lock" ] || continue
        lock_state="$lock_state $(basename "$lock")=$(cat "$lock/pid" 2>/dev/null || printf '?')"
      done
      fail "the successor never delivered its recovery wake and exited (new=$new claimed=$claimed locks:$lock_state): $(cat "$new_out")"
    fi
    wait "$new" || fail "the successor did not exit cleanly after its recovery wake: $(cat "$new_out")"
    # A successor that held the lock delivers a wake; one that stood down prints
    # only a watcher: refusal.
    [ "$claimed" -eq 1 ] || grep -q '^check: ' "$new_out" \
      || fail "a fresh watcher stood down beside a live holder whose legacy identity no longer recomputes: $(cat "$new_out")"
    [ "$released" = yes ] || fail "the exited successor left a lock holder behind, so the old watcher would not find the lock released"
  else
    [ "$claimed" -eq 1 ] || grep -q '^check: ' "$new_out" \
      || fail "a fresh watcher stood down beside a live holder whose legacy identity no longer recomputes: $(cat "$new_out")"
  fi
  # The old holder may already have stood down by now, so its clean exit below,
  # not its liveness here, proves it saw the successor's claim.
  i=0
  while [ "$i" -lt 200 ] && is_live_non_zombie "$old"; do
    sleep 0.1
    i=$((i + 1))
  done
  is_live_non_zombie "$old" && fail "the replaced watcher kept running beside its successor"
  wait "$old"
  old_rc=$?
  [ "$old_rc" -eq 0 ] || fail "the replaced watcher did not stand down on its own (exit $old_rc): $(cat "$old_out")"
  ! grep -q 'watcher: exiting' "$old_out" || fail "the replaced watcher exited for another reason, not by standing down: $(cat "$old_out")"
  kill "$new" 2>/dev/null || true
  wait "$new" 2>/dev/null || true
}

test_watch_replaces_live_holder_with_legacy_local_time_identity() {
  run_legacy_identity_takeover watch-legacy-local-time-identity 0
  pass "a fresh watcher replaces a live holder whose pre-UTC-pin identity no longer recomputes, and the old holder stands down unsignalled"
}

test_watch_replaced_holder_stands_down_after_successor_exits() {
  # The successor delivers its recovery wake and exits, releasing the lock,
  # before the old holder looks again. That released lock is not a torn-down
  # state directory, so the old holder still stands down with exit 0.
  run_legacy_identity_takeover watch-legacy-identity-successor-exited 1
  pass "a replaced holder stands down cleanly even when its successor has already exited and released the lock"
}

test_guard_warnings() {
  # The guard's two operator-visible states, with resilient substrings instead of
  # four copy-coupled tests:
  #   (1) watcher DOWN + queued wakes: a prominent no-watcher banner leads (alarm
  #       title, in-flight count, beacon age, fix command), the queued-wakes
  #       warning follows it, and the guidance is repair-after-drain (never the
  #       old conflicting "restart NOW first").
  #   (2) a fresh watcher and an empty queue: total silence.
  local dir state err first banner_line queue_line pid identity blind
  dir=$(make_case guard)
  # The repair line the cases below assert is the CLAUDE one, so detect_own has to
  # answer claude. A marker alone no longer pins that: a structural ancestor of a
  # different harness outranks it, so the harness this suite was launched from
  # would otherwise choose the wording. Blind the ancestry walk as well; every
  # other ps query (watcher liveness below) still reaches the real ps.
  blind=$(fm_fakebin "$dir/blind")
  fm_fake_blind_ancestry "$blind"
  state="$dir/state"
  err="$dir/guard.err"

  # (1) watcher down (no beacon) + two in-flight tasks + a queued wake.
  # FM_ROOT_OVERRIDE points the worktree-tangle check at a non-git dir so it stays
  # inert here; this case is about the watcher-down banner, not the tangle guard.
  printf 'project=x\n' > "$state/task.meta"
  printf 'project=y\n' > "$state/task2.meta"
  append_wake "$state" heartbeat heartbeat heartbeat || fail "guard heartbeat append failed"
  PATH="$blind:$PATH" CLAUDECODE=1 PI_CODING_AGENT='' GROK_AGENT='' FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=1 "$ROOT/bin/fm-guard.sh" 2> "$err" >/dev/null || fail "guard failed"
  first=$(grep -v '^[[:space:]]*$' "$err" | head -1)
  case "$first" in
    '●'*) ;;
    *) fail "no-watcher banner is not the first thing the guard prints (got '$first')" ;;
  esac
  grep -F 'WATCHER DOWN - SUPERVISION IS OFF' "$err" >/dev/null || fail "guard banner missing the alarm title"
  grep -F '2 task(s) in flight' "$err" >/dev/null || fail "guard banner missing the in-flight count"
  grep -F 'last beat: never' "$err" >/dev/null || fail "guard banner missing the beacon age"
  grep -F 'guarded operation WILL still run' "$err" >/dev/null || fail "guard banner missing generic continuation wording"
  ! grep -F 'requested message WILL still be sent' "$err" >/dev/null || fail "shared guard used send-specific continuation wording"
  grep -F 'watcher supervision needs Stop-owned automatic recovery' "$err" >/dev/null || fail "guard banner missing neutral automatic-recovery guidance"
  grep -F 'queued wakes pending - drain them' "$err" >/dev/null || fail "guard did not warn about pending queue"
  grep -F 'After draining queued wakes, watcher supervision needs Stop-owned automatic recovery' "$err" >/dev/null || fail "guard did not order neutral automatic recovery after drain"
  ! grep -F 'Restart it NOW, before anything else' "$err" >/dev/null || fail "guard still gave conflicting restart-first instruction"
  ! grep -F 'as the harness-tracked background task' "$err" >/dev/null || fail "guard still printed the old universal background-task repair text"
  banner_line=$(grep -n 'WATCHER DOWN' "$err" | head -1 | cut -d: -f1)
  queue_line=$(grep -n 'queued wakes pending - drain them' "$err" | head -1 | cut -d: -f1)
  [ "$banner_line" -lt "$queue_line" ] || fail "queued-wakes warning printed before the no-watcher banner"

  dir=$(make_case guard-xmode)
  state="$dir/state"
  err="$dir/guard.err"
  mkdir -p "$dir/config"
  printf 'project=x\n' > "$state/task.meta"
  : > "$dir/config/x-mode.env"
  PATH="$blind:$PATH" CLAUDECODE=1 PI_CODING_AGENT='' GROK_AGENT='' FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=1 "$ROOT/bin/fm-guard.sh" 2> "$err" >/dev/null || fail "guard failed"
  grep -F "source '$dir/config/x-mode.env' first" "$err" >/dev/null || fail "guard repair line did not source the X-mode cadence config"

  # (2) live watcher plus fresh beacon, empty queue -> silence.
  dir=$(make_case guard-fresh)
  state="$dir/state"
  err="$dir/guard.err"
  printf 'project=x\n' > "$state/task.meta"
  sleep 60 &
  pid=$!
  fm_test_track_pid "$pid"
  identity=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$pid") || fail "could not identify fresh guard watcher"
  mkdir -p "$state/.watch.lock"
  printf '%s\n' "$pid" > "$state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$state/.watch.lock/fm-home"
  printf '%s\n' "$WATCH" > "$state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$state/.watch.lock/pid-identity"
  touch "$state/.last-watcher-beat"
  # Non-git FM_ROOT keeps the worktree-tangle check inert so "fresh watcher ->
  # total silence" stays a pure assertion about watcher state.
  FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=300 "$ROOT/bin/fm-guard.sh" 2> "$err" >/dev/null || fail "guard failed"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  [ ! -s "$err" ] || fail "guard warned with a live watcher and fresh beacon: $(cat "$err")"
  pass "guard banner leads when down with pending wakes (repair-after-drain) and stays silent when live and fresh"
}

test_lock_single_winner_under_concurrency() {
  local dir state lockdir marker i pids pid wins
  dir=$(make_case lock-concurrency)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  marker="$dir/wins"
  : > "$marker"
  pids=
  i=1
  while [ "$i" -le 40 ]; do
    FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      if fm_lock_try_acquire "$2"; then
        printf "%s\n" "$$" >> "$3"
        # Stay alive so the held lock names a live pid for the whole window;
        # otherwise a late contender could legitimately reclaim a dead-pid lock.
        sleep 1
      fi
    ' _ "$LIB" "$lockdir" "$marker" &
    pids="$pids $!"
    i=$((i + 1))
  done
  for pid in $pids; do
    wait "$pid" 2>/dev/null || true
  done
  wins=$(awk 'NF { c++ } END { print c + 0 }' "$marker")
  [ "$wins" -eq 1 ] || fail "expected exactly one lock winner under concurrency, got $wins"
  pass "concurrent fm_lock_try_acquire yields exactly one winner"
}

test_lock_steals_dead_pid_lock() {
  local dir state lockdir dead rc newpid
  dir=$(make_case lock-dead-steal)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  dead=$(dead_pid)
  mkdir "$lockdir"
  printf '%s\n' "$dead" > "$lockdir/pid"
  rc=0
  newpid=$(FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    if fm_lock_try_acquire "$2"; then cat "$2/pid"; else exit 7; fi
  ' _ "$LIB" "$lockdir") || rc=$?
  [ "$rc" -eq 0 ] || fail "acquirer failed to steal a dead-pid stale lock (rc=$rc)"
  [ "$newpid" != "$dead" ] || fail "stale dead-pid lock was not replaced (still $dead)"
  [ -n "$newpid" ] || fail "reclaimed lock has no pid recorded"
  pass "dead-pid stale lock is reclaimed by a single acquirer"
}

# Start a process that claims each given link lock, then SIGKILL it so every
# claim is left behind with a dead owner - an acquirer TERMed mid-steal.
leave_dead_link_locks() {  # <state> <lock>...
  local state=$1 holder i last
  shift
  last=${!#}
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    shift
    for lock do fm_lock_try_create "$lock" || exit 7; done
    exec sleep 30
  ' _ "$LIB" "$@" >/dev/null 2>&1 &
  holder=$!
  fm_test_track_pid "$holder"
  # A loaded serial shard can stall the holder's startup past a second; allow
  # the same ~5s as this file's other child-startup waits.
  i=0
  while [ "$i" -lt 250 ] && [ ! -s "$last/pid" ]; do
    sleep 0.02
    i=$((i + 1))
  done
  [ -s "$last/pid" ] || fail "dead link-lock owner did not publish its pid"
  kill -KILL "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
}

test_lock_reclaims_dead_steal_owner_without_nested_markers() {
  local dir state lockdir fakebin lnlog real_ln rc
  dir=$(make_case lock-dead-steal-owner)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  fakebin="$dir/fakebin"
  lnlog="$dir/ln.log"
  # The host's own ln path, not a hardcoded /bin/ln: on a host that keeps only
  # sh in /bin (NixOS) the fixture's shim would exec a path that does not exist.
  real_ln=$(command -v ln)
  mkdir "$lockdir"
  printf '%s\n' "$(dead_pid)" > "$lockdir/pid"
  leave_dead_link_locks "$state" "$lockdir.steal"
  cat > "$fakebin/ln" <<'SH'
#!/usr/bin/env bash
last=
for arg do last=$arg; done
printf '%s\n' "$last" >> "$FM_TEST_LN_LOG"
exec "$FM_TEST_REAL_LN" "$@"
SH
  chmod +x "$fakebin/ln"
  : > "$lnlog"

  rc=0
  PATH="$fakebin:$PATH" FM_TEST_LN_LOG="$lnlog" FM_TEST_REAL_LN="$real_ln" \
    FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_try_acquire "$2" || exit 8
    fm_lock_release "$2"
  ' _ "$LIB" "$lockdir" || rc=$?
  [ "$rc" -eq 0 ] || fail "acquirer could not reclaim dead steal owner (rc=$rc)"
  ! grep -q '\.steal\.steal$' "$lnlog" \
    || fail "reclaiming a dead steal owner created a nested steal marker: $(tr '\n' ' ' < "$lnlog")"
  [ ! -e "$lockdir.steal" ] && [ ! -L "$lockdir.steal" ] \
    || fail "dead steal mutex remained linked after successful reclaim"
  pass "dead steal owner is reclaimed once without a nested steal marker"
}

test_lock_recovers_dead_nested_steal_chain() {
  local dir state lockdir rc marker
  dir=$(make_case lock-dead-nested-steal-chain)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  mkdir "$lockdir"
  printf '%s\n' "$(dead_pid)" > "$lockdir/pid"
  leave_dead_link_locks "$state" "$lockdir.steal" "$lockdir.steal.steal"

  rc=0
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_try_acquire "$2" || exit 8
    fm_lock_release "$2"
  ' _ "$LIB" "$lockdir" || rc=$?
  [ "$rc" -eq 0 ] || fail "dead nested steal chain kept the lock unrecoverable (rc=$rc)"
  for marker in "$lockdir.steal" "$lockdir.steal.steal"; do
    [ ! -e "$marker" ] && [ ! -L "$marker" ] || fail "dead steal marker remained: $marker"
  done
  pass "dead nested steal chain from an interrupted reclaim is recovered"
}

test_lock_reclaims_self_held_steal_mutex() {
  # A TERM that lands while this process holds the steal mutex runs the EXIT
  # path, which re-acquires the same dead-owner lock. The abandoned steal hold
  # is this process's own and must not wedge that exit path.
  local dir state lockdir rc
  dir=$(make_case lock-self-held-steal)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  mkdir "$lockdir"
  printf '%s\n' "$(dead_pid)" > "$lockdir/pid"

  rc=0
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_try_create "$2.steal" || exit 7
    fm_lock_try_acquire "$2" || exit 8
    [ "$(cat "$2/pid" 2>/dev/null)" = "${BASHPID:-$$}" ] || exit 9
    fm_lock_release "$2"
  ' _ "$LIB" "$lockdir" || rc=$?
  [ "$rc" -eq 0 ] || fail "self-held steal mutex blocked reclaiming a dead-owner lock (rc=$rc)"
  [ ! -e "$lockdir.steal" ] && [ ! -L "$lockdir.steal" ] \
    || fail "self-held steal mutex remained linked after reclaim"
  pass "a steal mutex abandoned by this process does not block its own reclaim"
}

test_lock_resumes_own_interrupted_steal_reap() {
  # A TERM that lands after this process renamed a dead steal owner to its own
  # tombstone, but before it unlinked the mutex, runs the EXIT path, which
  # re-acquires the same dead-owner lock. Its own tombstone must not wedge it.
  local dir state lockdir rc
  dir=$(make_case lock-own-steal-tomb)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  mkdir "$lockdir"
  printf '%s\n' "$(dead_pid)" > "$lockdir/pid"
  leave_dead_link_locks "$state" "$lockdir.steal"

  rc=0
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_current_pid me || exit 6
    owner=$(fm_lock_link_owner "$2.steal") || exit 6
    mv -- "$owner" "$owner.reaped.$me" || exit 7
    fm_lock_try_acquire "$2" || exit 8
    [ "$(cat "$2/pid" 2>/dev/null)" = "$me" ] || exit 9
    fm_lock_release "$2"
  ' _ "$LIB" "$lockdir" || rc=$?
  [ "$rc" -eq 0 ] || fail "own interrupted steal reap blocked reclaiming a dead-owner lock (rc=$rc)"
  [ ! -e "$lockdir.steal" ] && [ ! -L "$lockdir.steal" ] \
    || fail "own interrupted steal reap left the steal mutex linked"
  pass "a steal reap interrupted in this process is resumed from its own tombstone"
}

# Interrupt the real cleanup at its unlink, after it publishes its tombstone.
test_lock_tombstone_tracks_reaper_start_time() (
  local dir state lockdir owner reaper tomb i rc holder_start unrelated_start unrelated
  sleep "$FM_TEST_STUB_MAX_BLOCK_SECONDS" &
  unrelated=$!
  fm_test_track_pid "$unrelated"
  trap 'kill "$unrelated" 2>/dev/null || true; wait "$unrelated" 2>/dev/null || true' EXIT
  # macOS start times have one-second precision.
  sleep 2
  dir=$(make_case lock-reaper-pid-reuse)
  state="$dir/state"
  lockdir="$state/.contend.lock.steal"
  owner="$lockdir.owner.fixture"
  mkdir "$owner"
  printf '%s\n' "$(dead_pid)" > "$owner/pid"
  ln -s "$owner" "$lockdir"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    lock=$2
    ready=$3
    release=$4
    rm() {
      if [ "${!#}" = "$lock" ]; then
        : > "$ready"
        while [ ! -e "$release" ] && kill -0 "$FM_TEST_SUITE_PID" 2>/dev/null \
          && [ "$SECONDS" -lt "$FM_TEST_STUB_MAX_BLOCK_SECONDS" ]; do
          sleep 0.05
        done
      fi
      command rm "$@"
    }
    fm_lock_reap_dead_link "$lock"
  ' _ "$LIB" "$lockdir" "$dir/reaper.ready" "$dir/release" &
  reaper=$!
  fm_test_track_pid "$reaper"
  i=0
  while [ "$i" -lt 100 ] && [ ! -e "$dir/reaper.ready" ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -e "$dir/reaper.ready" ] \
    || { kill "$reaper" 2>/dev/null || true; fail "reaper did not publish its election tombstone"; }
  holder_start=$(start_time_of "$reaper")
  unrelated_start=$(start_time_of "$unrelated")
  [ -n "$holder_start" ] && [ -n "$unrelated_start" ] && [ "$holder_start" != "$unrelated_start" ] \
    || { kill "$reaper" 2>/dev/null || true; fail "reaper and unrelated process must have distinct starts"; }
  rc=0
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_lock_reap_dead_link "$2"' _ "$LIB" "$lockdir" || rc=$?
  if [ "$rc" -eq 0 ] || [ ! -L "$lockdir" ]; then
    : > "$dir/release"
    wait "$reaper" 2>/dev/null || true
    fail "contender cleared a genuinely live reaper's tombstone"
  fi
  kill -KILL "$reaper" 2>/dev/null || true
  wait "$reaper" 2>/dev/null || true
  tomb=
  for tomb in "$owner".reaped.*; do [ ! -d "$tomb" ] || break; done
  [ -d "$tomb" ] || fail "interrupted reaper left no tombstone"
  # Model PID reuse by substituting a known unrelated live process, preserving
  # whatever start-time identity the production election actually published.
  mv -- "$tomb" "$owner.reaped.$unrelated${tomb#"$owner.reaped.$reaper"}"
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_lock_reap_dead_link "$2"' _ "$LIB" "$lockdir" \
    || fail "recycled reaper pid kept an abandoned tombstone alive"
  [ ! -L "$lockdir" ] || fail "recycled-pid cleanup left the stale link"
  for tomb in "$owner".reaped.*; do
    [ ! -d "$tomb" ] || fail "recycled-pid cleanup left a tombstone"
  done
  is_live_non_zombie "$unrelated" || fail "cleanup disturbed the unrelated live process"
  pass "tombstone cleanup respects a live reaper and recovers a recycled reaper pid"
)

test_lock_steal_reap_cannot_remove_successor() {
  # Two reapers verify the same dead steal owner. The competitor runs to
  # completion exactly when the first one is about to remove the link; at most
  # one of them may end up believing it holds the mutex.
  local dir state steal fakebin out real_rm rc shape=${1:-link} trigger
  dir=$(make_case "lock-steal-reap-race-$shape")
  state="$dir/state"
  steal="$state/.contend.lock.steal"
  fakebin="$dir/fakebin"
  out="$dir/competitor"
  # The host's own rm path, not a hardcoded /bin/rm: on a host that keeps only
  # sh in /bin (NixOS) the fixture's shim would exec a path that does not exist.
  real_rm=$(command -v rm)
  if [ "$shape" = directory ]; then
    mkdir "$steal"
    trigger=./watcher-path
  else
    leave_dead_link_locks "$state" "$steal"
    trigger=$steal
  fi
  # The killed fixture owner may have its PID reused during a loaded serial
  # shard. Pin a verified-dead PID so the race exercises reaping, not liveness.
  printf '%s\n' "$(dead_pid)" > "$steal/pid"
  cat > "$fakebin/rm" <<'SH'
#!/usr/bin/env bash
last=
for arg do last=$arg; done
if [ "$last" = "$FM_TEST_RACE_REMOVE_PATH" ] && mkdir "$FM_TEST_RACE_ONCE" 2>/dev/null; then
  bash -c '
    . "$1"
    if fm_lock_try_acquire_steal_mutex "$2"; then
      printf "won %s\n" "${BASHPID:-$$}" > "$3"
      exec sleep 30
    fi
    printf "lost\n" > "$3"
  ' _ "$FM_TEST_LIB" "$FM_TEST_RACE_PATH" "$FM_TEST_RACE_OUT" >/dev/null 2>&1 &
  i=0
  while [ "$i" -lt 100 ] && [ ! -s "$FM_TEST_RACE_OUT" ]; do
    sleep 0.05
    i=$((i + 1))
  done
fi
exec "$FM_TEST_REAL_RM" "$@"
SH
  chmod +x "$fakebin/rm"

  rc=0
  PATH="$fakebin:$PATH" FM_TEST_LIB="$LIB" FM_TEST_RACE_PATH="$steal" FM_TEST_RACE_REMOVE_PATH="$trigger" \
    FM_TEST_RACE_ONCE="$dir/race-once" FM_TEST_RACE_OUT="$out" \
    FM_TEST_REAL_RM="$real_rm" FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      fm_lock_try_acquire_steal_mutex "$2" || exit 1
      [ "$(cat "$2/pid" 2>/dev/null)" = "${BASHPID:-$$}" ] || exit 2
    ' _ "$LIB" "$steal" || rc=$?
  [ -d "$dir/race-once" ] || fail "reap race hook never fired"
  case "$(cat "$out" 2>/dev/null || true)" in
    won\ *)
      kill -KILL "$(sed 's/^won //' "$out")" 2>/dev/null || true
      [ "$rc" -ne 0 ] || fail "competing reapers both hold the steal mutex"
      ;;
    lost)
      [ "$rc" -eq 0 ] || fail "no reaper acquired the dead steal mutex (rc=$rc)"
      ;;
    *) fail "competing reaper did not report an outcome" ;;
  esac
  pass "a competing $shape reaper cannot remove the successor's steal mutex"
}

test_lock_directory_reap_cannot_remove_successor() {
  test_lock_steal_reap_cannot_remove_successor directory
}

test_lock_stale_steal_single_winner_under_concurrency() {
  local dir state lockdir dead marker gate hold attempts i pids pid waiter winner wins ready
  dir=$(make_case lock-stale-concurrency)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  marker="$dir/wins"
  gate="$dir/first-winner"
  hold="$dir/winner-release"
  attempts="$dir/attempts"
  dead=$(dead_pid)
  mkdir "$lockdir"
  printf '%s\n' "$dead" > "$lockdir/pid"
  : > "$marker"
  mkdir "$attempts"
  # try_acquire is nonblocking: all one-shot candidates may lose to a transient
  # steal mutex. A waiting contender guarantees eventual acquisition, and the
  # release marker keeps winners alive until every contender has tried. Publish
  # completed records through regular files. An interrupted FIFO open can leave
  # its peer blocked forever, before the assertion can even run.
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_acquire_wait "$2" || exit 1
    self=${BASHPID:-$$}
    printf "%s\n" "$self" >> "$3"
    printf "%s\n" "$self" > "$6/winner.$self"
    ln "$6/winner.$self" "$4" 2>/dev/null || true
    while [ ! -e "$5" ]; do sleep 0.05; done
  ' _ "$LIB" "$lockdir" "$marker" "$gate" "$hold" "$attempts" &
  waiter=$!
  fm_test_track_pid "$waiter"
  pids=
  i=1
  while [ "$i" -le 39 ]; do
    FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      self=${BASHPID:-$$}
      if fm_lock_try_acquire "$2"; then
        printf "%s\n" "$self" >> "$3"
        printf "%s\n" "$self" > "$6/winner.$self"
        ln "$6/winner.$self" "$4" 2>/dev/null || true
        : > "$6/$self"
        while [ ! -e "$5" ]; do sleep 0.05; done
      else
        : > "$6/$self"
      fi
    ' _ "$LIB" "$lockdir" "$marker" "$gate" "$hold" "$attempts" &
    pids="$pids $!"
    i=$((i + 1))
  done
  i=0
  ready=0
  while [ "$i" -lt 400 ]; do
    ready=1
    [ -s "$gate" ] || ready=0
    for pid in $pids; do
      [ -e "$attempts/$pid" ] || ready=0
    done
    [ "$ready" -eq 1 ] && break
    sleep 0.1
    i=$((i + 1))
  done
  if [ "$ready" -ne 1 ]; then
    : > "$hold"
    fail "stale-lock contenders did not publish their completed attempts"
  fi
  winner=$(cat "$gate")
  [ "$winner" = "$waiter" ] || { kill "$waiter" 2>/dev/null || true; wait "$waiter" 2>/dev/null || true; }
  wins=$(awk 'NF { c++ } END { print c + 0 }' "$marker")
  : > "$hold"
  for pid in $pids; do
    wait "$pid" 2>/dev/null || true
  done
  wait "$winner" 2>/dev/null || true
  [ "$wins" -eq 1 ] || fail "expected exactly one stale-lock stealer, got $wins"
  pass "concurrent stale-lock steal yields exactly one winner"
}

test_lock_live_steal_mutex_is_not_reclaimed() {
  local dir state lockdir dead holder_file holder out i lockpid stealpid
  dir=$(make_case lock-live-stealer)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  holder_file="$dir/holder"
  dead=$(dead_pid)
  mkdir "$lockdir"
  printf '%s\n' "$dead" > "$lockdir/pid"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_try_acquire "$2.steal" || exit 7
    printf "%s\n" "${BASHPID:-$$}" > "$3"
    sleep 2
    fm_lock_release "$2.steal"
  ' _ "$LIB" "$lockdir" "$holder_file" &
  holder=$!
  fm_test_track_pid "$holder"
  i=0
  while [ "$i" -lt 50 ] && [ ! -s "$holder_file" ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -s "$holder_file" ] || fail "live steal mutex holder did not start"
  out=$(FM_LOCK_STALE_AFTER=0 FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    if fm_lock_try_acquire "$2"; then rc=0; else rc=1; fi
    printf "rc=%s held=%s lockpid=%s stealpid=%s\n" "$rc" "${FM_LOCK_HELD_PID:-}" "$(cat "$2/pid" 2>/dev/null || true)" "$(cat "$2.steal/pid" 2>/dev/null || true)"
  ' _ "$LIB" "$lockdir")
  wait "$holder" || fail "live steal mutex holder failed"
  case "$out" in
    *"rc=1"*) ;;
    *) fail "stale lock was stolen while a live stealer held the mutex: $out" ;;
  esac
  lockpid=${out#*lockpid=}; lockpid=${lockpid%% *}
  stealpid=${out#*stealpid=}; stealpid=${stealpid%% *}
  [ "$lockpid" = "$dead" ] || fail "primary lock changed while live steal mutex was held: $out"
  [ "$stealpid" = "$(cat "$holder_file")" ] || fail "live steal mutex owner changed: $out"
  pass "live steal mutex is not reclaimed"
}

test_lock_does_not_steal_live_lock() {
  local dir state lockdir live out lockpid
  dir=$(make_case lock-live-noop)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  sleep 300 &
  live=$!
  fm_test_track_pid "$live"
  mkdir "$lockdir"
  printf '%s\n' "$live" > "$lockdir/pid"
  out=$(FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    if fm_lock_try_acquire "$2"; then rc=0; else rc=1; fi
    printf "rc=%s held=%s\n" "$rc" "${FM_LOCK_HELD_PID:-}"
  ' _ "$LIB" "$lockdir")
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  case "$out" in
    *"rc=1"*) ;;
    *) fail "live-held lock was acquired instead of refused: $out" ;;
  esac
  case "$out" in
    *"held=$live"*) ;;
    *) fail "live holder pid not reported via FM_LOCK_HELD_PID: $out" ;;
  esac
  lockpid=$(cat "$lockdir/pid" 2>/dev/null || true)
  [ "$lockpid" = "$live" ] || fail "live holder's lock pid was clobbered (got '$lockpid')"
  pass "live-held lock is not stolen"
}

start_time_of() {  # <pid>
  FM_STATE_OVERRIDE="$TMP_ROOT" bash -c '. "$1"; fm_pid_start_time "$2"' _ "$LIB" "$1"
}

# The recorded holder died and the kernel handed its pid to an unrelated live
# process. Pid liveness alone reads that lock as held forever, so the record's
# holder start time must expose the reuse and let the next acquirer take it over.
test_lock_reclaims_reused_pid_lock() {
  local dir state lockdir owner unrelated out lockpid holder_start
  dir=$(make_case lock-reused-pid)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  owner="$lockdir.owner.fixture"
  # The original holder's start time: pid 1 started long before the process
  # that now occupies the recorded pid, so the two can never match.
  holder_start=$(start_time_of 1) || fail "could not read a start time for the fixture holder"
  sleep 300 &
  unrelated=$!
  fm_test_track_pid "$unrelated"
  mkdir "$owner"
  printf '%s\n' "$unrelated" > "$owner/pid"
  printf '%s\n' "$holder_start" > "$owner/pid-start"
  ln -s "$owner" "$lockdir"
  out=$(FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    if fm_lock_try_acquire "$2"; then rc=0; else rc=1; fi
    printf "rc=%s held=%s recovered=%s self=%s\n" "$rc" "${FM_LOCK_HELD_PID:-}" \
      "${FM_LOCK_RECOVERED_PID:-}" "${BASHPID:-$$}"
    [ "$rc" -ne 0 ] || fm_lock_release "$2"
  ' _ "$LIB" "$lockdir")
  is_live_non_zombie "$unrelated" || fail "reclaiming a reused-pid lock signalled the unrelated process"
  kill "$unrelated" 2>/dev/null || true
  wait "$unrelated" 2>/dev/null || true
  case "$out" in
    *"rc=0"*) ;;
    *) fail "lock whose live pid no longer answers to its recorded holder was refused: $out" ;;
  esac
  case "$out" in
    *"recovered=$unrelated "*) ;;
    *) fail "reused-pid takeover did not report the pid it took over: $out" ;;
  esac
  lockpid=$(cat "$lockdir/pid" 2>/dev/null || true)
  [ -z "$lockpid" ] || fail "reused-pid takeover left a lock behind after release (pid '$lockpid')"
  pass "lock whose recorded holder pid was reused by a live process is reclaimed"
}

# A holder that took the lock through the library records its start time, and
# while it stays alive a contender still reads that record as held.
test_lock_respects_live_holder_matching_its_start_time() {
  local dir state lockdir holder i out recorded expected
  dir=$(make_case lock-live-identity)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_try_acquire "$2" || exit 10
    printf "ready\n" > "$3"
    while [ ! -e "$4" ]; do sleep 0.05; done
    fm_lock_release "$2"
  ' _ "$LIB" "$lockdir" "$dir/holder.ready" "$dir/release-holder" &
  holder=$!
  fm_test_track_pid "$holder"
  i=0
  while [ "$i" -lt 100 ] && [ ! -s "$dir/holder.ready" ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -s "$dir/holder.ready" ] \
    || { kill "$holder" 2>/dev/null || true; fail "identity fixture holder never acquired its lock"; }
  recorded=$(cat "$lockdir/pid-start" 2>/dev/null || true)
  expected=$(start_time_of "$holder" 2>/dev/null || true)
  out=$(FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    if fm_lock_try_acquire "$2"; then rc=0; fm_lock_release "$2"; else rc=1; fi
    printf "rc=%s held=%s\n" "$rc" "${FM_LOCK_HELD_PID:-}"
  ' _ "$LIB" "$lockdir")
  : > "$dir/release-holder"
  wait "$holder" || fail "identity fixture holder did not release cleanly"
  [ -n "$expected" ] && [ "$recorded" = "$expected" ] \
    || fail "lock record does not carry its live holder's start time (recorded '$recorded', expected '$expected')"
  case "$out" in
    *"rc=1 held=$holder"*) ;;
    *) fail "lock held by a live holder matching its recorded start time was not refused: $out" ;;
  esac
  pass "live holder matching its recorded start time keeps its lock"
}

test_lock_reclaims_holder_whose_identity_no_longer_recomputes() {
  # A watch lock that records a pid-identity but no start time (a watcher's
  # claim made before start times were recorded) is held only while that
  # identity still recomputes for its live pid. A mismatch is reclaimed
  # without signalling the pid; a matching identity, or no recorded identity
  # at all, still reads as live.
  local dir home state lockdir live identity out case_name recorded i
  dir=$(make_case lock-identity-mismatch)
  mkdir -p "$dir/home/state"
  ln -s "$dir/home" "$dir/logical-home"
  # Naming the holder under the fixture root lets the suite's cleanup reap it
  # if an assertion below fails before the kill at the end. A python holder
  # carries that name as its own argument instead of through `exec -a`, which a
  # multicall sleep rejects by dispatching on argv[0] and exiting at once.
  # The ready file is written only once the process runs as Python, so the
  # identity read below is the holder's own rather than that of the forked shell
  # or of a python3 wrapper that has not exec'd yet.
  python3 -c 'import pathlib, sys, time; pathlib.Path(sys.argv[2]).write_text("ready\n"); time.sleep(300)' "$dir/holder" "$dir/holder.ready" >/dev/null 2>&1 &
  live=$!
  fm_test_track_pid "$live"
  i=0
  while [ "$i" -lt 100 ] && [ ! -s "$dir/holder.ready" ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -s "$dir/holder.ready" ] \
    || { kill "$live" 2>/dev/null || true; fail "identity fixture holder never became ready"; }
  for home in "$dir/home" "$dir/logical-home"; do
    state="$home/state"
    lockdir="$state/.watch.lock"
    identity=$(FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$live") \
      || fail "could not identify the fixture holder"
    for case_name in mismatched matching unrecorded; do
      rm -rf "$lockdir"
      mkdir "$lockdir"
      printf '%s\n' "$live" > "$lockdir/pid"
      case "$case_name" in
        mismatched) printf '%s\n' "identity no current rendering produces" > "$lockdir/pid-identity" ;;
        matching) printf '%s\n' "$identity" > "$lockdir/pid-identity" ;;
      esac
      out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash -c '
        . "$1"
        if fm_lock_try_acquire "$2"; then rc=0; else rc=1; fi
        printf "rc=%s held=%s recovered=%s pid=%s\n" "$rc" "${FM_LOCK_HELD_PID:-}" "${FM_LOCK_RECOVERED_PID:-}" "$(cat "$2/pid" 2>/dev/null)"
      ' _ "$LIB" "$lockdir")
      is_live_non_zombie "$live" || fail "$home $case_name identity: the live pid was signalled"
      recorded=$(cat "$lockdir/pid" 2>/dev/null || true)
      case "$case_name" in
        mismatched)
          case "$out" in
            *"rc=0 held= recovered=$live "*) ;;
            *) fail "$home: lock whose recorded identity no longer recomputes was not reclaimed: $out" ;;
          esac
          [ "$recorded" != "$live" ] || fail "$home: reclaimed lock still records the mismatched pid"
          ;;
        *)
          case "$out" in
            *"rc=1 held=$live "*) ;;
            *) fail "$home $case_name identity: live holder was not refused: $out" ;;
          esac
          [ "$recorded" = "$live" ] || fail "$home $case_name identity: live holder's lock pid was clobbered ('$recorded')"
          ;;
      esac
    done
  done
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  pass "lock whose recorded identity no longer recomputes is reclaimed without signalling its pid; a matching or unrecorded identity stays held"
}

test_lock_keeps_live_daemon_holder_with_stale_identity() {
  # The identity check is the watcher's alone: the supervise daemon never
  # re-checks that it still owns its lock, so reclaiming a live daemon's lock
  # over a pre-UTC-pin local-time identity would leave two daemons running.
  # Its lock keeps the pid-start-then-pid-liveness answer.
  local dir state lockdir live identity legacy out recorded i
  dir=$(make_case lock-daemon-stale-identity)
  state="$dir/state"
  lockdir="$state/.supervise-daemon.lock"
  # Naming the holder under the fixture root lets the suite's cleanup reap it
  # if an assertion below fails before the kill at the end. A python holder
  # carries that name as its own argument instead of through `exec -a`, which a
  # multicall sleep rejects by dispatching on argv[0] and exiting at once.
  # The ready file is written only once the process runs as Python, so the
  # identity read below is the holder's own rather than that of the forked shell
  # or of a python3 wrapper that has not exec'd yet.
  python3 -c 'import pathlib, sys, time; pathlib.Path(sys.argv[2]).write_text("ready\n"); time.sleep(300)' "$dir/holder" "$dir/holder.ready" >/dev/null 2>&1 &
  live=$!
  fm_test_track_pid "$live"
  i=0
  while [ "$i" -lt 100 ] && [ ! -s "$dir/holder.ready" ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -s "$dir/holder.ready" ] \
    || { kill "$live" 2>/dev/null || true; fail "fixture daemon never became ready"; }
  identity=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$live") \
    || fail "could not identify the fixture daemon"
  legacy=$(COLUMNS=10000 LC_ALL=C TZ=America/Los_Angeles ps -p "$live" -o lstart= -o command= 2>/dev/null | sed 's/^[[:space:]]*//')
  [ -n "$legacy" ] && [ "$legacy" != "$identity" ] \
    || fail "the legacy local-time identity does not differ from the current identity, so this case would pass vacuously ('$legacy')"
  mkdir -p "$lockdir"
  printf '%s\n' "$live" > "$lockdir/pid"
  printf '%s\n' "$legacy" > "$lockdir/pid-identity"
  out=$(FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    if fm_lock_try_acquire "$2"; then rc=0; else rc=1; fi
    printf "rc=%s held=%s recovered=%s\n" "$rc" "${FM_LOCK_HELD_PID:-}" "${FM_LOCK_RECOVERED_PID:-}"
  ' _ "$LIB" "$lockdir")
  is_live_non_zombie "$live" || fail "the live daemon pid was signalled"
  recorded=$(cat "$lockdir/pid" 2>/dev/null || true)
  case "$out" in
    "rc=1 held=$live recovered=") ;;
    *) fail "live supervise-daemon lock with a stale identity was reclaimed: $out" ;;
  esac
  [ "$recorded" = "$live" ] || fail "live daemon's lock pid was clobbered ('$recorded')"
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  pass "live supervise-daemon lock with a stale local-time identity and no start time is not reclaimed"
}

test_lock_real_directory_residue() {
  python3 - "$LIB" "$TMP_ROOT" "$(dead_pid)" <<'PY' || fail "real-directory lock recovery"
import os
from pathlib import Path
import subprocess
import sys

lib, root, dead = sys.argv[1:]
for name in ('.lock.acquire', '.turnend-claude-blocks.lock'):
    for shape in ('nested', 'top-level'):
        state = Path(root) / ('real-dir-' + name + shape)
        state.mkdir()
        lock = state / name
        for path in (lock, Path(str(lock) + '.steal')):
            path.mkdir()
            owner = path / (path.name + '.owner.fixture') if shape == 'nested' else path
            owner.mkdir(exist_ok=True)
            (owner / 'pid').write_text(dead + '\n')
            (owner / 'pid-start').write_text('dead holder\n')
            os.utime(owner, (1, 1))
            os.utime(path, (1, 1))
        result = subprocess.run(
            ['bash', '-c', '. "$1"; fm_lock_acquire_wait "$2" || exit 10; '
             '[ -L "$2" ] || exit 11; fm_lock_release "$2"', '_', lib, str(lock)],
            env=dict(os.environ, FM_STATE_OVERRIDE=str(state)),
            capture_output=True, text=True, timeout=10)
        assert result.returncode == 0, (name, shape, result.stderr)
        assert list(state.iterdir()) == [], list(state.iterdir())
PY
  pass "dead real-directory primary and steal locks recover without leaked owners"
}

test_lock_real_directory_live_nested_owner() {
  python3 - "$LIB" "$TMP_ROOT" "$(dead_pid)" <<'PY' || fail "live nested lock owner"
import os
from pathlib import Path
import subprocess
import sys

lib, root, dead = sys.argv[1:]
for suffix in ('', '.steal'):
    state = Path(root) / ('real-dir-live' + suffix)
    state.mkdir()
    lock = state / '.lock.acquire'
    for path in (lock, Path(str(lock) + '.steal')):
        path.mkdir()
        (path / 'pid').write_text(dead + '\n')
        owner = path / (path.name + '.owner.fixture')
        owner.mkdir()
        (owner / 'pid').write_text(str(os.getpid()) + '\n' if path == Path(str(lock) + suffix)
                                   else dead + '\n')
        os.utime(owner, (1, 1))
        os.utime(path, (1, 1))
    result = subprocess.run(
        ['bash', '-c', '. "$1"; if fm_lock_try_acquire "$2"; then exit 10; fi',
         '_', lib, str(lock)], env=dict(os.environ, FM_STATE_OVERRIDE=str(state)),
        capture_output=True, text=True, timeout=10)
    assert result.returncode == 0, result.stderr
    live_owner = Path(str(lock) + suffix) / (lock.name + suffix + '.owner.fixture')
    assert (live_owner / 'pid').read_text().strip() == str(os.getpid())
PY
  pass "a live nested owner blocks reclamation even in an old directory"
}

test_lock_real_directory_named_refusal() {
  python3 - "$LIB" "$TMP_ROOT" "$(dead_pid)" <<'PY' || fail "named directory-lock refusal"
import os
from pathlib import Path
import subprocess
import sys

lib, root, dead = sys.argv[1:]
for suffix in ('', '.steal'):
    state = Path(root) / ('real-dir-refusal' + suffix)
    state.mkdir()
    lock = state / '.lock.acquire'
    wedged = Path(str(lock) + suffix)
    for path in (lock, Path(str(lock) + '.steal')):
        path.mkdir()
        (path / 'pid').write_text(dead + '\n')
        os.utime(path, (1, 1))
    (wedged / 'unrecognized-record').write_text('preserve me\n')
    os.utime(wedged, (1, 1))
    result = subprocess.run(
        ['bash', '-c', '. "$1"; fm_lock_acquire_wait_bounded "$2" 5', '_', lib, str(lock)],
        env=dict(os.environ, FM_STATE_OVERRIDE=str(state)),
        capture_output=True, text=True, timeout=10)
    assert result.returncode != 0, result
    assert 'cannot reclaim lock directory ' + str(wedged) in result.stderr, result.stderr
    assert (wedged / 'unrecognized-record').read_text() == 'preserve me\n'
    assert not list(state.glob('*.owner.*')), list(state.iterdir())
PY
  pass "unreapable real-directory locks refuse promptly naming the wedged path"
}

test_lock_real_directory_permission_refusal() {
  if [ "$(id -u)" -eq 0 ]; then
    pass "SKIP permission refusal: root bypasses directory search permissions"
    return
  fi
  # Triage #8275 requires a prompt named refusal. Missing search permission
  # must not turn either session claim path back into an unbounded wait.
  python3 - "$LIB" "$ROOT/bin/fm-lock.sh" "$TMP_ROOT" "$(dead_pid)" <<'PY' || fail "inaccessible directory-lock refusal"
import os
from pathlib import Path
import shutil
import subprocess
import sys

lib, script, root, dead = sys.argv[1:]
fixture = Path(root) / 'permission-refusal'
fixture.mkdir()
harness = fixture / 'claude'
harness.symlink_to(shutil.which('bash'))
for mode in ('library', 'new-session', 'own-session'):
    for suffix in ('', '.steal'):
        home = fixture / (mode + suffix)
        state = home / 'state'
        state.mkdir(parents=True)
        lock = state / '.lock.acquire'
        wedged = Path(str(lock) + suffix)
        for path in (lock, Path(str(lock) + '.steal')):
            path.mkdir()
            (path / 'pid').write_text(dead + '\n')
            os.utime(path, (1, 1))
        wedged.chmod(0o600)
        try:
            probe = subprocess.run(['bash', '-c', 'cd -- "$1"', '_', str(wedged)],
                                   capture_output=True, timeout=5)
            if probe.returncode == 0:
                print('SKIP permission refusal: filesystem does not enforce search permissions')
                sys.exit(0)
            env = dict(os.environ, FM_HOME=str(home), FM_STATE_OVERRIDE=str(state))
            for name in ('CLAUDE_CODE_SESSION_ID', 'CLAUDE_PID'):
                env.pop(name, None)
            if mode == 'library':
                command = ['bash', '-c', '. "$1"; fm_lock_acquire_wait_bounded "$2" 5',
                           '_', lib, str(lock)]
            else:
                command = [str(harness), '-c', 'if [ "$2" = own-session ]; then '
                           'printf "%s\\n" "$$" > "$FM_HOME/state/.lock"; fi; '
                           'bash "$1"; rc=$?; exit "$rc"', '_', script, mode]
            result = subprocess.run(command, env=env, capture_output=True, text=True, timeout=10)
            assert result.returncode == 1, (mode, suffix, result)
            assert 'cannot reclaim lock directory ' + str(wedged) in result.stderr, result.stderr
            assert 'lock acquired:' not in result.stdout, result.stdout
            assert wedged.is_dir() and not wedged.is_symlink()
            assert not list(state.glob('*.owner.*')), list(state.iterdir())
        finally:
            wedged.chmod(0o700)
        assert (wedged / 'pid').read_text() == dead + '\n'
PY
  pass "inaccessible primary and steal directories refuse by name on both session claim paths"
}

test_lock_inaccessible_directory_replacement_is_retriable() {
  if [ "$(id -u)" -eq 0 ]; then
    pass "SKIP permission replacement: root bypasses directory search permissions"
    return
  fi
  # Pause immediately after a real cd failure. A concurrent removal or
  # successor publication must not be diagnosed as a stable blocked directory.
  python3 - "$LIB" "$TMP_ROOT" <<'PY' || fail "inaccessible directory replacement safety"
import os
from pathlib import Path
import subprocess
import sys
import time

lib, root = sys.argv[1:]
for suffix in ('', '.steal'):
    for replacement in ('removed', 'directory', 'symlink'):
        state = Path(root) / ('permission-replacement-' + replacement + suffix)
        state.mkdir()
        lock = state / ('.lock.acquire' + suffix)
        lock.mkdir()
        os.utime(lock, (1, 1))
        lock.chmod(0o600)
        probe = subprocess.run(['bash', '-c', 'cd -- "$1"', '_', str(lock)],
                               capture_output=True, timeout=5)
        if probe.returncode == 0:
            lock.chmod(0o700)
            print('SKIP permission replacement: filesystem does not enforce search permissions')
            sys.exit(0)
        old = state / 'old-directory'
        ready, resume = state / 'ready', state / 'resume'
        child = subprocess.Popen(
            ['bash', '-c', '''
. "$1"
cd() {
  if [ "${1:-}" = -- ] && [ "${2:-}" = "$lock_path" ]; then
    builtin cd "$@" && return 0
    : > "$ready"
    while [ ! -e "$resume" ]; do sleep 0.01; done
    return 1
  fi
  builtin cd "$@"
}
if fm_lock_reap_dead_directory "$lock_path"; then exit 10; fi
[ -z "${FM_LOCK_RECLAIM_FAILED_PATH:-}" ] || exit 11
''', '_', lib],
            env=dict(os.environ, FM_STATE_OVERRIDE=str(state), lock_path=str(lock),
                     ready=str(ready), resume=str(resume)),
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            deadline = time.monotonic() + 5
            while not ready.exists() and child.poll() is None and time.monotonic() < deadline:
                time.sleep(0.01)
            assert ready.exists(), 'real failed cd was never reached'
            lock.rename(old)
            if replacement != 'removed':
                owner = state / 'successor' if replacement == 'symlink' else lock
                owner.mkdir()
                (owner / 'pid').write_text(str(os.getpid()) + '\n')
                (owner / 'record').write_text('preserve successor\n')
                if replacement == 'symlink':
                    lock.symlink_to(owner)
            resume.touch()
            out, err = child.communicate(timeout=5)
            assert child.returncode == 0, (replacement, out, err)
            if replacement == 'removed':
                assert not lock.exists()
            else:
                assert (lock / 'pid').read_text() == str(os.getpid()) + '\n'
                assert (lock / 'record').read_text() == 'preserve successor\n'
                assert lock.is_symlink() == (replacement == 'symlink')
        finally:
            if child.poll() is None:
                child.kill()
            child.wait()
            (old if old.exists() else lock).chmod(0o700)
PY
  pass "failed directory entry stays retriable after concurrent removal or replacement"
}

test_lock_real_directory_default_wait() {
  python3 - "$LIB" "$TMP_ROOT" "$(dead_pid)" <<'PY' || fail "ordinary directory-lock wait"
import os
from pathlib import Path
import subprocess
import sys
import time

lib, root, dead = sys.argv[1:]
state = Path(root) / 'real-dir-default-wait'
state.mkdir()
lock = state / '.contend.lock'
lock.mkdir()
(lock / 'pid').write_text(dead + '\n')
record = lock / 'unrecognized-record'
record.write_text('preserve me\n')
os.utime(lock, (1, 1))
child = subprocess.Popen(
    ['bash', '-c', '. "$1"; fm_lock_acquire_wait "$2" || exit 10; fm_lock_release "$2"',
     '_', lib, str(lock)], env=dict(os.environ, FM_STATE_OVERRIDE=str(state)),
    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
try:
    for _ in range(100):
        if not (lock / 'pid').exists():
            break
        time.sleep(0.05)
    assert not (lock / 'pid').exists(), 'reclamation was never attempted'
    assert child.poll() is None, 'ordinary wait returned without ownership'
    assert record.read_text() == 'preserve me\n'
    # Hand the directory back and never touch it again. A missing pid proves a
    # reclaim attempt started, not that it finished: the waiter removes the
    # known files about a millisecond before its own rmdir, so re-aging the
    # directory here raced that rmdir and died on a path the waiter had
    # already reclaimed. Removing the residue is still the only thing that can
    # let any rmdir succeed; whether the in-flight attempt takes it or the next
    # one does after the empty-pid grace (max(FM_LOCK_STALE_AFTER, 2)s), the
    # acquisition lands well inside the bound below.
    record.unlink()
    out, err = child.communicate(timeout=10)
    assert child.returncode == 0, (out, err)
finally:
    if child.poll() is None:
        child.kill()
    child.wait()
PY
  pass "ordinary wait keeps waiting until directory residue can be reclaimed"
}

test_lock_failed_create_discards_owner() {
  local dir state
  dir=$(make_case lock-failed-create-cleanup)
  state="$dir/state"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_owner_dir() {
      mktemp -d "$1.owner.XXXXXX"
      return 1
    }
    if fm_lock_try_create "$2"; then exit 10; fi
    for owner in "$2.owner."*; do
      [ ! -d "$owner" ] || exit 11
    done
  ' _ "$LIB" "$state/.contend.lock" || fail "failed owner publication leaked its staging directory"
  pass "failed owner publication discards the staging directory"
}

test_session_lock_real_directory_residue() {
  python3 - "$ROOT/bin/fm-lock.sh" "$TMP_ROOT" "$(dead_pid)" <<'PY' || fail "session-lock directory recovery/refusal"
import os
from pathlib import Path
import shutil
import subprocess
import sys

script, root, dead = sys.argv[1:]
harness = Path(root) / 'claude'
harness.symlink_to(shutil.which('bash'))
for mode in ('recover', 'refuse', 'own-refuse'):
    home = Path(root) / ('session-real-dir-' + mode)
    state = home / 'state'
    state.mkdir(parents=True)
    lock = state / '.lock.acquire'
    for path in (lock, Path(str(lock) + '.steal')):
        path.mkdir()
        owner = path / (path.name + '.owner.fixture')
        owner.mkdir()
        (owner / 'pid').write_text(dead + '\n')
        os.utime(owner, (1, 1))
        os.utime(path, (1, 1))
    if mode != 'recover':
        (lock / 'unrecognized-record').write_text('preserve me\n')
        os.utime(lock, (1, 1))
    env = dict(os.environ, FM_HOME=str(home), FM_STATE_OVERRIDE=str(state))
    for name in ('CLAUDE_CODE_SESSION_ID', 'CLAUDE_PID'):
        env.pop(name, None)
    result = subprocess.run(
        [str(harness), '-c', 'if [ "$2" = own-refuse ]; then '
         'printf "%s\\n" "$$" > "$FM_HOME/state/.lock"; fi; '
         'bash "$1"; rc=$?; exit "$rc"', '_', script, mode],
        env=env, capture_output=True, text=True, timeout=15)
    if mode == 'recover':
        assert result.returncode == 0, result.stderr
        assert 'lock acquired:' in result.stdout, result.stdout
    else:
        assert result.returncode == 1, (mode, result)
        assert 'cannot reclaim lock directory ' + str(lock) in result.stderr, result.stderr
        assert 'lock acquired:' not in result.stdout, result.stdout
    assert not list(state.glob('*.owner.*')), list(state.iterdir())
PY
  pass "session-lock acquisition recovers directory residue and honors named refusal on both claim paths"
}

test_lock_empty_pid_uses_minimum_grace() {
  local dir state lockdir out
  dir=$(make_case lock-empty-grace)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  mkdir "$lockdir"
  out=$(FM_LOCK_STALE_AFTER=0 FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    if fm_lock_try_acquire "$2"; then rc=0; else rc=1; fi
    printf "rc=%s held=%s\n" "$rc" "${FM_LOCK_HELD_PID:-}"
  ' _ "$LIB" "$lockdir")
  case "$out" in
    *"rc=1"*) ;;
    *) fail "empty mid-acquire lock was stolen with zero stale threshold: $out" ;;
  esac
  [ -d "$lockdir" ] || fail "empty mid-acquire lock dir was removed during grace"
  [ ! -e "$lockdir/pid" ] || fail "empty mid-acquire lock gained a pid during grace"
  pass "empty mid-acquire lock keeps a minimum grace"
}

test_lock_late_claim_loses_after_recreate() {
  local dir state lockdir out
  dir=$(make_case lock-late-claim)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  out=$(FM_LOCK_STALE_AFTER=0 FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    owner1=$(fm_lock_owner_dir "$2") || exit 20
    ln -s "$owner1" "$2" || exit 21
    touch -h -t 200001010000 "$2" 2>/dev/null || sleep 2
    if ! fm_lock_try_acquire "$2"; then exit 22; fi
    before=$(cat "$2/pid" 2>/dev/null || true)
    if fm_lock_claim "$2" "$owner1"; then late=won; else late=lost; fi
    after=$(cat "$2/pid" 2>/dev/null || true)
    current_owner=$(readlink "$2" 2>/dev/null || true)
    printf "late=%s before=%s after=%s owner_changed=%s\n" "$late" "$before" "$after" "$([ "$current_owner" != "$owner1" ] && echo yes || echo no)"
  ' _ "$LIB" "$lockdir")
  case "$out" in
    *"late=lost"*) ;;
    *) fail "late original claimant succeeded after lock recreation: $out" ;;
  esac
  case "$out" in
    *"owner_changed=yes"*) ;;
    *) fail "stale owner was not replaced before late claim: $out" ;;
  esac
  before=${out#*before=}; before=${before%% *}
  after=${out#*after=}; after=${after%% *}
  [ -n "$before" ] || fail "recreated lock did not record a pid: $out"
  [ "$before" = "$after" ] || fail "late claim changed the recreated lock pid: $out"
  pass "late original claimant cannot claim a recreated lock"
}

test_lock_bounded_wait_earns_one_grace_window_for_unpublished_pid() {
  # A creator killed inside its claim write leaves a linked owner dir with no
  # pid. Every contender defers to that residue as a fresh mid-acquire lock
  # for the whole freshness window, so a bounded wait no larger than the
  # window could never become reclaimable: it would return 1 on its deadline
  # while the lock sat un-stealable one tick away. The bounded wait earns one
  # extra freshness window for that unpublished-pid case only; a lock with a
  # published live holder still fails at the original bound.
  local dir state lockdir out pid live live_elapsed
  dir=$(make_case lock-bounded-unpublished-pid)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  sleep 30 &
  live=$!
  fm_test_track_pid "$live"
  out=$(FM_LOCK_STALE_AFTER=2 FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    live=$4
    owner=$(fm_lock_owner_dir "$2") || exit 20
    ln -s "$owner" "$2" || exit 21
    start=$SECONDS
    if fm_lock_acquire_wait_max "$2" 1; then rc=0; else rc=1; fi
    printf "rc=%s elapsed=%s pid=%s\n" "$rc" "$((SECONDS - start))" "$(cat "$2/pid" 2>/dev/null || true)"
    fm_lock_release "$2" || true
    owner=$(fm_lock_owner_dir "$3") || exit 22
    printf "%s\n" "$live" > "$owner/pid" || exit 23
    ln -s "$owner" "$3" || exit 24
    start=$SECONDS
    if fm_lock_acquire_wait_max "$3" 1; then rc=0; else rc=1; fi
    printf "live_rc=%s live_elapsed=%s\n" "$rc" "$((SECONDS - start))"
  ' _ "$LIB" "$lockdir" "$state/.contend-live.lock" "$live")
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  case "$out" in
    *"rc=0"*) ;;
    *) fail "bounded wait did not outlast an unpublished-pid lock: $out" ;;
  esac
  pid=${out#*pid=}; pid=${pid%% *}
  [ -n "$pid" ] || fail "bounded wait left the lock unowned after reclaim: $out"
  case "$out" in
    *"live_rc=1"*) ;;
    *) fail "bounded wait no longer bounds a published live holder: $out" ;;
  esac
  live_elapsed=${out##*live_elapsed=}
  case "$live_elapsed" in
    ''|*[!0-9]*) fail "missing live-holder elapsed time: $out" ;;
  esac
  # Original bound (1s) plus one default freshness window (2s). This leaves
  # nearly two seconds of scheduling slack but rejects the extra grace wait.
  [ "$live_elapsed" -lt 3 ] || fail "published live holder earned unpublished-pid grace: $out"
  pass "bounded wait earns one grace window for an unpublished-pid lock, still bounds a live holder"
}

assert_bounded_deadline_result() {
  local mode=$1 expected=$2 dir out
  dir=$(make_case "bounded-deadline-$mode")
  out=$(FM_LOCK_STALE_AFTER=3600 FM_STATE_OVERRIDE="$dir/state" bash -c '
    . "$1"
    lock=$2
    mode=$3
    mkdir "$lock" "$lock.steal" || exit 20
    printf "%s\n" "$4" > "$lock.steal/pid"
    sleep 300 &
    holder=$!
    trap "kill $holder 2>/dev/null || true; wait $holder 2>/dev/null || true" EXIT
    printf "%s\n" "$holder" > "$lock/pid"
    _fm_wake_require_timeout || exit 21
    fm_run_timed() {
      case "$mode" in
        unpublished) rm "$lock/pid" ;;
        exited) kill "$holder"; wait "$holder" 2>/dev/null || true ;;
        absent) rm "$lock/pid"; rmdir "$lock" ;;
        malformed) printf "invalid\n" > "$lock/pid" ;;
        file) rm "$lock/pid"; rmdir "$lock"; printf "invalid\n" > "$lock" ;;
      esac
      return 124
    }
    rc=0
    fm_lock_acquire_wait_bounded "$lock" 1 || rc=$?
    case "$mode" in
      live) [ "${FM_LOCK_HELD_PID:-}" = "$holder" ] || exit 22 ;;
      *) [ -z "${FM_LOCK_HELD_PID:-}" ] || exit 23 ;;
    esac
    printf "%s\n" "$rc"
  ' _ "$LIB" "$dir/state/.contend.lock" "$mode" "$$") || fail "$mode deadline fixture failed"
  [ "$out" = "$expected" ] || fail "$mode deadline returned $out, expected $expected"
}

test_bounded_deadline_unpublished_holder() {
  assert_bounded_deadline_result unpublished 124
  pass "bounded deadline with an unpublished holder is retriable"
}

test_bounded_deadline_exited_holder() {
  assert_bounded_deadline_result exited 124
  pass "bounded deadline with an exited holder is retriable"
}

test_bounded_deadline_released_lock() {
  assert_bounded_deadline_result absent 124
  pass "bounded deadline with a released lock is retriable"
}

test_bounded_deadline_live_holder() {
  assert_bounded_deadline_result live 124
  pass "bounded deadline preserves the live holder advisory"
}

test_bounded_deadline_malformed_lock() {
  assert_bounded_deadline_result malformed 1
  assert_bounded_deadline_result file 1
  pass "bounded deadline rejects malformed pid data and non-directory locks"
}

test_lock_paused_mid_acquire_claim_fails_during_steal() {
  local dir state lockdir out pid
  dir=$(make_case lock-paused-claim-steal)
  state="$dir/state"
  lockdir="$state/.contend.lock"
  out=$(FM_LOCK_STALE_AFTER=0 FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    owner=$(fm_lock_owner_dir "$2") || exit 20
    ln -s "$owner" "$2" || exit 21
    fm_lock_try_acquire "$2.steal" || exit 22
    steal_owner=${FM_LOCK_OWNER_DIR:-}
    if fm_lock_claim "$2" "$owner"; then late=won; else late=lost; fi
    if fm_lock_try_create "$2" "$steal_owner"; then stealer=won; else stealer=lost; fi
    pid=$(cat "$2/pid" 2>/dev/null || true)
    printf "late=%s stealer=%s pid=%s\n" "$late" "$stealer" "$pid"
  ' _ "$LIB" "$lockdir")
  case "$out" in
    *"late=lost"*) ;;
    *) fail "paused claimant succeeded while steal mutex was held: $out" ;;
  esac
  case "$out" in
    *"stealer=won"*) ;;
    *) fail "stealer could not claim after paused claimant backed off: $out" ;;
  esac
  pid=${out#*pid=}; pid=${pid%% *}
  [ -n "$pid" ] || fail "stealer claim did not record a pid: $out"
  pass "paused mid-acquire claimant backs off to active stealer"
}

test_watch_restart_rejects_reused_pid() {
  local dir state fakebin out live pid i
  dir=$(make_case restart-reused-pid)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/restart.out"
  sleep 300 &
  live=$!
  fm_test_track_pid "$live"
  mkdir "$state/.watch.lock"
  printf '%s\n' "$live" > "$state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$state/.watch.lock/fm-home"
  printf '%s\n' "$WATCH" > "$state/.watch.lock/watcher-path"
  printf '%s\n' "stale watcher identity" > "$state/.watch.lock/pid-identity"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH_ARM" --restart > "$out" &
  pid=$!
  fm_test_track_pid "$pid"
  i=0
  while [ "$i" -lt 80 ] && is_live_non_zombie "$pid"; do
    sleep 0.1
    i=$((i + 1))
  done
  is_live_non_zombie "$pid" \
    && fail "restart did not surface recovery after replacing a reused-pid lock"
  wait "$pid" 2>/dev/null || true
  grep -F 'check: rearm-resurface' "$out" >/dev/null \
    || fail "restart replaced reused-pid lock without surfacing recovery: $(cat "$out")"
  is_live_non_zombie "$live" || fail "restart killed a reused unrelated pid"
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  pass "watch restart preserves recovery without signaling a reused pid"
}

test_watch_restart_attaches_to_healthy_peer() {
  local dir state fakebin out peer_ready peer identity armpid status i
  dir=$(make_case restart-healthy-peer)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/restart.out"
  peer_ready="$dir/peer.ready"
  node -e 'const fs = require("node:fs"); process.on("SIGTERM", () => {}); fs.writeFileSync(process.argv[1], "ready\n"); setTimeout(() => {}, 300000)' "$peer_ready" &
  peer=$!
  fm_test_track_pid "$peer"
  i=0
  while [ "$i" -lt 50 ] && [ ! -s "$peer_ready" ]; do
    sleep 0.1
    i=$((i + 1))
  done
  if [ ! -s "$peer_ready" ]; then
    kill -KILL "$peer" 2>/dev/null || true
    wait "$peer" 2>/dev/null || true
    fail "TERM-resistant peer did not become ready"
  fi
  identity=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$peer") || fail "could not identify peer pid"
  mkdir "$state/.watch.lock"
  printf '%s\n' "$peer" > "$state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$state/.watch.lock/fm-home"
  printf '%s\n' "$WATCH" > "$state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$state/.watch.lock/pid-identity"
  touch "$state/.last-watcher-beat"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_ARM_ATTACH_POLL=0.1 FM_ARM_SUCCESSOR_CONFIRM_TIMEOUT=1 "$WATCH_ARM" --restart > "$out" &
  armpid=$!
  fm_test_track_pid "$armpid"
  i=0
  while [ "$i" -lt 80 ]; do
    grep -qF "watcher: attached pid=$peer" "$out" 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
  done
  grep -qF "watcher: attached pid=$peer" "$out" || fail "restart did not attach to the verified healthy peer: $(cat "$out")"
  is_live_non_zombie "$armpid" || fail "restart arm exited instead of following the healthy peer"
  is_live_non_zombie "$peer" || fail "restart killed a TERM-resistant peer unexpectedly"
  kill -KILL "$peer" 2>/dev/null || true
  wait "$peer" 2>/dev/null || true
  wait_for_exit "$armpid" 80
  status=$?
  [ "$status" -ne 0 ] && [ "$status" -ne 124 ] || fail "restart arm did not fail after its attached peer ended without a successor (status $status)"
  grep -qF 'watcher: FAILED - cycle ended without an actionable reason' "$out" || fail "restart arm did not surface the attached cycle end"
  pass "watch restart attaches to a verified healthy peer and later surfaces a successor gap"
}

test_watcher_self_evicts_on_lock_takeover() {
  local dir state fakebin out pid i lock_pid
  dir=$(make_case self-evict)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=0.2 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  fm_test_track_pid "$pid"
  i=0
  while [ "$i" -lt 80 ]; do
    [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$pid" ] \
      && [ -s "$state/.watch.lock/pid-identity" ] \
      && [ -e "$state/.last-watcher-beat" ] \
      && break
    sleep 0.1
    i=$((i + 1))
  done
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$pid" ] \
    && [ -s "$state/.watch.lock/pid-identity" ] \
    && [ -e "$state/.last-watcher-beat" ] \
    || fail "watcher did not finish publishing its lock ownership"
  # Simulate a second watcher taking over the singleton lock. $$ (the test
  # runner) is a live pid that is not the watcher.
  printf '%s\n' "$$" > "$state/.watch.lock/pid"
  wait_for_exit "$pid" 60 || fail "watcher did not self-evict after lock takeover"
  lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  [ "$lock_pid" = "$$" ] || fail "self-evicting watcher clobbered the new holder's lock (got '$lock_pid')"
  pass "watcher self-evicts when the lock pid no longer names it"
}

test_watcher_exits_on_state_teardown_during_startup() {
  # A state directory torn down and recreated at the same path just after the
  # watcher claimed its lock - before the main loop - is still a teardown: the
  # empty lock in the recreated directory was never released by a successor.
  local dir state fakebin out pid end stopped rc
  dir=$(make_case startup-teardown)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=1 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2>&1 &
  pid=$!
  fm_test_track_pid "$pid"
  # watcher-path is written only after the claim, a few lines before the main
  # loop, so pause the watcher the moment it appears.
  stopped=0
  end=$((SECONDS + 20))
  while [ "$SECONDS" -lt "$end" ] && is_live_non_zombie "$pid"; do
    [ -e "$state/.watch.lock/watcher-path" ] && kill -STOP "$pid" 2>/dev/null && { stopped=1; break; }
  done
  [ "$stopped" -eq 1 ] || fail "watcher never finished claiming its lock: $(cat "$out")"
  # Stopping the watcher shell does not stop its already-forked helpers.
  # Atomically detach the old directory instead of racing their writes with
  # recursive deletion. Retain it until fixture cleanup so its inode cannot
  # be reused for the replacement and mistaken for a successor's release.
  mv "$state" "$dir/retired-state" || fail "could not detach startup state"
  mkdir -p "$state" || fail "could not recreate startup state"
  kill -CONT "$pid" 2>/dev/null || true
  # wait_for_exit returns the watcher's own status, or TERMs a watcher that
  # kept running in the torn-down directory.
  rc=0
  wait_for_exit "$pid" 100 || rc=$?
  [ "$rc" -eq 1 ] || fail "watcher read a startup teardown as a successor's release (exit $rc): $(cat "$out")"
  grep -q '^watcher: exiting - state directory was torn down' "$out" \
    || fail "watcher exited without its teardown reason: $(cat "$out")"
  pass "watcher exits 1 with its reason when its state directory is torn down and recreated during startup"
}

test_arm_self_eviction_is_loud_without_successor() {
  local dir state fakebin armout armpid watcher_pid status i
  dir=$(make_case arm-self-evict)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  # The arm's confirmation budget bounds a REAL child startup (fork, exec, lock
  # acquisition, beacon publication), so this case holds the arm to production's
  # own budget rather than a shrunken fixture one: a one-second budget turned
  # ordinary CPU contention into an honest "FAILED - no live watcher with a fresh
  # beacon" and broke this case's premise under full-suite load (issue #2844).
  # It stays at the production default rather than something roomier because the
  # same budget bounds the successor wait this case deliberately spends below.
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=0.2 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH_ARM" > "$armout" &
  armpid=$!
  fm_test_track_pid "$armpid"
  i=0
  while [ "$i" -lt 80 ]; do
    grep -qF 'watcher: started pid=' "$armout" 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
  done
  watcher_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  grep -qF "watcher: started pid=$watcher_pid" "$armout" || fail "arm did not start before self-eviction check"

  # A live but identity-mismatched replacement lock makes the owned watcher
  # self-evict normally. With no verified successor, the arm must turn that
  # otherwise clean empty close into the typed nonzero failure.
  printf '%s\n' "$$" > "$state/.watch.lock/pid"
  wait_for_exit "$armpid" "$ARM_FAIL_EXIT_POLLS"
  status=$?
  [ "$status" -ne 0 ] && [ "$status" -ne 124 ] || fail "self-evicted arm did not fail nonzero (status $status)"
  grep -qF 'watcher: FAILED - cycle ended without an actionable reason' "$armout" || fail "self-evicted arm omitted the typed cycle-end failure"
  grep -q "reason=unexpected-clean-exit" "$state/.watch-cycle-exits.log" || fail "self-evicted cycle was not classified in the lifecycle ledger"
  pass "arm turns clean self-eviction without a successor into a typed failure"
}

test_arm_attaches_and_waits_for_live_fresh_watcher() {
  local dir state fakebin out armout i wpid armpid status
  dir=$(make_case arm-attach)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  armout="$dir/arm.out"
  # A genuinely live watcher with a fresh beacon already holds the singleton.
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2>&1 &
  wpid=$!
  fm_test_track_pid "$wpid"
  i=0
  while [ "$i" -lt 60 ]; do
    [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$wpid" ] && [ -e "$state/.last-watcher-beat" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$wpid" ] || fail "seed watcher did not take the lock"
  # Arming must attach to the existing watcher, NOT start a second one, and NOT
  # exit while the seed still holds the healthy lock. Bound the successor-gap
  # wait independently of the cold-start confirmation budget.
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_ARM_ATTACH_POLL=0.1 FM_ARM_SUCCESSOR_CONFIRM_TIMEOUT=1 "$WATCH_ARM" > "$armout" &
  armpid=$!
  fm_test_track_pid "$armpid"
  i=0
  while [ "$i" -lt 80 ]; do
    grep -qF "watcher: attached pid=$wpid" "$armout" 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
  done
  grep -qF "watcher: attached pid=$wpid" "$armout" || fail "arm did not report attach to the live watcher"
  ! grep -qF 'watcher: started' "$armout" || fail "arm started a second watcher behind a healthy one"
  ! grep -qF 'watcher: FAILED' "$armout" || fail "arm reported FAILED for a healthy watcher"
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$wpid" ] || fail "arm disturbed the healthy watcher's lock"
  is_live_non_zombie "$armpid" || fail "arm exited while the seed watcher was still healthy"
  # After the seed dies without a successor, the attached arm must fail loudly.
  stop_seed_watcher "$wpid" "$out"
  wait_for_exit "$armpid" 80
  status=$?
  [ "$status" -ne 0 ] && [ "$status" -ne 124 ] || fail "attached arm did not fail after seed died (status $status)"
  grep -qF 'watcher: FAILED - cycle ended without an actionable reason' "$armout" || fail "attached arm did not emit the typed cycle-end failure"
  pass "arm attaches to a live fresh watcher and fails loudly when that cycle has no successor"
}

test_attached_arm_signal_is_recorded_in_cycle_ledger() {
  local dir state fakebin out armout i wpid armpid status
  dir=$(make_case attached-arm-signal-ledger)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  armout="$dir/arm.out"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2>&1 &
  wpid=$!
  fm_test_track_pid "$wpid"
  i=0
  while [ "$i" -lt 60 ]; do
    [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$wpid" ] && [ -e "$state/.last-watcher-beat" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$wpid" ] || fail "seed watcher did not take the lock"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_ARM_ATTACH_POLL=0.1 FM_ARM_CONFIRM_TIMEOUT=1 "$WATCH_ARM" > "$armout" &
  armpid=$!
  fm_test_track_pid "$armpid"
  i=0
  while [ "$i" -lt 80 ]; do
    grep -qF "watcher: attached pid=$wpid" "$armout" 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
  done
  grep -qF "watcher: attached pid=$wpid" "$armout" || fail "arm did not report attach before signal"
  kill -TERM "$armpid" 2>/dev/null || fail "could not signal the attached arm"
  wait_for_exit "$armpid" 80
  status=$?
  [ "$status" -eq 143 ] || fail "attached arm did not exit with TERM status (got $status)"
  grep -q "arm_pid=$armpid.*watcher_pid=$wpid.*origin=attached.*exit_code=143.*signal=TERM.*reason=arm-interrupted" "$state/.watch-cycle-exits.log" \
    || fail "attached arm signal was not recorded in the lifecycle ledger"
  is_live_non_zombie "$wpid" || fail "signaling an attached arm terminated the peer watcher"
  stop_seed_watcher "$wpid" "$out"
  pass "attached arm signals record a classified lifecycle entry"
}

test_arm_term_during_steal_waits_for_watcher_cleanup_trap() {
  local dir state fakebin armout armpid i dead pidfile real_ln status
  dir=$(make_case arm-term-mid-steal)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  pidfile="$dir/arm.pid"
  real_ln=$(command -v ln)
  mkdir "$state/.watch.lock"
  dead=$(dead_pid)
  printf '%s\n' "$dead" > "$state/.watch.lock/pid"
  mkdir -p "$fakebin"
  cat > "$fakebin/ln" <<'SH'
#!/usr/bin/env bash
last=
for arg do last=$arg; done
case "$last" in
  *.watch.lock.steal)
    sleep 0.2
    arm_pid=$(cat "$FM_TEST_ARM_PID_FILE" 2>/dev/null || true)
    [ -n "$arm_pid" ] && kill -TERM "$arm_pid" 2>/dev/null || true
    ;;
esac
exec "$FM_TEST_REAL_LN" "$@"
SH
  chmod +x "$fakebin/ln"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" \
    FM_TEST_REAL_LN="$real_ln" \
    FM_TEST_ARM_PID_FILE="$pidfile" FM_POLL=5 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH_ARM" > "$armout" 2>&1 &
  armpid=$!
  fm_test_track_pid "$armpid"
  printf '%s\n' "$armpid" > "$pidfile"
  i=0
  while [ "$i" -lt 100 ] && is_live_non_zombie "$armpid"; do
    [ -e "$state/.watch.lock.steal" ] && break
    sleep 0.02
    i=$((i + 1))
  done
  status=0
  wait_for_exit "$armpid" 150 || status=$?
  [ "$status" -eq 143 ] || fail "arm did not finish with TERM after stale-lock recovery (status $status)"
  [ ! -e "$state/.watch.lock.steal" ] && [ ! -L "$state/.watch.lock.steal" ] \
    || fail "TERM during startup left the steal marker behind"
  pass "arm defers TERM until startup watcher can run its lock cleanup"
}

test_arm_term_waits_out_a_stalled_claim() {
  local dir state fakebin armout pidfile release armpid real_ln status
  dir=$(make_case arm-term-stalled-startup)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  pidfile="$dir/arm.pid"
  release="$dir/release"
  real_ln=$(command -v ln)
  cat > "$fakebin/ln" <<'SH'
#!/usr/bin/env bash
last=
for arg do last=$arg; done
case "$last" in
  */.watch.lock)
    i=0
    while [ "$i" -lt 100 ] && [ ! -s "$FM_TEST_ARM_PID_FILE" ]; do
      sleep 0.02
      i=$((i + 1))
    done
    kill -TERM "$(cat "$FM_TEST_ARM_PID_FILE")" 2>/dev/null || true
    while [ ! -e "$FM_TEST_RELEASE" ]; do sleep 0.05; done
    ;;
esac
exec "$FM_TEST_REAL_LN" "$@"
SH
  chmod +x "$fakebin/ln"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" \
    FM_TEST_REAL_LN="$real_ln" \
    FM_TEST_ARM_PID_FILE="$pidfile" FM_TEST_RELEASE="$release" \
    FM_ARM_CONFIRM_TIMEOUT=2 FM_POLL=5 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH_ARM" > "$armout" 2>&1 &
  armpid=$!
  fm_test_track_pid "$armpid"
  printf '%s\n' "$armpid" > "$pidfile"
  sleep 5
  if ! is_live_non_zombie "$armpid"; then
    : > "$release"
    fail "arm TERM'd a startup still inside its singleton claim once the deadline passed"
  fi
  : > "$release"
  status=0
  wait_for_exit "$armpid" "$ARM_FAIL_EXIT_POLLS" || status=$?
  [ "$status" -eq 143 ] || fail "arm did not finish with TERM after a stalled startup (status $status)"
  grep -q 'reason=arm-interrupted.*lock_after=pid:none' "$state/.watch-cycle-exits.log" \
    || fail "stalled-claim TERM left lock evidence: $(cat "$state/.watch-cycle-exits.log")"
  assert_no_startup_lock_evidence "$state" "stalled-claim TERM"
  pass "arm TERM waits out a stalled singleton claim past the deadline and leaves no lock evidence"
}

test_arm_starts_and_self_heals() {
  # Arming with no confirmable watcher must FORK one and confirm it live + fresh
  # before reporting 'started' - whether the lock is empty (clean start) or held
  # by a dead pid with a fresh-looking leftover beacon (self-heal). It must never
  # report 'healthy' off a dead pid. One row per pre-state, one assertion block.
  local row dir state fakebin armout armpid i lock_pid dead_pid
  for row in clean dead-pid; do
    dir=$(make_case "arm-$row")
    state="$dir/state"
    fakebin="$dir/fakebin"
    armout="$dir/arm.out"
    dead_pid=
    if [ "$row" = dead-pid ]; then
      dead_pid=999999
      while kill -0 "$dead_pid" 2>/dev/null; do dead_pid=$((dead_pid + 1)); done
      mkdir "$state/.watch.lock"
      printf '%s\n' "$dead_pid" > "$state/.watch.lock/pid"
      printf '%s\n' "$dir" > "$state/.watch.lock/fm-home"
      printf '%s\n' "$WATCH" > "$state/.watch.lock/watcher-path"
      printf '%s\n' "dead watcher identity" > "$state/.watch.lock/pid-identity"
      touch "$state/.last-watcher-beat"
    fi
    PATH="$fakebin:$PATH" FM_HOME="$dir" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH_ARM" > "$armout" &
    armpid=$!
    fm_test_track_pid "$armpid"
    i=0
    while [ "$i" -lt 80 ]; do
      if [ "$row" = dead-pid ]; then
        is_live_non_zombie "$armpid" || break
      else
        grep -qF 'watcher: started pid=' "$armout" 2>/dev/null && break
      fi
      sleep 0.1; i=$((i + 1))
    done
    if [ "$row" = dead-pid ]; then
      is_live_non_zombie "$armpid" \
        && fail "arm did not surface recovery after reclaiming a dead-pid lock"
      wait "$armpid" 2>/dev/null || true
      grep -F 'check: rearm-resurface' "$armout" >/dev/null \
        || fail "arm reclaimed dead-pid lock without surfacing recovery: $(cat "$armout")"
      continue
    fi
    grep -qF 'watcher: started pid=' "$armout" || fail "arm ($row) did not report a started watcher"
    ! grep -qE 'watcher: (healthy|attached)' "$armout" || fail "arm ($row) wrongly reported attached/healthy instead of starting a fresh watcher"
    lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
    # The 'started' line prints only after the fresh watcher passed (live pid +
    # fresh beacon), so it doubles as proof the beacon was confirmed fresh.
    grep -F "watcher: started pid=$lock_pid (beacon fresh)" "$armout" >/dev/null \
      || fail "arm ($row) started line did not name the confirmed live watcher (lock '$lock_pid')"
    kill -0 "$lock_pid" 2>/dev/null || fail "arm ($row) confirmed-started watcher is not actually alive"
    kill "$armpid" "$lock_pid" 2>/dev/null || true
    wait "$armpid" 2>/dev/null || true
  done
  pass "arm starts cleanly and resurfaces recovery after a dead-pid lock"
}

test_arm_hup_cleans_child_and_temp_output() {
  local dir state fakebin armout i armpid lock_pid status
  dir=$(make_case arm-hup-cleanup)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH_ARM" > "$armout" &
  armpid=$!
  fm_test_track_pid "$armpid"
  i=0
  while [ "$i" -lt 80 ]; do
    grep -qF 'watcher: started pid=' "$armout" 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
  done
  grep -qF 'watcher: started pid=' "$armout" || fail "arm did not start before HUP cleanup check"
  lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  kill -HUP "$armpid" 2>/dev/null || fail "could not send HUP to arm"
  wait_for_exit "$armpid" 80
  status=$?
  [ "$status" -eq 129 ] || fail "arm did not exit with HUP status (got $status)"
  i=0
  while [ "$i" -lt 80 ] && is_live_non_zombie "$lock_pid"; do
    sleep 0.1
    i=$((i + 1))
  done
  ! is_live_non_zombie "$lock_pid" || fail "HUP cleanup left watcher child running"
  ! ls "$state"/.watch-arm-output.* >/dev/null 2>&1 || fail "HUP cleanup left temp output behind"
  pass "arm cleans child watcher and temp output on HUP"
}

test_arm_propagates_immediate_wake_before_confirmation() {
  local dir state fakebin armout drain_out check_file rc
  dir=$(make_case arm-immediate-wake)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  drain_out="$dir/drain.out"
  check_file="$state/task.check.sh"
  cat > "$check_file" <<'SH'
#!/usr/bin/env bash
printf 'merged: https://example.test/pr/7\n'
SH
  chmod 0700 "$check_file"
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-check-register.sh" task >/dev/null \
    || fail "could not register immediate-wake custom check"
  rc=0
  # This case asserts wake propagation, not the confirmation deadline, and its
  # child must also run the registered check before exiting: measured at 1.9-2.3s
  # idle but 9.1-13.1s at 3x CPU oversubscription, against an 11s production
  # budget. An explicit budget takes the deadline out of the assertion and costs
  # nothing on a passing run, because the arm returns as soon as the child
  # settles (issue #2844).
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=0 FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=0 FM_HEARTBEAT=999999 FM_ARM_CONFIRM_TIMEOUT=60 "$WATCH_ARM" > "$armout" || rc=$?
  [ "$rc" -eq 0 ] || fail "arm returned non-zero for an immediate wake (status $rc): $(cat "$armout")"
  grep -F "check: $check_file: merged: https://example.test/pr/7" "$armout" >/dev/null || fail "arm did not propagate the immediate check wake"
  ! grep -qF 'watcher: FAILED' "$armout" || fail "arm printed FAILED after a valid immediate wake"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" || fail "drain after immediate arm wake failed"
  grep "$(printf '\tcheck\t')" "$drain_out" | grep -F "$check_file" | grep -F 'merged: https://example.test/pr/7' >/dev/null || fail "immediate check wake was not queued"
  pass "arm propagates an immediate watcher wake before confirmation"
}

test_arm_waits_for_peer_beacon_after_child_stands_down() {
  local dir state fakebin armout peer identity armpid status i
  dir=$(make_case arm-peer-startup-race)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  sleep 300 &
  peer=$!
  fm_test_track_pid "$peer"
  identity=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$peer") || fail "could not identify peer pid"
  mkdir "$state/.watch.lock"
  printf '%s\n' "$peer" > "$state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$state/.watch.lock/fm-home"
  printf '%s\n' "$WATCH" > "$state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$state/.watch.lock/pid-identity"
  # Same budget contract as the self-eviction case: the owned child's real
  # startup and stand-down happen inside the arm's confirmation window, so the
  # window stays production-sized (issue #2844).
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_ARM_ATTACH_POLL=0.1 "$WATCH_ARM" > "$armout" &
  armpid=$!
  fm_test_track_pid "$armpid"
  # Synchronize on the owned child declining the live peer lock before making
  # the peer healthy. Sleeping for the same budget the arm spends made this
  # regression fixture race the confirmation deadline under full-suite load,
  # rather than testing the intended successor-handshake boundary.
  i=0
  while [ "$i" -lt 80 ]; do
    grep -qF "watcher: already running pid $peer" "$state"/.watch-arm-output.* 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
  done
  grep -qF "watcher: already running pid $peer" "$state"/.watch-arm-output.* 2>/dev/null \
    || fail "arm child did not stand down behind the peer watcher"
  touch "$state/.last-watcher-beat"
  i=0
  while [ "$i" -lt 80 ]; do
    grep -qF "watcher: attached pid=$peer" "$armout" 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
  done
  grep -qF "watcher: attached pid=$peer" "$armout" || fail "arm did not wait for and attach to the peer watcher: $(cat "$armout")"
  ! grep -qF 'watcher: FAILED' "$armout" || fail "arm falsely reported FAILED during peer startup race"
  is_live_non_zombie "$armpid" || fail "arm exited while the peer was still healthy"
  # After the peer dies without a successor, the attached arm must fail loudly.
  kill "$peer" 2>/dev/null || true
  wait "$peer" 2>/dev/null || true
  wait_for_exit "$armpid" "$ARM_FAIL_EXIT_POLLS"
  status=$?
  [ "$status" -ne 0 ] && [ "$status" -ne 124 ] || fail "attached arm did not fail after peer died (status $status): $(cat "$armout")"
  grep -qF 'watcher: FAILED - cycle ended without an actionable reason' "$armout" || fail "peer-attached arm did not emit the typed cycle-end failure"
  pass "arm attaches to a peer watcher after child stands down and surfaces a missing successor"
}

test_arm_fails_loud_when_no_fresh_watcher_confirmable() {
  local dir state fakebin armout live armpid status
  dir=$(make_case arm-failed-stale)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  sleep 300 &
  live=$!
  fm_test_track_pid "$live"
  # A live process holds the lock but is NOT a confirmable watcher (no identity),
  # and the beacon is stale. The fresh child cannot steal a LIVE lock, so no
  # watcher can ever be confirmed - the honest answer is FAILED, not healthy.
  mkdir "$state/.watch.lock"
  printf '%s\n' "$live" > "$state/.watch.lock/pid"
  touch -t 200001010000 "$state/.last-watcher-beat"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_ARM_CONFIRM_TIMEOUT=3 "$WATCH_ARM" > "$armout" &
  armpid=$!
  fm_test_track_pid "$armpid"
  wait_for_exit "$armpid" 120
  status=$?
  [ "$status" -ne 124 ] || fail "arm never returned for an unconfirmable watcher"
  [ "$status" -ne 0 ] || fail "arm exited zero when no fresh watcher could be confirmed"
  grep -F 'watcher: FAILED' "$armout" >/dev/null || fail "arm did not print a typed FAILED line"
  ! grep -qE 'watcher: (healthy|attached)' "$armout" || fail "arm reported attached/healthy off a stale beacon"
  ! grep -qF 'watcher: started' "$armout" || fail "arm falsely reported started"
  is_live_non_zombie "$live" || fail "arm killed the unrelated live lock holder"
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  pass "arm reports FAILED and exits non-zero when no fresh watcher can be confirmed"
}

test_cycle_exit_ledger_links_successor_and_stays_bounded() {
  local dir state fakebin armout check_file first_arm successor_arm successor_pid i size iteration
  dir=$(make_case cycle-ledger)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/first-arm.out"
  check_file="$state/task.check.sh"
  cat > "$check_file" <<'SH'
#!/usr/bin/env bash
printf 'done: synthetic cycle\n'
SH
  chmod 0700 "$check_file"
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-check-register.sh" task >/dev/null \
    || fail "could not register cycle-ledger check"

  # Same budget contract as the immediate-wake case above: the child's check
  # fires on its first poll and it exits by wake, not beacon, so grace stays
  # zero but the confirm deadline gets the explicit loaded-host budget.
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=0 FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=0 FM_HEARTBEAT=999999 FM_ARM_CONFIRM_TIMEOUT=60 "$WATCH_ARM" > "$armout" &
  first_arm=$!
  fm_test_track_pid "$first_arm"
  wait "$first_arm" || fail "first ledger cycle did not surface its actionable wake"
  grep -q "arm_pid=$first_arm.*reason=actionable-check.*successor=none" "$state/.watch-cycle-exits.log" \
    || fail "first ledger record omitted its actionable classification"
  drain_and_ack "$state" || fail "first ledger wake handling acknowledgement failed"

  rm -f "$check_file" "$state/task.check-trust"
  armout="$dir/successor-arm.out"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_WATCH_PREDECESSOR_ARM_PID="$first_arm" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH_ARM" > "$armout" &
  successor_arm=$!
  fm_test_track_pid "$successor_arm"
  wait_for_started "$armout" || fail "successor ledger cycle did not start"
  successor_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  grep -qF "watcher: started pid=$successor_pid" "$armout" || fail "successor ledger cycle did not start"
  grep -q "arm_pid=$first_arm.*successor=started:$successor_pid" "$state/.watch-cycle-exits.log" \
    || fail "predecessor ledger record was not linked to its verified successor"
  kill -HUP "$successor_arm" 2>/dev/null || true
  wait "$successor_arm" 2>/dev/null || true
  # The forced interruption is a watcher-down interval. Consume the prior
  # delivered wake before beginning independent ledger cycles, just as the
  # recovery handling turn does, so this fixture does not intentionally carry a
  # durable wake into the next arm.
  drain_and_ack "$state" || fail "recovery drain after forced arm interruption failed"

  # Produce enough short cycles to cross a deliberately small cap. The cap is
  # applied by the arm layer itself and keeps only complete ledger records.
  iteration=0
  while [ "$iteration" -lt 6 ]; do
    armout="$dir/bounded-$iteration.out"
    PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_WATCH_CYCLE_LOG_MAX_BYTES=1400 FM_WATCH_CYCLE_LOG_KEEP_LINES=2 FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH_ARM" > "$armout" &
    successor_arm=$!
    fm_test_track_pid "$successor_arm"
    wait_for_started "$armout" \
      || fail "bounded ledger cycle $iteration did not start"
    kill -HUP "$successor_arm" 2>/dev/null || true
    wait "$successor_arm" 2>/dev/null || true
    drain_and_ack "$state" \
      || fail "recovery drain after bounded ledger cycle $iteration failed"
    iteration=$((iteration + 1))
  done
  size=$(wc -c < "$state/.watch-cycle-exits.log" | tr -d '[:space:]')
  [ "$size" -le 1400 ] || fail "cycle ledger exceeded its configured cap ($size bytes)"
  ! grep -v '^arm_pid=.*watcher_pid=.*started_at=.*ended_at=.*exit_code=.*signal=.*reason=.*beacon_age=.*lock_before=.*lock_after=.*successor=' "$state/.watch-cycle-exits.log" | grep . >/dev/null \
    || fail "bounded lifecycle ledger contains a partial or malformed record"
  pass "cycle-exit ledger links a verified successor and remains size-capped"
}

# A child that claims the singleton quickly but is slow through the rest of
# startup must still confirm: the backstop tracks the guard grace (300s here)
# rather than the old 10s fork budget, so a stall above the legacy default is
# waited out, never TERM'd. FM_TEST_WATCHER_PRE_IDENTITY_DELAY holds the child
# after the claim before its lock identity exists.
test_arm_confirms_a_slow_post_claim_startup() {
  local dir state fakebin armout armpid lock_pid
  dir=$(make_case arm-slow-startup-confirm)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" \
    FM_TEST_WATCHER_PRE_IDENTITY_DELAY=15 \
    FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$WATCH_ARM" > "$armout" &
  armpid=$!
  fm_test_track_pid "$armpid"
  wait_for_started "$armout" \
    || fail "arm did not confirm a startup slower than the legacy budget: $(cat "$armout")"
  lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  grep -qF "watcher: started pid=$lock_pid" "$armout" \
    || fail "slow-startup arm named a different watcher pid"
  kill -HUP "$armpid" 2>/dev/null || true
  wait "$armpid" 2>/dev/null || true
  drain_and_ack "$state" || fail "drain after the slow-startup arm's interruption failed"
  pass "arm confirms a watcher whose post-claim startup exceeds the legacy budget"
}

# A live foreign .wake-queue.lock holder makes the child's bounded startup
# recovery read refuse inside FM_WATCHER_STARTUP_LOCK_BOUND; the child ends
# with the typed line, the arm relays it verbatim, and the same clean exit
# still publishes a drainable downtime. A predecessor's fresh beacon must not
# confirm the child while it is still blocked before its first poll.
test_arm_relays_a_startup_lock_held_by_live_pid() {
  local dir state fakebin armout holder status i
  dir=$(make_case arm-startup-lock-held)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1" || exit 1
    fm_lock_acquire_wait "$2" || exit 1
    : > "$3"
    i=0
    while [ ! -e "$4" ] && [ "$i" -lt 1200 ]; do sleep 0.1; i=$((i + 1)); done
    fm_lock_release "$2"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state/.wake-queue.lock" \
    "$dir/lock-held" "$dir/lock-release" &
  holder=$!
  fm_test_track_pid "$holder"
  i=0
  while [ ! -e "$dir/lock-held" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  if [ ! -e "$dir/lock-held" ]; then
    kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true
    fail "the fixture could not take the wake-queue lock"
  fi
  touch "$state/.last-watcher-beat"
  status=0
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" \
    FM_WATCHER_STARTUP_LOCK_BOUND=2 \
    FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$WATCH_ARM" > "$armout" 2>&1 || status=$?
  : > "$dir/lock-release"
  wait "$holder" 2>/dev/null || true
  [ "$status" -ne 0 ] || fail "arm exited zero while the child's startup lock was held"
  if grep -qF 'watcher: started' "$armout"; then
    fail "an inherited beacon confirmed a child that never polled: $(cat "$armout")"
  fi
  grep -F "watcher: FAILED - startup lock $state/.wake-queue.lock held by live pid" "$armout" \
    || fail "arm did not relay the typed startup-lock line: $(cat "$armout")"
  [ ! -e "$state/.watch.lock" ] \
    || fail "the refused child retained its singleton instead of publishing downtime"
  drain_and_ack "$state" \
    || fail "drain after the typed startup-lock failure did not present the downtime"
  pass "arm relays a live-holder startup-lock refusal and keeps the downtime drainable"
}

# A stop forced before the startup safe point - by the confirmation deadline
# (the FM_ARM_CONFIRM_TIMEOUT home override, here far below the startup) or by
# a signal - must wait for the child's published identity and TERM it there,
# so the child exits through its own cleanup and leaves no dead lock evidence
# at all: no singleton, no steal mutex, no micro-lock.
assert_no_startup_lock_evidence() {  # <state> <label>
  local state=$1 label=$2 lock owner
  for lock in .watch.lock .watch.lock.steal .wake-queue.lock .wake-queue.lock.steal \
    .watcher-down.lock .watcher-down.lock.steal; do
    if [ -e "$state/$lock" ] || [ -L "$state/$lock" ]; then
      fail "$label left $lock behind (pid $(cat "$state/$lock/pid" 2>/dev/null || echo none))"
    fi
    for owner in "$state/$lock".owner.*; do
      [ ! -e "$owner" ] && [ ! -L "$owner" ] \
        || fail "$label left staging owner $owner behind"
    done
  done
}

# Clean interruption requires removing unpublished self-owned staging, not a
# foreign acquirer's directory or the owner behind a still-published lock.
# This persisted-lock contract rejects both leaked staging and overbroad glob
# deletion; the expected state follows the clean-interruption ownership rule.
test_staged_owner_cleanup_preserves_other_acquirers() {
  local dir state
  dir=$(make_case staged-owner-cleanup)
  state="$dir/state"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1" || exit 1
    fm_current_pid me || exit 1
    lock="$2/.wake-queue.lock"
    scope="$me.fixture"
    for suffix in empty ours foreign published; do
      mkdir "$lock.owner.$scope.$suffix" || exit 1
    done
    mkdir "$lock.owner.other.empty" || exit 1
    printf "%s\n" "$me" > "$lock.owner.$scope.ours/pid"
    printf "%s\n" "$PPID" > "$lock.owner.$scope.foreign/pid"
    printf "%s\n" "$me" > "$lock.owner.$scope.published/pid"
    ln -s "$lock.owner.$scope.published" "$lock" || exit 1
    fm_lock_discard_staged_owners "$lock" "$scope" "$me"
    [ ! -e "$lock.owner.$scope.empty" ] || exit 2
    [ ! -e "$lock.owner.$scope.ours" ] || exit 3
    [ "$(cat "$lock.owner.$scope.foreign/pid")" = "$PPID" ] || exit 4
    [ -d "$lock.owner.other.empty" ] || exit 5
    [ "$(cat "$lock/pid")" = "$me" ] || exit 6
  ' _ "$LIB" "$state" || fail "staged-owner cleanup violated ownership boundaries"
  pass "staged-owner cleanup removes only unpublished empty or self-owned staging"
}

# The clean-interruption contract includes mutations still running in external
# children: cleanup must wait for them before releasing published locks and
# discarding staging. Delaying the real filesystem command after signalling the
# watcher deterministically rejects a release sweep that runs too early.
test_startup_cleanup_waits_for_inflight_lock_mutations() {
  local dir state fakebin tool sig pid status real_tool i
  for tool in mktemp ln; do
    real_tool=$(command -v "$tool")
    for sig in HUP TERM; do
      dir=$(make_case "inflight-$tool-$sig")
      state="$dir/state"
      fakebin="$dir/fakebin"
      mkdir "$state/.wake-queue.lock.owner.foreign"
      printf '%s\n' "$$" > "$state/.wake-queue.lock.owner.foreign/pid"
      cat > "$fakebin/$tool" <<'SH'
#!/usr/bin/env bash
# Model an external mutation that outlives the watcher's fatal signal, even
# on shells that also forward HUP to their command-substitution children.
trap '' HUP TERM
case "$*" in
  *".wake-queue.lock"*)
    if mkdir "$TEST_MUTATION_ONCE" 2>/dev/null; then
      pid=$(cat "$FM_STATE_OVERRIDE/.watch.lock/pid")
      kill -"$TEST_MUTATION_SIGNAL" "$pid"
      sleep 0.5
      "$TEST_MUTATION_REAL" "$@"
      status=$?
      : > "$TEST_MUTATION_DONE"
      exit "$status"
    fi ;;
esac
exec "$TEST_MUTATION_REAL" "$@"
SH
      chmod +x "$fakebin/$tool"
      PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" \
        TEST_MUTATION_ONCE="$dir/once" TEST_MUTATION_DONE="$dir/done" \
        TEST_MUTATION_SIGNAL="$sig" TEST_MUTATION_REAL="$real_tool" \
        FM_POLL=5 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
        "$WATCH" > "$dir/watch.out" 2>&1 &
      pid=$!
      fm_test_track_pid "$pid"
      status=0
      wait_for_exit "$pid" 100 || status=$?
      [ "$status" -ne 124 ] || fail "$tool/$sig watcher failed to exit"
      i=0
      while [ ! -e "$dir/done" ] && [ "$i" -lt 100 ]; do
        sleep 0.1
        i=$((i + 1))
      done
      [ -e "$dir/done" ] || fail "$tool/$sig filesystem child did not finish: $(cat "$dir/watch.out")"
      [ "$(cat "$state/.wake-queue.lock.owner.foreign/pid")" = "$$" ] \
        || fail "$tool/$sig cleanup removed foreign staging"
      rm -rf "$state/.wake-queue.lock.owner.foreign"
      assert_no_startup_lock_evidence "$state" "$tool/$sig interruption"
      drain_and_ack "$state" || fail "$tool/$sig recovery drain failed"
    done
  done
  pass "startup cleanup waits for in-flight staging and publication, preserving foreign owners"
}

test_forced_term_before_the_safe_point_stays_clean() {
  local dir state fakebin armout status armpid i
  dir=$(make_case arm-pre-identity-term)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  status=0
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" \
    FM_ARM_CONFIRM_TIMEOUT=2 FM_TEST_WATCHER_PRE_IDENTITY_DELAY=8 \
    FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$WATCH_ARM" > "$armout" 2>&1 || status=$?
  [ "$status" -ne 0 ] || fail "deadline-forced arm exited zero"
  grep -qF 'watcher: FAILED - no live watcher with a fresh beacon' "$armout" \
    || fail "deadline-forced arm did not report its typed failure: $(cat "$armout")"
  grep -q 'reason=confirmation-timeout.*lock_after=pid:none' "$state/.watch-cycle-exits.log" \
    || fail "deadline-forced TERM left lock evidence: $(cat "$state/.watch-cycle-exits.log")"
  assert_no_startup_lock_evidence "$state" "deadline-forced TERM"
  drain_and_ack "$state" \
    || fail "drain after the deadline-forced startup TERM failed"

  armout="$dir/arm-hup.out"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" \
    FM_TEST_WATCHER_PRE_IDENTITY_DELAY=6 \
    FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$WATCH_ARM" > "$armout" &
  armpid=$!
  fm_test_track_pid "$armpid"
  i=0
  while [ ! -e "$state/.watch.lock" ] && [ ! -L "$state/.watch.lock" ] \
    && [ "$i" -lt "$ARM_FAIL_EXIT_POLLS" ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$state/.watch.lock" ] || [ -L "$state/.watch.lock" ] \
    || fail "the HUP arm's child never claimed the singleton"
  kill -HUP "$armpid" 2>/dev/null || true
  status=0
  wait "$armpid" 2>/dev/null || status=$?
  [ "$status" -eq 129 ] || fail "HUP'd arm exited with status $status, not 129"
  grep -q 'reason=arm-interrupted.*lock_after=pid:none' "$state/.watch-cycle-exits.log" \
    || fail "HUP-deferred TERM left lock evidence: $(cat "$state/.watch-cycle-exits.log")"
  assert_no_startup_lock_evidence "$state" "signal-deferred TERM"
  drain_and_ack "$state" \
    || fail "drain after a signal-deferred startup TERM failed"
  pass "a stop forced before the safe point waits for it and leaves no lock evidence"
}

# A watcher whose startup identity probe fails can never reach the arm's
# startup safe point, so it must exit through its own cleanup with a typed
# failure instead of polling as a child no arm can confirm or stop. The fake ps
# fails only the lstart+command probe fm_pid_identity uses on a /proc-less host.
# Delay the probe past the arm deadline so the typed failure must also survive
# the safe-point join, not just the arm's ordinary child-exit path.
test_unpublishable_identity_exits_through_cleanup() {
  local dir state fakebin no_proc armout armpid real_ps status
  dir=$(make_case arm-identity-probe-fails)
  state="$dir/state"
  fakebin="$dir/fakebin"
  no_proc="$dir/no-proc"
  armout="$dir/arm.out"
  # The host's own ps path, not a hardcoded /bin/ps: on a host that keeps only
  # sh in /bin (NixOS) the fixture's shim would exec a path that does not exist.
  real_ps=$(command -v ps)
  mkdir -p "$no_proc"
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *" lstart= "*" command= "*) exit 1 ;;
esac
exec "$FM_TEST_REAL_PS" "$@"
SH
  chmod +x "$fakebin/ps"
  PATH="$fakebin:$PATH" FM_PROC_ROOT_OVERRIDE="$no_proc" FM_STATE_OVERRIDE="$state" \
    FM_TEST_REAL_PS="$real_ps" \
    FM_ARM_CONFIRM_TIMEOUT=2 FM_TEST_WATCHER_PRE_IDENTITY_DELAY=4 \
    FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$WATCH_ARM" > "$armout" 2>&1 &
  armpid=$!
  fm_test_track_pid "$armpid"
  status=0
  wait_for_exit "$armpid" "$ARM_FAIL_EXIT_POLLS" || status=$?
  [ "$status" -ne 124 ] \
    || fail "arm hung on a child that could not publish its identity: $(cat "$armout")"
  [ "$status" -ne 0 ] || fail "arm exited zero for a child with no published identity"
  grep -qF "watcher: FAILED - could not publish watcher identity" "$armout" \
    || fail "arm did not relay the typed identity failure: $(cat "$armout")"
  assert_no_startup_lock_evidence "$state" "identity-publication failure"
  pass "a watcher that cannot publish its identity exits through its cleanup"
}

test_stopped_watcher_is_live_but_stale_then_exit_is_classified() {
  local dir state fakebin armout armpid watcher_pid i status
  dir=$(make_case stopped-watcher)
  state="$dir/state"
  fakebin="$dir/fakebin"
  armout="$dir/arm.out"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_POLL=5 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH_ARM" > "$armout" &
  armpid=$!
  fm_test_track_pid "$armpid"
  i=0
  while [ "$i" -lt 80 ]; do
    grep -qF 'watcher: started pid=' "$armout" 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
  done
  watcher_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
  grep -qF "watcher: started pid=$watcher_pid" "$armout" || fail "load counterfactual watcher did not start"

  kill -STOP "$watcher_pid" 2>/dev/null || fail "could not SIGSTOP watcher"
  touch -t 200001010000 "$state/.last-watcher-beat"
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_alive "$2"' _ "$LIB" "$watcher_pid" \
    || fail "SIGSTOP watcher was not classified as a live pid"
  if FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_watcher_healthy "$2" "$3" 300 "$4"' _ "$LIB" "$state" "$WATCH" "$dir"; then
    fail "SIGSTOP watcher with a stale beacon was classified healthy"
  fi

  kill -CONT "$watcher_pid" 2>/dev/null || true
  kill -TERM "$watcher_pid" 2>/dev/null || true
  wait_for_exit "$armpid" 80
  status=$?
  [ "$status" -ne 0 ] && [ "$status" -ne 124 ] || fail "terminated stopped-watcher cycle did not surface nonzero (status $status)"
  grep -Eq 'reason=(nonzero-exit|signal-exit)' "$state/.watch-cycle-exits.log" \
    || fail "terminated watcher exit was not classified in the lifecycle ledger"
  pass "SIGSTOP distinguishes live PID from stale beacon and termination records the exit class"
}

test_pid_identity_is_locale_invariant() {
  # The portable fallback records its process identity under one locale, then
  # arm/guard/turn-end re-read it under the machine's ambient locale. ps's lstart
  # date format follows LC_TIME, so an unpinned read on a non-C locale (e.g. ko_KR)
  # would reject a genuinely live watcher. The fallback pins LC_ALL=C inside
  # fm_pid_identity, so its output must be byte-identical regardless of the caller's
  # exported LC_ALL/LC_TIME. This stays deterministic on CI even where an alternate
  # locale like ko_KR.UTF-8 is not installed (the equality then holds trivially).
  local live no_proc fakebin locale_log baseline via_lc_all via_lc_time
  local real_first real_second observed
  sleep 300 &
  live=$!
  fm_test_track_pid "$live"
  no_proc="$TMP_ROOT/no-proc"
  fakebin="$TMP_ROOT/locale-ps"
  locale_log="$TMP_ROOT/locale-ps.observed"
  mkdir -p "$fakebin"
  : > "$locale_log"
  # The stub renders lstart through date under whatever locale it inherits, so its
  # output really does change when the caller's locale leaks through. Dropping the
  # LC_ALL=C pin in fm_pid_identity therefore breaks the equality assertions below
  # on any host with a second locale installed, and the recorded LC_ALL below keeps
  # the pin asserted even where ko_KR.UTF-8 is missing and date falls back to C.
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${LC_ALL-<unset>}" >> "$FAKE_PS_LOCALE_LOG"
stamp=$(date -d @1784094040 '+%a %b %e %H:%M:%S %Y' 2>/dev/null) \
  || stamp=$(date -r 1784094040 '+%a %b %e %H:%M:%S %Y' 2>/dev/null) \
  || stamp='Mon Jul 28 20:00:00 2026'
printf '%s sleep 300\n' "$stamp"
SH
  chmod +x "$fakebin/ps"
  baseline=$(PATH="$fakebin:$PATH" FAKE_PS_LOCALE_LOG="$locale_log" FM_PROC_ROOT_OVERRIDE="$no_proc" LC_ALL=C bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$live" 2>/dev/null)
  via_lc_all=$(PATH="$fakebin:$PATH" FAKE_PS_LOCALE_LOG="$locale_log" FM_PROC_ROOT_OVERRIDE="$no_proc" LC_ALL=ko_KR.UTF-8 bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$live" 2>/dev/null)
  via_lc_time=$(PATH="$fakebin:$PATH" FAKE_PS_LOCALE_LOG="$locale_log" FM_PROC_ROOT_OVERRIDE="$no_proc" LC_TIME=ko_KR.UTF-8 bash -c 'unset LC_ALL; . "$1"; fm_pid_identity "$2"' _ "$LIB" "$live" 2>/dev/null)
  # Keep the real ps fallback exercised wherever it supports the portable -o fields.
  real_first=
  real_second=
  if LC_ALL=C ps -p "$live" -o lstart= -o command= >/dev/null 2>&1; then
    real_first=$(FM_PROC_ROOT_OVERRIDE="$no_proc" LC_ALL=C bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$live" 2>/dev/null)
    real_second=$(FM_PROC_ROOT_OVERRIDE="$no_proc" LC_TIME=ko_KR.UTF-8 bash -c 'unset LC_ALL; . "$1"; fm_pid_identity "$2"' _ "$LIB" "$live" 2>/dev/null)
  fi
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  [ -n "$baseline" ] || fail "fm_pid_identity produced no baseline identity under LC_ALL=C"
  [ "$via_lc_all" = "$baseline" ] || fail "fm_pid_identity varied with exported LC_ALL (got '$via_lc_all', want '$baseline')"
  [ "$via_lc_time" = "$baseline" ] || fail "fm_pid_identity varied with exported LC_TIME (got '$via_lc_time', want '$baseline')"
  while read -r observed; do
    [ "$observed" = C ] || fail "fm_pid_identity invoked ps without pinning LC_ALL=C (saw '$observed')"
  done < "$locale_log"
  if [ -n "$real_first" ]; then
    [ "$real_second" = "$real_first" ] \
      || fail "real ps fallback varied with exported LC_TIME (got '$real_second', want '$real_first')"
    pass "fm_pid_identity real ps fallback is locale-invariant"
  else
    pass "real ps fallback locale check skipped where ps -o lstart= is unsupported"
  fi
  pass "fm_pid_identity is locale-invariant across LC_ALL/LC_TIME"
}

test_pid_identity_is_terminal_width_invariant() {
  # The portable fallback records its identity from a wide shell (the arm or
  # watcher process) but re-reads it inside a narrow-COLUMNS hook, where ps cuts
  # the command column to the ambient width unless the fallback pins COLUMNS wide.
  # A truncated command then never equals the recorded one and every fleet command
  # is denied (issue #799). A long sleep argument makes the cut visible on GNU and
  # BSD ps alike, so both readings must be byte-identical and carry the whole command.
  local live no_proc narrow wide
  local long_arg=300.0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000
  no_proc="$TMP_ROOT/no-width-proc"
  if ! LC_ALL=C ps -p "$$" -o lstart= -o command= >/dev/null 2>&1; then
    pass "terminal-width check skipped where ps -o lstart= is unsupported"
    return
  fi
  sleep "$long_arg" &
  live=$!
  fm_test_track_pid "$live"
  narrow=$(COLUMNS=20 FM_PROC_ROOT_OVERRIDE="$no_proc" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$live" 2>/dev/null)
  wide=$(COLUMNS=1000 FM_PROC_ROOT_OVERRIDE="$no_proc" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$live" 2>/dev/null)
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  [ -n "$wide" ] || fail "fm_pid_identity produced no identity under a wide COLUMNS"
  case "$wide" in
    *"sleep $long_arg"*) ;;
    *) fail "fm_pid_identity dropped the full command under a wide COLUMNS (got '$wide')" ;;
  esac
  [ "$narrow" = "$wide" ] || fail "fm_pid_identity varied with COLUMNS (narrow '$narrow', wide '$wide')"
  pass "fm_pid_identity ps fallback is terminal-width-invariant"
}

# Run a wake-library identity reader against a stub ps that prints <output> and
# returns <status>; sets probe_out and probe_rc. FM_PROC_ROOT_OVERRIDE names a
# directory that does not exist so Linux hosts take the ps fallback too, and the
# call log proves the stub ran, so no case can pass without reaching it.
# The stub is a shell function in a fresh shell, not an executable, because the
# fault these cases cover also strikes a trivial stub script that prints a line
# and exits 1: a macOS build was seen to report it as 139 in a few percent of
# runs, and within an affected shell every child exit read 139, including ones
# that should have been 0.
# A single run can therefore never prove that an ordinary non-zero status stays
# a failure, so probe_stub_ps_rejected asks only that some run reject it, which a
# wrongly accepting implementation never does; the other cases give the same
# verdict whether or not that fault flips a run to 139, and the success cases
# assert the identity itself rather than a status the fault can overwrite.
probe_stub_ps() {  # <function> <ps-status> <ps-output>
  local log="$TMP_ROOT/signalled-ps.calls"
  : > "$log"
  probe_rc=0
  probe_out=$(FAKE_PS_LOG="$log" FAKE_PS_STATUS="$2" FAKE_PS_OUTPUT="$3" \
    FM_PROC_ROOT_OVERRIDE="$TMP_ROOT/no-signalled-proc" FM_STATE_OVERRIDE="$TMP_ROOT/signalled-state" \
    bash -c '. "$1"
      ps() {
        printf "%s\n" "$*" >> "$FAKE_PS_LOG"
        [ -z "$FAKE_PS_OUTPUT" ] || printf "%b\n" "$FAKE_PS_OUTPUT"
        return "$FAKE_PS_STATUS"
      }
      "$2" "$3"' _ "$LIB" "$1" "$$" 2>/dev/null) || probe_rc=$?
  [ -s "$log" ] || fail "stub ps was never consulted ($1, status $2, output '$3')"
}

probe_stub_ps_rejected() {  # <function> <ps-status> <ps-output>
  local _
  for _ in 1 2 3 4 5 6 7 8; do
    probe_stub_ps "$1" "$2" "$3"
    if [ "$probe_rc" -ne 0 ] && [ -z "$probe_out" ]; then
      return 0
    fi
  done
  return 1
}

test_pid_identity_salvages_a_signalled_ps_answer() {
  # macOS ps intermittently reports a signal status (139) right after printing a
  # complete answer for a just-started process (issue #9056). The whole answer
  # is real, so an exit status alone must not discard it, but only a reported
  # signal status (above 128) carrying one well-formed line may be kept. An
  # ordinary non-zero exit is rejected because real ps prints no line for a
  # missing pid, and a garbage line or one cut off before its command proves
  # nothing.
  local valid='  Tue Dec  8 09:24:01 2026 bash /x/fm-watch.sh --flag'
  local want='Tue Dec  8 09:24:01 2026 bash /x/fm-watch.sh --flag'
  local start='  Tue Dec  8 09:24:01 2026'
  local want_start='Tue Dec  8 09:24:01 2026'
  local case_status_output

  probe_stub_ps fm_pid_identity 0 "$valid"
  [ "$probe_out" = "$want" ] || fail "fm_pid_identity changed its ordinary answer (got '$probe_out')"
  probe_stub_ps fm_pid_identity 139 "$valid"
  [ "$probe_out" = "$want" ] \
    || fail "fm_pid_identity returned '$probe_out' for a ps line followed by exit 139, want '$want'"
  pass "fm_pid_identity keeps a well-formed ps line when ps reports a signal status (above 128)"

  probe_stub_ps fm_pid_identity 1 ''
  [ "$probe_rc" -ne 0 ] && [ -z "$probe_out" ] || fail "fm_pid_identity accepted a ps that exited 1 with no output"
  probe_stub_ps fm_pid_identity 139 ''
  [ "$probe_rc" -ne 0 ] && [ -z "$probe_out" ] || fail "fm_pid_identity accepted a signalled ps with no output"
  probe_stub_ps_rejected fm_pid_identity 1 "$valid" \
    || fail "fm_pid_identity kept a line from an ordinary non-zero ps exit"
  probe_stub_ps_rejected fm_pid_identity 128 "$valid" \
    || fail "fm_pid_identity treated status 128 as a reported signal status"
  pass "fm_pid_identity still fails when ps exits non-zero without a reported signal status"

  probe_stub_ps fm_pid_identity 139 'not a ps line'
  [ "$probe_rc" -ne 0 ] && [ -z "$probe_out" ] || fail "fm_pid_identity kept a garbage line from a signalled ps"
  probe_stub_ps fm_pid_identity 139 'Tue Dec  8 09:2'
  [ "$probe_rc" -ne 0 ] && [ -z "$probe_out" ] || fail "fm_pid_identity kept a line cut inside lstart"
  probe_stub_ps fm_pid_identity 139 'Tue Dec  8 09:24:01 2026'
  [ "$probe_rc" -ne 0 ] && [ -z "$probe_out" ] || fail "fm_pid_identity kept an lstart with no command"
  probe_stub_ps fm_pid_identity 139 "$valid\n$valid"
  [ "$probe_rc" -ne 0 ] && [ -z "$probe_out" ] || fail "fm_pid_identity kept a multi-line answer from a signalled ps"
  pass "fm_pid_identity rejects a malformed line from a signalled ps"

  probe_stub_ps fm_pid_start_time 0 "$start"
  [ "$probe_out" = "$want_start" ] || fail "fm_pid_start_time changed its ordinary answer (got '$probe_out')"
  probe_stub_ps fm_pid_start_time 139 "$start"
  [ "$probe_out" = "$want_start" ] \
    || fail "fm_pid_start_time returned '$probe_out' for an lstart followed by exit 139, want '$want_start'"
  probe_stub_ps_rejected fm_pid_start_time 1 "$start" \
    || fail "fm_pid_start_time kept an lstart from an ordinary non-zero ps exit"
  for case_status_output in '1|' '139|' '139|not a ps line' '139|Tue Dec  8 09:2' "139|$valid"; do
    probe_stub_ps fm_pid_start_time "${case_status_output%%|*}" "${case_status_output#*|}"
    [ "$probe_rc" -ne 0 ] && [ -z "$probe_out" ] \
      || fail "fm_pid_start_time accepted status ${case_status_output%%|*} with output '${case_status_output#*|}'"
  done
  pass "fm_pid_start_time keeps a well-formed lstart from a signalled ps and rejects the rest"
}

write_fake_proc_identity() {
  local proc_root=$1 pid=$2 starttime=$3
  mkdir -p "$proc_root/$pid"
  printf '%s\n' "$pid (watcher ) with spaces) S 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 $starttime 20 21 22" > "$proc_root/$pid/stat"
  printf 'bash\0/path with spaces/fm-watch.sh\0--flag\0' > "$proc_root/$pid/cmdline"
}

test_proc_pid_identity_ignores_wall_clock_and_detects_pid_reuse() {
  local dir state proc_root pid identity_key before after_time_jump after_pid_reuse
  dir=$(make_case proc-pid-identity)
  state="$dir/state"
  proc_root="$dir/proc"
  pid=4242
  identity_key=proc-starttime
  [ "$(uname)" != Linux ] || identity_key=linux-starttime
  mkdir -p "$proc_root"
  printf 'btime 1784094040\n' > "$proc_root/stat"
  write_fake_proc_identity "$proc_root" "$pid" 987654

  before=$(FM_PROC_ROOT_OVERRIDE="$proc_root" FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$pid") \
    || fail "could not read initial fake Linux process identity"
  printf 'btime 1784094016\n' > "$proc_root/stat"
  after_time_jump=$(FM_PROC_ROOT_OVERRIDE="$proc_root" FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$pid") \
    || fail "could not re-read fake Linux process identity after btime change"

  [ "$after_time_jump" = "$before" ] \
    || fail "/proc process identity changed with btime (before '$before', after '$after_time_jump')"
  [ "$before" = "$identity_key=987654 cmdline-hex=62617368002f706174682077697468207370616365732f666d2d77617463682e7368002d2d666c616700" ] \
    || fail "/proc process identity did not combine parsed starttime field 22 with the full cmdline ('$before')"
  pass "/proc process identity ignores simulated btime changes"

  write_fake_proc_identity "$proc_root" "$pid" 987655
  after_pid_reuse=$(FM_PROC_ROOT_OVERRIDE="$proc_root" FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$pid") \
    || fail "could not read reused fake /proc pid identity"
  [ "$after_pid_reuse" != "$before" ] || fail "/proc process identity missed changed starttime for reused pid"
  pass "/proc process identity detects pid reuse"
}

test_stale_watch_reclaim_publishes_before_clear() {
  local dir state lockdir rc token
  dir=$(make_case stale-watch-publish-before-clear)
  state="$dir/state"
  lockdir="$state/.watch.lock"
  mkdir -p "$lockdir"
  printf '99999999\n' > "$lockdir/pid"

  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_remove_path() {
      if [ "$1" = "$STATE/.watch.lock" ]; then
        kill -KILL "${BASHPID:-$$}"
      fi
      return 1
    }
    fm_lock_try_acquire "$2"
  ' _ "$LIB" "$lockdir" >/dev/null 2>&1
  rc=$?
  [ "$rc" -ne 0 ] || fail "interrupted stale watcher reclaim unexpectedly completed"
  [ -e "$lockdir" ] || [ -L "$lockdir" ] \
    || fail "stale watcher lock cleared before recovery publication boundary"
  token=$(FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_recovery_marker_read "$2" || exit 1
    printf "%s\n" "$FM_RECOVERY_MARKER_TOKEN"
  ' _ "$LIB" "$state/.watcher-down") \
    || fail "stale watcher reclaim interruption left no durable recovery evidence"
  case "$token" in
    pending:downtime:*) ;;
    *) fail "stale watcher reclaim published invalid recovery evidence: $token" ;;
  esac

  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_try_acquire "$2" || exit 1
    fm_lock_release "$2"
  ' _ "$LIB" "$lockdir" \
    || fail "successor could not reclaim watcher lock after interrupted clear"
  pass "stale watcher reclaim publishes durable recovery evidence before clear"
}

test_msys_pid_identity_uses_proc() {
  local live identity
  case "$(uname)" in
    MSYS*|MINGW*|CYGWIN*) ;;
    *)
      pass "MSYS /proc process identity regression skipped on non-Windows host"
      return
      ;;
  esac
  sleep 300 &
  live=$!
  fm_test_track_pid "$live"
  identity=$(bash -c '. "$1"; fm_pid_identity "$2"' _ "$LIB" "$live" 2>/dev/null)
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  case "$identity" in
    proc-starttime=*" cmdline-hex="*) ;;
    *) fail "MSYS process identity did not use compatible /proc fields ('$identity')" ;;
  esac
  pass "MSYS process identity uses compatible /proc fields"
}

test_typed_lock_refusal() {
  local state="$TMP_ROOT/typed-refusal"
  mkdir -p "$state"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_try_acquire "$2/missing/lock" && exit 1
    [ "$FM_LOCK_OUTCOME" = refused ] && [ "$FM_LOCK_CAUSE" = parent-unresolvable ] && [ -z "$FM_LOCK_HELD_PID" ]
  ' _ "$LIB" "$state" || fail "unresolvable parent must report typed refusal"
  pass "unresolvable parent reports typed refusal"
}

test_typed_lock_occupied() {
  local state="$TMP_ROOT/typed-occupied"
  mkdir -p "$state"
  printf x > "$state/lock"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    for n in 1 2 3; do
      fm_lock_try_acquire "$2/lock" && exit 1
      [ "$FM_LOCK_OUTCOME" = refused ] && [ "$FM_LOCK_CAUSE" = lock-path-occupied ] || exit 1
    done
  ' _ "$LIB" "$state" || fail "occupied lock must repeatedly report typed refusal"
  pass "occupied lock repeatedly reports typed refusal"
}

test_typed_lock_freshness() {
  local state="$TMP_ROOT/typed-freshness"
  mkdir -p "$state/fresh" "$state/stale"
  touch -t 202001010000 "$state/stale"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_freshness "$2/fresh"; [ "$FM_LOCK_FRESHNESS" = fresh ] || exit 1
    fm_lock_freshness "$2/stale"; [ "$FM_LOCK_FRESHNESS" = stale ] || exit 1
    fm_lock_freshness "$2/absent"; [ "$FM_LOCK_FRESHNESS" = absent ] || exit 1
    fm_lock_freshness "$2/missing/lock"; [ "$FM_LOCK_FRESHNESS" = unreadable ] || exit 1
    long=$(printf "%0300d" 0)
    fm_lock_freshness "$2/$long"; [ "$FM_LOCK_FRESHNESS" = absent ] || exit 1
    fm_lock_try_acquire "$2/$long" && exit 1
    [ "$FM_LOCK_OUTCOME" = refused ] && [ "$FM_LOCK_CAUSE" = create-denied ] || exit 1
  ' _ "$LIB" "$state" || fail "freshness classes must be distinct"
  pass "freshness classes are distinct"
}

test_typed_lock_fresh_holder() {
  local state="$TMP_ROOT/typed-holder"
  mkdir -p "$state/lock"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_try_acquire "$2/lock" && exit 1
    [ "$FM_LOCK_OUTCOME" = held ] && [ "$FM_LOCK_CAUSE" = mid-acquire ]
  ' _ "$LIB" "$state" || fail "fresh unpublished pid must remain held"
  pass "fresh unpublished pid remains held"
}

test_typed_wait_reports_refusal() {
  local state="$TMP_ROOT/typed-wait" child i=0 lines
  mkdir -p "$state"
  printf x > "$state/lock"
  FM_STATE_OVERRIDE="$state" FM_LOCK_WAIT_REFUSAL_REPORT_SECS=1 FM_LOCK_WAIT_REFUSAL_REPEAT_SECS=2 \
    bash -c '. "$1"; fm_lock_acquire_wait "$2/lock"; printf returned > "$2/returned"' _ "$LIB" "$state" 2> "$state/err" &
  child=$!
  while [ "$i" -lt 70 ]; do
    lines=$(wc -l < "$state/err")
    [ "$lines" -ge 2 ] && break
    sleep 0.1
    i=$((i + 1))
  done
  kill "$child" 2>/dev/null || true
  wait "$child" 2>/dev/null || true
  [ ! -e "$state/returned" ] || fail "unbounded wait returned without the lock"
  [ "$lines" -ge 2 ] && [ "$lines" -le 3 ] || fail "refusal diagnostic must repeat at its bounded interval ($lines)"
  grep -F "$state/lock" "$state/err" >/dev/null || fail "diagnostic omitted lock path"
  grep -F lock-path-occupied "$state/err" >/dev/null || fail "diagnostic omitted refusal cause"
  pass "unbounded wait reports refusal periodically and keeps waiting"
}

# Only a positively removed parent ends the unbounded wait; a parent hidden
# behind an unsearchable ancestor may still exist and must keep waiting.
test_typed_wait_parent_removal_is_positive() {
  local state="$TMP_ROOT/typed-wait-parent" child i=0
  mkdir -p "$state/sealed/inner"
  chmod 000 "$state/sealed"
  if [ -d "$state/sealed/inner" ]; then
    chmod 700 "$state/sealed"
    pass "unsearchable-parent wait case skipped: account can search mode-000 directories"
    return 0
  fi
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_lock_acquire_wait "$2/sealed/inner/lock"; printf "%s" "$?" > "$2/returned"' \
    _ "$LIB" "$state" 2>/dev/null &
  child=$!
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_lock_acquire_wait "$2/missing/lock"; printf "%s" "$?" > "$2/removed-rc"' \
    _ "$LIB" "$state" 2>/dev/null
  while [ "$i" -lt 10 ] && [ ! -e "$state/returned" ]; do
    sleep 0.1
    i=$((i + 1))
  done
  kill "$child" 2>/dev/null || true
  wait "$child" 2>/dev/null || true
  chmod 700 "$state/sealed"
  [ "$(cat "$state/removed-rc" 2>/dev/null)" = 1 ] || fail "wait on a removed parent did not return its error"
  [ ! -e "$state/returned" ] || fail "an unsearchable parent was mistaken for a removed one"
  pass "unbounded wait ends only on a positively removed parent"
}

# A reaper renames a dead steal owner to its tombstone before unlinking the
# steal link. A rival that sees that dangling protocol link meanwhile is
# contended, not refused; a dangling foreign link stays an invalid shape.
test_typed_dangling_steal_link_mid_reap_is_held() {
  local state="$TMP_ROOT/typed-dangling-steal" reaper dead rc=0
  mkdir -p "$state/primary-owner"
  dead=$(dead_pid)
  printf '%s\n' "$dead" > "$state/primary-owner/pid"
  ln -s "$state/primary-owner" "$state/lock"
  sleep 30 &
  reaper=$!
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    owner="$(fm_lock_abs_path "$2/lock.steal").owner.dead"
    start=$(fm_pid_start_time "$3" 2>/dev/null || true)
    tomb="$owner.reaped.$3"
    [ -z "$start" ] || tomb="$tomb.start-$(printf "%s" "$start" | od -An -v -tx1 | tr -d "[:space:]")"
    mkdir "$tomb" && ln -s "$owner" "$2/lock.steal" || exit 2
    fm_lock_try_acquire "$2/lock" && exit 3
    [ "$FM_LOCK_OUTCOME" = held ] && [ "$FM_LOCK_CAUSE" = reclaim-marker-held ] || exit 4
    [ -L "$2/lock.steal" ] && [ -d "$tomb" ] && [ "$(cat "$2/lock/pid")" = "$4" ] || exit 5
    ln -s "$2/elsewhere" "$2/foreign" || exit 6
    fm_lock_try_acquire "$2/foreign" && exit 7
    [ "$FM_LOCK_OUTCOME" = refused ] && [ "$FM_LOCK_CAUSE" = lock-path-occupied ] || exit 8
  ' _ "$LIB" "$state" "$reaper" "$dead" || rc=$?
  kill "$reaper" 2>/dev/null || true
  wait "$reaper" 2>/dev/null || true
  [ "$rc" -eq 0 ] || fail "dangling steal link during a live reap was not held (rc $rc)"
  pass "dangling protocol steal link mid-reap stays held; foreign dangling link is refused"
}

# A live downtime-marker holder past the startup bound is positive contention:
# the watcher reports the typed startup-lock line the arm relays.
test_stale_watch_reclaim_reports_live_marker_holder() {
  local dir state fakebin out pid status=0
  dir=$(make_case stale-lock-marker-held)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  mkdir "$state/.watch.lock" "$state/.watcher-down.lock"
  printf '%s\n' "$(dead_pid)" > "$state/.watch.lock/pid"
  printf '%s\n' "$$" > "$state/.watcher-down.lock/pid"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_WATCHER_STARTUP_LOCK_BOUND=1 \
    "$WATCH" > "$out" 2>&1 &
  pid=$!
  wait_for_exit "$pid" 100 || status=$?
  [ "$status" -eq 1 ] || fail "live marker holder must fail watcher startup (exit $status): $(cat "$out")"
  grep -Fx "watcher: FAILED - startup lock $state/.watcher-down.lock held by live pid $$" "$out" >/dev/null \
    || fail "live marker holder lacked the typed startup-lock line: $(cat "$out")"
  [ "$(cat "$state/.watcher-down.lock/pid")" = "$$" ] || fail "live marker holder evidence was removed"
  pass "live downtime-marker holder reports the typed startup-lock line"
}

test_typed_watcher_occupied_and_held() {
  local state="$TMP_ROOT/typed-watch" rc=0
  mkdir -p "$state"
  printf x > "$state/.watch.lock"
  FM_HOME="$state" FM_STATE_OVERRIDE="$state" bash "$WATCH" > "$state/out" 2> "$state/err" || rc=$?
  [ "$rc" -eq 1 ] || fail "occupied watch lock must exit 1 (got $rc)"
  ! grep -F 'already running' "$state/out" >/dev/null || fail "occupied watch lock claimed a watcher exists"
  grep -F "$state/.watch.lock" "$state/err" >/dev/null || fail "watcher refusal omitted lock path"
  grep -F lock-path-occupied "$state/err" >/dev/null || fail "watcher refusal omitted cause"
  rm "$state/.watch.lock"
  mkdir "$state/.watch.lock"
  rc=0
  FM_HOME="$state" FM_STATE_OVERRIDE="$state" bash "$WATCH" > "$state/out" 2> "$state/err" || rc=$?
  [ "$rc" -eq 0 ] || fail "fresh unpublished holder must keep the existing watcher response"
  grep -Fx 'watcher: already running' "$state/out" >/dev/null || fail "fresh unpublished holder not reported as held"
  pass "watcher distinguishes occupied path from fresh unpublished holder"
}

test_typed_lock_publication_lost() {
  local state="$TMP_ROOT/typed-publication" real_ln
  mkdir -p "$state/fake"
  real_ln=$(command -v ln)
  cat > "$state/fake/ln" <<'SH'
#!/usr/bin/env bash
"$FM_TEST_REAL_LN" "$@" || exit $?
if [ "$#" -eq 3 ] && [ "$3" = "$FM_TEST_LOCK" ]; then
  printf 'removed\n' >> "$FM_TEST_REMOVALS"
  rm -f "$FM_TEST_LOCK"
fi
SH
  chmod +x "$state/fake/ln"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_try_acquire "$2/normal" || exit 1
    [ "$FM_LOCK_OUTCOME" = acquired ] || exit 1
    [ -L "$2/normal" ] && [ "$(cat "$2/normal/pid")" = "${BASHPID:-$$}" ] || exit 1
    fm_lock_release "$2/normal"
  ' _ "$LIB" "$state" || fail "uncontended publication must remain present and acquired"
  PATH="$state/fake:$PATH" FM_TEST_REAL_LN="$real_ln" FM_TEST_LOCK="$state/lock" \
    FM_TEST_REMOVALS="$state/removals" FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      fm_lock_try_acquire "$FM_TEST_LOCK" && exit 1
      [ "$FM_LOCK_OUTCOME" = refused ] && [ "$FM_LOCK_CAUSE" = publication-lost ] || exit 1
      [ ! -e "$FM_TEST_LOCK" ] && [ ! -L "$FM_TEST_LOCK" ] || exit 1
      [ "$(wc -l < "$FM_TEST_REMOVALS")" -eq 3 ] || exit 1
    ' _ "$LIB" || fail "lost publications must end in bounded typed refusal"
  pass "publication loss is bounded and uncontended publication persists"
}

test_typed_unreadable_is_not_reclaimed() {
  local state="$TMP_ROOT/typed-unreadable" real_stat real_mktemp
  mkdir -p "$state/owner" "$state/fake"
  printf 'preserve\n' > "$state/owner/evidence"
  ln -s "$state/owner" "$state/lock"
  touch -h -t 202001010000 "$state/lock"
  real_stat=$(command -v stat)
  real_mktemp=$(command -v mktemp)
  cat > "$state/fake/stat" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do [ "$arg" != "$FM_TEST_LOCK" ] || exit 1; done
exec "$FM_TEST_REAL_STAT" "$@"
SH
  cat > "$state/fake/mktemp" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *"$FM_TEST_LOCK.owner."*)
    if [ -e "$FM_TEST_ATTEMPT" ]; then exit 1; fi
    : > "$FM_TEST_ATTEMPT"
    ;;
esac
exec "$FM_TEST_REAL_MKTEMP" "$@"
SH
  chmod +x "$state/fake/stat" "$state/fake/mktemp"
  PATH="$state/fake:$PATH" FM_TEST_LOCK="$state/lock" FM_TEST_ATTEMPT="$state/attempt" \
    FM_TEST_REAL_STAT="$real_stat" FM_TEST_REAL_MKTEMP="$real_mktemp" FM_STATE_OVERRIDE="$state" \
    bash -c '
      . "$1"
      # Exercise the stat shim on both GNU and BSD hosts.
      _FM_UNAME=Linux
      fm_lock_try_acquire "$FM_TEST_LOCK" && exit 1
      [ -L "$FM_TEST_LOCK" ] && [ "$(cat "$FM_TEST_LOCK/evidence")" = preserve ] || { echo "unreadable lock was removed" >&2; exit 1; }
      [ "${FM_LOCK_OUTCOME:-}" = refused ] && [ "${FM_LOCK_CAUSE:-}" = create-denied ] || exit 1
    ' _ "$LIB" || fail "unreadable lock must survive and creation failure must be refused"
  [ -e "$state/attempt" ] || fail "the initial creation did not execute"
  pass "unreadable lock is never reclaimed"
}

test_typed_wait_contention_is_silent() {
  local state="$TMP_ROOT/typed-wait-held" child waiter i=0 rc=0
  mkdir -p "$state/lock"
  sleep 30 &
  child=$!
  printf '%s\n' "$child" > "$state/lock/pid"
  FM_STATE_OVERRIDE="$state" FM_LOCK_WAIT_REFUSAL_REPORT_SECS=1 FM_LOCK_WAIT_REFUSAL_REPEAT_SECS=1 \
    bash -c '. "$1"; fm_lock_acquire_wait "$2/lock"; printf done > "$2/done"; fm_lock_release "$2/lock"' _ "$LIB" "$state" 2> "$state/err" &
  waiter=$!
  sleep 2
  [ ! -e "$state/done" ] || { kill "$child" "$waiter" 2>/dev/null || true; fail "wait returned while a holder was live"; }
  kill "$child" 2>/dev/null || true
  wait "$child" 2>/dev/null || true
  while [ "$i" -lt 100 ] && [ ! -e "$state/done" ]; do sleep 0.1; i=$((i + 1)); done
  if [ ! -e "$state/done" ]; then kill "$waiter" 2>/dev/null || true; rc=1; fi
  wait "$waiter" 2>/dev/null || rc=1
  [ "$rc" -eq 0 ] || fail "wait did not acquire after the holder exited"
  [ ! -s "$state/err" ] || fail "ordinary contention emitted refusal diagnostics"
  pass "wait silently acquires after live contention"
}

test_typed_lock_release_during_acquire() {
  local state="$TMP_ROOT/typed-release" real_rmdir
  mkdir -p "$state/lock" "$state/fake"
  printf '99999999\n' > "$state/lock/pid"
  real_rmdir=$(command -v rmdir)
  cat > "$state/fake/rmdir" <<'SH'
#!/usr/bin/env bash
"$FM_TEST_REAL_RMDIR" "$@" || exit $?
case "$1" in
  "$FM_TEST_LOCK".owner.*)
    if [ ! -e "$FM_TEST_RELEASED" ]; then
      rm -f "$FM_TEST_LOCK/pid"
      "$FM_TEST_REAL_RMDIR" "$FM_TEST_LOCK" || exit 1
      : > "$FM_TEST_RELEASED"
    fi
    ;;
esac
SH
  chmod +x "$state/fake/rmdir"
  PATH="$state/fake:$PATH" FM_TEST_REAL_RMDIR="$real_rmdir" FM_TEST_LOCK="$state/lock" \
    FM_TEST_RELEASED="$state/released" FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      fm_lock_try_acquire "$FM_TEST_LOCK" || exit 1
      [ "${FM_LOCK_OUTCOME:-}" = acquired ] || exit 1
      [ -e "$FM_TEST_RELEASED" ] || exit 1
      [ "$(cat "$FM_TEST_LOCK/pid")" = "${BASHPID:-$$}" ] || exit 1
      fm_lock_release "$FM_TEST_LOCK"
    ' _ "$LIB" || fail "release during acquisition must acquire, and the release must fire"
  pass "release during acquisition is followed by an actual acquisition"
}

test_typed_lock_release_during_freshness() {
  local state="$TMP_ROOT/typed-freshness-release" real_stat real_rmdir
  mkdir -p "$state/lock" "$state/fake"
  real_stat=$(command -v stat)
  real_rmdir=$(command -v rmdir)
  cat > "$state/fake/stat" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  if [ "$arg" = "$FM_TEST_LOCK" ] && [ ! -e "$FM_TEST_RELEASED" ]; then
    "$FM_TEST_REAL_RMDIR" "$FM_TEST_LOCK" || exit 1
    : > "$FM_TEST_RELEASED"
    exit 1
  fi
done
exec "$FM_TEST_REAL_STAT" "$@"
SH
  chmod +x "$state/fake/stat"
  PATH="$state/fake:$PATH" FM_TEST_REAL_STAT="$real_stat" FM_TEST_REAL_RMDIR="$real_rmdir" \
    FM_TEST_LOCK="$state/lock" FM_TEST_RELEASED="$state/released" FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      _FM_UNAME=Linux
      [ -d "$FM_TEST_LOCK" ] || exit 1
      fm_lock_try_acquire "$FM_TEST_LOCK" || exit 1
      [ -e "$FM_TEST_RELEASED" ] || exit 1
      [ "${FM_LOCK_OUTCOME:-}" = acquired ] || exit 1
      [ "$(cat "$FM_TEST_LOCK/pid")" = "${BASHPID:-$$}" ] || exit 1
      fm_lock_release "$FM_TEST_LOCK"
    ' _ "$LIB" || fail "release during freshness read must acquire after the release fires"
  pass "release during freshness read ends in acquisition"
}

test_typed_bounded_refusal_is_immediate() {
  local state="$TMP_ROOT/typed-bounded-refusal" child i=0
  mkdir -p "$state"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    if fm_lock_acquire_wait_max "$2/missing/lock" 20; then exit 1; fi
    [ "${FM_LOCK_OUTCOME:-}" = refused ] && [ "${FM_LOCK_CAUSE:-}" = parent-unresolvable ] || exit 1
    : > "$2/done"
  ' _ "$LIB" "$state" &
  child=$!
  while [ "$i" -lt 40 ] && [ ! -e "$state/done" ] && kill -0 "$child" 2>/dev/null; do
    sleep 0.1
    i=$((i + 1))
  done
  if [ ! -e "$state/done" ]; then
    kill "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
    fail "bounded wait did not surface refusal promptly"
  fi
  wait "$child" || fail "bounded wait failed to preserve refusal cause"
  pass "bounded wait surfaces refusal without spending its deadline"
}

test_typed_transient_publication_read() {
  local state="$TMP_ROOT/typed-transient-read" real_readlink
  mkdir -p "$state/fake"
  real_readlink=$(command -v readlink)
  cat > "$state/fake/readlink" <<'SH'
#!/usr/bin/env bash
if [ "$1" = "$FM_TEST_LOCK" ] && [ ! -e "$FM_TEST_BLINDED" ]; then
  : > "$FM_TEST_BLINDED"
  exit 1
fi
exec "$FM_TEST_REAL_READLINK" "$@"
SH
  chmod +x "$state/fake/readlink"
  PATH="$state/fake:$PATH" FM_TEST_REAL_READLINK="$real_readlink" FM_TEST_LOCK="$state/lock" \
    FM_TEST_BLINDED="$state/blinded" FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      fm_lock_try_acquire "$FM_TEST_LOCK" || exit 1
      [ -e "$FM_TEST_BLINDED" ] && [ "$FM_LOCK_OUTCOME" = acquired ] || exit 1
      [ "$(cat "$FM_TEST_LOCK/pid")" = "${BASHPID:-$$}" ] || exit 1
      fm_lock_release "$FM_TEST_LOCK"
    ' _ "$LIB" || fail "a transient confirmation read failure must not discard our published lock"
  pass "a transient confirmation read failure preserves the uncontended lock"
}

test_typed_watcher_release_during_acquire() {
  local state="$TMP_ROOT/typed-watcher-release" real_rmdir child i=0 rc=0 observed=0
  mkdir -p "$state/.watch.lock" "$state/fake"
  printf '99999999\n' > "$state/.watch.lock/pid"
  real_rmdir=$(command -v rmdir)
  cat > "$state/fake/rmdir" <<'SH'
#!/usr/bin/env bash
"$FM_TEST_REAL_RMDIR" "$@" || exit $?
case "$1" in
  "$FM_TEST_LOCK".owner.*)
    if [ ! -e "$FM_TEST_RELEASED" ]; then
      rm -f "$FM_TEST_LOCK/pid"
      "$FM_TEST_REAL_RMDIR" "$FM_TEST_LOCK" || exit 1
      : > "$FM_TEST_RELEASED"
    fi
    ;;
esac
SH
  chmod +x "$state/fake/rmdir"
  PATH="$state/fake:$PATH" FM_TEST_REAL_RMDIR="$real_rmdir" FM_TEST_LOCK="$state/.watch.lock" \
    FM_TEST_RELEASED="$state/released" FM_HOME="$state" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 bash "$WATCH" > "$state/out" 2> "$state/err" &
  child=$!
  while [ "$i" -lt 100 ]; do
    if [ -e "$state/released" ] && [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$child" ]; then
      observed=1
      break
    fi
    kill -0 "$child" 2>/dev/null || break
    sleep 0.1
    i=$((i + 1))
  done
  if [ "$observed" -eq 1 ]; then kill "$child" 2>/dev/null || true; fi
  wait_for_exit "$child" 100 || rc=$?
  [ "$rc" -ne 124 ] || fail "watcher did not exit after bounded cleanup"
  [ -e "$state/released" ] || fail "watcher release race did not fire"
  ! grep -F 'already running' "$state/out" >/dev/null || fail "watcher falsely claimed a holder after release"
  if [ "$observed" -eq 0 ]; then
    if [ "$rc" -eq 0 ] || ! grep -F 'watcher:' "$state/err" >/dev/null; then
      fail "watcher neither acquired nor refused with a diagnostic"
    fi
  fi
  pass "watcher does not claim a holder when release races acquisition"
}

test_typed_unreadable_pid_is_held() {
  local state="$TMP_ROOT/typed-unreadable-pid" real_cat holder rc=0
  mkdir -p "$state/owner" "$state/fake"
  sleep 30 &
  holder=$!
  printf '%s\n' "$holder" > "$state/owner/pid"
  ln -s "$state/owner" "$state/lock"
  touch -h -t 202001010000 "$state/lock"
  real_cat=$(command -v cat)
  cat > "$state/fake/cat" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "$FM_TEST_LOCK/pid" ]; then
  : > "$FM_TEST_PID_BLINDED"
  exit 1
fi
exec "$FM_TEST_REAL_CAT" "$@"
SH
  chmod +x "$state/fake/cat"
  PATH="$state/fake:$PATH" FM_TEST_LOCK="$state/lock" FM_TEST_REAL_CAT="$real_cat" FM_TEST_PID_BLINDED="$state/blinded" \
    FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      fm_lock_try_acquire "$FM_TEST_LOCK" && exit 1
      [ "${FM_LOCK_OUTCOME:-}" = held ] && [ "${FM_LOCK_CAUSE:-}" = holder-pid-unreadable ] || exit 1
      [ -z "$FM_LOCK_HELD_PID" ] && [ -L "$FM_TEST_LOCK" ] || exit 1
      [ "$(command cat "$FM_TEST_LOCK/pid" 2>/dev/null || true)" = "" ] || exit 1
    ' _ "$LIB" || rc=$?
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  [ -e "$state/blinded" ] || fail "pid-read failure was not injected"
  [ "$rc" -eq 0 ] || fail "an unreadable live pid must remain held even when the lock is old"
  [ "$(cat "$state/owner/pid" 2>/dev/null)" = "$holder" ] || fail "unreadable live holder evidence was removed"
  pass "an unreadable live pid remains held even when the lock is old"
}

test_typed_unsearchable_owner_is_not_reclaimed() {
  local state="$TMP_ROOT/typed-unsearchable-owner" holder rc=0
  mkdir -p "$state/owner"
  sleep 30 &
  holder=$!
  printf '%s\n' "$holder" > "$state/owner/pid"
  ln -s "$state/owner" "$state/lock"
  touch -h -t 202001010000 "$state/lock"
  chmod 000 "$state/owner"
  if [ -e "$state/lock/pid" ]; then
    chmod 700 "$state/owner"
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true
    pass "unsearchable-owner case skipped: account can search mode-000 directories"
    return 0
  fi
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_try_acquire "$2/lock" && exit 1
    [ "${FM_LOCK_OUTCOME:-}" = held ] && [ "${FM_LOCK_CAUSE:-}" = holder-pid-unreadable ] || exit 1
    [ -L "$2/lock" ] && [ -z "$FM_LOCK_HELD_PID" ] || exit 1
  ' _ "$LIB" "$state" || rc=$?
  chmod 700 "$state/owner"
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  [ "$rc" -eq 0 ] || fail "unsearchable owner was not conservatively held"
  [ "$(cat "$state/owner/pid" 2>/dev/null)" = "$holder" ] || fail "unsearchable holder evidence was removed"
  pass "unsearchable owner remains held without reclaim"
}

test_lock_real_directory_unreadable_nested_owner() {
  local state="$TMP_ROOT/nested-unreadable" holder rc=0 real_cat owner
  mkdir -p "$state/lock/lock.owner.fixture" "$state/fake"
  owner="$state/lock/lock.owner.fixture"
  sleep 30 &
  holder=$!
  printf '%s\n' "$holder" > "$owner/pid"
  printf '99999999\n' > "$state/lock/pid"
  touch -t 202001010000 "$state/lock" "$owner"
  real_cat=$(command -v cat)
  cat > "$state/fake/cat" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  "$FM_TEST_NESTED/pid"|./lock.owner.fixture/pid)
    : > "$FM_TEST_BLINDED"
    exit 1
    ;;
esac
exec "$FM_TEST_REAL_CAT" "$@"
SH
  chmod +x "$state/fake/cat"
  PATH="$state/fake:$PATH" FM_TEST_NESTED="$owner" FM_TEST_BLINDED="$state/blinded" \
    FM_TEST_REAL_CAT="$real_cat" FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      fm_lock_try_acquire "$2/lock" && exit 1
      [ -e "$2/blinded" ] && [ -d "$FM_TEST_NESTED" ] || exit 1
    ' _ "$LIB" "$state" || rc=$?
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  [ "$rc" -eq 0 ] || fail "unreadable live nested owner must not be reclaimed"
  [ "$(cat "$owner/pid" 2>/dev/null)" = "$holder" ] || fail "nested holder evidence was removed"
  pass "an unreadable live nested owner prevents real-directory reclaim"
}

# Optional function names allow focused regression verification without running
# unrelated watcher scenarios.
if [ "$#" -gt 0 ]; then
  for test_name in "$@"; do
    case "$test_name" in test_*) "$test_name" || exit 1 ;; *) exit 2 ;; esac
  done
  exit 0
fi

test_lock_real_directory_unreadable_nested_owner
test_typed_unsearchable_owner_is_not_reclaimed
test_typed_unreadable_pid_is_held
test_typed_watcher_release_during_acquire
test_typed_transient_publication_read
test_typed_bounded_refusal_is_immediate
test_typed_lock_release_during_freshness
test_typed_lock_release_during_acquire
test_typed_wait_contention_is_silent
test_typed_unreadable_is_not_reclaimed
test_typed_lock_publication_lost
test_typed_watcher_occupied_and_held
test_typed_wait_reports_refusal
test_typed_wait_parent_removal_is_positive
test_typed_dangling_steal_link_mid_reap_is_held
test_stale_watch_reclaim_reports_live_marker_holder
test_typed_lock_refusal
test_typed_lock_occupied
test_typed_lock_freshness
test_typed_lock_fresh_holder
test_lock_tombstone_tracks_reaper_start_time || exit 1
test_wait_deadline_reaps_a_stopped_child
test_singleton_start
test_pid_identity_is_locale_invariant
test_pid_identity_is_terminal_width_invariant
test_pid_identity_salvages_a_signalled_ps_answer
test_proc_pid_identity_ignores_wall_clock_and_detects_pid_reuse
test_msys_pid_identity_uses_proc
test_stale_watch_lock_reclaimed
test_stale_watch_reclaim_rejects_unwritable_downtime_marker
test_stale_watch_reclaim_publishes_before_clear
test_live_stale_watch_lock_is_actionable
test_live_stalled_watch_lock_is_replaced_past_hard_bound
test_watch_replaces_live_holder_with_legacy_local_time_identity
test_watch_replaced_holder_stands_down_after_successor_exits
test_guard_warnings
test_lock_single_winner_under_concurrency
test_lock_steals_dead_pid_lock
test_lock_stale_steal_single_winner_under_concurrency
test_lock_reclaims_dead_steal_owner_without_nested_markers
test_lock_recovers_dead_nested_steal_chain
test_lock_steal_reap_cannot_remove_successor
test_lock_directory_reap_cannot_remove_successor
test_lock_reclaims_self_held_steal_mutex
test_lock_resumes_own_interrupted_steal_reap
test_lock_live_steal_mutex_is_not_reclaimed
test_lock_does_not_steal_live_lock
test_lock_reclaims_reused_pid_lock
test_lock_respects_live_holder_matching_its_start_time
test_lock_reclaims_holder_whose_identity_no_longer_recomputes
test_lock_keeps_live_daemon_holder_with_stale_identity
test_lock_real_directory_residue
test_lock_real_directory_live_nested_owner
test_lock_real_directory_named_refusal
test_lock_real_directory_permission_refusal
test_lock_inaccessible_directory_replacement_is_retriable
test_lock_real_directory_default_wait
test_lock_failed_create_discards_owner
test_session_lock_real_directory_residue
test_lock_empty_pid_uses_minimum_grace
test_lock_late_claim_loses_after_recreate
test_lock_bounded_wait_earns_one_grace_window_for_unpublished_pid
test_bounded_deadline_unpublished_holder
test_bounded_deadline_exited_holder
test_bounded_deadline_released_lock
test_bounded_deadline_live_holder
test_bounded_deadline_malformed_lock
test_lock_paused_mid_acquire_claim_fails_during_steal
test_watch_restart_rejects_reused_pid
test_watch_restart_attaches_to_healthy_peer
test_watcher_self_evicts_on_lock_takeover
test_watcher_exits_on_state_teardown_during_startup
test_arm_self_eviction_is_loud_without_successor
test_arm_attaches_and_waits_for_live_fresh_watcher
test_attached_arm_signal_is_recorded_in_cycle_ledger
test_arm_starts_and_self_heals
test_arm_hup_cleans_child_and_temp_output
test_arm_term_during_steal_waits_for_watcher_cleanup_trap
test_arm_term_waits_out_a_stalled_claim
test_arm_propagates_immediate_wake_before_confirmation
test_arm_waits_for_peer_beacon_after_child_stands_down
test_arm_fails_loud_when_no_fresh_watcher_confirmable
test_cycle_exit_ledger_links_successor_and_stays_bounded
test_arm_confirms_a_slow_post_claim_startup
test_arm_relays_a_startup_lock_held_by_live_pid
test_staged_owner_cleanup_preserves_other_acquirers
test_startup_cleanup_waits_for_inflight_lock_mutations
test_forced_term_before_the_safe_point_stays_clean
test_unpublishable_identity_exits_through_cleanup
test_stopped_watcher_is_live_but_stale_then_exit_is_classified
