#!/usr/bin/env bash
# Behavior tests for bin/fm-watch-doorbell.sh, doorbell_sleep, and push-stream
# fast-wake interruption under config/watch-fast-wake.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-wake-lib.sh"

DOORBELL="$ROOT/bin/fm-watch-doorbell.sh"
WATCH="$ROOT/bin/fm-watch.sh"
TMP_ROOT=$(fm_test_tmproot fm-watch-doorbell)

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

test_legacy_or_non_watcher_lock_never_signals() {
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

  printf 'watcher-identity\n' > "$state/.watch.lock/pid-identity"
  "$DOORBELL" "$state" "$cfg" || fail "doorbell failed on legacy watcher lock"
  kill -0 "$sleeper" 2>/dev/null || fail "doorbell sent SIGUSR1 to a legacy watcher"

  printf 'other-watcher-identity\n' > "$state/.watch.lock/doorbell-identity"
  "$DOORBELL" "$state" "$cfg" || fail "doorbell failed on mismatched readiness identity"
  kill -0 "$sleeper" 2>/dev/null || fail "doorbell sent SIGUSR1 with mismatched readiness identity"

  printf 'watcher-identity\n' > "$state/.watch.lock/doorbell-identity"
  printf 'autoarm\n' > "$state/.watch.lock/role"
  "$DOORBELL" "$state" "$cfg" || fail "doorbell failed on non-watcher lock role"
  kill -0 "$sleeper" 2>/dev/null || fail "doorbell sent SIGUSR1 to a non-watcher lock role"

  kill "$sleeper" 2>/dev/null || true
  wait "$sleeper" 2>/dev/null || true
  pass "fm-watch-doorbell.sh: only a ready watcher lock holder can receive SIGUSR1"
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
  printf 'watcher-identity\n' > "$state/.watch.lock/doorbell-identity"

  "$DOORBELL" "$state" "$cfg" || fail "doorbell failed on pid-start mismatch"
  assert_present "$state/.watch-doorbell" "token must still advance on stale lock"
  kill -0 "$sleeper" 2>/dev/null || fail "doorbell sent SIGUSR1 to a recycled PID with mismatched start time"

  kill "$sleeper" 2>/dev/null || true
  wait "$sleeper" 2>/dev/null || true
  pass "fm-watch-doorbell.sh: mismatched pid-start prevents signaling a recycled PID"
}

test_busy_event_honors_config_independent_of_state() {
  local dir="$TMP_ROOT/split" state gen task
  state="$dir/standalone/state"
  mkdir -p "$state" "$dir/home/config" "$dir/override"
  : > "$dir/home/config/watch-fast-wake"
  for task in pi omp; do
    gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" "$task") || fail "could not arm $task"
    FM_HOME="$dir/home" FM_STATE_OVERRIDE="$state" \
      "$ROOT/bin/fm-busy-event.sh" apply "$state" "$task" idle --gen "$gen" \
      --source "$task-ext" --event settled || fail "could not settle $task"
    assert_present "$state/.watch-doorbell" "$task did not ring with config under FM_HOME"
    rm -f "$state/.watch-doorbell"
  done
  FM_HOME="$dir/home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/override" \
    "$ROOT/bin/fm-busy-event.sh" apply "$state" omp idle --gen "$gen" \
    --source omp-ext --event settled || fail "could not settle omp with config override"
  assert_absent "$state/.watch-doorbell" "FM_CONFIG_OVERRIDE must select the config directory"
  pass "fm-busy-event.sh: config selection is independent of state"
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
    cp "$2/.watch.lock/pid-identity" "$2/.watch.lock/doorbell-identity"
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
    cp "$2/.watch.lock/pid-identity" "$2/.watch.lock/doorbell-identity"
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

test_pre_wait_usr1_between_second_token_check_and_wait() {
  local dir="$TMP_ROOT/prewait-usr1" state cfg subpid t0 t1 elapsed i
  state="$dir/state"
  cfg="$dir/config"
  mkdir -p "$state/.watch.lock" "$cfg"
  : > "$cfg/watch-fast-wake"

  # 1. doorbell_sleep: park inside the second .watch-doorbell read via a FIFO,
  # keep the read token unchanged ("") so only the USR1 trap can wake the sleep,
  # and deliver SIGUSR1 before `wait` enters.
  mkfifo "$state/.watch-doorbell"
  exec 3<>"$state/.watch-doorbell"
  printf '\n' >&3
  # shellcheck disable=SC2016 # The inner shell expands its own positional parameters.
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$cfg" "$BASH" -c '
    . "$1"
    FAST_WAKE_ENABLED=1
    WATCH_DOORBELL_SEEN=
    FM_DOORBELL_RUNG=0
    : > "$2/sleep-started"
    doorbell_sleep 15
    [ "$FM_DOORBELL_RUNG" = 1 ] && printf "ok\n" > "$2/sleep-done"
  ' _ "$WATCH" "$dir" &
  subpid=$!

  i=0
  while [ ! -e "$dir/sleep-started" ] && [ "$i" -lt 50 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -e "$dir/sleep-started" ] || { kill "$subpid" 2>/dev/null || true; exec 3>&-; fail "pre-wait doorbell_sleep child did not start"; }
  sleep 0.15
  kill -STOP "$subpid"
  printf '\n\n' >&3
  kill -USR1 "$subpid"
  t0=$(now_ms)
  kill -CONT "$subpid"
  wait "$subpid" || { exec 3>&-; fail "pre-wait doorbell_sleep child exited non-zero"; }
  t1=$(now_ms)
  exec 3>&-
  rm -f "$state/.watch-doorbell"
  elapsed=$((t1 - t0))
  [ -f "$dir/sleep-done" ] || fail "pre-wait SIGUSR1 in doorbell_sleep did not set FM_DOORBELL_RUNG=1"
  [ "$elapsed" -lt 2500 ] || fail "pre-wait SIGUSR1 in doorbell_sleep lost the wakeup (${elapsed}ms)"

  # 2. watcher_waited (event_wait_or_sleep): same pre-wait SIGUSR1 window before
  # `wait "$FM_ACTIVE_CHECK_PID"` with unchanged .watch-doorbell token.
  mkfifo "$state/.watch-doorbell"
  exec 3<>"$state/.watch-doorbell"
  # shellcheck disable=SC2016 # The inner shell expands its own positional parameters.
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$cfg" "$BASH" -c '
    . "$1"
    FAST_WAKE_ENABLED=1
    POLL=15
    WATCH_DOORBELL_SEEN=
    FM_DOORBELL_RUNG=0
    recorded_windows() { printf "default:pane-1\n"; }
    window_backend() { printf "herdr\n"; }
    window_kind() { printf "ship\n"; }
    fm_backend_has_push() { return 0; }
    fm_backend_events_capable() { return 0; }
    fm_backend_wait_transition() { sleep 15; return 1; }
    : > "$2/waited-started"
    event_wait_or_sleep
    printf "fails=%s ok=%s rung=%s\n" "$_event_cap_fails" "$_event_cap_ok" "$FM_DOORBELL_RUNG" > "$2/waited-done"
  ' _ "$WATCH" "$dir" &
  subpid=$!

  i=0
  while [ ! -e "$dir/waited-started" ] && [ "$i" -lt 50 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -e "$dir/waited-started" ] || { kill "$subpid" 2>/dev/null || true; exec 3>&-; fail "pre-wait watcher_waited child did not start"; }
  sleep 0.2
  kill -STOP "$subpid"
  printf '\n\n' >&3
  kill -USR1 "$subpid"
  t0=$(now_ms)
  kill -CONT "$subpid"
  wait "$subpid" || { exec 3>&-; fail "pre-wait watcher_waited child exited non-zero"; }
  t1=$(now_ms)
  exec 3>&-
  rm -f "$state/.watch-doorbell"
  elapsed=$((t1 - t0))
  [ "$elapsed" -lt 2500 ] || fail "pre-wait SIGUSR1 in watcher_waited lost the wakeup (${elapsed}ms)"
  assert_contains "$(cat "$dir/waited-done")" "fails=0 ok=1 rung=1" \
    "pre-wait SIGUSR1 in watcher_waited must set FM_DOORBELL_RUNG=1 without capability failure"
  pass "doorbell_sleep + watcher_waited: pre-wait SIGUSR1 between second token read and wait returns immediately"
}

test_env_override_without_flag_file_across_generated_commands() {
  local dir="$TMP_ROOT/env-override" home proj proj_grok wt_codex wt_grok fakebin launch_log grok_home
  local brief_cmd launch codex_notify_cmd grok_hook token
  home="$dir/home"
  proj="$dir/project"
  proj_grok="$dir/project-grok"
  wt_codex="$dir/wt-codex"
  wt_grok="$dir/wt-grok"
  grok_home="$dir/grok-home"
  launch_log="$dir/launch.log"
  mkdir -p "$grok_home"
  fakebin=$(make_spawn_fakebin "$dir/fake" gh-axi gh codex grok)
  fm_test_spawn_home "$home"
  fm_git_worktree "$proj" "$wt_codex" "fm/env-codex"
  fm_git_worktree "$proj_grok" "$wt_grok" "fm/env-grok"

  # 1. bin/fm-brief.sh generated status command, scaffolded under an
  # environment-only opt-in so it carries the doorbell.
  FM_WATCH_FAST_WAKE=1 FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    "$ROOT/bin/fm-brief.sh" env-brief-1 "repo" --project "$proj" --mode direct-PR >/dev/null \
    || fail "fm-brief.sh failed"
  # shellcheck disable=SC2016 # The backticks match literal Markdown in brief.md.
  brief_cmd=$(sed -n 's/^   `\(echo "{state}.*\)`$/\1/p' "$home/data/env-brief-1/brief.md")
  [ -n "$brief_cmd" ] || fail "could not extract generated status command from brief.md"
  brief_cmd=${brief_cmd//\{state\}/working}
  brief_cmd=${brief_cmd//<epoch>/1700000000}
  brief_cmd=${brief_cmd//\{one short line\}/env override check}

  assert_absent "$home/config/watch-fast-wake" "watch-fast-wake flag must start absent"
  "$BASH" -c "$brief_cmd" || fail "generated brief status command failed when default-off"
  assert_absent "$home/state/.watch-doorbell" "default-off brief status command must not write .watch-doorbell"

  FM_WATCH_FAST_WAKE=1 "$BASH" -c "$brief_cmd" || fail "generated brief status command failed with FM_WATCH_FAST_WAKE=1"
  assert_present "$home/state/.watch-doorbell" "FM_WATCH_FAST_WAKE=1 must ring doorbell from brief command without config/watch-fast-wake"

  rm -f "$home/state/.watch-doorbell"
  : > "$home/config/watch-fast-wake"
  FM_WATCH_FAST_WAKE=0 "$BASH" -c "$brief_cmd" || fail "generated brief status command failed with FM_WATCH_FAST_WAKE=0"
  assert_absent "$home/state/.watch-doorbell" "FM_WATCH_FAST_WAKE=0 must suppress brief doorbell even with config/watch-fast-wake"
  rm -f "$home/config/watch-fast-wake"

  # 2. bin/fm-spawn.sh Codex -c notify=[...] turn-end command.
  fm_test_spawn_brief "$home" env-codex brief
  FM_FAKE_LAUNCH_LOG="$launch_log" fm_test_run_spawn "$home" "$wt_codex" "$fakebin" \
    env-codex "$proj" codex --mode direct-PR --yolo off >/dev/null \
    || fail "codex spawn failed"
  launch=$(fm_test_launch_unframe "$(cat "$launch_log")")
  codex_notify_cmd=$(python3 - "$launch" <<'PY'
import json
import shlex
import sys

tokens = shlex.split(sys.argv[1])
for i, tok in enumerate(tokens):
    if tok == "-c" and i + 1 < len(tokens) and tokens[i + 1].startswith("notify="):
        arr = json.loads(tokens[i + 1].split("notify=", 1)[1])
        assert arr[:2] == ["bash", "-c"], arr
        print(arr[2])
        raise SystemExit(0)
raise SystemExit(1)
PY
  ) || fail "could not parse Codex -c notify=[...] command from launch: $launch"

  rm -f "$home/state/.watch-doorbell" "$home/state/env-codex.turn-ended" "$home/config/watch-fast-wake"
  FM_WATCH_FAST_WAKE=1 "$BASH" -c "$codex_notify_cmd" || fail "Codex notify command failed under FM_WATCH_FAST_WAKE=1"
  assert_present "$home/state/env-codex.turn-ended" "Codex notify command did not touch .turn-ended"
  assert_present "$home/state/.watch-doorbell" "FM_WATCH_FAST_WAKE=1 must ring doorbell from Codex notify without config/watch-fast-wake"

  rm -f "$home/state/.watch-doorbell"
  : > "$home/config/watch-fast-wake"
  FM_WATCH_FAST_WAKE=0 "$BASH" -c "$codex_notify_cmd" || fail "Codex notify command failed under FM_WATCH_FAST_WAKE=0"
  assert_absent "$home/state/.watch-doorbell" "FM_WATCH_FAST_WAKE=0 must suppress Codex notify doorbell even with config/watch-fast-wake"
  rm -f "$home/config/watch-fast-wake"

  # 3. bin/fm-spawn.sh Grok installed fm-turn-end.sh hook.
  fm_test_spawn_brief "$home" env-grok brief
  GROK_HOME="$grok_home" fm_test_run_spawn "$home" "$wt_grok" "$fakebin" \
    env-grok "$proj_grok" grok --mode direct-PR --yolo off >/dev/null \
    || fail "grok spawn failed"
  grok_hook="$grok_home/hooks/fm-turn-end.sh"
  rm -f "$home/state/.watch-doorbell" "$home/state/env-grok.turn-ended" "$home/config/watch-fast-wake"
  FM_WATCH_FAST_WAKE=1 GROK_WORKSPACE_ROOT="$wt_grok" "$BASH" "$grok_hook" || fail "Grok turn-end hook failed under FM_WATCH_FAST_WAKE=1"
  assert_present "$home/state/env-grok.turn-ended" "Grok turn-end hook did not touch .turn-ended"
  assert_present "$home/state/.watch-doorbell" "FM_WATCH_FAST_WAKE=1 must ring doorbell from Grok hook without config/watch-fast-wake"

  rm -f "$home/state/.watch-doorbell"
  : > "$home/config/watch-fast-wake"
  FM_WATCH_FAST_WAKE=0 GROK_WORKSPACE_ROOT="$wt_grok" "$BASH" "$grok_hook" || fail "Grok turn-end hook failed under FM_WATCH_FAST_WAKE=0"
  assert_absent "$home/state/.watch-doorbell" "FM_WATCH_FAST_WAKE=0 must suppress Grok hook doorbell even with config/watch-fast-wake"
  rm -f "$home/config/watch-fast-wake"
  pass "FM_WATCH_FAST_WAKE=1/0 overrides config/watch-fast-wake across fm-brief.sh, Codex notify, and Grok turn-end hook"

  token=$(sed -n 's/^token=//p' "$wt_grok/.fm-grok-turnend")
  printf '%s\n' "$home/state/legacy.turn-ended" > "$grok_home/hooks/fm-turn-end.d/$token"
  mkdir -p "$home/bin"
  printf 'touch "%s"\n' "$home/sourced" > "$home/bin/fm-watch-doorbell.sh"
  FM_WATCH_FAST_WAKE=0 GROK_WORKSPACE_ROOT="$wt_grok" "$BASH" "$grok_hook"
  assert_present "$home/state/legacy.turn-ended" "Grok hook did not touch its legacy marker"
  assert_absent "$home/sourced" "Grok hook sourced a script inferred from a legacy marker"
  pass "Grok legacy registration authorizes only a marker"
}

test_kimi_legacy_registration_only_touches_marker() {
  local dir="$TMP_ROOT/kimi-legacy" token=fm.123456789012
  mkdir -p "$dir/.kimi-code" "$dir/workspace" "$dir/mate/state" "$dir/mate/bin"
  printf 'model = "test"\n' > "$dir/.kimi-code/config.toml"
  HOME="$dir" "$ROOT/bin/fm-kimi-turnend-hook.sh" install || fail "Kimi hook install failed"
  printf 'token=%s\n' "$token" > "$dir/workspace/.fm-kimi-turnend"
  printf '%s\n' "$dir/mate/state/legacy.turn-ended" > "$dir/.kimi-code/fm-turn-end.d/$token"
  printf 'touch "%s"\n' "$dir/sourced" > "$dir/mate/bin/fm-watch-doorbell.sh"
  printf '{"hook_event_name":"Stop","cwd":"%s"}\n' "$dir/workspace" \
    | HOME="$dir" FM_WATCH_FAST_WAKE=0 "$BASH" "$dir/.kimi-code/fm-turn-end.sh"
  assert_present "$dir/mate/state/legacy.turn-ended" "Kimi hook did not touch its legacy marker"
  assert_absent "$dir/sourced" "Kimi hook sourced a script inferred from a legacy marker"
  pass "Kimi legacy registration authorizes only a marker"
}

test_pi_and_omp_marker_rings_after_idle() {
  local dir="$TMP_ROOT/marker-after-idle" harness home proj wt fakebin id out
  fakebin=$(make_spawn_fakebin "$dir/fake" gh-axi gh pi omp)
  for harness in pi omp; do
    home="$dir/$harness/home"
    proj="$dir/$harness/project"
    wt="$dir/$harness/wt"
    id="$harness-fast"
    fm_test_spawn_home "$home"
    fm_test_spawn_brief "$home" "$id" brief
    fm_git_worktree "$proj" "$wt" "fm/$id"
    out=$(fm_test_run_spawn "$home" "$wt" "$fakebin" "$id" "$proj" "$harness" --mode direct-PR --yolo off) \
      || fail "$harness spawn failed: $out"
    FM_WATCH_FAST_WAKE=1 node --input-type=module - "$home/state" "$id" "$harness" <<'JS' || fail "$harness marker hook failed"
import assert from "node:assert/strict";
import { existsSync, rmSync } from "node:fs";
import { setTimeout } from "node:timers/promises";
import { pathToFileURL } from "node:url";

const [state, id, harness] = process.argv.slice(2);
const extension = await import(pathToFileURL(state + "/" + id + "." + harness + "-ext.ts"));
const hooks = {};
extension.default({ on: (event, handler) => { hooks[event] = handler; } });
const doorbell = state + "/.watch-doorbell";
const marker = state + "/" + id + ".turn-ended";
await hooks[harness === "pi" ? "agent_settled" : "agent_end"]({});
assert.ok(existsSync(doorbell), "idle event must ring");
rmSync(doorbell);
hooks.turn_end();
for (let i = 0; i < 60 && !existsSync(doorbell); i++) await setTimeout(50);
assert.ok(existsSync(marker), "turn_end must write its marker");
assert.ok(existsSync(doorbell), "late marker must ring independently of the idle event");
JS
  done
  pass "Pi and omp markers ring independently after idle"
}

test_help_and_usage
test_opt_in_off_is_complete_noop
test_legacy_or_non_watcher_lock_never_signals
test_pid_reuse_start_time_mismatch_never_signals
test_busy_event_honors_config_independent_of_state
test_doorbell_sleep_usr1_and_dekker_prewait_wakeup
test_push_event_wait_interrupts_without_cap_failure
test_herdr_live_stream_breaks_out_only_on_dirty_signals
test_pre_wait_usr1_between_second_token_check_and_wait
test_env_override_without_flag_file_across_generated_commands
test_kimi_legacy_registration_only_touches_marker
test_pi_and_omp_marker_rings_after_idle
