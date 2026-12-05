#!/usr/bin/env bash
# The idle-fleet queued-work wake through the real watcher and the shared
# supervision-need predicate: a home with no task lane and a ready backlog item
# wakes once after a grace and then only on a long cadence, while an empty
# queue, any lane (live or parked holding a finished result), and the away and
# quiet postures stay as they were. Needs tasks-axi; no endpoint or model call.
set -eu

# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"

# A missing tasks-axi must not shrink this suite to a passing one-line plan: the
# check under test reads its ready list, so without it nothing is proven.
command -v tasks-axi >/dev/null 2>&1 \
  || fail "tasks-axi is required: the idle-fleet check reads its ready list, so this suite proves nothing without it"

TMP_ROOT=$(fm_test_tmproot fm-watch-idle-queue)
TASKS_AXI="$ROOT/bin/fm-tasks-axi.sh"
REASON_PREFIX='check: idle fleet with queued work: '

# Every child this suite runs gets only the environment named here, so whoever
# calls the suite cannot change what the watcher, drain, or backlog read: a
# supervision role (FM_SUPERVISION_ACTOR=branch makes a drain acknowledge
# nothing), a live FM_HOME, or any *_OVERRIDE. The two harness seams the shared
# test helpers install are passed through explicitly, as is tests/lib.sh's
# FM_GATE_REFUSE_BYPASS, without which a run from a no-mistakes gate worktree
# has fm-watch-arm.sh --stop refused and stop_watch waits on a live watcher.
clean() {  # [VAR=value...] <command> [args...]
  env -i PATH="$PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" LANG=C \
    FM_ROOT_OVERRIDE="$FM_ROOT_OVERRIDE" FM_WEDGE_ALARM_EXEC="$FM_WEDGE_ALARM_EXEC" \
    FM_GATE_REFUSE_BYPASS="${FM_GATE_REFUSE_BYPASS:-}" "$@"
}

make_home() {  # <name> -> prints the home path
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/config" "$home/data"
  # The idle-fleet wake is opt-in (config/idle-fleet-queue-wake); a home has it
  # unless the case names MAKE_HOME_SWITCH=off.
  [ "${MAKE_HOME_SWITCH:-on}" = off ] || : > "$home/config/idle-fleet-queue-wake"
  fm_test_tasks_toml "$home/.tasks.toml"
  # The heartbeat is not under test; a fresh schedule keeps it from firing.
  touch "$home/state/.last-heartbeat"
  printf '%s\n' "$home"
}

add_item() {  # <home> <id>
  clean FM_HOME="$1" "$TASKS_AXI" add "$2" "queued work $2" --repo demo >/dev/null 2>&1 \
    || fail "could not add backlog item $2"
}

hold_item() {  # <home> <id>
  clean FM_HOME="$1" "$TASKS_AXI" hold "$2" --reason "waiting on the captain" >/dev/null 2>&1 \
    || fail "could not hold backlog item $2"
}

# Start the real watcher for <home> with tight cadences and a zero grace unless
# the caller overrides one; WATCH_PID names it.
start_watch() {  # <home> <out> [env assignments...]
  local home=$1 out=$2
  shift 2
  fm_test_track_watcher_state "$home/state"
  clean FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    FM_HEARTBEAT=999999 FM_SECONDMATE_LIVENESS_SECS=99999999 \
    FM_IDLE_QUEUE_CHECK_SECS=1 FM_IDLE_QUEUE_GRACE_SECS=0 "$@" \
    "$ROOT/bin/fm-watch.sh" > "$out" 2> "$out.err" &
  WATCH_PID=$!
}

stop_watch() {  # <home>
  clean FM_HOME="$1" "$ROOT/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
  wait "$WATCH_PID" 2>/dev/null || true
}

idle_rows() {  # <home> -> number of queued idle-fleet rows
  awk -F '\t' '$3 == "check" && $4 == "idle-queue"' "$1/state/.wake-queue" 2>/dev/null | wc -l | tr -d ' '
}

# Drain and acknowledge <home>'s queue exactly as main would, so the next cycle
# starts settled instead of resurfacing this one; the drain's printed
# acknowledgement is the only sequence acknowledged.
ack_cycle() {  # <home>
  local home=$1 err="$1/drain.err" sequence generation
  clean FM_HOME="$home" "$DRAIN" >/dev/null 2> "$err" || return 1
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  [ -n "$sequence" ] && [ -n "$generation" ] || return 1
  clean FM_HOME="$home" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" >/dev/null 2>&1
}

# Count the cycle's idle-fleet rows into IDLE_WAKES, then settle the queue.
IDLE_WAKES=0
settle() {  # <home>
  IDLE_WAKES=$((IDLE_WAKES + $(idle_rows "$1")))
  ack_cycle "$1" || fail "could not acknowledge the finished cycle's queue: $(cat "$1/drain.err" 2>/dev/null)"
}

# 0 once the watcher exited by itself within the budget.
wait_exit() {  # [ticks]
  local i=0 limit=${1:-150}
  while [ "$i" -lt "$limit" ]; do
    kill -0 "$WATCH_PID" 2>/dev/null || { wait "$WATCH_PID" 2>/dev/null || true; return 0; }
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

# Run one watcher that must wake on the idle-fleet check.
expect_idle_wake() {  # <home> <label> [env assignments...]
  local home=$1 label=$2 out
  shift 2
  out="$home/watch-$label.out"
  start_watch "$home" "$out" "$@"
  wait_exit || { stop_watch "$home"; fail "$label: the watcher did not wake on an idle fleet with queued work"; }
  grep -F "$REASON_PREFIX" "$out" >/dev/null \
    || fail "$label: the watcher woke for something else: $(cat "$out" "$out.err")"
  settle "$home"
}

# Run one watcher through one whole poll cycle, which runs the idle-fleet check
# with FM_IDLE_QUEUE_CHECK_SECS=1, and require that it did not wake on it, then
# stop it. A watcher that exits before completing that cycle proves nothing, so
# it fails instead of passing vacuously.
expect_no_idle_wake() {  # <home> <label> [env assignments...]
  local home=$1 label=$2 out
  shift 2
  out="$home/watch-$label.out"
  start_watch "$home" "$out" "$@"
  if ! wait_poll_cycle "$home/state" "$WATCH_PID"; then
    stop_watch "$home"
    fail "$label: the watcher exited before a whole poll cycle: $(cat "$out" "$out.err")"
  fi
  stop_watch "$home"
  if grep -F "$REASON_PREFIX" "$out" >/dev/null 2>&1 || [ "$(idle_rows "$home")" != 0 ]; then
    fail "$label: the idle-fleet check woke: $(cat "$out")"
  fi
  settle "$home"
}

# shellcheck disable=SC2016 # Expanded by the inner bash.
needed() {  # <home> -> "<needed> <ready count>" from the shared supervision-need predicate
  clean bash -c '
    . "$1/bin/fm-supervision-lib.sh"
    fm_supervision_status "$2/state"
    printf "%s %s\n" "$FM_SUP_NEEDED" "$FM_SUP_READY_QUEUED"
  ' _ "$ROOT" "$1"
}

test_idle_fleet_with_queued_work_wakes() {
  local home reason
  home=$(make_home idle)
  IDLE_WAKES=0
  add_item "$home" job-a
  add_item "$home" job-b
  [ "$(needed "$home")" = "true 2" ] \
    || fail "the supervision-need predicate did not keep a watcher armed for ready work: $(needed "$home")"
  expect_idle_wake "$home" idle
  reason=$(grep -F "$REASON_PREFIX" "$home/watch-idle.out")
  assert_contains "$reason" '2 ready backlog item(s) and no task lane' "the wake names the ready count"
  [ "$IDLE_WAKES" = 1 ] || fail "the wake was not queued durably exactly once ($IDLE_WAKES)"
  pass "an idle fleet with ready queued work wakes once and keeps supervision armed"
}

test_empty_queue_stays_silent() {
  local home
  home=$(make_home empty)
  [ "$(needed "$home")" = "false 0" ] \
    || fail "an empty backlog counted as supervision need: $(needed "$home")"
  add_item "$home" job-held
  hold_item "$home" job-held
  [ "$(needed "$home")" = "false 0" ] \
    || fail "held-only work still counted as supervision need: $(needed "$home")"
  expect_no_idle_wake "$home" held-only
  [ ! -e "$home/state/.idle-queue-since" ] || fail "an empty ready list left an idle episode open"
  pass "a genuinely empty or fully held queue neither wakes nor needs supervision"
}

test_parked_finished_lane_is_not_a_stall() {
  local home
  home=$(make_home parked)
  add_item "$home" job-next
  fm_write_meta "$home/state/lane.meta" kind=ship mode=no-mistakes yolo=off
  printf 'done [at=1000]: ready in https://example.invalid/pr/1\npaused [at=1001]: parked for review\n' \
    > "$home/state/lane.status"
  printf '%s' "$(seen_sig "$home/state/lane.status")" > "$home/state/.seen-lane_status"
  expect_no_idle_wake "$home" parked
  # The lane is what kept it quiet: once it is cleaned up the same queue counts.
  rm -f "$home/state/lane.meta"
  [ "$(needed "$home")" = "true 1" ] \
    || fail "the parked case was vacuous: without the lane the queue still did not count: $(needed "$home")"
  pass "a parked lane holding a finished result is a deliberate state, not an idle-fleet stall"
}

test_secondmate_is_not_a_task_lane() {
  local home
  home=$(make_home mate)
  add_item "$home" job-main
  fm_write_secondmate_meta "$home/state/mate.meta" "$TMP_ROOT/mate-home"
  expect_idle_wake "$home" mate
  pass "an idle persistent secondmate does not hide ready work in its parent's queue"
}

test_away_and_quiet_postures_unchanged() {
  local home mode
  for mode in away quiet; do
    home=$(make_home "posture-$mode")
    add_item "$home" job-x
    printf '%s\n' "$mode" > "$home/state/.afk"
    [ "$(needed "$home")" = "false 0" ] \
      || fail "$mode posture changed the supervision-need answer: $(needed "$home")"
    expect_no_idle_wake "$home" "$mode"
    # The posture is what kept it quiet: once it ends the same queue counts.
    rm -f "$home/state/.afk"
    [ "$(needed "$home")" = "true 1" ] \
      || fail "the $mode case was vacuous: without the posture the queue still did not count: $(needed "$home")"
  done
  pass "away and quiet postures keep their existing supervision need and wakes"
}

test_repeat_is_bounded() {
  local home past
  home=$(make_home repeat)
  IDLE_WAKES=0
  add_item "$home" job-r
  # Inside the grace the first sighting only opens the episode.
  expect_no_idle_wake "$home" in-grace FM_IDLE_QUEUE_GRACE_SECS=3600
  [ -e "$home/state/.idle-queue-since" ] || fail "the first sighting did not open an idle episode"
  expect_idle_wake "$home" first
  # The backlog is re-read every poll, yet a fresh wake does not repeat.
  expect_no_idle_wake "$home" repoll
  [ "$IDLE_WAKES" = 1 ] || fail "the idle-fleet wake repeated per poll ($IDLE_WAKES)"
  past=$(( $(date +%s) - 14400 - 60 ))
  fm_touch_epoch "$past" "$home/state/.idle-queue-woken"
  expect_idle_wake "$home" resurfaced
  [ "$IDLE_WAKES" = 2 ] || fail "the long-cadence repeat did not queue exactly one more wake ($IDLE_WAKES)"
  pass "the idle-fleet wake waits out its grace and repeats only on its long cadence"
}

# Without config/idle-fleet-queue-wake an idle fleet with ready queued work
# needs no supervision and never wakes: today's behaviour, byte for byte.
test_idle_fleet_wake_is_off_without_the_switch() {
  local home
  home=$(MAKE_HOME_SWITCH=off make_home switch-off)
  IDLE_WAKES=0
  add_item "$home" job-a
  [ "$(needed "$home")" = "false 0" ] \
    || fail "an idle fleet needed supervision without the switch: $(needed "$home")"
  expect_no_idle_wake "$home" switch-off
  [ "$IDLE_WAKES" = 0 ] || fail "the idle-fleet check woke without the switch ($IDLE_WAKES)"
  : > "$home/config/idle-fleet-queue-wake"
  [ "$(needed "$home")" = "true 1" ] \
    || fail "adding the switch did not turn the idle-fleet check on: $(needed "$home")"
  pass "without config/idle-fleet-queue-wake an idle fleet with queued work needs no supervision and never wakes"
}

# Polling callers of the supervision-need predicate (the Codex park loop checks
# every second) must not each start a backlog read: a successful ready count is
# reused for FM_IDLE_QUEUE_CHECK_SECS (default 300), and a stale, missing, or
# unreadable cache reads again. A tasks-axi shim first on PATH logs every read.
counting_path() {  # <dir> -> prints a PATH whose tasks-axi logs each call to <dir>/reads
  local dir=$1 real
  real=$(command -v tasks-axi)
  mkdir -p "$dir/shim"
  printf '#!/usr/bin/env bash\necho read >> %q\nexec %q "$@"\n' "$dir/reads" "$real" > "$dir/shim/tasks-axi"
  chmod +x "$dir/shim/tasks-axi"
  printf '%s:%s\n' "$dir/shim" "$PATH"
}

# shellcheck disable=SC2016 # Expanded by the inner bash.
counted_ready() {  # <path> <home> [fresh] -> ready count with tasks-axi from <path>
  clean PATH="$1" bash -c '. "$1/bin/fm-supervision-lib.sh"; fm_idle_fleet_ready_count "$2/state" ${3:+"$3"}' \
    _ "$ROOT" "$2" "${3:-}"
}

reads_of() {  # <dir>
  if [ -e "$1/reads" ]; then grep -c . "$1/reads"; else echo 0; fi
}

backdate_data() {  # <home> <seconds-ago>: age every backlog file as if last written then
  local files
  files=$(find "$1/data")
  # shellcheck disable=SC2086 # One path per line; test paths carry no spaces.
  fm_touch_epoch "$(( $(date +%s) - $2 ))" $files
}

test_ready_count_is_cached_between_polls() {
  local home dir path cache
  home=$(make_home cached)
  dir="$TMP_ROOT/counting"
  cache="$home/state/.idle-queue-ready-cache"
  add_item "$home" job-c
  backdate_data "$home" 120
  path=$(counting_path "$dir")
  [ "$(counted_ready "$path" "$home")" = 1 ] || fail "the first read did not report the ready item"
  [ "$(reads_of "$dir")" = 1 ] || fail "the first call did not read the backlog ($(reads_of "$dir"))"
  [ "$(counted_ready "$path" "$home")" = 1 ] || fail "a call inside the window did not report the cached count"
  [ "$(reads_of "$dir")" = 1 ] || fail "a call inside the window read the backlog again ($(reads_of "$dir"))"
  [ "$(counted_ready "$path" "$home" fresh)" = 1 ] || fail "a fresh call did not report the current count"
  [ "$(reads_of "$dir")" = 2 ] || fail "a fresh call did not read the backlog ($(reads_of "$dir"))"
  add_item "$home" job-d
  [ "$(counted_ready "$path" "$home")" = 2 ] || fail "a backlog change inside the window kept the cached count"
  [ "$(reads_of "$dir")" = 3 ] || fail "a backlog change inside the window did not read again ($(reads_of "$dir"))"
  backdate_data "$home" 600
  fm_touch_epoch "$(( $(date +%s) - 300 - 60 ))" "$cache"
  [ "$(counted_ready "$path" "$home")" = 2 ] || fail "a call after the window did not report the current count"
  [ "$(reads_of "$dir")" = 4 ] || fail "a call after the window did not read again ($(reads_of "$dir"))"
  [ "$(counted_ready "$path" "$home")" = 2 ] || fail "the refreshed cache did not report the count"
  [ "$(reads_of "$dir")" = 4 ] || fail "the refreshed cache was not reused ($(reads_of "$dir"))"
  rm -f "$cache"
  [ "$(counted_ready "$path" "$home")" = 2 ] || fail "a missing cache did not report the current count"
  [ "$(reads_of "$dir")" = 5 ] || fail "a missing cache did not read fresh ($(reads_of "$dir"))"
  printf 'garbage\n' > "$cache"
  [ "$(counted_ready "$path" "$home")" = 2 ] || fail "a non-integer cache was trusted"
  [ "$(reads_of "$dir")" = 6 ] || fail "a non-integer cache did not read fresh ($(reads_of "$dir"))"
  rm -f "$cache"
  mkdir "$cache"
  [ "$(counted_ready "$path" "$home")" = 2 ] || fail "an unreadable, unwritable cache did not report the current count"
  [ "$(reads_of "$dir")" = 7 ] || fail "an unreadable cache did not read fresh ($(reads_of "$dir"))"
  pass "the ready count is reused inside FM_IDLE_QUEUE_CHECK_SECS until the backlog changes, and read again when stale, missing, or unreadable"
}

# A cached zero must not hide work that becomes ready inside the window: the
# supervision need this feature reports would otherwise go unseen.
test_cached_zero_does_not_hide_newly_ready_work() {
  local home dir path
  home=$(make_home cached-zero)
  dir="$TMP_ROOT/counting-zero"
  add_item "$home" job-h
  hold_item "$home" job-h
  backdate_data "$home" 120
  path=$(counting_path "$dir")
  [ "$(counted_ready "$path" "$home")" = 0 ] || fail "held-only work reported a ready count"
  [ "$(counted_ready "$path" "$home")" = 0 ] || fail "the cached zero was not reported"
  [ "$(reads_of "$dir")" = 1 ] || fail "the zero was not cached ($(reads_of "$dir"))"
  clean FM_HOME="$home" "$TASKS_AXI" unhold job-h >/dev/null 2>&1 || fail "could not unhold job-h"
  [ "$(counted_ready "$path" "$home")" = 1 ] || fail "an unheld item stayed hidden behind the cached zero"
  pass "a cached zero gives way to work made ready inside the window"
}

# Another tasks-axi adapter keeps its store outside data/, so data/ mtimes say
# nothing about its ready list: a stamp that would be valid on a markdown home
# must be ignored, and every call reads the adapter. The shim stands in for the
# adapter and is the oracle for the count.
test_non_markdown_backend_never_uses_the_cache() {
  local home dir cache
  home=$(make_home adapter)
  dir="$TMP_ROOT/counting-adapter"
  cache="$home/state/.idle-queue-ready-cache"
  printf 'backend = "beads"\n' > "$home/.tasks.toml"
  mkdir -p "$dir/shim"
  # shellcheck disable=SC2016 # the single-quoted stub body expands when the stub runs
  printf '#!/usr/bin/env bash\necho read >> %q\n[ "${1:-}" = ready ] && echo "count: 3"\nexit 0\n' "$dir/reads" \
    > "$dir/shim/tasks-axi"
  chmod +x "$dir/shim/tasks-axi"
  backdate_data "$home" 600
  printf '0\n' > "$cache"
  fm_touch_epoch "$(( $(date +%s) - 60 ))" "$cache"
  [ "$(counted_ready "$dir/shim:$PATH" "$home")" = 3 ] || fail "a non-markdown backend was served the cached count"
  [ "$(counted_ready "$dir/shim:$PATH" "$home")" = 3 ] || fail "a repeat call on a non-markdown backend did not report the adapter's count"
  [ "$(reads_of "$dir")" = 2 ] || fail "a non-markdown backend did not read the adapter on every call ($(reads_of "$dir"))"
  [ "$(cat "$cache")" = 0 ] || fail "a non-markdown read rewrote the markdown-only cache"
  pass "a non-markdown tasks-axi adapter reads fresh on every call and leaves the cache alone"
}

fm_test_run \
  test_ready_count_is_cached_between_polls \
  test_cached_zero_does_not_hide_newly_ready_work \
  test_non_markdown_backend_never_uses_the_cache \
  test_idle_fleet_wake_is_off_without_the_switch \
  test_idle_fleet_with_queued_work_wakes \
  test_empty_queue_stays_silent \
  test_parked_finished_lane_is_not_a_stall \
  test_secondmate_is_not_a_task_lane \
  test_away_and_quiet_postures_unchanged \
  test_repeat_is_bounded
