#!/usr/bin/env bash
# Behavior tests for bin/fm-watch-doorbell.sh, doorbell_sleep, and push-stream
# fast-wake interruption under config/watch-fast-wake.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-wake-lib.sh"

DOORBELL="$ROOT/bin/fm-watch-doorbell.sh"
WATCH="$ROOT/bin/fm-watch.sh"
TMP_ROOT=$(fm_test_tmproot fm-watch-doorbell)
trap 'fm_test_remove_tree "$TMP_ROOT"' EXIT

now_ms() {
  python3 -c 'import time; print(int(time.time() * 1000))'
}

test_help_and_usage() {
  local out rc=0
  out=$("$DOORBELL" --help 2>&1) || rc=$?
  expect_code 0 "$rc" "fm-watch-doorbell.sh --help must exit 0"
  assert_contains "$out" "fm-watch-doorbell.sh" "--help omitted usage header"

  rc=0
  out=$("$DOORBELL" 2>&1) || rc=$?
  expect_code 2 "$rc" "missing state-dir must exit 2"
  pass "fm-watch-doorbell.sh: --help and usage validation follow CLI contract"
}

test_opt_in_off_is_complete_noop() {
  local dir="$TMP_ROOT/off" state cfg sleeper start_str
  state="$dir/state"
  cfg="$dir/config"
  mkdir -p "$state/.watch.lock" "$cfg"

  # Unguarded child: default SIGUSR1 disposition would terminate it if signaled.
  sleep 30 &
  sleeper=$!
  start_str=$(fm_pid_start_time "$sleeper")
  printf '%s\n' "$sleeper" > "$state/.watch.lock/pid"
  printf '%s\n' "$start_str" > "$state/.watch.lock/pid-start"
  printf 'watcher-identity\n' > "$state/.watch.lock/pid-identity"

  "$DOORBELL" "$state" "$cfg" || fail "doorbell failed when opt-in absent"
  assert_absent "$state/.watch-doorbell" "opt-in absent must not write .watch-doorbell"
  kill -0 "$sleeper" 2>/dev/null || fail "opt-in absent signaled a live pid"

  : > "$cfg/watch-fast-wake"
  FM_WATCH_FAST_WAKE=0 "$DOORBELL" "$state" "$cfg" || fail "doorbell failed with FM_WATCH_FAST_WAKE=0"
  assert_absent "$state/.watch-doorbell" "FM_WATCH_FAST_WAKE=0 override must suppress .watch-doorbell"
  kill -0 "$sleeper" 2>/dev/null || fail "FM_WATCH_FAST_WAKE=0 signaled a live pid"

  kill "$sleeper" 2>/dev/null || true
  wait "$sleeper" 2>/dev/null || true
  pass "fm-watch-doorbell.sh: default-off and FM_WATCH_FAST_WAKE=0 write nothing and signal nothing"
}

test_missing_identity_or_non_watcher_role_never_signals() {
  local dir="$TMP_ROOT/non-watcher" state cfg sleeper start_str
  state="$dir/state"
  cfg="$dir/config"
  mkdir -p "$state/.watch.lock" "$cfg"
  : > "$cfg/watch-fast-wake"

  sleep 30 &
  sleeper=$!
  start_str=$(fm_pid_start_time "$sleeper")
  printf '%s\n' "$sleeper" > "$state/.watch.lock/pid"
  printf '%s\n' "$start_str" > "$state/.watch.lock/pid-start"

  # 1. Missing pid-identity (non-watcher temporary lock holder).
  "$DOORBELL" "$state" "$cfg" || fail "doorbell failed on missing pid-identity"
  assert_present "$state/.watch-doorbell" "enabled doorbell must publish .watch-doorbell token"
  kill -0 "$sleeper" 2>/dev/null || fail "doorbell sent SIGUSR1 without pid-identity"

  # 2. Non-watcher role recorded alongside pid-identity.
  printf 'watcher-identity\n' > "$state/.watch.lock/pid-identity"
  printf 'autoarm\n' > "$state/.watch.lock/role"
  "$DOORBELL" "$state" "$cfg" || fail "doorbell failed on non-watcher lock role"
  kill -0 "$sleeper" 2>/dev/null || fail "doorbell sent SIGUSR1 to a non-watcher lock role"

  kill "$sleeper" 2>/dev/null || true
  wait "$sleeper" 2>/dev/null || true
  pass "fm-watch-doorbell.sh: missing pid-identity or non-watcher lock role never sends SIGUSR1"
}

test_pid_reuse_start_time_mismatch_never_signals() {
  local dir="$TMP_ROOT/pid-reuse" state cfg sleeper
  state="$dir/state"
  cfg="$dir/config"
  mkdir -p "$state/.watch.lock" "$cfg"
  : > "$cfg/watch-fast-wake"

  sleep 30 &
  sleeper=$!
  printf '%s\n' "$sleeper" > "$state/.watch.lock/pid"
  printf 'stale-start-time-from-dead-watcher\n' > "$state/.watch.lock/pid-start"
  printf 'watcher-identity\n' > "$state/.watch.lock/pid-identity"

  "$DOORBELL" "$state" "$cfg" || fail "doorbell failed on pid-start mismatch"
  assert_present "$state/.watch-doorbell" "token must still advance on stale lock"
  kill -0 "$sleeper" 2>/dev/null || fail "doorbell sent SIGUSR1 to a recycled PID with mismatched start time"

  kill "$sleeper" 2>/dev/null || true
  wait "$sleeper" 2>/dev/null || true
  pass "fm-watch-doorbell.sh: mismatched pid-start prevents signaling a recycled PID"
}

test_doorbell_sleep_usr1_and_dekker_prewait_wakeup() {
  local dir="$TMP_ROOT/sleep-wake" state cfg t0 t1 elapsed subpid i
  state="$dir/state"
  cfg="$dir/config"
  mkdir -p "$state/.watch.lock" "$cfg"
  : > "$cfg/watch-fast-wake"

  # Case A: Dekker pre-wait ring (token advances before doorbell_sleep starts).
  t0=$(now_ms)
  # shellcheck disable=SC2016 # The inner shell expands its own positional parameters.
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$cfg" "$BASH" -c '
    . "$1"
    FAST_WAKE_ENABLED=1
    WATCH_DOORBELL_SEEN="prior-token"
    "$2" "$3" "$4"
    doorbell_sleep 15
    [ "$FM_DOORBELL_RUNG" = 1 ]
  ' _ "$WATCH" "$DOORBELL" "$state" "$cfg" || fail "pre-wait token change did not set FM_DOORBELL_RUNG=1"
  t1=$(now_ms)
  elapsed=$((t1 - t0))
  [ "$elapsed" -lt 2000 ] || fail "pre-wait token change slept instead of returning immediately (${elapsed}ms)"

  # Case B: Live SIGUSR1 interruption while blocked inside doorbell_sleep 15.
  rm -f "$state/.watch-doorbell" "$dir/ready" "$dir/done"
  # shellcheck disable=SC2016 # The inner shell expands its own positional parameters.
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$cfg" "$BASH" -c '
    . "$1"
    mypid=
    fm_current_pid mypid
    printf "%s\n" "$mypid" > "$2/.watch.lock/pid"
    fm_pid_start_time "$mypid" > "$2/.watch.lock/pid-start"
    fm_pid_identity "$mypid" > "$2/.watch.lock/pid-identity"
    FAST_WAKE_ENABLED=1
    WATCH_DOORBELL_SEEN=
    : > "$3/ready"
    doorbell_sleep 15
    [ "$FM_DOORBELL_RUNG" = 1 ] && printf "ok\n" > "$3/done"
  ' _ "$WATCH" "$state" "$dir" &
  subpid=$!

  i=0
  while [ ! -e "$dir/ready" ] && [ "$i" -lt 50 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -e "$dir/ready" ] || { kill "$subpid" 2>/dev/null || true; fail "doorbell_sleep fixture did not become ready"; }
  sleep 0.15
  t0=$(now_ms)
  "$DOORBELL" "$state" "$cfg"
  wait "$subpid" || fail "doorbell_sleep child exited non-zero"
  t1=$(now_ms)
  elapsed=$((t1 - t0))
  [ -f "$dir/done" ] || fail "doorbell_sleep did not record FM_DOORBELL_RUNG=1 on SIGUSR1"
  [ "$elapsed" -lt 2000 ] || fail "SIGUSR1 did not interrupt doorbell_sleep 15 promptly (${elapsed}ms)"
  pass "doorbell_sleep: wakes promptly on both pre-wait token race and live SIGUSR1"
}

test_push_event_wait_interrupts_without_cap_failure() {
  local dir="$TMP_ROOT/push-wait" state cfg subpid t0 t1 elapsed i
  state="$dir/state"
  cfg="$dir/config"
  mkdir -p "$state/.watch.lock" "$cfg"
  : > "$cfg/watch-fast-wake"

  # shellcheck disable=SC2016 # The inner shell expands its own positional parameters.
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$cfg" "$BASH" -c '
    . "$1"
    mypid=
    fm_current_pid mypid
    printf "%s\n" "$mypid" > "$2/.watch.lock/pid"
    fm_pid_start_time "$mypid" > "$2/.watch.lock/pid-start"
    fm_pid_identity "$mypid" > "$2/.watch.lock/pid-identity"
    FAST_WAKE_ENABLED=1
    POLL=15
    WATCH_DOORBELL_SEEN=
    recorded_windows() { printf "default:pane-1\n"; }
    window_backend() { printf "herdr\n"; }
    window_kind() { printf "ship\n"; }
    fm_backend_has_push() { return 0; }
    fm_backend_events_capable() { return 0; }
    fm_backend_wait_transition() { sleep 15; return 1; }
    : > "$3/ready"
    event_wait_or_sleep
    printf "fails=%s ok=%s rung=%s\n" "$_event_cap_fails" "$_event_cap_ok" "$FM_DOORBELL_RUNG" > "$3/result"
  ' _ "$WATCH" "$state" "$dir" &
  subpid=$!

  i=0
  while [ ! -e "$dir/ready" ] && [ "$i" -lt 50 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -e "$dir/ready" ] || { kill "$subpid" 2>/dev/null || true; fail "event_wait_or_sleep fixture did not start"; }
  sleep 0.25
  t0=$(now_ms)
  "$DOORBELL" "$state" "$cfg"
  wait "$subpid" || fail "event_wait_or_sleep child failed"
  t1=$(now_ms)
  elapsed=$((t1 - t0))
  [ "$elapsed" -lt 2500 ] || fail "doorbell did not interrupt push event_wait_or_sleep promptly (${elapsed}ms)"
  assert_contains "$(cat "$dir/result")" "fails=0 ok=1 rung=1" \
    "interrupted push wait must preserve capability health and set FM_DOORBELL_RUNG=1"
  pass "event_wait_or_sleep: doorbell interrupts push transition wait cleanly with _event_cap_fails=0"
}

test_herdr_live_stream_breaks_out_only_on_dirty_signals() {
  local dir="$TMP_ROOT/herdr-stream" state fake_sock reader t0 t1 elapsed rc
  state="$dir/state"
  fake_sock="$dir/fake.sock"
  reader="$dir/fake-reader.sh"
  mkdir -p "$state"
  : > "$fake_sock"

  cat > "$reader" <<'SH'
#!/usr/bin/env bash
printf '@subscribed\n'
sleep 0.1
printf 'pane-1\tws-1\tidle\tclaude\n'
sleep 8
exit 0
SH
  chmod +x "$reader"

  # 1. With dirty scan_signals and FM_WAIT_ALLOW_DOORBELL=1, idle edge breaks out immediately (rc=1).
  t0=$(now_ms)
  rc=0
  # shellcheck disable=SC2016 # The inner shell expands its own positional parameters.
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_WAIT_ALLOW_DOORBELL=1 FM_BACKEND_EVENTS_CAPABILITY_CONFIRMED=1 "$BASH" -c '
    . "$1"
    . "$2"
    _test_sock=$3; _test_rdr=$4; _test_st=$5
    fm_backend_herdr_socket_path() { printf "%s\n" "$_test_sock"; }
    fm_backend_herdr_event_reader_cmd() { printf "%s\n" "$_test_rdr"; }
    fm_backend_herdr_agent_status_raw() { printf "working\n"; }
    scan_signals() { printf "%s/.seen-t\tsig\t%s/t.status\n" "$_test_st" "$_test_st"; }
    fm_backend_herdr_wait_transition fm-lab-test 8 "$_test_st" fm-lab-test:pane-1
  ' _ "$ROOT/bin/fm-push-transition-lib.sh" "$ROOT/bin/backends/herdr.sh" "$fake_sock" "$reader" "$state" || rc=$?
  t1=$(now_ms)
  elapsed=$((t1 - t0))
  expect_code 1 "$rc" "dirty-signal idle edge must return 1 for early rescan"
  [ "$elapsed" -lt 3000 ] || fail "dirty-signal idle edge waited full stream budget (${elapsed}ms)"

  # 2. With clean scan_signals (empty), idle edge does NOT break out early.
  cat > "$reader" <<'SH'
#!/usr/bin/env bash
printf '@subscribed\n'
printf 'pane-1\tws-1\tidle\tclaude\n'
sleep 0.4
exit 0
SH
  chmod +x "$reader"
  t0=$(now_ms)
  rc=0
  # shellcheck disable=SC2016 # The inner shell expands its own positional parameters.
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_WAIT_ALLOW_DOORBELL=1 FM_BACKEND_EVENTS_CAPABILITY_CONFIRMED=1 "$BASH" -c '
    . "$1"
    . "$2"
    _test_sock=$3; _test_rdr=$4; _test_st=$5
    fm_backend_herdr_socket_path() { printf "%s\n" "$_test_sock"; }
    fm_backend_herdr_event_reader_cmd() { printf "%s\n" "$_test_rdr"; }
    fm_backend_herdr_agent_status_raw() { printf "idle\n"; }
    scan_signals() { :; }
    fm_backend_herdr_wait_transition fm-lab-test 1 "$_test_st" fm-lab-test:pane-1
  ' _ "$ROOT/bin/fm-push-transition-lib.sh" "$ROOT/bin/backends/herdr.sh" "$fake_sock" "$reader" "$state" || rc=$?
  t1=$(now_ms)
  elapsed=$((t1 - t0))
  expect_code 1 "$rc" "clean-signal idle edge must wait out reader cleanly"
  [ "$elapsed" -ge 300 ] || fail "clean-signal idle edge broke out prematurely (${elapsed}ms), risking spin"
  pass "fm_backend_herdr_wait_transition: live idle edge triggers early rescan only when scan_signals is dirty"
}

test_help_and_usage
test_opt_in_off_is_complete_noop
test_missing_identity_or_non_watcher_role_never_signals
test_pid_reuse_start_time_mismatch_never_signals
test_doorbell_sleep_usr1_and_dekker_prewait_wakeup
test_push_event_wait_interrupts_without_cap_failure
test_herdr_live_stream_breaks_out_only_on_dirty_signals
