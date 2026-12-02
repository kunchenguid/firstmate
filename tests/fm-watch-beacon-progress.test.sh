#!/usr/bin/env bash
# tests/fm-watch-beacon-progress.test.sh - the watcher's liveness beacon ages
# with the watcher's PROGRESS, not with the length of a whole cycle, however
# that progress is observed, and every beacon reader judges the cadence the
# watcher itself declares.
#
# A busy home (many workers, registered process-event sources, remote
# secondmates, a deep pending-reply backlog) legitimately spends longer in one
# cycle than the guard's grace while every step still returns. The beacon is
# refreshed two ways: watcher_checkpoint touches it at rate-limited step
# boundaries inside the watcher process, and work running in a spawned child -
# a command-substitution read, a display sweep, a helper script - reports to
# state/.last-watcher-progress, which the waiting parent relays onto the beacon
# only while the parent itself is running (docs/turnend-guard.md "Cycle progress
# keeps the beacon fresh"). A watcher genuinely wedged inside one step, or
# frozen outright, reaches neither path and must still read as down.
#
# These are real-process tests: real bin/fm-watch.sh runs against isolated
# homes, real bin/fm-guard.sh and bin/fm-watch-arm.sh judge it, and real
# stalled or frozen holders prove the alarm and the eviction still fire.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

WATCH="$ROOT/bin/fm-watch.sh"
WATCH_ARM="$ROOT/bin/fm-watch-arm.sh"
GUARD="$ROOT/bin/fm-guard.sh"
# The fixture root for make_case and make_home, which read TMP_ROOT at call time.
# shellcheck disable=SC2034
TMP_ROOT=$(fm_test_tmproot fm-watch-beacon-progress)

GRACE=6
CAPTURE_SECONDS=1

# Both starters background a real process the test later waits on, so they set a
# global instead of echoing: a command substitution would make the pid a child of
# a subshell this shell can no longer wait for.
SEED_PID=
ARM_PID=
HOLDER_PID=

# A check that is genuinely slow but silent: an empty result keeps the sweep
# walking the remaining checks instead of waking the cycle, which is what makes
# one cycle long here.
SLOW_CHECK_SOURCE='#!/usr/bin/env bash
sleep 2
exit 0
'

file_mtime() {
  if [ "$(uname)" = Darwin ]; then stat -f %m "$1" 2>/dev/null; else stat -c %Y "$1" 2>/dev/null; fi
}

# A tmux whose pane capture takes <seconds> and counts its calls. A capture
# beyond the Nth hangs for <hang-seconds> instead, to model a step that never
# returns within the observation.
install_slow_tmux() {  # <fakebin> <counter-file> <seconds> [hang-after-count] [hang-seconds]
  local fakebin=$1 counter=$2 seconds=$3 hang_after=${4:-} hang_seconds=${5:-0}
  cat > "$fakebin/tmux" <<SH
#!/usr/bin/env bash
case "\${1:-}" in
  list-windows) exit 0 ;;
  capture-pane)
    n=\$(cat "$counter" 2>/dev/null || echo 0)
    printf '%s\n' \$((n + 1)) > "$counter"
    if [ -n "$hang_after" ] && [ "\$n" -ge "$hang_after" ]; then
      sleep "$hang_seconds"
    else
      sleep "$seconds"
    fi
    echo "pane"
    exit 0
    ;;
esac
exit 1
SH
  chmod +x "$fakebin/tmux"
}

# Start a watcher over <windows> in-flight tasks. The guard and the watcher read
# one grace, and a checkpoint is allowed every second so the case runs in
# seconds instead of minutes.
start_case() {  # <name> <windows> <hang-after-count|"">
  local name=$1 windows=$2 hang_after=${3:-} dir state fakebin i
  dir=$(make_case "$name")
  state="$dir/state"
  fakebin="$dir/fakebin"
  install_slow_tmux "$fakebin" "$dir/captures" "$CAPTURE_SECONDS" "$hang_after" 30
  for i in $(seq 1 "$windows"); do
    printf 'window=sb:fm-w%s\nkind=ship\n' "$i" > "$state/w$i.meta"
  done
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_SECONDMATE_LIVENESS_SECS=99999999 \
    FM_WATCHER_STALE_GRACE="$GRACE" FM_WATCHER_CHECKPOINT_SECS=1 "$WATCH" > "$dir/watch.out" 2>&1 &
  CASE_PID=$!
  CASE_DIR=$dir
}

stop_case() {
  kill "$CASE_PID" 2>/dev/null || true
  wait "$CASE_PID" 2>/dev/null || true
}

# What an operator sees: the guard, run against this home, naming the watcher.
guard_verdict() {  # <dir> -> "down" or "ok"
  local dir=$1 out
  out=$(FM_STATE_OVERRIDE="$dir/state" FM_GUARD_GRACE="$GRACE" \
    FM_SUPERVISION_MODEL=persistent "$GUARD" 2>&1)
  case "$out" in
    *"WATCHER DOWN"*|*"watcher still down"*) printf 'down\n' ;;
    *) printf 'ok\n' ;;
  esac
}

# Observe for <seconds>, recording the oldest beacon age seen and whether the
# guard ever called the live watcher down. Starts only once a first beacon exists.
OBSERVED_MAX_AGE=0
OBSERVED_DOWN=0
observe() {  # <dir> <seconds>
  local dir=$1 seconds=$2 beat end m age
  beat="$dir/state/.last-watcher-beat"
  OBSERVED_MAX_AGE=0
  OBSERVED_DOWN=0
  end=$((SECONDS + seconds))
  while [ "$SECONDS" -lt "$end" ]; do
    kill -0 "$CASE_PID" 2>/dev/null || return 1
    m=$(file_mtime "$beat")
    if [ -n "$m" ]; then
      age=$(( $(date +%s) - m ))
      [ "$age" -le "$OBSERVED_MAX_AGE" ] || OBSERVED_MAX_AGE=$age
      [ "$(guard_verdict "$dir")" != down ] || OBSERVED_DOWN=1
    fi
    sleep 1
  done
  return 0
}

make_home() {  # <name> -> echoes the case dir
  local dir=$1
  mkdir -p "$TMP_ROOT/$dir/home/state" "$TMP_ROOT/$dir/home/config" \
    "$TMP_ROOT/$dir/home/data" "$TMP_ROOT/$dir/root"
  printf '%s\n' "$TMP_ROOT/$dir"
}

case_home() {  # <case-dir>
  printf '%s/home\n' "$1"
}

case_root() {  # <case-dir>
  printf '%s/root\n' "$1"
}

age_of_beacon() {  # <path>
  local path=$1 now m
  now=$(date +%s)
  m=$(stat -c %Y "$path" 2>/dev/null) || m=$(stat -f %m "$path" 2>/dev/null) \
    || { printf '999999\n'; return 0; }
  printf '%s\n' "$(( now - m ))"
}

backdate_beacon() {  # <home> <seconds-in-the-past>
  local home=$1 secs=$2
  fm_touch_epoch "$(( $(date +%s) - secs ))" "$home/state/.last-watcher-beat"
}

stop_pid() {  # <pid>
  local pid=$1 i=0
  [ -n "$pid" ] || return 0
  kill -TERM "$pid" 2>/dev/null || return 0
  while [ "$i" -lt 100 ] && kill -0 "$pid" 2>/dev/null; do
    sleep 0.05
    i=$((i + 1))
  done
  kill -KILL "$pid" 2>/dev/null || true
}

register_slow_checks() {  # <home> <count>
  local home=$1 count=$2 i
  i=0
  while [ "$i" -lt "$count" ]; do
    i=$((i + 1))
    printf '%s' "$SLOW_CHECK_SOURCE" > "$home/state/slow-$i.check.sh"
    chmod 0700 "$home/state/slow-$i.check.sh"
    FM_HOME="$home" "$ROOT/bin/fm-check-register.sh" "slow-$i" >/dev/null \
      || fail "could not register fixture check slow-$i"
  done
}

# Start the real watcher against a home whose check sweep keeps one cycle busy
# far longer than the grace the readers below are given. The checkpoint
# interval is pinned to one second so the mid-cycle touches land inside the
# observation instead of waiting out the production default.
start_slow_cycle_watcher() {  # <home> <out> <grace-seconds>
  local home=$1 out=$2 grace=$3 i
  fm_test_track_watcher_state "$home/state"
  FM_HOME="$home" FM_GUARD_GRACE="$grace" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=1 FM_CHECK_TIMEOUT=30 FM_HEARTBEAT=999999 \
    FM_WATCHER_CHECKPOINT_SECS=1 \
    "$WATCH" > "$out" 2>&1 &
  SEED_PID=$!
  i=0
  while [ "$i" -lt 100 ]; do
    [ "$(cat "$home/state/.watch.lock/pid" 2>/dev/null || true)" = "$SEED_PID" ] \
      && [ -e "$home/state/.last-watcher-beat" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  [ "$(cat "$home/state/.watch.lock/pid" 2>/dev/null || true)" = "$SEED_PID" ] \
    || fail "fixture watcher did not take the lock: $(cat "$out" 2>/dev/null)"
}

run_guard() {  # <case-dir> <grace>
  local dir=$1 grace=$2
  FM_ROOT_OVERRIDE="$(case_root "$dir")" \
    FM_HOME="$(case_home "$dir")" \
    FM_GUARD_GRACE="$grace" \
    FM_SUPERVISION_MODEL=persistent \
    "$GUARD" 2>&1
}

run_guard_derived() {  # <case-dir> -- no explicit grace
  local dir=$1
  FM_ROOT_OVERRIDE="$(case_root "$dir")" \
    FM_HOME="$(case_home "$dir")" \
    FM_SUPERVISION_MODEL=persistent \
    "$GUARD" 2>&1
}

# Record a live, identity-matched lock holder for a process the test controls, so
# the readers below see a genuine holder whose beacon the test backdates.
record_live_holder() {  # <home> <pid>
  local home=$1 pid=$2 identity
  identity=$(bash -c '. "$1"; fm_pid_identity "$2"' _ "$ROOT/bin/fm-wake-lib.sh" "$pid") \
    || fail "could not compute fixture holder identity"
  mkdir -p "$home/state/.watch.lock"
  printf '%s\n' "$pid" > "$home/state/.watch.lock/pid"
  printf '%s\n' "$home" > "$home/state/.watch.lock/fm-home"
  printf '%s\n' "$WATCH" > "$home/state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$home/state/.watch.lock/pid-identity"
}

# A live holder whose recorded beacon is 20s old: stale past a small explicit
# grace, inside a generous explicit hard bound.
start_stalled_holder() {  # <home>
  local home=$1
  fm_test_track_watcher_state "$home/state"
  # Supervision need without a window: an in-flight task record, so the guard
  # judges the beacon instead of exiting silently on an idle home.
  fm_write_meta "$home/state/task.meta" "kind=ship"
  # The holder must be a live process the readers can identity-match.
  sleep 300 &
  HOLDER_PID=$!
  record_live_holder "$home" "$HOLDER_PID"
  : > "$home/state/.last-watcher-beat"
  backdate_beacon "$home" 20
}

run_arm() {  # <home> [extra env...] -> echoes arm output, nonzero status preserved
  local home=$1
  shift
  env FM_HOME="$home" "$@" "$WATCH_ARM" 2>&1
}

# One cycle spends windows x CAPTURE_SECONDS = 14s in its window loop, well past
# the 6s grace, and every capture returns. The observation runs longer than the
# loop itself because the managed-child reads this suite also exercises add a
# bounded per-call cost, and the point is a whole cycle inside the window, not a
# race against it.
test_slow_cycle_keeps_beacon_fresh() {
  local captures
  start_case slow-cycle 14 ""
  observe "$CASE_DIR" 30 || { stop_case; fail "the watcher exited during a slow cycle: $(cat "$CASE_DIR/watch.out")"; }
  captures=$(cat "$CASE_DIR/captures" 2>/dev/null || echo 0)
  stop_case
  [ "$captures" -ge 14 ] \
    || fail "the observation never covered a whole slow cycle ($captures captures), so it proves nothing"
  [ "$OBSERVED_MAX_AGE" -lt "$GRACE" ] \
    || fail "the beacon aged ${OBSERVED_MAX_AGE}s (grace ${GRACE}s) while the watcher was progressing through a slow cycle"
  [ "$OBSERVED_DOWN" -eq 0 ] \
    || fail "the guard called a live, progressing watcher down during a slow cycle"
  pass "a slow cycle keeps the beacon under the grace and the guard quiet (max age ${OBSERVED_MAX_AGE}s)"
}

# The fifth capture never returns inside the observation, so no checkpoint is
# reached after it: the beacon must go stale and the guard must say so.
test_wedged_step_still_reads_down() {
  start_case wedged-step 14 4
  observe "$CASE_DIR" 18 || { stop_case; fail "the watcher exited before the wedge could be observed: $(cat "$CASE_DIR/watch.out")"; }
  kill -0 "$CASE_PID" 2>/dev/null || { stop_case; fail "the wedged watcher should still be alive"; }
  stop_case
  [ "$OBSERVED_MAX_AGE" -ge "$GRACE" ] \
    || fail "a watcher stuck inside one step kept a beacon younger than the grace (max age ${OBSERVED_MAX_AGE}s)"
  [ "$OBSERVED_DOWN" -eq 1 ] \
    || fail "the guard never reported a watcher stuck inside one step as down"
  pass "a watcher stuck inside one step still goes stale and reads down (max age ${OBSERVED_MAX_AGE}s)"
}

# Zero uses the default interval: FM_WATCHER_CHECKPOINT_SECS=0 is rejected to
# the 30s default, so watcher_checkpoint stays rate-limited and a short cycle
# keeps its cycle-top-only checkpoint writes. The beacon's other mid-cycle
# refreshes come from propagated child progress, which this unit-level check
# does not exercise.
test_zero_checkpoint_uses_default() {
  local dir state beat
  dir=$(make_case zero-checkpoint)
  state="$dir/state"
  mkdir -p "$state"
  beat="$state/.last-watcher-beat"
  FM_STATE_OVERRIDE="$state" FM_WATCHER_CHECKPOINT_SECS=0 bash -c '
    . "$1/bin/fm-watch.sh" || exit 1
    [ "$WATCHER_CHECKPOINT_SECS" = 30 ] || exit 2
    [ ! -e "$2" ] || exit 3
    # Inside the default interval a checkpoint is a no-op.
    watcher_checkpoint || exit 4
    [ ! -e "$2" ] || exit 5
    # Past it, the same call touches the beacon and resets the clock.
    WATCHER_BEAT_AT=$((SECONDS - 31))
    watcher_checkpoint || exit 6
    [ -e "$2" ] || exit 7
  ' _ "$ROOT" "$beat" \
    || fail "zero checkpoint did not fall back to the default interval"
  pass "zero checkpoint uses the default interval"
}

test_working_long_cycle_keeps_the_beacon_fresh() {
  local dur home out grace=4 max_age i age
  dur=$(make_home working-cycle)
  home=$(case_home "$dur")
  out="$dur/watch.out"
  # Five 2s checks make one cycle about five times the grace below.
  register_slow_checks "$home" 5
  start_slow_cycle_watcher "$home" "$out" "$grace"
  max_age=0
  i=0
  while [ "$i" -lt 60 ]; do
    age=$(age_of_beacon "$home/state/.last-watcher-beat")
    [ "$age" -le "$max_age" ] || max_age=$age
    sleep 0.2
    i=$((i + 1))
  done
  stop_pid "$SEED_PID"
  [ "$max_age" -lt "$grace" ] \
    || fail "a working cycle aged the beacon to ${max_age}s past the ${grace}s grace"
  pass "a live watcher mid-sweep refreshes its beacon, so a long cycle never reads as dead"
}

test_working_long_cycle_raises_no_alarm_and_accepts_a_successor() {
  local dir home out arm_out arm_pid i
  dir=$(make_home working-guard)
  home=$(case_home "$dir")
  out="$dir/watch.out"
  arm_out="$dir/arm.out"
  register_slow_checks "$home" 5
  start_slow_cycle_watcher "$home" "$out" 4
  sleep 2
  case "$(run_guard "$dir" 4)" in
    *"WATCHER DOWN"*) fail "a working cycle raised the watcher-down banner" ;;
  esac

  env FM_HOME="$home" FM_GUARD_GRACE=4 FM_ARM_ATTACH_POLL=0.1 \
    FM_ARM_CONFIRM_TIMEOUT=5 "$WATCH_ARM" > "$arm_out" 2>&1 &
  arm_pid=$!
  i=0
  while [ "$i" -lt 120 ]; do
    grep -qF "watcher: attached pid=$SEED_PID" "$arm_out" 2>/dev/null && break
    grep -qF "watcher: FAILED" "$arm_out" 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
  done
  stop_pid "$arm_pid"
  grep -qF "watcher: attached pid=$SEED_PID" "$arm_out" \
    || fail "a successor could not attach to the working cycle: $(cat "$arm_out")"
  pass "a working cycle keeps the guard quiet and accepts an attachment"
  stop_pid "$SEED_PID"
}

test_stalled_holder_still_trips_the_banner() {
  local dir home out
  dir=$(make_home stalled-banner)
  home=$(case_home "$dir")
  start_stalled_holder "$home"
  out=$(run_guard "$dir" 7)
  stop_pid "$HOLDER_PID"
  case "$out" in
    *"WATCHER DOWN"*) ;;
    *) fail "a genuinely stalled beacon no longer trips the banner: $out" ;;
  esac
  case "$out" in
    *"grace 7s"*) ;;
    *) fail "the banner did not judge the explicit FM_GUARD_GRACE of 7s: $out" ;;
  esac
  pass "a stalled beacon still raises the banner, judged with the explicit grace"
}

test_stalled_holder_is_evicted_only_past_the_hard_bound() {
  local dir home out holder
  dir=$(make_home stalled-evict)
  home=$(case_home "$dir")
  start_stalled_holder "$home"
  holder=$HOLDER_PID
  # 20s stale: past the 7s grace, far inside this explicit 60s hard bound.
  out=$(run_arm "$home" FM_GUARD_GRACE=7 FM_WATCHER_STALL_BOUND=60 FM_ARM_CONFIRM_TIMEOUT=5)
  kill -0 "$holder" 2>/dev/null \
    || fail "a holder inside the explicit hard bound was killed: $out"
  case "$out" in
    *"replaced stalled pid"*) fail "a holder inside the hard bound was replaced: $out" ;;
  esac

  # Past a 5s hard bound the same holder must be evicted and replaced.
  backdate_beacon "$home" 30
  fm_test_track_watcher_state "$home/state"
  env FM_HOME="$home" FM_GUARD_GRACE=7 FM_WATCHER_STALL_BOUND=5 \
    FM_ARM_CONFIRM_TIMEOUT=5 FM_ARM_ATTACH_POLL=0.1 "$WATCH_ARM" > "$dir/evict.out" 2>&1 &
  ARM_PID=$!
  i=0
  while [ "$i" -lt 200 ]; do
    grep -qF "replaced stalled pid $holder" "$dir/evict.out" 2>/dev/null && break
    grep -qF "watcher: FAILED" "$dir/evict.out" 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
  done
  stop_pid "$ARM_PID"
  if [ -e "$home/state/.watch.lock/pid" ]; then
    stop_pid "$(cat "$home/state/.watch.lock/pid" 2>/dev/null || true)"
  fi
  grep -qF "replaced stalled pid $holder" "$dir/evict.out" \
    || fail "a beacon past the explicit hard bound was not evicted: $(cat "$dir/evict.out")"
  kill -0 "$holder" 2>/dev/null \
    && fail "the stalled holder outlived the eviction"
  pass "the explicit stall bound protects a slow holder and permits eviction past the bound"
}

test_explicit_grace_overrides_the_derived_default() {
  local dir home out
  dir=$(make_home grace-override)
  home=$(case_home "$dir")
  start_stalled_holder "$home"
  # The same 20s-stale beacon reads fresh under 60s and stale under 7s.
  out=$(run_guard "$dir" 60)
  [ -z "$out" ] || fail "an explicit 60s grace did not read the 20s-stale beacon as fresh: $out"
  out=$(run_guard "$dir" 7)
  case "$out" in
    *"WATCHER DOWN"*) ;;
    *) fail "an explicit 7s grace did not read the 20s-stale beacon as stale: $out" ;;
  esac
  stop_pid "$HOLDER_PID"
  pass "an explicit FM_GUARD_GRACE wins over the derived default in both directions"
}

test_derived_grace_follows_the_poll_cadence() {
  local dir out
  dir=$(make_home derived-grace)
  # A long-poll home: the derived default grows past the historical 300s floor so
  # the guard, the arm, and the watcher judge one cadence.
  out=$(FM_POLL=300 run_guard_derived "$dir")
  # No supervision need in this home, so the guard exits silently; the assertion
  # is on the derivation itself, which every reader shares.
  [ -z "$out" ] || fail "an idle home printed guard output: $out"
  out=$(bash -c '. "$1"; FM_POLL=300; fm_beacon_grace' _ "$ROOT/bin/fm-wake-lib.sh")
  assert_equals 360 "$out" "derived beacon grace for a 300s poll"
  out=$(bash -c '. "$1"; FM_POLL=15; fm_beacon_grace' _ "$ROOT/bin/fm-wake-lib.sh")
  assert_equals 300 "$out" "derived beacon grace floor for a short poll"
  out=$(bash -c '. "$1"; FM_POLL=300; FM_GUARD_GRACE=42; fm_beacon_grace' _ "$ROOT/bin/fm-wake-lib.sh")
  assert_equals 42 "$out" "an explicit FM_GUARD_GRACE still wins over the derivation"
  pass "the shared beacon grace derives from the poll cadence and honours an explicit override"
}

test_home_configured_poll_governs_readers() {
  local dir home out
  dir=$(make_home configured-poll)
  home=$(case_home "$dir")
  printf '%s\n' 'export FM_POLL=0600.5' > "$home/config/watch.env"
  start_stalled_holder "$home"
  backdate_beacon "$home" 320
  out=$(FM_POLL=15 run_guard_derived "$dir")
  [ -z "$out" ] || fail "home-configured long poll raised an alarm: $out"
  out=$(FM_HOME="$home" FM_POLL=15 bash -c '
    . "$1"
    fm_beacon_grace
    fm_watcher_stall_bound
    fm_poll_derived_grace 15
    FM_POLL=600.000 fm_poll_derived_grace
    [ "$FM_POLL" = 15 ]
  ' _ "$ROOT/bin/fm-wake-lib.sh")
  assert_equals $'661\n1983\n300\n660' "$out" "fractional poll, stall bound, and explicit and ambient poll arguments"
  printf '%s\n' 'export FM_GUARD_GRACE=01200' >> "$home/config/watch.env"
  backdate_beacon "$home" 700
  out=$(FM_GUARD_GRACE=300 run_guard_derived "$dir")
  [ -z "$out" ] || fail "configured grace did not override the reader environment: $out"
  out=$(FM_HOME="$home" bash -c '
    . "$1"
    fm_beacon_grace
    fm_watcher_stall_bound
    FM_WATCHER_STALE_GRACE=0800 fm_watcher_stall_bound
  ' _ "$ROOT/bin/fm-wake-lib.sh")
  assert_equals $'01200\n3600\n2400' "$out" "configured grace and stall bound"
  printf '%s\n' 'export FM_POLL=600' 'export FM_GUARD_GRACE=60' > "$home/config/watch.env"
  backdate_beacon "$home" 100
  out=$(run_guard_derived "$dir")
  case "$out" in
    *"WATCHER DOWN"*) ;;
    *) fail "configured short grace was replaced by the long poll default: $out" ;;
  esac
  FM_HOME="$home" bash -c '
    . "$1/bin/fm-supervision-lib.sh"
    fm_supervision_status "$FM_HOME/state"
    [ "$FM_SUP_WATCHER_FRESH" = false ]
  ' _ "$ROOT" || fail "standalone supervision ignored the configured short grace"
  printf '%s\n' 'export FM_POLL=600' > "$home/config/watch.env"
  backdate_beacon "$home" 320
  printf '%s\n' 'export FM_POLL=15' > "$home/config/x-mode.env"
  out=$(run_guard_derived "$dir")
  stop_pid "$HOLDER_PID"
  case "$out" in
    *"WATCHER DOWN"*) ;;
    *"watcher still down"*) ;;
    *) fail "Relay cadence did not supersede the home long poll: $out" ;;
  esac
  pass "readers resolve home cadence and Relay precedence without leaking configuration"
}

test_direct_watcher_loads_home_settings() {
  local dir home
  dir=$(make_home direct-settings)
  home=$(case_home "$dir")
  printf '%s\n' 'export FM_POLL=600.5' 'export FM_WATCH_TRIAGE_LOG_MAX_BYTES=8192' \
    'export FM_WATCH_DELIVERY_MAX_BYTES=1024' 'export FM_WATCH_DELIVERY_KEEP_LINES=1' > "$home/config/watch.env"
  seq 2001 | awk '{ print "old triage row " $0 }' > "$home/state/.watch-triage.log"
  seq 70 | awk '{ print $0 "\tfixture-identity\tfixture reason" }' > "$home/state/.watch-deliveries.log"
  FM_HOME="$home" FM_POLL=15 bash -c '
    . "$1/bin/fm-watch.sh" || exit 1
    [ "$POLL:$WATCHER_STALE_GRACE:$WATCHER_STALL_BOUND" = 600.5:661:1983 ] || exit 2
    triage_log "new triage row"
    FM_WATCH_DELIVERY_PID=$$
    FM_WATCH_DELIVERY_IDENTITY=fixture-identity
    watch_delivery_publish "new delivery"
  ' _ "$ROOT" || fail "a direct watcher launch did not load config/watch.env"
  assert_equals "old triage row 3" "$(head -1 "$home/state/.watch-triage.log")" "configured triage log retention"
  assert_equals $'fixture-identity\tnew delivery' \
    "$(cut -f2- "$home/state/.watch-deliveries.log")" "configured delivery log retention"
  printf '%s\n' 'export FM_POLL=30' > "$home/config/x-mode.env"
  FM_HOME="$home" FM_POLL=15 bash -c '
    . "$1/bin/fm-watch.sh" || exit 1
    [ "$POLL" = 30 ] || exit 2
  ' _ "$ROOT" || fail "config/x-mode.env did not supersede config/watch.env"
  pass "direct watcher launches load watch.env then x-mode.env like armed ones"
}

test_standalone_supervision_uses_derived_grace() {
  local dir home
  dir=$(make_home standalone-supervision)
  home=$(case_home "$dir")
  fm_write_meta "$home/state/task.meta" "kind=ship"
  : > "$home/state/.last-watcher-beat"
  backdate_beacon "$home" 320
  FM_HOME="$home" bash -c '
    set -eu
    unset FM_GUARD_GRACE
    . "$1"
    FM_POLL=300
    fm_supervision_status "$2"
    [ "$FM_SUP_WATCHER_FRESH" = true ]
    fm_supervision_needed "$2"
    if fm_supervision_unhealthy "$2"; then exit 1; fi
    FM_POLL=15
    fm_supervision_status "$2"
    [ "$FM_SUP_WATCHER_FRESH" = false ]
    fm_supervision_unhealthy "$2"
  ' _ "$ROOT/bin/fm-supervision-lib.sh" "$home/state" \
    || fail "standalone supervision did not distinguish the 360s and 300s grace windows"
  FM_HOME="$dir/unused-home" FM_STATE_OVERRIDE="$dir/unused-home/state" bash -c '
    . "$1"
    [ ! -e "$FM_HOME" ]
  ' _ "$ROOT/bin/fm-supervision-lib.sh" \
    || fail "sourcing supervision predicates initialized watcher state"
  pass "standalone supervision predicates share the poll-derived grace"
}

test_progress_refresh_is_throttled_and_inert_outside_a_watcher() {
  local dir home beat
  dir=$(make_home progress-entry)
  home=$(case_home "$dir")
  beat="$home/state/.last-watcher-beat"
  bash -c '
    set -u
    . "$1"
    beat=$2
    unset SECONDS
    SECONDS=100
    FM_WATCH_BEACON_PATH=$beat
    FM_WATCHER_PID=$$
    fm_watch_beacon_progress || exit 1
    [ -e "$beat" ] || exit 2
    touch -t 200001010000 "$beat"
    before=$(fm_path_mtime "$beat")
    fm_watch_beacon_progress || exit 3
    [ "$(fm_path_mtime "$beat")" = "$before" ] || exit 4
    SECONDS=101
    fm_watch_beacon_progress || exit 5
    [ "$(fm_path_age "$beat")" -le 1 ] || exit 6
    exit 0
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$beat" \
    || fail "progress refresh did not touch the beacon or did not throttle the repeat"
  [ "$(age_of_beacon "$beat")" -le 1 ] \
    || fail "a fresh progress tick left the beacon older than 1s"

  fm_touch_epoch "$(( $(date +%s) - 20 ))" "$beat"
  bash -c '
    set -u
    . "$1"
    beat=$2
    FM_WATCH_BEACON_PATH=$beat
    unset FM_WATCHER_PID
    before=$(fm_path_age "$beat")
    [ "$before" -ge 20 ] || exit 2
    fm_watch_beacon_progress || exit 3
    [ "$(fm_path_age "$beat")" -ge "$before" ] || exit 4
    exit 0
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$beat" \
    || fail "progress refresh was not inert outside a watcher"
  pass "unowned progress stays inert and watcher progress is throttled"
}

test_crew_classification_refreshes_progress() {
  local dir home
  dir=$(make_home classification-progress)
  home=$(case_home "$dir")
  # shellcheck disable=SC2016 # Fixture leaves "$1" for runtime expansion.
  printf '%s\n' '#!/usr/bin/env bash' \
    'printf "state: %s · source: run-step · fixture\n" "$1"' > "$dir/crew-state"
  chmod 0700 "$dir/crew-state"
  FM_HOME="$home" bash -c '
    set -eu
    . "$1/bin/fm-wake-lib.sh"
    . "$1/bin/fm-classify-lib.sh"
    FM_CREW_STATE_BIN=$2
    FM_WATCH_BEACON_PATH=$3
    FM_WATCH_PROGRESS_PATH=$3.progress
    FM_WATCHER_PID=$$
    unset SECONDS
    SECONDS=100
    for state in working paused unknown; do
      touch -t 200001010000 "$3"
      touch -t 200001010000 "$FM_WATCH_PROGRESS_PATH"
      result=$(crew_absorb_class "$state")
      [ "$(fm_path_age "$3")" -gt 20 ]
      [ "$(fm_path_age "$FM_WATCH_PROGRESS_PATH")" -le 1 ]
      case "$state:$result" in
        working:working|paused:paused|unknown:none) ;;
        *) exit 1 ;;
      esac
    done
    unset FM_WATCH_BEACON_PATH
    touch -t 200001010000 "$3"
    before=$(fm_path_mtime "$3")
    crew_is_provably_working working
    crew_is_paused paused
    [ "$(fm_path_mtime "$3")" = "$before" ]
  ' _ "$ROOT" "$dir/crew-state" "$home/state/.last-watcher-beat" \
    || fail "crew classification lost its verdict or watcher-scoped progress refresh"
  pass "crew classification refreshes watcher progress and preserves standalone verdicts"
}

test_progress_throttle_has_a_fixed_interval() {
  local dir home beat
  dir=$(make_home fixed-progress-interval)
  home=$(case_home "$dir")
  beat="$home/state/.last-watcher-beat"
  FM_HOME="$home" FM_BEACON_TICK_INTERVAL=999999 bash -c '
    set -eu
    . "$1"
    fm_watch_beacon_tick "$2" 999999
    SECONDS=$((SECONDS + 2))
    touch -t 200001010000 "$2"
    fm_watch_beacon_tick "$2" 999999
    [ "$(fm_path_age "$2")" -le 1 ]
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$beat" \
    || fail "an optional interval suppressed real progress refreshes"
  pass "progress refresh keeps a fixed cadence regardless of unused interval inputs"
}

test_child_process_updates_progress_marker_not_beacon() {
  local dir home beat progress beat_before
  dir=$(make_home child-progress-marker)
  home=$(case_home "$dir")
  beat="$home/state/.last-watcher-beat"
  progress="$home/state/.last-watcher-progress"
  : > "$beat"
  fm_touch_epoch "$(( $(date +%s) - 50 ))" "$beat"
  beat_before=$(age_of_beacon "$beat")

  # In a child subprocess ($$ != parent FM_WATCHER_PID), fm_watch_beacon_progress
  # touches FM_WATCH_PROGRESS_PATH, not the beacon.
  bash -c '
    set -u
    . "$1"
    FM_WATCH_BEACON_PATH=$2
    FM_WATCH_PROGRESS_PATH=$3
    FM_WATCHER_PID=1
    fm_watch_beacon_progress || exit 1
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$beat" "$progress" \
    || fail "child progress refresh failed"

  [ -e "$progress" ] || fail "child progress did not create the progress marker"
  [ "$(age_of_beacon "$beat")" -ge "$beat_before" ] \
    || fail "child process touched the beacon directly"
  pass "child processes update the progress marker and cannot touch the beacon directly"
}

test_frozen_watcher_during_display_sweep_trips_guard() {
  local dir home out pid i before after age
  dir=$(make_home frozen-display-sweep)
  home=$(case_home "$dir")
  out="$dir/watch.out"

  printf '%s\n' subtle > "$home/config/rex-tint"
  printf '%s\n' on > "$home/config/rex-status-marks"
  mkdir -p "$dir/fakebin" "$dir/task-worktree"
  cat > "$dir/fakebin/no-mistakes" <<'EOF'
#!/usr/bin/env bash
[ "$*" = 'axi status' ] || exit 1
printf '%s\n' "$PWD" >> "$FM_HOME/display-reads"
sleep 1
EOF
  chmod +x "$dir/fakebin/no-mistakes"
  for i in {1..20}; do
    fm_write_meta "$home/state/task-$i.meta" kind=ship backend=rex \
      "window=session:fixture/block:$i" mode=no-mistakes \
      "worktree=$dir/task-worktree" branch=fixture
  done
  PATH="$dir/fakebin:$PATH" start_slow_cycle_watcher "$home" "$out" 4
  pid=$SEED_PID
  i=0
  while [ "$i" -lt 150 ]; do
    [ -f "$home/display-reads" ] && [ "$(wc -l < "$home/display-reads")" -ge 2 ] && break
    sleep 0.1
    i=$((i + 1))
  done
  [ "$i" -lt 150 ] || fail "display sweep never processed two tasks: $(cat "$out")"
  before=$(wc -l < "$home/display-reads")
  kill -STOP "$pid" 2>/dev/null || fail "could not SIGSTOP watcher pid $pid"
  sleep 5
  after=$(wc -l < "$home/display-reads")
  age=$(age_of_beacon "$home/state/.last-watcher-beat")
  out=$(run_guard "$dir" 4)
  kill -CONT "$pid" 2>/dev/null || true
  stop_pid "$pid"
  [ "$after" -ge "$((before + 3))" ] \
    || fail "display child did not continue processing tasks while watcher was frozen"
  [ "$age" -gt 4 ] \
    || fail "display child refreshed the frozen watcher's beacon"
  case "$out" in
    *"WATCHER DOWN"*) ;;
    *) fail "a frozen watcher during display sweep did not trip the guard: $out" ;;
  esac
  pass "a watcher frozen with SIGSTOP during a display sweep trips the guard"
}

test_signal_scan_progress_requires_a_running_watcher() {
  local dir home out pid i before after age
  dir=$(make_home signal-scan-progress)
  home=$(case_home "$dir")
  out="$dir/watch.out"
  cat > "$dir/size-reader" <<'EOF'
#!/usr/bin/env bash
printf 'read\n' >> "$FM_HOME/scan-reads"
sleep 1
wc -c < "$1"
EOF
  chmod +x "$dir/size-reader"
  for i in {1..30}; do
    printf 'working: scanning fixture\n' > "$home/state/task-$i.status"
  done
  FM_STATUS_SIZE_READER="$dir/size-reader" start_slow_cycle_watcher "$home" "$out" 4
  pid=$SEED_PID
  i=0
  while [ "$i" -lt 150 ]; do
    [ -f "$home/scan-reads" ] && [ "$(wc -l < "$home/scan-reads")" -ge 2 ] && break
    sleep 0.1
    i=$((i + 1))
  done
  [ "$i" -lt 150 ] || fail "signal scan never processed two records: $(cat "$out")"
  sleep 5
  age=$(age_of_beacon "$home/state/.last-watcher-beat")
  [ "$age" -le 2 ] || fail "healthy long signal scan left a stale beacon ($age seconds)"
  before=$(wc -l < "$home/scan-reads")
  kill -STOP "$pid" || fail "could not freeze scanning watcher"
  sleep 5
  after=$(wc -l < "$home/scan-reads")
  age=$(age_of_beacon "$home/state/.last-watcher-beat")
  kill -CONT "$pid" || true
  stop_pid "$pid"
  [ "$after" -ge "$((before + 3))" ] || fail "signal scan stopped with its frozen parent"
  [ "$age" -gt 4 ] || fail "signal scan refreshed its frozen parent beacon"
  pass "signal scan progress keeps only a running watcher healthy"
}

test_signal_scan_capture_failure_stops_the_watcher() {
  local dir home scan pid i rc mktemp_path
  mktemp_path=$(type -P mktemp)
  for scan in 1 2; do
    dir=$(make_home "failed-scan-$scan")
    home=$(case_home "$dir")
    mkdir -p "$dir/fakebin"
    cat > "$dir/fakebin/mktemp" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *'/.fm-capture-output.'*)
    count=$(cat "$FM_HOME/capture-attempts" 2>/dev/null || printf 0)
    count=$((count + 1))
    printf '%s\n' "$count" > "$FM_HOME/capture-attempts"
    [ "$count" -ne "$FAIL_CAPTURE_ATTEMPT" ] || exit 1
    ;;
esac
exec "$REAL_MKTEMP" "$@"
EOF
    chmod +x "$dir/fakebin/mktemp"
    printf 'needs-decision: review fixture\n' > "$home/state/task.status"
    fm_test_track_watcher_state "$home/state"
    FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_HEARTBEAT=999999 \
      FAIL_CAPTURE_ATTEMPT="$scan" REAL_MKTEMP="$mktemp_path" PATH="$dir/fakebin:$PATH" \
      "$WATCH" > "$dir/watch.out" 2>&1 &
    pid=$!
    i=0
    while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 100 ]; do
      sleep 0.1
      i=$((i + 1))
    done
    if [ "$i" -ge 100 ]; then
      stop_pid "$pid"
      fail "watcher kept running after signal scan $scan failed: $(cat "$dir/watch.out")"
    fi
    rc=0
    wait "$pid" || rc=$?
    [ "$rc" -eq 1 ] && [ "$(cat "$home/capture-attempts")" = "$scan" ] \
      && grep -q '^watcher: FAILED - scan_signals ' "$dir/watch.out" \
      && [ ! -e "$home/state/.watch.lock" ] \
      || fail "watcher did not report signal scan $scan failure and release its lock: $(cat "$dir/watch.out")"
  done
  pass "failure of either signal scan is reported and releases the watcher lock"
}

test_explicit_heartbeat_cadence_still_governs() {
  local dir home out i slow_home slow_pid
  dir=$(make_home heartbeat-override)
  home=$(case_home "$dir")
  slow_home=$(case_home "$(make_home heartbeat-long-interval)")
  out="$dir/watch.out"
  fm_test_track_watcher_state "$slow_home/state"
  FM_HOME="$slow_home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    FM_HEARTBEAT=999999 FM_HEARTBEAT_MAX=999999 "$WATCH" > "$dir/slow.out" 2>&1 &
  slow_pid=$!
  fm_test_track_watcher_state "$home/state"
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    FM_HEARTBEAT=1 FM_HEARTBEAT_MAX=1 "$WATCH" > "$out" 2>&1 &
  SEED_PID=$!
  i=0
  while [ "$i" -lt 150 ]; do
    [ -s "$home/state/.heartbeat-streak" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  stop_pid "$SEED_PID"
  stop_pid "$slow_pid"
  [ -s "$home/state/.heartbeat-streak" ] \
    || fail "an explicit one-second FM_HEARTBEAT never ran: $(cat "$out")"
  [ -e "$slow_home/state/.last-heartbeat" ] \
    || fail "long-interval watcher never initialized: $(cat "$dir/slow.out")"
  [ ! -e "$slow_home/state/.heartbeat-streak" ] \
    || fail "a long FM_HEARTBEAT ran during the short cadence observation"
  pass "explicit short and long FM_HEARTBEAT cadences govern scheduled heartbeats"
}

fm_test_run \
  test_slow_cycle_keeps_beacon_fresh \
  test_wedged_step_still_reads_down \
  test_zero_checkpoint_uses_default \
  test_working_long_cycle_keeps_the_beacon_fresh \
  test_working_long_cycle_raises_no_alarm_and_accepts_a_successor \
  test_stalled_holder_still_trips_the_banner \
  test_stalled_holder_is_evicted_only_past_the_hard_bound \
  test_explicit_grace_overrides_the_derived_default \
  test_derived_grace_follows_the_poll_cadence \
  test_home_configured_poll_governs_readers \
  test_direct_watcher_loads_home_settings \
  test_standalone_supervision_uses_derived_grace \
  test_progress_refresh_is_throttled_and_inert_outside_a_watcher \
  test_crew_classification_refreshes_progress \
  test_progress_throttle_has_a_fixed_interval \
  test_child_process_updates_progress_marker_not_beacon \
  test_frozen_watcher_during_display_sweep_trips_guard \
  test_signal_scan_progress_requires_a_running_watcher \
  test_signal_scan_capture_failure_stops_the_watcher \
  test_explicit_heartbeat_cadence_still_governs
