#!/usr/bin/env bash
# The independent owner must restore coverage after each observed dead cycle.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

# shellcheck disable=SC2034 # make_case uses this shared fixture root.
TMP_ROOT=$(fm_test_tmproot fm-monitor-watchdog-tests)
WATCHDOG="$ROOT/bin/fm-monitor-watchdog.sh"
WATCH="$ROOT/bin/fm-watch.sh"

healthy_pid() {  # <home>
  local home=$1 pid
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash -c '
    . "$1"
    fm_watcher_healthy "$2" "$3" 10 "$4" || exit 1
    printf "%s\n" "$FM_WATCHER_HEALTHY_PID"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$home/state" "$WATCH" "$home"
}

wait_healthy() {  # <home> [different-from-pid]
  local home=$1 old=${2:-} pid i
  for i in $(seq 1 100); do
    pid=$(healthy_pid "$home" 2>/dev/null || true)
    if [ -n "$pid" ] && [ "$pid" != "$old" ]; then
      printf '%s\n' "$pid"
      return 0
    fi
    sleep 0.1
  done
  return 1
}

start_owner() {  # <home>
  local home=$1
  # Startup can exceed five seconds on a busy shared test host. The cases
  # assert watcher health and recovery, not the arm's confirmation deadline.
  LC_ALL=C FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 \
    FM_GUARD_GRACE=10 FM_ARM_CONFIRM_TIMEOUT=30 \
    bash "$WATCHDOG" run > "$home/watchdog.out" 2>&1 &
  OWNER_PID=$!
}

stop_owner() {
  kill -TERM "$OWNER_PID" 2>/dev/null || true
  wait "$OWNER_PID" 2>/dev/null || true
}

BUDGET_STUB="$TMP_ROOT/escalate-stub"
cat > "$BUDGET_STUB" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "${FM_ESCALATE_LOG:-/dev/null}"
exit 0
EOF
chmod +x "$BUDGET_STUB"

enable_restart_budget() {
  printf 'restart-budget=on\n' > "$1/config/monitor-watchdog"
}

install_counting_arm() {
  cat > "$1" <<'SH'
#!/usr/bin/env bash
count=$(cat "$FM_STATE_OVERRIDE/attempts" 2>/dev/null || echo 0)
count=$((count + 1))
printf '%s\n' "$count" > "$FM_STATE_OVERRIDE/attempts"
if [ -f "$FM_STATE_OVERRIDE/succeed-after" ]; then
  need=$(cat "$FM_STATE_OVERRIDE/succeed-after")
  if [ "$count" -gt "$need" ]; then
    exec bash "$FM_TEST_REAL_ARM"
  fi
fi
echo 'watcher: FAILED - fixture arm could not start'
exit 1
SH
  chmod 0700 "$1"
}

wait_attempts() {
  local home=$1 want=$2 i got
  for i in $(seq 1 200); do
    got=$(cat "$home/state/attempts" 2>/dev/null || echo 0)
    [ "$got" -ge "$want" ] && return 0
    sleep 0.1
  done
  return 1
}

wait_grep() {
  local file=$1 pattern=$2 i
  for i in $(seq 1 200); do
    grep -q "$pattern" "$file" 2>/dev/null && return 0
    sleep 0.1
  done
  return 1
}

budget_count() {
  sed -n 's/^count=//p' "$1/state/.monitor-watchdog-budget" 2>/dev/null || true
}

budget_mtime() {
  stat -c %y "$1" 2>/dev/null || stat -f %m "$1"
}

start_budget_owner() {
  local home=$1 arm=$2
  FM_ESCALATE_DELIVER="$BUDGET_STUB" \
    FM_ESCALATE_LOG="$home/escalate.log" \
    FM_TEST_WATCHDOG_ARM="$arm" FM_TEST_REAL_ARM="$ROOT/bin/fm-watch-arm.sh" \
    start_owner "$home"
}

budget_delay_for() {
  case "$1" in
    1) printf '30\n' ;;
    2) printf '60\n' ;;
    3) printf '120\n' ;;
    4) printf '240\n' ;;
    *) return 1 ;;
  esac
}

assert_kept_idle() {
  local home=$1 why=$2
  wait_grep "$home/watchdog.out" 'idling until' \
    || fail "$why did not idle: $(cat "$home/watchdog.out")"
  [ -f "$home/state/.monitor-watchdog-escalated" ] \
    || fail "$why dropped the marker"
  [ ! -f "$home/state/attempts" ] \
    || fail "$why re-armed: $(cat "$home/state/attempts")"
}

marker_fp() {
  local path=$1 st sum='' bytes='' _
  case "$(uname -s)" in
    Darwin) st=$(/usr/bin/stat -L -f '%d:%i:%z:%m' "$path") ;;
    *) st=$(stat -L -c '%d:%i:%s:%Y' "$path") ;;
  esac
  read -r sum bytes _ <<EOF
$(cksum < "$path")
EOF
  printf '%s:%s:%s\n' "$st" "$sum" "$bytes"
}

drain_and_ack() {  # <home>
  local home=$1 err sequence generation
  err="$home/drain.err"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash "$ROOT/bin/fm-wake-drain.sh" \
    > "$home/drain.out" 2> "$err" || return 1
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  [ -n "$sequence" ] && [ -n "$generation" ] || return 1
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash "$ROOT/bin/fm-wake-drain.sh" \
    --ack-through "$sequence" --recovery-generation "$generation" >/dev/null
}

test_actionable_close_without_successor() {
  local home first second arm_pid still queued
  home=$(make_case actionable-close)
  mkdir -p "$home/config"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_POLL=1 FM_GUARD_GRACE=10 bash "$ROOT/bin/fm-watch-arm.sh" > "$home/arm.out" 2>&1 &
  arm_pid=$!
  first=$(wait_healthy "$home") || fail 'plain arm did not start a watcher'
  cat > "$home/state/probe.check.sh" <<'SH'
#!/usr/bin/env bash
printf 'done: one actionable close\n'
SH
  chmod 0700 "$home/state/probe.check.sh"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash "$ROOT/bin/fm-check-register.sh" probe >/dev/null \
    || fail "could not register actionable check"
  for _ in $(seq 1 100); do
    grep -q 'reason=actionable-check' "$home/state/.watch-cycle-exits.log" 2>/dev/null && break
    sleep 0.1
  done
  grep -q 'reason=actionable-check' "$home/state/.watch-cycle-exits.log" 2>/dev/null \
    || fail "watcher did not close on the actionable check"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash "$ROOT/bin/fm-check-unregister.sh" probe >/dev/null \
    || fail "could not unregister actionable check"
  wait "$arm_pid" || fail 'plain arm did not finish its actionable cycle'
  [ -z "$(healthy_pid "$home" 2>/dev/null || true)" ] || fail 'plain arm left a successor before recovery'
  start_owner "$home"
  second=$(wait_healthy "$home" "$first") || fail "no successor after actionable close: $(cat "$home/watchdog.out")"
  [ "$second" != "$first" ] || fail "actionable close kept the old watcher pid"
  queued=$(wc -l < "$home/state/.wake-queue" | tr -d ' ')
  [ "$queued" -ge 1 ] || fail 'recovery consumed the unacknowledged wake'
  sleep 3
  still=$(healthy_pid "$home") || fail 'managed successor did not stay live'
  [ "$still" = "$second" ] || fail 'managed successor was replaced during the unacknowledged wake'
  stop_owner
  pass "independent owner restores a stable watcher after actionable close without ack"
}

test_unacked_actionable_close_stability() {
  local home first count second deliveries
  home=$(make_case unacked-actionable)
  mkdir -p "$home/config"
  start_owner "$home"
  first=$(wait_healthy "$home") || fail 'unacked case did not start a watcher'
  cat > "$home/state/probe.check.sh" <<'SH'
#!/usr/bin/env bash
printf 'done: one actionable close\n'
SH
  chmod 0700 "$home/state/probe.check.sh"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash "$ROOT/bin/fm-check-register.sh" probe >/dev/null
  for _ in $(seq 1 100); do
    [ -s "$home/state/.wake-queue" ] && break
    sleep 0.1
  done
  [ -s "$home/state/.wake-queue" ] || fail 'managed watcher did not publish actionable wake'
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash "$ROOT/bin/fm-check-unregister.sh" probe >/dev/null
  sleep 3
  count=$(wc -l < "$home/state/.wake-queue" | tr -d ' ')
  deliveries=$(wc -l < "$home/state/.watch-deliveries.log" | tr -d ' ')
  second=$(healthy_pid "$home" 2>/dev/null || true)
  stop_owner
  [ "$second" = "$first" ] || fail "unacknowledged wake lost the managed watcher (queue=$count)"
  [ "$count" -eq 1 ] || fail "unacknowledged wake duplicated $count queued rows"
  [ "$deliveries" -eq 1 ] || fail "managed watcher delivered $deliveries notifications: $(cut -f3 "$home/state/.watch-deliveries.log" | tr '\n' ';')"
  pass 'unacknowledged actionable wake retains stable watcher coverage'
}

test_dead_owner_lock() {
  local home dead current
  home=$(make_case dead-lock)
  mkdir -p "$home/config" "$home/state/.watch.lock"
  dead=999999
  while kill -0 "$dead" 2>/dev/null; do dead=$((dead + 1)); done
  printf '%s\n' "$dead" > "$home/state/.watch.lock/pid"
  start_owner "$home"
  current=$(wait_healthy "$home") || fail "dead-owner lock was not recovered: $(cat "$home/watchdog.out")"
  [ "$current" != "$dead" ] || fail "dead-owner pid remained the lock owner"
  stop_owner
  pass "independent owner reclaims a dead watch lock"
}

test_healthy_owner_and_takeover() {
  local home first first_owner second_owner rc still arm_pid
  home=$(make_case healthy-owner)
  mkdir -p "$home/config"
  start_owner "$home"; first_owner=$OWNER_PID
  first=$(wait_healthy "$home") || fail 'healthy owner did not start a watcher'
  start_owner "$home"; second_owner=$OWNER_PID
  rc=0; wait "$second_owner" || rc=$?
  [ "$rc" -ne 0 ] || fail 'a second independent owner acquired the same home'
  still=$(healthy_pid "$home") || fail 'duplicate owner disturbed the watcher'
  [ "$still" = "$first" ] || fail 'duplicate owner replaced a healthy watcher'
  OWNER_PID=$first_owner; stop_owner

  home=$(make_case healthy-takeover)
  mkdir -p "$home/config"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_POLL=1 FM_GUARD_GRACE=10 bash "$ROOT/bin/fm-watch-arm.sh" > "$home/arm.out" 2>&1 &
  arm_pid=$!
  first=$(wait_healthy "$home") || fail 'existing arm did not start a watcher'
  start_owner "$home"
  sleep 2
  still=$(healthy_pid "$home") || fail 'watchdog did not attach to healthy predecessor'
  [ "$still" = "$first" ] || fail 'watchdog replaced a healthy predecessor'
  stop_owner
  kill -TERM "$arm_pid" 2>/dev/null || true
  wait "$arm_pid" 2>/dev/null || true
  pass 'healthy owner and healthy take-over retain one watcher'
}

test_alert_clears_after_recovery() {
  local home arm i current
  home=$(make_case alert-clears)
  mkdir -p "$home/config"
  printf 'off\n' > "$home/config/wedge-alarm"
  arm="$home/two-failures-then-arm.sh"
  cat > "$arm" <<'SH'
#!/usr/bin/env bash
count=$(cat "$FM_STATE_OVERRIDE/attempts" 2>/dev/null || echo 0)
count=$((count + 1))
printf '%s\n' "$count" > "$FM_STATE_OVERRIDE/attempts"
if [ "$count" -le 2 ]; then echo 'watcher: FAILED - fixture failure'; exit 1; fi
exec bash "$FM_TEST_REAL_ARM"
SH
  chmod 0700 "$arm"
  FM_TEST_WATCHDOG_ARM="$arm" FM_TEST_REAL_ARM="$ROOT/bin/fm-watch-arm.sh" start_owner "$home"
  current=$(wait_healthy "$home") || fail "watcher did not recover: $(cat "$home/watchdog.out")"
  for i in $(seq 1 50); do
    [ ! -f "$home/state/.monitor-watchdog-alert" ] && break
    sleep 0.1
  done
  [ ! -f "$home/state/.monitor-watchdog-alert" ] || fail 'recovered watcher left stale failure alert'
  [ "$(cat "$home/state/attempts")" -ge 3 ] || fail 'fixture did not exercise two failed arms'
  [ -n "$current" ] || fail 'recovered watcher identity missing'
  stop_owner
  pass 'successful recovery retires the prior failure alert'
}

test_term_without_successor() {
  local home first second
  home=$(make_case term-no-successor)
  mkdir -p "$home/config"
  start_owner "$home"
  first=$(wait_healthy "$home") || fail "independent owner did not start a watcher: $(cat "$home/watchdog.out")"
  kill -TERM "$first" || fail "could not TERM this home's watcher"
  second=$(wait_healthy "$home" "$first") || fail "no successor after watcher TERM: $(cat "$home/watchdog.out")"
  [ "$second" != "$first" ] || fail "TERM did not replace watcher"
  stop_owner
  pass "independent owner restores watcher after TERM"
}

test_page_channel_result() {
  local home result
  home=$(make_case page-result)
  mkdir -p "$home/config"
  result="$home/page"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_WEDGE_ALARM_CHANNEL=off python3 - "$ROOT/bin/fm-supervise-daemon.sh" "$result" <<'PY'
import os
import signal
import subprocess
import sys

script, result = sys.argv[1:]
with open(result + '.out', 'w') as out, open(result + '.err', 'w') as err:
    proc = subprocess.Popen(['bash', script, 'page', 'watcher recovery failed', result],
                            stdout=out, stderr=err, start_new_session=True)
    try:
        code = proc.wait(timeout=8)
    except subprocess.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL)
        proc.wait()
        code = 124
with open(result + '.rc', 'w') as receipt:
    receipt.write(str(code) + '\n')
PY
  [ "$(cat "$result.rc")" = 2 ] \
    || fail "missing channel did not return page-pending: rc=$(cat "$result.rc") $(cat "$result.out" "$result.err")"
  grep -q '^page: pending$' "$result.out" \
    || fail "missing channel falsely claimed a page: $(cat "$result.out" "$result.err")"
  pass "missing page channel returns a typed pending result"
}

test_failed_rearm_records_pending_page() {
  local home arm i alert
  home=$(make_case failed-rearm)
  mkdir -p "$home/config"
  arm="$home/failing-arm.sh"
  cat > "$arm" <<'SH'
#!/usr/bin/env bash
echo 'watcher: FAILED - fixture arm could not start'
exit 1
SH
  chmod 0700 "$arm"
  FM_TEST_WATCHDOG_ARM="$arm" FM_WEDGE_ALARM_CHANNEL=off start_owner "$home"
  alert="$home/state/.monitor-watchdog-alert"
  for _ in $(seq 1 50); do
    [ -f "$alert" ] && break
    sleep 0.1
  done
  stop_owner
  [ -f "$alert" ] || fail "failed rearm left no durable alert: $(cat "$home/watchdog.out")"
  grep -q 'page=pending' "$alert" || fail "missing channel was not marked pending: $(cat "$alert")"
  pass "failed rearm records pending page without claiming delivery"
}

test_two_home_term_isolation() {
  local first_home second_home first second replacement first_owner second_owner still
  first_home=$(make_case term-home-a)
  second_home=$(make_case term-home-b)
  mkdir -p "$first_home/config" "$second_home/config"
  start_owner "$first_home"; first_owner=$OWNER_PID
  start_owner "$second_home"; second_owner=$OWNER_PID
  first=$(wait_healthy "$first_home") || fail 'first home has no watcher'
  second=$(wait_healthy "$second_home") || fail 'second home has no watcher'
  kill -TERM "$first" || fail 'could not TERM first home watcher'
  replacement=$(wait_healthy "$first_home" "$first") || fail 'first home was not recovered'
  still=$(healthy_pid "$second_home") || fail 'second home lost its watcher'
  [ "$still" = "$second" ] || fail 'recovery replaced the other home watcher'
  OWNER_PID=$first_owner; stop_owner
  OWNER_PID=$second_owner; stop_owner
  [ "$replacement" != "$second" ] || fail 'homes share a watcher'
  pass 'TERM recovery is confined to the affected home'
}

test_stalled_watcher_bound() {
  local home first replacement i
  home=$(make_case stalled-watcher)
  mkdir -p "$home/config"
  FM_WATCHER_STALL_BOUND=3 start_owner "$home"
  first=$(wait_healthy "$home") || fail 'stalled case did not start a watcher'
  kill -STOP "$first" || fail 'could not freeze the watcher'
  sleep 1
  kill -0 "$first" 2>/dev/null || fail 'watcher was replaced before the stall bound'
  replacement=
  for i in $(seq 1 200); do
    replacement=$(healthy_pid "$home" 2>/dev/null || true)
    [ -n "$replacement" ] && [ "$replacement" != "$first" ] && break
    sleep 0.1
  done
  if [ -z "$replacement" ] || [ "$replacement" = "$first" ]; then
    kill -CONT "$first" 2>/dev/null || true
    fail "stalled watcher was not replaced: $(cat "$home/watchdog.out")"
  fi
  stop_owner
  pass 'stale beacon is replaced after the bounded stall check'
}

test_configured_page_results() {
  local home out rc
  home=$(make_case configured-page)
  mkdir -p "$home/config"
  out=$(env -u FM_WEDGE_ALARM_EXEC FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_WEDGE_ALARM_CHANNEL=command:true \
    bash "$ROOT/bin/fm-supervise-daemon.sh" page 'watcher recovery failed' "$home/state/alert")
  [ "$out" = 'page: sent' ] || fail "working notifier was not confirmed: $out"
  rc=0
  out=$(env -u FM_WEDGE_ALARM_EXEC FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_WEDGE_ALARM_CHANNEL=command:false \
    bash "$ROOT/bin/fm-supervise-daemon.sh" page 'watcher recovery failed' "$home/state/alert") || rc=$?
  [ "$rc" -eq 1 ] && [ "$out" = 'page: failed' ] \
    || fail "failed notifier was misreported: rc=$rc result=$out"
  pass 'configured notifier records actual success and failure'
}

test_budget_off_by_default() {
  local home arm start elapsed label min
  assert_uncapped() {
    label=$1
    min=$2
    mkdir -p "$home/config"
    arm="$home/failing-arm.sh"
    install_counting_arm "$arm"
    start=$(date +%s)
    FM_TEST_WATCHDOG_ARM="$arm" start_owner "$home"
    wait_attempts "$home" "$min" \
      || fail "$label did not keep re-arming: $(cat "$home/watchdog.out")"
    if [ "$min" -ge 7 ]; then
      elapsed=$(( $(date +%s) - start ))
      [ "$elapsed" -ge 5 ] \
        || fail "$label cadence ${elapsed}s is faster than about 1 to 2 s per cycle"
    fi
    stop_owner
    [ ! -f "$home/state/.monitor-watchdog-budget" ] \
      || fail "$label wrote a budget file"
    [ ! -f "$home/state/.monitor-watchdog-escalated" ] \
      || fail "$label wrote an escalated marker"
    grep -q 'restart backoff' "$home/watchdog.out" \
      && fail "$label applied restart backoff"
  }
  home=$(make_case budget-off)
  assert_uncapped default 7
  home=$(make_case budget-off-value)
  mkdir -p "$home/config"
  printf 'restart-budget=off\n' > "$home/config/monitor-watchdog"
  assert_uncapped 'restart-budget=off' 3
  home=$(make_case budget-true-value)
  mkdir -p "$home/config"
  printf 'restart-budget=true\n' > "$home/config/monitor-watchdog"
  assert_uncapped 'restart-budget=true' 3
  home=$(make_case budget-empty-value)
  mkdir -p "$home/config"
  printf 'restart-budget=\n' > "$home/config/monitor-watchdog"
  assert_uncapped 'restart-budget empty' 3
  pass 'restart budget stays off without config/monitor-watchdog restart-budget=on'
}

test_budget_delays_grow_and_sum() {
  local home arm lines sum
  home=$(make_case budget-delays)
  mkdir -p "$home/config"
  enable_restart_budget "$home"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'restart backoff 240s' \
    || fail "backoff lines missing: $(cat "$home/watchdog.out")"
  stop_owner
  lines=$(grep 'restart backoff ' "$home/watchdog.out" | sed -n 's/.*restart backoff \([0-9][0-9]*\)s/\1/p')
  [ "$(printf '%s\n' "$lines" | tr '\n' ' ' | sed 's/ $//')" = '15 30 60 120 240' ] \
    || fail "delays were not 15 30 60 120 240: $(printf '%s' "$lines" | tr '\n' ',')"
  sum=0
  for n in $lines; do sum=$((sum + n)); done
  [ "$sum" -eq 465 ] || fail "backoff total $sum is not 465"
  pass 'restart backoff delays grow 15 30 60 120 240 and sum to 465'
}

test_budget_persists_across_relaunch() {
  local home arm first got want delay_line
  home=$(make_case budget-persist)
  mkdir -p "$home/config"
  enable_restart_budget "$home"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  start_budget_owner "$home" "$arm"
  for _ in $(seq 1 200); do
    first=$(budget_count "$home")
    case "$first" in
      1|2|3|4) break ;;
    esac
    sleep 0.1
  done
  stop_owner
  first=$(budget_count "$home")
  case "$first" in
    1|2|3|4) ;;
    *) fail "count did not persist mid-window: $(cat "$home/state/.monitor-watchdog-budget" 2>/dev/null) $(cat "$home/watchdog.out")" ;;
  esac
  want=$(budget_delay_for "$first") \
    || fail "count $first has no delay"
  : > "$home/watchdog.out"
  start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" "restart backoff ${want}s" \
    || fail "relaunch did not resume delay ${want}s for count=$first: $(cat "$home/watchdog.out")"
  delay_line=$(grep 'restart backoff ' "$home/watchdog.out" | head -n 1)
  [ "$delay_line" = "watchdog: restart backoff ${want}s" ] \
    || fail "relaunch first backoff was not ${want}s for count=$first: $delay_line"
  got=
  for _ in $(seq 1 200); do
    got=$(budget_count "$home")
    case "$got" in
      ''|*[!0-9]*) ;;
      *)
        [ "$got" -ge "$first" ] \
          || fail "relaunch lowered the budget: before=$first after=$got"
        if [ "$got" -gt "$first" ]; then
          break
        fi
        ;;
    esac
    sleep 0.1
  done
  case "$got" in
    ''|*[!0-9]*) fail "relaunch did not step the budget: before=$first after=$got out=$(cat "$home/watchdog.out")" ;;
  esac
  [ "$got" -gt "$first" ] \
    || fail "relaunch did not climb past saved count=$first: after=$got out=$(cat "$home/watchdog.out")"
  for _ in $(seq 1 20); do
    got=$(budget_count "$home")
    case "$got" in
      ''|*[!0-9]*) fail "relaunch dropped the budget after climb: before=$first" ;;
    esac
    [ "$got" -ge "$first" ] \
      || fail "relaunch lowered the budget after climb: before=$first after=$got"
    sleep 0.1
  done
  stop_owner
  pass 'restart budget count survives a service relaunch'
}

test_budget_exhaustion_one_marker_one_page() {
  local home arm marker pages mtime attempts marker_body
  home=$(make_case budget-exhaust)
  mkdir -p "$home/config"
  enable_restart_budget "$home"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  start_budget_owner "$home" "$arm"
  marker="$home/state/.monitor-watchdog-escalated"
  wait_grep "$home/watchdog.out" 'restart budget exhausted' \
    || fail "exhaustion was not logged: $(cat "$home/watchdog.out")"
  wait_grep "$home/escalate.log" 'state=budget-exhausted' \
    || fail "exhaustion page did not send: out=$(cat "$home/watchdog.out") log=$(cat "$home/escalate.log" 2>/dev/null)"
  for _ in $(seq 1 80); do
    [ -f "$marker" ] && break
    sleep 0.1
  done
  [ -f "$marker" ] || fail "exhaustion left no marker"
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  pages=${pages:-0}
  [ "$pages" -eq 1 ] || fail "exhaustion pages=$pages log=$(cat "$home/escalate.log" 2>/dev/null) out=$(cat "$home/watchdog.out")"
  if [ -f "$home/state/.wake-queue" ] && grep -q incident "$home/state/.wake-queue"; then
    fail "exhaustion enqueued an incident wake: $(cat "$home/state/.wake-queue")"
  fi
  sleep 1
  mtime=$(budget_mtime "$marker")
  marker_body=$(cat "$marker")
  attempts=$(cat "$home/state/attempts")
  sleep 2
  [ "$(budget_mtime "$marker")" = "$mtime" ] && [ "$(cat "$marker")" = "$marker_body" ] \
    || fail "repeated passes rewrote the marker"
  [ "$(grep -c 'state=budget-exhausted' "$home/escalate.log")" -eq 1 ] \
    || fail "repeated passes sent another page"
  [ "$(cat "$home/state/attempts")" = "$attempts" ] \
    || fail "exhausted owner kept re-arming: $(cat "$home/state/attempts")"
  [ "$attempts" = 6 ] \
    || fail "five delayed re-arms should be six attempts, got $attempts"
  stop_owner
  [ -f "$marker" ] || fail "stop removed the marker"
  : > "$home/escalate.log"
  start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'idling until' \
    || fail "relaunch after exhaustion did not idle: $(cat "$home/watchdog.out")"
  [ -f "$marker" ] || fail "relaunch after exhaustion dropped the marker"
  [ "$(budget_mtime "$marker")" = "$mtime" ] && [ "$(cat "$marker")" = "$marker_body" ] \
    || fail "relaunch rewrote the marker"
  [ ! -s "$home/escalate.log" ] || fail "relaunch after exhaustion paged again: $(cat "$home/escalate.log")"
  [ "$(cat "$home/state/attempts")" = "$attempts" ] \
    || fail "relaunch after exhaustion re-armed: was $attempts now $(cat "$home/state/attempts")"
  stop_owner
  pass 'exhaustion writes one marker and one page and relaunch stays idle'
}

test_budget_comment_config_enables() {
  local home arm
  home=$(make_case budget-comment-config)
  mkdir -p "$home/config"
  printf '  restart-budget = on # opt in\n' > "$home/config/monitor-watchdog"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'restart backoff 15s' \
    || fail "commented config did not enable the budget: $(cat "$home/watchdog.out")"
  stop_owner
  [ -f "$home/state/.monitor-watchdog-budget" ] \
    || fail "commented config did not persist a budget count"
  pass 'restart-budget=on still wins with spaces and a trailing comment'
}

test_budget_clears_after_exhaustion_when_healthy() {
  local home arm marker extra_arm
  home=$(make_case budget-exhaust-healthy)
  mkdir -p "$home/config"
  enable_restart_budget "$home"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  start_budget_owner "$home" "$arm"
  marker="$home/state/.monitor-watchdog-escalated"
  wait_grep "$home/watchdog.out" 'restart budget exhausted' \
    || fail "exhaustion was not logged: $(cat "$home/watchdog.out")"
  for _ in $(seq 1 80); do
    [ -f "$marker" ] && break
    sleep 0.1
  done
  [ -f "$marker" ] || fail "exhaustion left no marker"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 \
    FM_GUARD_GRACE=10 FM_ARM_CONFIRM_TIMEOUT=30 \
    bash "$ROOT/bin/fm-watch-arm.sh" >/dev/null 2>&1 &
  extra_arm=$!
  wait_healthy "$home" >/dev/null \
    || fail "independent arm did not start a watcher: $(cat "$home/watchdog.out")"
  wait_grep "$home/escalate.log" 'state=cleared' \
    || fail "healthy recovery did not close the incident: $(cat "$home/escalate.log") out=$(cat "$home/watchdog.out")"
  for _ in $(seq 1 80); do
    [ ! -f "$marker" ] && [ ! -f "$home/state/.monitor-watchdog-budget" ] && break
    sleep 0.1
  done
  stop_owner
  kill -TERM "$extra_arm" 2>/dev/null || true
  wait "$extra_arm" 2>/dev/null || true
  [ ! -f "$marker" ] || fail "healthy watcher left the exhaustion marker"
  [ ! -f "$home/state/.monitor-watchdog-budget" ] \
    || fail "healthy watcher left a budget file: $(cat "$home/state/.monitor-watchdog-budget")"
  pass 'a healthy watcher after exhaustion clears the marker and closes the incident'
}

test_budget_resets_after_healthy() {
  local home arm
  home=$(make_case budget-healthy)
  mkdir -p "$home/config"
  enable_restart_budget "$home"
  arm="$home/fail-then-arm.sh"
  install_counting_arm "$arm"
  printf '2\n' > "$home/state/succeed-after"
  start_budget_owner "$home" "$arm"
  wait_healthy "$home" >/dev/null || fail "watcher did not recover: $(cat "$home/watchdog.out")"
  for _ in $(seq 1 50); do
    [ ! -f "$home/state/.monitor-watchdog-budget" ] && break
    sleep 0.1
  done
  stop_owner
  [ ! -f "$home/state/.monitor-watchdog-budget" ] \
    || fail "healthy watcher left a budget file: $(cat "$home/state/.monitor-watchdog-budget")"
  [ ! -f "$home/state/.monitor-watchdog-escalated" ] \
    || fail "healthy watcher left an escalated marker"
  pass 'a healthy watcher clears the restart budget'
}

test_budget_window_expiry_resets() {
  local home arm t0
  home=$(make_case budget-window)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  t0=1800000000
  printf 'count=4\nwindow_start=%s\n' "$((t0 - 7200))" > "$home/state/.monitor-watchdog-budget"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'restart backoff 15s' \
    || fail "expired window did not restart at 15s: $(cat "$home/watchdog.out") $(cat "$home/state/.monitor-watchdog-budget" 2>/dev/null)"
  for _ in $(seq 1 80); do
    [ "$(budget_count "$home")" = 1 ] && break
    sleep 0.1
  done
  stop_owner
  [ "$(budget_count "$home")" = 1 ] || fail "expired window kept the old count: $(cat "$home/state/.monitor-watchdog-budget")"
  grep -q 'restart backoff 240s' "$home/watchdog.out" \
    && fail "expired window used the pre-expiry delay"
  pass 'window expiry resets the restart budget'
}

test_budget_corrupt_and_unwritable_fail_closed() {
  local home arm got pages msgs
  home=$(make_case budget-corrupt)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'not-a-budget\n' > "$home/state/.monitor-watchdog-budget"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'watchdog: budget file corrupt' \
    || fail "corrupt budget was silent: $(cat "$home/watchdog.out")"
  wait_grep "$home/escalate.log" 'state=budget-exhausted' \
    || fail "corrupt budget did not page: $(cat "$home/escalate.log") $(cat "$home/watchdog.out")"
  for _ in $(seq 1 80); do
    [ -f "$home/state/.monitor-watchdog-escalated" ] && break
    sleep 0.1
  done
  sleep 2
  stop_owner
  [ -f "$home/state/.monitor-watchdog-escalated" ] \
    || fail "corrupt budget left no marker"
  grep -q 'reason=corrupt' "$home/state/.monitor-watchdog-escalated" \
    || fail "corrupt marker missing reason: $(cat "$home/state/.monitor-watchdog-escalated")"
  [ ! -f "$home/state/attempts" ] \
    || fail "corrupt budget still re-armed: attempts=$(cat "$home/state/attempts")"
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "$pages" -eq 1 ] || fail "corrupt pages=$pages log=$(cat "$home/escalate.log")"
  msgs=$(grep -c 'watchdog: budget file corrupt' "$home/watchdog.out" || true)
  [ "$msgs" -eq 1 ] || fail "corrupt messages=$msgs out=$(cat "$home/watchdog.out")"
  pass 'corrupt pages once then idles'
}

test_budget_hand_clear_corrupt_pages() {
  local home arm pages cleared_at corrupt_at page_at
  home=$(make_case budget-hand-clear-corrupt)
  mkdir -p "$home/config"
  enable_restart_budget "$home"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  start_budget_owner "$home" "$arm"
  wait_grep "$home/escalate.log" 'state=budget-exhausted' \
    || fail "first exhaustion did not page: $(cat "$home/escalate.log") $(cat "$home/watchdog.out")"
  wait_grep "$home/watchdog.out" 'restart budget exhausted' \
    || fail "first exhaustion was not logged: $(cat "$home/watchdog.out")"
  for _ in $(seq 1 80); do
    [ -f "$home/state/.monitor-watchdog-escalated" ] && break
    sleep 0.1
  done
  [ -f "$home/state/.monitor-watchdog-escalated" ] \
    || fail "first exhaustion left no marker"
  stop_owner
  rm -f -- "$home/state/.monitor-watchdog-escalated" "$home/state/.monitor-watchdog-budget"
  printf 'not-a-budget\n' > "$home/state/.monitor-watchdog-budget"
  : > "$home/watchdog.out"
  start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'watchdog: budget file corrupt' \
    || fail "hand-clear corrupt was silent: $(cat "$home/watchdog.out")"
  wait_grep "$home/watchdog.out" 'escalate cleared' \
    || fail "hand-clear corrupt sent no cleared: $(cat "$home/watchdog.out") log=$(cat "$home/escalate.log")"
  for _ in $(seq 1 80); do
    pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
    [ "${pages:-0}" -ge 2 ] && break
    sleep 0.1
  done
  # Delivery precedes marker publication. Let that durable write finish before
  # stopping the owner; interrupting it here tests the separate crash contract.
  wait_grep "$home/state/.monitor-watchdog-escalated" '^reason=corrupt$' \
    || fail "hand-clear corrupt left no marker: $(cat "$home/watchdog.out")"
  stop_owner
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "${pages:-0}" -eq 2 ] \
    || fail "hand-clear corrupt pages=$pages log=$(cat "$home/escalate.log") out=$(cat "$home/watchdog.out")"
  grep -q 'state=cleared' "$home/escalate.log" \
    || fail "hand-clear corrupt did not close the episode: $(cat "$home/escalate.log")"
  grep -q 'reason=corrupt' "$home/state/.monitor-watchdog-escalated" 2>/dev/null \
    || fail "hand-clear corrupt marker missing reason: $(cat "$home/state/.monitor-watchdog-escalated" 2>/dev/null)"
  cleared_at=$(grep -n 'escalate cleared' "$home/watchdog.out" | head -n 1 | cut -d: -f1)
  corrupt_at=$(grep -n 'budget file corrupt' "$home/watchdog.out" | head -n 1 | cut -d: -f1)
  page_at=$(grep -n 'escalate budget-exhausted' "$home/watchdog.out" | head -n 1 | cut -d: -f1)
  [ -n "$cleared_at" ] && [ -n "$corrupt_at" ] && [ -n "$page_at" ] \
    || fail "hand-clear corrupt missing order lines: $(cat "$home/watchdog.out")"
  [ "$cleared_at" -lt "$corrupt_at" ] && [ "$cleared_at" -lt "$page_at" ] \
    || fail "hand-clear corrupt paged before cleared: cleared=$cleared_at corrupt=$corrupt_at page=$page_at out=$(cat "$home/watchdog.out")"
  pass 'hand-clear then corrupt budget sends cleared before the corrupt page'
}

test_budget_directory_at_budget_file() {
  local home arm got msgs pages
  home=$(make_case budget-dir-at-budget)
  mkdir -p "$home/config" "$home/state/.monitor-watchdog-budget"
  enable_restart_budget "$home"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'watchdog: cannot persist restart budget' \
    || fail "directory at BUDGET was silent: $(cat "$home/watchdog.out")"
  wait_grep "$home/escalate.log" 'state=budget-exhausted' \
    || fail "directory at BUDGET did not page: $(cat "$home/escalate.log") $(cat "$home/watchdog.out")"
  sleep 2
  stop_owner
  got=$(cat "$home/state/attempts" 2>/dev/null || echo 0)
  [ "$got" -le 1 ] \
    || fail "directory at BUDGET kept re-arming: $got"
  msgs=$(grep -c 'watchdog: cannot persist restart budget' "$home/watchdog.out" || true)
  [ "$msgs" -eq 1 ] || fail "directory-at-BUDGET messages=$msgs out=$(cat "$home/watchdog.out")"
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "$pages" -eq 1 ] || fail "directory at BUDGET pages=$pages log=$(cat "$home/escalate.log")"
  pass 'a directory at the budget path idles, pages once, and rate-limits the persist message'
}

test_budget_directory_healthy_does_not_storm() {
  local home arm extra_arm pages1 pages2 cleared1 cleared2
  home=$(make_case budget-dir-healthy)
  mkdir -p "$home/config" "$home/state/.monitor-watchdog-budget"
  enable_restart_budget "$home"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 \
    FM_GUARD_GRACE=10 FM_ARM_CONFIRM_TIMEOUT=30 \
    bash "$ROOT/bin/fm-watch-arm.sh" >/dev/null 2>&1 &
  extra_arm=$!
  wait_healthy "$home" >/dev/null \
    || fail "independent arm did not start a watcher"
  start_budget_owner "$home" "$arm"
  wait_attempts "$home" 1 \
    || fail "directory plus healthy watcher owner did not run a pass: $(cat "$home/watchdog.out")"
  pages1=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  cleared1=$(grep -c 'state=cleared' "$home/escalate.log" 2>/dev/null || true)
  sleep 2
  pages2=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  cleared2=$(grep -c 'state=cleared' "$home/escalate.log" 2>/dev/null || true)
  stop_owner
  kill -TERM "$extra_arm" 2>/dev/null || true
  wait "$extra_arm" 2>/dev/null || true
  pages1=${pages1:-0}
  pages2=${pages2:-0}
  cleared1=${cleared1:-0}
  cleared2=${cleared2:-0}
  [ "$pages2" -eq 0 ] \
    || fail "directory plus healthy watcher pages=$pages2 log=$(cat "$home/escalate.log") out=$(cat "$home/watchdog.out")"
  [ "$cleared2" -eq 0 ] \
    || fail "directory plus healthy watcher cleared=$cleared2 log=$(cat "$home/escalate.log")"
  [ -d "$home/state/.monitor-watchdog-budget" ] \
    || fail "directory plus healthy watcher removed the budget path"
  LC_ALL=C grep -qE 'Is a directory|cannot remove' "$home/watchdog.out" \
    && fail "directory plus healthy watcher logged rm errors: $(cat "$home/watchdog.out")"
  [ "$pages2" -eq "$pages1" ] && [ "$cleared2" -eq "$cleared1" ] \
    || fail "directory plus healthy watcher grew during the sample"
  pass 'a directory at the budget path with a healthy watcher does not page, clear, or log rm errors'
}

test_budget_save_failure_holds() {
  local home arm got pages
  home=$(make_case budget-save-fail)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  FM_BUDGET_SAVE_FAIL=1 start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'watchdog: cannot persist restart budget' \
    || fail "save failure was silent: $(cat "$home/watchdog.out")"
  wait_grep "$home/escalate.log" 'state=budget-exhausted' \
    || fail "save failure did not page: $(cat "$home/escalate.log") $(cat "$home/watchdog.out")"
  sleep 2
  stop_owner
  got=$(cat "$home/state/attempts" 2>/dev/null || echo 0)
  [ "$got" -eq 1 ] || fail "save failure re-armed uncapped: $got out=$(cat "$home/watchdog.out")"
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "$pages" -eq 1 ] || fail "save failure pages=$pages log=$(cat "$home/escalate.log")"
  pass 'a save failure holds with one page and no uncapped re-arm'
}

test_budget_two_exhaustions_page_twice() {
  local home arm extra_arm pages pid got later
  home=$(make_case budget-two-exhaust)
  mkdir -p "$home/config"
  enable_restart_budget "$home"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'restart budget exhausted' \
    || fail "first exhaustion was not logged: $(cat "$home/watchdog.out")"
  wait_grep "$home/escalate.log" 'state=budget-exhausted' \
    || fail "first exhaustion did not page: $(cat "$home/escalate.log")"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 \
    FM_GUARD_GRACE=10 FM_ARM_CONFIRM_TIMEOUT=30 \
    bash "$ROOT/bin/fm-watch-arm.sh" >/dev/null 2>&1 &
  extra_arm=$!
  pid=$(wait_healthy "$home") \
    || fail "independent arm did not start a watcher: $(cat "$home/watchdog.out")"
  wait_grep "$home/escalate.log" 'state=cleared' \
    || fail "healthy recovery did not close the first incident: $(cat "$home/escalate.log")"
  kill -TERM "$extra_arm" "$pid" 2>/dev/null || true
  wait "$extra_arm" 2>/dev/null || true
  for _ in $(seq 1 50); do
    [ -z "$(healthy_pid "$home" 2>/dev/null || true)" ] && break
    sleep 0.1
  done
  for _ in $(seq 1 400); do
    pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
    [ "${pages:-0}" -ge 2 ] && break
    sleep 0.1
  done
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "$pages" -eq 2 ] \
    || fail "expected two exhaustion pages in one process, got $pages log=$(cat "$home/escalate.log") out=$(cat "$home/watchdog.out")"
  got=$(cat "$home/state/attempts" 2>/dev/null || echo 0)
  sleep 3
  later=$(cat "$home/state/attempts" 2>/dev/null || echo 0)
  stop_owner
  [ "$later" -eq "$got" ] \
    || fail "attempts kept growing after the second exhaustion: $got then $later out=$(cat "$home/watchdog.out")"
  pass 'exhaust, healthy, exhaust again pages twice in one process'
}

test_budget_hold_then_exhaust_still_pages() {
  local home arm extra_arm pages pid
  home=$(make_case budget-hold-then-exhaust)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  : > "$home/state/.budget-save-fail"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  start_budget_owner "$home" "$arm"
  wait_grep "$home/escalate.log" 'state=budget-exhausted' \
    || fail "persist-failed hold did not page: $(cat "$home/escalate.log") $(cat "$home/watchdog.out")"
  rm -f -- "$home/state/.budget-save-fail"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 \
    FM_GUARD_GRACE=10 FM_ARM_CONFIRM_TIMEOUT=30 \
    bash "$ROOT/bin/fm-watch-arm.sh" >/dev/null 2>&1 &
  extra_arm=$!
  pid=$(wait_healthy "$home") \
    || fail "independent arm did not clear the hold: $(cat "$home/watchdog.out")"
  wait_grep "$home/escalate.log" 'state=cleared' \
    || fail "healthy recovery did not close the persist-failed incident: $(cat "$home/escalate.log")"
  kill -TERM "$extra_arm" "$pid" 2>/dev/null || true
  wait "$extra_arm" 2>/dev/null || true
  for _ in $(seq 1 50); do
    [ -z "$(healthy_pid "$home" 2>/dev/null || true)" ] && break
    sleep 0.1
  done
  wait_grep "$home/watchdog.out" 'restart budget exhausted' \
    || fail "later exhaustion was not logged: $(cat "$home/watchdog.out")"
  for _ in $(seq 1 400); do
    pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
    [ "${pages:-0}" -ge 2 ] && break
    sleep 0.1
  done
  stop_owner
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "$pages" -eq 2 ] \
    || fail "later exhaustion did not page after a persist hold, pages=$pages log=$(cat "$home/escalate.log") out=$(cat "$home/watchdog.out")"
  pass 'a persist-failed hold that a healthy watcher clears still pages a later exhaustion'
}

test_budget_marker_directory_idles() {
  local home arm got pages
  home=$(make_case budget-marker-dir)
  mkdir -p "$home/config" "$home/state/.monitor-watchdog-escalated"
  enable_restart_budget "$home"
  printf 'count=5\nwindow_start=1800000000\n' > "$home/state/.monitor-watchdog-budget"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  FM_NOW=1800000000 start_budget_owner "$home" "$arm"
  wait_grep "$home/escalate.log" 'state=budget-exhausted' \
    || fail "directory at ESCALATED did not page: $(cat "$home/escalate.log") $(cat "$home/watchdog.out")"
  sleep 2
  stop_owner
  got=$(cat "$home/state/attempts" 2>/dev/null || echo 0)
  [ "$got" -le 1 ] || fail "directory at ESCALATED kept re-arming: $got"
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "$pages" -eq 1 ] || fail "directory at ESCALATED pages=$pages log=$(cat "$home/escalate.log")"
  [ -d "$home/state/.monitor-watchdog-escalated" ] \
    || fail "directory at ESCALATED was replaced"
  pass 'a directory at the marker path idles and calls escalate at most once'
}

test_budget_backward_clock_keeps_marker() {
  local home arm t0
  home=$(make_case budget-clock-back)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  t0=1800000000
  printf 'count=5\nwindow_start=%s\n' "$((t0 + 1000))" > "$home/state/.monitor-watchdog-budget"
  printf 'at=%s\nreason=exhausted\n' "$t0" > "$home/state/.monitor-watchdog-escalated"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  assert_kept_idle "$home" 'backward clock'
  stop_owner
  grep -q 'state=cleared' "$home/escalate.log" 2>/dev/null \
    && fail "backward clock sent cleared: $(cat "$home/escalate.log")"
  pass 'a backward clock jump keeps the marker and sends no cleared report'
}

test_budget_corrupt_healthy_clears_silently() {
  local home extra_arm
  home=$(make_case budget-corrupt-healthy)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'not-a-budget\n' > "$home/state/.monitor-watchdog-budget"
  : > "$home/escalate.log"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 \
    FM_GUARD_GRACE=10 FM_ARM_CONFIRM_TIMEOUT=30 \
    bash "$ROOT/bin/fm-watch-arm.sh" >/dev/null 2>&1 &
  extra_arm=$!
  wait_healthy "$home" >/dev/null || fail "independent arm did not start a watcher"
  FM_ESCALATE_DELIVER="$BUDGET_STUB" FM_ESCALATE_LOG="$home/escalate.log" \
    start_owner "$home"
  for _ in $(seq 1 50); do
    [ ! -f "$home/state/.monitor-watchdog-budget" ] && break
    sleep 0.1
  done
  stop_owner
  kill -TERM "$extra_arm" 2>/dev/null || true
  wait "$extra_arm" 2>/dev/null || true
  [ ! -f "$home/state/.monitor-watchdog-budget" ] \
    || fail "healthy watcher left the corrupt budget: $(cat "$home/state/.monitor-watchdog-budget" 2>/dev/null) out=$(cat "$home/watchdog.out")"
  grep -q 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null \
    && fail "healthy corrupt path paged: $(cat "$home/escalate.log") out=$(cat "$home/watchdog.out")"
  grep -q 'state=cleared' "$home/escalate.log" 2>/dev/null \
    && fail "healthy corrupt path sent cleared: $(cat "$home/escalate.log")"
  pass 'a corrupt budget with a healthy watcher clears silently with no page'
}

test_budget_marker_expires_without_budget_file() {
  local home arm t0
  home=$(make_case budget-marker-expire)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  t0=1800000000
  printf 'at=%s\nreason=exhausted\n' "$((t0 - 7200))" > "$home/state/.monitor-watchdog-escalated"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  wait_attempts "$home" 1 \
    || fail "expired marker without a budget file did not re-arm: $(cat "$home/watchdog.out")"
  stop_owner
  [ ! -f "$home/state/.monitor-watchdog-escalated" ] \
    || fail "expired marker was left in place"
  pass 'a marker with no budget file expires after 7200s and the guard re-arms'
}

test_budget_crash_between_report_and_marker() {
  local home arm pages
  home=$(make_case budget-crash-report)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'count=5\nwindow_start=1800000000\n' > "$home/state/.monitor-watchdog-budget"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  FM_NOW=1800000000 FM_BUDGET_CRASH_AT=after-report start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'crash after exhaustion report' \
    || fail "crash seam did not fire: $(cat "$home/watchdog.out")"
  wait_grep "$home/escalate.log" 'state=budget-exhausted' \
    || fail "report before crash did not page: $(cat "$home/escalate.log")"
  stop_owner
  [ ! -f "$home/state/.monitor-watchdog-escalated" ] \
    || fail "crash after report already wrote the marker"
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  unset FM_BUDGET_CRASH_AT
  : > "$home/escalate.log"
  FM_NOW=1800000000 start_budget_owner "$home" "$arm"
  for _ in $(seq 1 80); do
    [ -f "$home/state/.monitor-watchdog-escalated" ] && break
    sleep 0.1
  done
  stop_owner
  [ -f "$home/state/.monitor-watchdog-escalated" ] \
    || fail "relaunch after crash did not write the marker: $(cat "$home/watchdog.out")"
  pages=$((pages + $(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)))
  [ "$pages" -le 1 ] || fail "relaunch paged again: pages=$pages"
  pass 'a crash between report and marker pages at most once then writes the marker'
}

test_budget_cleared_report_failure_keeps_marker() {
  local home arm msgs t0
  home=$(make_case budget-cleared-fail)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  t0=1800000000
  printf 'count=5\nwindow_start=%s\n' "$((t0 - 7200))" > "$home/state/.monitor-watchdog-budget"
  printf 'at=%s\nreason=exhausted\n' "$((t0 - 7200))" > "$home/state/.monitor-watchdog-escalated"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  FM_NOW=$t0 FM_BUDGET_REPORT_FAIL=cleared start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'could not close restart-budget incident' \
    || fail "failed cleared report was silent: $(cat "$home/watchdog.out")"
  sleep 2
  stop_owner
  [ -f "$home/state/.monitor-watchdog-escalated" ] \
    || fail "failed cleared report removed the marker"
  msgs=$(grep -c 'could not close restart-budget incident' "$home/watchdog.out" || true)
  [ "$msgs" -eq 1 ] || fail "cleared-failure messages=$msgs out=$(cat "$home/watchdog.out")"
  pass 'a failed cleared report keeps the marker and rate-limits the error'
}

test_budget_cleared_report_retry_throttled() {
  local home arm extra_arm n1 n2 at owner
  home=$(make_case budget-cleared-retry)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  at=$(date +%s)
  printf 'at=%s\nreason=exhausted\n' "$at" > "$home/state/.monitor-watchdog-escalated"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 \
    FM_GUARD_GRACE=10 FM_ARM_CONFIRM_TIMEOUT=30 \
    bash "$ROOT/bin/fm-watch-arm.sh" >/dev/null 2>&1 &
  extra_arm=$!
  wait_healthy "$home" >/dev/null \
    || fail "independent arm did not start a watcher"
  FM_BUDGET_REPORT_FAIL=cleared FM_BUDGET_CLEAR_RETRY_SECS=8 \
    start_budget_owner "$home" "$arm"
  owner=$OWNER_PID
  wait_grep "$home/watchdog.out" 'escalate cleared' \
    || fail "failed cleared report was silent: $(cat "$home/watchdog.out")"
  sleep 1
  n1=$(grep -c 'escalate cleared' "$home/watchdog.out" 2>/dev/null || true)
  sleep 1
  n2=$(grep -c 'escalate cleared' "$home/watchdog.out" 2>/dev/null || true)
  n1=${n1:-0}
  n2=${n2:-0}
  [ "$n2" -eq "$n1" ] \
    || fail "cleared retry grew $n1 to $n2 inside the throttle window out=$(cat "$home/watchdog.out")"
  [ "$n1" -eq 1 ] \
    || fail "cleared retry attempts=$n1 out=$(cat "$home/watchdog.out")"
  [ -f "$home/state/.monitor-watchdog-escalated" ] \
    || fail "failed cleared report removed the marker"
  : > "$home/state/.budget-cleared-ok"
  wait_grep "$home/watchdog.out" 'escalate cleared rc=0' \
    || fail "same process did not retry cleared after the window: log=$(cat "$home/escalate.log") out=$(cat "$home/watchdog.out")"
  kill -0 "$owner" 2>/dev/null \
    || fail "cleared retry left the original owner"
  for _ in $(seq 1 50); do
    [ ! -f "$home/state/.monitor-watchdog-escalated" ] && break
    sleep 0.1
  done
  stop_owner
  kill -TERM "$extra_arm" 2>/dev/null || true
  wait "$extra_arm" 2>/dev/null || true
  [ ! -f "$home/state/.monitor-watchdog-escalated" ] \
    || fail "recovered cleared report kept the marker out=$(cat "$home/watchdog.out")"
  pass 'a failing cleared report retries at most once per throttle window and recovers'
}

test_budget_leading_zeros_do_not_crash() {
  local home arm
  home=$(make_case budget-octal)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'count=08\nwindow_start=0000000008\n' > "$home/state/.monitor-watchdog-budget"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  FM_NOW=100 start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'idling until' \
    || fail "leading zeros did not idle as exhausted: $(cat "$home/watchdog.out")"
  kill -0 "$OWNER_PID" 2>/dev/null \
    || fail "leading zeros aborted the owner: $(cat "$home/watchdog.out")"
  grep -q 'budget file corrupt' "$home/watchdog.out" \
    && fail "leading zeros treated the budget as corrupt: $(cat "$home/watchdog.out")"
  grep -q 'reason=corrupt' "$home/state/.monitor-watchdog-escalated" 2>/dev/null \
    && fail "leading zeros wrote reason=corrupt: $(cat "$home/state/.monitor-watchdog-escalated")"
  stop_owner
  pass 'count=08 and window_start=0000000008 do not crash'
}

test_budget_crash_recovery_next_exhaust_pages() {
  local home arm extra_arm pages pid
  home=$(make_case budget-crash-next)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'count=5\nwindow_start=1800000000\n' > "$home/state/.monitor-watchdog-budget"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  FM_NOW=1800000000 FM_BUDGET_CRASH_AT=after-report start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'crash after exhaustion report' \
    || fail "crash seam did not fire: $(cat "$home/watchdog.out")"
  wait_grep "$home/escalate.log" 'state=budget-exhausted' \
    || fail "report before crash did not page: $(cat "$home/escalate.log")"
  stop_owner
  unset FM_BUDGET_CRASH_AT
  [ ! -f "$home/state/.monitor-watchdog-escalated" ] \
    || fail "crash after report already wrote the marker"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 \
    FM_GUARD_GRACE=10 FM_ARM_CONFIRM_TIMEOUT=30 \
    bash "$ROOT/bin/fm-watch-arm.sh" >/dev/null 2>&1 &
  extra_arm=$!
  pid=$(wait_healthy "$home") \
    || fail "independent arm did not start a watcher: $(cat "$home/watchdog.out")"
  FM_NOW=1800000000 start_budget_owner "$home" "$arm"
  for _ in $(seq 1 50); do
    [ ! -f "$home/state/.monitor-watchdog-budget" ] && break
    sleep 0.1
  done
  [ ! -f "$home/state/.monitor-watchdog-budget" ] \
    || fail "healthy after crash did not reset the budget: $(cat "$home/watchdog.out")"
  [ ! -f "$home/state/.monitor-watchdog-escalated" ] \
    || fail "healthy after crash wrote a marker: $(cat "$home/watchdog.out")"
  grep -q 'state=cleared' "$home/escalate.log" 2>/dev/null \
    && fail "healthy after crash sent cleared: $(cat "$home/escalate.log")"
  kill -TERM "$extra_arm" "$pid" 2>/dev/null || true
  wait "$extra_arm" 2>/dev/null || true
  for _ in $(seq 1 50); do
    [ -z "$(healthy_pid "$home" 2>/dev/null || true)" ] && break
    sleep 0.1
  done
  for _ in $(seq 1 400); do
    pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
    [ "${pages:-0}" -ge 2 ] && break
    sleep 0.1
  done
  stop_owner
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "$pages" -eq 2 ] \
    || fail "later exhaustion after crash recovery did not page, pages=$pages log=$(cat "$home/escalate.log") out=$(cat "$home/watchdog.out")"
  pass 'crash between report and marker, healthy reset, later exhaustion pages'
}

test_budget_restart_after_persist_hold_pages() {
  local home arm pages
  home=$(make_case budget-hold-restart)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  : > "$home/state/.budget-save-fail"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  start_budget_owner "$home" "$arm"
  wait_grep "$home/escalate.log" 'state=budget-exhausted' \
    || fail "persist-failed hold did not page: $(cat "$home/escalate.log") $(cat "$home/watchdog.out")"
  stop_owner
  rm -f -- "$home/state/.budget-save-fail"
  start_budget_owner "$home" "$arm"
  for _ in $(seq 1 400); do
    pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
    [ "${pages:-0}" -ge 2 ] && break
    sleep 0.1
  done
  stop_owner
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "$pages" -eq 2 ] \
    || fail "later exhaustion after persist-hold restart did not page, pages=$pages log=$(cat "$home/escalate.log") out=$(cat "$home/watchdog.out")"
  pass 'restart after a persist-failed hold still pages a later exhaustion'
}

test_budget_failed_cleared_hold_next_exhaust_pages() {
  local home arm extra_arm pages pid before n
  home=$(make_case budget-cleared-hold-next)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  : > "$home/state/.budget-save-fail"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  FM_BUDGET_REPORT_FAIL=cleared start_budget_owner "$home" "$arm"
  wait_grep "$home/escalate.log" 'state=budget-exhausted' \
    || fail "persist-failed hold did not page: $(cat "$home/escalate.log") $(cat "$home/watchdog.out")"
  before=$(grep -c 'escalate cleared' "$home/watchdog.out" 2>/dev/null || true)
  before=${before:-0}
  rm -f -- "$home/state/.budget-save-fail"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 \
    FM_GUARD_GRACE=10 FM_ARM_CONFIRM_TIMEOUT=30 \
    bash "$ROOT/bin/fm-watch-arm.sh" >/dev/null 2>&1 &
  extra_arm=$!
  pid=$(wait_healthy "$home") \
    || fail "independent arm did not start a watcher: $(cat "$home/watchdog.out")"
  for _ in $(seq 1 80); do
    n=$(grep -c 'escalate cleared' "$home/watchdog.out" 2>/dev/null || true)
    [ "${n:-0}" -gt "$before" ] && break
    sleep 0.1
  done
  n=$(grep -c 'escalate cleared' "$home/watchdog.out" 2>/dev/null || true)
  [ "${n:-0}" -gt "$before" ] \
    || fail "failed cleared report was silent: before=$before out=$(cat "$home/watchdog.out")"
  kill -TERM "$extra_arm" "$pid" 2>/dev/null || true
  wait "$extra_arm" 2>/dev/null || true
  for _ in $(seq 1 50); do
    [ -z "$(healthy_pid "$home" 2>/dev/null || true)" ] && break
    sleep 0.1
  done
  : > "$home/state/.budget-cleared-ok"
  for _ in $(seq 1 400); do
    pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
    [ "${pages:-0}" -ge 2 ] && break
    sleep 0.1
  done
  stop_owner
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "$pages" -eq 2 ] \
    || fail "later exhaustion after a failed hold cleared did not page, pages=$pages log=$(cat "$home/escalate.log") out=$(cat "$home/watchdog.out")"
  pass 'a failed hold cleared still pages a later exhaustion'
}

test_budget_failed_cleared_healthy_death_rearms() {
  local home arm extra_arm pid got
  home=$(make_case budget-cleared-death-rearm)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'at=%s\nreason=exhausted\n' "$(date +%s)" > "$home/state/.monitor-watchdog-escalated"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 \
    FM_GUARD_GRACE=10 FM_ARM_CONFIRM_TIMEOUT=30 \
    bash "$ROOT/bin/fm-watch-arm.sh" >/dev/null 2>&1 &
  extra_arm=$!
  pid=$(wait_healthy "$home") \
    || fail "independent arm did not start a watcher"
  FM_BUDGET_REPORT_FAIL=cleared start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'could not close restart-budget incident' \
    || fail "failed cleared report was silent: $(cat "$home/watchdog.out")"
  [ -f "$home/state/.monitor-watchdog-escalated" ] \
    || fail "failed cleared report removed the marker"
  kill -TERM "$extra_arm" "$pid" 2>/dev/null || true
  wait "$extra_arm" 2>/dev/null || true
  for _ in $(seq 1 50); do
    [ -z "$(healthy_pid "$home" 2>/dev/null || true)" ] && break
    sleep 0.1
  done
  [ -z "$(healthy_pid "$home" 2>/dev/null || true)" ] \
    || fail "watcher still healthy after kill: $(cat "$home/watchdog.out")"
  got=$(cat "$home/state/attempts" 2>/dev/null || echo 0)
  wait_attempts "$home" "$((got + 1))" \
    || fail "guard did not re-arm after death: before=$got after=$(cat "$home/state/attempts" 2>/dev/null || echo 0) out=$(cat "$home/watchdog.out")"
  stop_owner
  pass 'failing cleared, healthy watcher, then death, guard re-arms'
}

test_budget_far_future_window_expires() {
  local home arm t0
  home=$(make_case budget-future-far)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  t0=1800000000
  printf 'count=5\nwindow_start=%s\n' "$((t0 + 8000))" > "$home/state/.monitor-watchdog-budget"
  printf 'at=%s\nreason=exhausted\n' "$t0" > "$home/state/.monitor-watchdog-escalated"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  wait_attempts "$home" 1 \
    || fail "far-future window_start did not expire: $(cat "$home/watchdog.out")"
  stop_owner
  [ ! -f "$home/state/.monitor-watchdog-escalated" ] \
    || fail "far-future window_start kept the marker"
  home=$(make_case budget-future-slight)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'count=5\nwindow_start=%s\n' "$((t0 + 1000))" > "$home/state/.monitor-watchdog-budget"
  printf 'at=%s\nreason=exhausted\n' "$t0" > "$home/state/.monitor-watchdog-escalated"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  assert_kept_idle "$home" 'slight-future window_start'
  stop_owner
  grep -q 'state=cleared' "$home/escalate.log" 2>/dev/null \
    && fail "slight-future window_start sent cleared: $(cat "$home/escalate.log")"
  pass 'window_start far in the future expires; slightly in the future keeps state'
}

test_budget_idle_after_healthy_then_exhaust() {
  local home arm extra_arm pages pid got later
  home=$(make_case budget-idle-after-healthy)
  mkdir -p "$home/config"
  enable_restart_budget "$home"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 \
    FM_GUARD_GRACE=10 FM_ARM_CONFIRM_TIMEOUT=30 \
    bash "$ROOT/bin/fm-watch-arm.sh" >/dev/null 2>&1 &
  extra_arm=$!
  pid=$(wait_healthy "$home") \
    || fail "independent arm did not start a watcher"
  start_budget_owner "$home" "$arm"
  sleep 1
  kill -TERM "$extra_arm" "$pid" 2>/dev/null || true
  wait "$extra_arm" 2>/dev/null || true
  for _ in $(seq 1 50); do
    [ -z "$(healthy_pid "$home" 2>/dev/null || true)" ] && break
    sleep 0.1
  done
  wait_grep "$home/escalate.log" 'state=budget-exhausted' \
    || fail "exhaustion after healthy did not page: $(cat "$home/escalate.log") $(cat "$home/watchdog.out")"
  for _ in $(seq 1 80); do
    [ -f "$home/state/.monitor-watchdog-escalated" ] && break
    sleep 0.1
  done
  [ -f "$home/state/.monitor-watchdog-escalated" ] \
    || fail "exhaustion after healthy left no marker: $(cat "$home/watchdog.out")"
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "${pages:-0}" -eq 1 ] \
    || fail "exhaustion after healthy pages=$pages log=$(cat "$home/escalate.log")"
  got=$(cat "$home/state/attempts" 2>/dev/null || echo 0)
  sleep 3
  later=$(cat "$home/state/attempts" 2>/dev/null || echo 0)
  stop_owner
  [ "$later" -eq "$got" ] \
    || fail "attempts kept growing after exhaustion: $got then $later out=$(cat "$home/watchdog.out")"
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "$pages" -eq 1 ] \
    || fail "idle after exhaustion paged again, pages=$pages log=$(cat "$home/escalate.log")"
  pass 'healthy then death then exhaust idles with one page'
}

test_budget_expired_cleared_fail_still_arms() {
  local home arm t0
  home=$(make_case budget-expire-cleared-arm)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  t0=1800000000
  printf 'count=5\nwindow_start=%s\n' "$((t0 - 7200))" > "$home/state/.monitor-watchdog-budget"
  printf 'at=%s\nreason=exhausted\n' "$((t0 - 7200))" > "$home/state/.monitor-watchdog-escalated"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  FM_NOW=$t0 FM_BUDGET_REPORT_FAIL=cleared start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'could not close restart-budget incident' \
    || fail "failed cleared report was silent: $(cat "$home/watchdog.out")"
  wait_attempts "$home" 1 \
    || fail "expired window with failing cleared did not arm: $(cat "$home/watchdog.out")"
  stop_owner
  [ -f "$home/state/.monitor-watchdog-escalated" ] \
    || fail "expired failing cleared removed the marker"
  pass 'expired window with failing cleared still arms'
}

test_budget_failed_cleared_hold_then_later_hold_pages() {
  local home arm extra_arm pages pid before n
  home=$(make_case budget-hold-cleared-later)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  : > "$home/state/.budget-save-fail"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  FM_BUDGET_REPORT_FAIL=cleared start_budget_owner "$home" "$arm"
  wait_grep "$home/escalate.log" 'state=budget-exhausted' \
    || fail "persist-failed hold did not page: $(cat "$home/escalate.log") $(cat "$home/watchdog.out")"
  before=$(grep -c 'escalate cleared' "$home/watchdog.out" 2>/dev/null || true)
  before=${before:-0}
  rm -f -- "$home/state/.budget-save-fail"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 \
    FM_GUARD_GRACE=10 FM_ARM_CONFIRM_TIMEOUT=30 \
    bash "$ROOT/bin/fm-watch-arm.sh" >/dev/null 2>&1 &
  extra_arm=$!
  pid=$(wait_healthy "$home") \
    || fail "independent arm did not start a watcher: $(cat "$home/watchdog.out")"
  for _ in $(seq 1 80); do
    n=$(grep -c 'escalate cleared' "$home/watchdog.out" 2>/dev/null || true)
    [ "${n:-0}" -gt "$before" ] && break
    sleep 0.1
  done
  n=$(grep -c 'escalate cleared' "$home/watchdog.out" 2>/dev/null || true)
  [ "${n:-0}" -gt "$before" ] \
    || fail "failed hold cleared was silent: before=$before out=$(cat "$home/watchdog.out")"
  kill -TERM "$extra_arm" "$pid" 2>/dev/null || true
  wait "$extra_arm" 2>/dev/null || true
  for _ in $(seq 1 50); do
    [ -z "$(healthy_pid "$home" 2>/dev/null || true)" ] && break
    sleep 0.1
  done
  : > "$home/state/.budget-cleared-ok"
  : > "$home/state/.budget-save-fail"
  for _ in $(seq 1 400); do
    pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
    [ "${pages:-0}" -ge 2 ] && break
    sleep 0.1
  done
  stop_owner
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "$pages" -eq 2 ] \
    || fail "later hold did not page after a failed hold cleared, pages=$pages log=$(cat "$home/escalate.log") out=$(cat "$home/watchdog.out")"
  pass 'a failed hold cleared still pages a later hold'
}

test_budget_term_during_backoff() {
  local home arm start elapsed
  home=$(make_case budget-term-backoff)
  mkdir -p "$home/config"
  enable_restart_budget "$home"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  FM_BUDGET_TEST_DELAY=8 start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'restart backoff ' \
    || fail "backoff did not start: $(cat "$home/watchdog.out")"
  start=$(date +%s)
  kill -TERM "$OWNER_PID"
  wait "$OWNER_PID" 2>/dev/null || true
  elapsed=$(( $(date +%s) - start ))
  OWNER_PID=
  [ "$elapsed" -le 3 ] || fail "TERM during backoff took ${elapsed}s"
  pass 'TERM during backoff exits promptly'
}

test_budget_window_bounds() {
  local home arm t0
  t0=1800000000
  home=$(make_case budget-window-past-3600)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'count=5\nwindow_start=%s\n' "$((t0 - 3600))" > "$home/state/.monitor-watchdog-budget"
  printf 'at=%s\nreason=exhausted\n' "$((t0 - 3600))" > "$home/state/.monitor-watchdog-escalated"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  assert_kept_idle "$home" 'window_start t0-3600'
  stop_owner
  home=$(make_case budget-window-past-7199)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'count=5\nwindow_start=%s\n' "$((t0 - 7199))" > "$home/state/.monitor-watchdog-budget"
  printf 'at=%s\nreason=exhausted\n' "$((t0 - 7199))" > "$home/state/.monitor-watchdog-escalated"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  assert_kept_idle "$home" 'window_start t0-7199'
  stop_owner
  home=$(make_case budget-marker-ahead-elapsed)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'at=%s\nreason=exhausted\n' "$((t0 + 7201))" > "$home/state/.monitor-watchdog-escalated"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  wait_attempts "$home" 1 \
    || fail "marker at= t0+7201 did not expire: $(cat "$home/watchdog.out")"
  stop_owner
  [ ! -f "$home/state/.monitor-watchdog-escalated" ] \
    || fail "marker at= t0+7201 kept the marker"
  home=$(make_case budget-marker-ahead-kept)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'at=%s\nreason=exhausted\n' "$((t0 + 7200))" > "$home/state/.monitor-watchdog-escalated"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  assert_kept_idle "$home" 'marker at= t0+7200'
  stop_owner
  pass 'window_start inside 7200s past is kept; marker at= more than 7200s ahead expires, at most 7200s ahead is kept'
}

test_budget_healthy_during_backoff_recovers() {
  local home arm extra_arm got pages start elapsed reset
  home=$(make_case budget-backoff-healthy)
  mkdir -p "$home/config"
  enable_restart_budget "$home"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  FM_BUDGET_TEST_DELAY=30 start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'restart backoff ' \
    || fail "backoff did not start: $(cat "$home/watchdog.out")"
  got=$(budget_count "$home")
  case "$got" in
    ''|0) fail "backoff started with no count: $(cat "$home/state/.monitor-watchdog-budget" 2>/dev/null)" ;;
  esac
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 \
    FM_GUARD_GRACE=10 FM_ARM_CONFIRM_TIMEOUT=30 \
    bash "$ROOT/bin/fm-watch-arm.sh" >/dev/null 2>&1 &
  extra_arm=$!
  wait_healthy "$home" >/dev/null \
    || fail "independent arm did not start a watcher during backoff"
  start=$(date +%s)
  reset=0
  for _ in $(seq 1 70); do
    got=$(budget_count "$home")
    case "$got" in
      ''|0)
        reset=1
        break
        ;;
    esac
    elapsed=$(( $(date +%s) - start ))
    [ "$elapsed" -le 6 ] \
      || fail "healthy watcher during backoff reset after ${elapsed}s, not about 3s: count=$got"
    sleep 0.1
  done
  elapsed=$(( $(date +%s) - start ))
  [ "$reset" -eq 1 ] && [ "$elapsed" -le 6 ] \
    || fail "healthy watcher during backoff did not reset within about 3s: count=$got elapsed=${elapsed}s"
  stop_owner
  kill -TERM "$extra_arm" 2>/dev/null || true
  wait "$extra_arm" 2>/dev/null || true
  got=$(budget_count "$home")
  case "$got" in
    ''|0) ;;
    *) fail "healthy watcher during backoff left count=$got $(cat "$home/state/.monitor-watchdog-budget" 2>/dev/null)" ;;
  esac
  [ ! -f "$home/state/.monitor-watchdog-escalated" ] \
    || fail "healthy watcher during backoff left a marker"
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "${pages:-0}" -eq 0 ] \
    || fail "healthy watcher during backoff paged: $(cat "$home/escalate.log")"
  grep -q 'could not close restart-budget incident' "$home/watchdog.out" \
    && fail "healthy watcher during backoff left a failed cleared report: $(cat "$home/watchdog.out")"
  pass 'a healthy watcher during backoff resets the budget with no page'
}

test_budget_idle_note_once_per_throttle() {
  local home arm t0 msgs pages
  t0=1800000000
  home=$(make_case budget-idle-note)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'count=5\nwindow_start=%s\n' "$t0" > "$home/state/.monitor-watchdog-budget"
  printf 'at=%s\nreason=exhausted\n' "$t0" > "$home/state/.monitor-watchdog-escalated"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'idling until' \
    || fail "idle note missing on first owner: $(cat "$home/watchdog.out")"
  stop_owner
  [ -f "$home/state/.monitor-watchdog-escalated" ] \
    || fail "idle note path dropped the marker"
  : > "$home/watchdog.out"
  : > "$home/escalate.log"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'idling until' \
    || fail "idle note missing after relaunch: $(cat "$home/watchdog.out")"
  sleep 2
  msgs=$(grep -c 'idling until' "$home/watchdog.out" 2>/dev/null || true)
  [ "${msgs:-0}" -eq 1 ] \
    || fail "idle note count=$msgs inside the throttle window out=$(cat "$home/watchdog.out")"
  grep -q 'remove state/.monitor-watchdog-escalated and state/.monitor-watchdog-budget to clear' "$home/watchdog.out" \
    || fail "idle note omitted the clear path: $(cat "$home/watchdog.out")"
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "${pages:-0}" -eq 0 ] \
    || fail "idle note paged: $(cat "$home/escalate.log")"
  if [ -f "$home/state/.wake-queue" ] && grep -q incident "$home/state/.wake-queue"; then
    fail "idle note enqueued a wake: $(cat "$home/state/.wake-queue")"
  fi
  stop_owner
  pass 'idle-while-exhausted logs one throttled line after relaunch and does not page'
}

test_budget_failed_cleared_then_exhaust_pages_after_closure() {
  local home arm extra_arm marker old_marker pid pages got later c1 c2 c3 cleared_at page_at
  home=$(make_case budget-cleared-fail-exhaust)
  mkdir -p "$home/config"
  enable_restart_budget "$home"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  start_budget_owner "$home" "$arm"
  marker="$home/state/.monitor-watchdog-escalated"
  wait_grep "$home/escalate.log" 'state=budget-exhausted' \
    || fail "first exhaustion did not page: $(cat "$home/escalate.log") $(cat "$home/watchdog.out")"
  for _ in $(seq 1 80); do
    [ -f "$marker" ] && break
    sleep 0.1
  done
  [ -f "$marker" ] || fail "first exhaustion left no marker"
  stop_owner
  old_marker=$(cat "$marker")
  rm -f -- "$home/state/attempts"
  : > "$home/watchdog.out"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 \
    FM_GUARD_GRACE=10 FM_ARM_CONFIRM_TIMEOUT=30 \
    bash "$ROOT/bin/fm-watch-arm.sh" >/dev/null 2>&1 &
  extra_arm=$!
  pid=$(wait_healthy "$home") \
    || fail "independent arm did not start a watcher"
  FM_BUDGET_REPORT_FAIL=cleared FM_BUDGET_CLEAR_RETRY_SECS=6 \
    start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'could not close restart-budget incident' \
    || fail "failed cleared report was silent: $(cat "$home/watchdog.out")"
  [ -f "$marker" ] && [ "$(cat "$marker")" = "$old_marker" ] \
    || fail "failed cleared report altered the old marker"
  kill -TERM "$extra_arm" "$pid" 2>/dev/null || true
  wait "$extra_arm" 2>/dev/null || true
  for _ in $(seq 1 50); do
    [ -z "$(healthy_pid "$home" 2>/dev/null || true)" ] && break
    sleep 0.1
  done
  c1=$(grep -c 'escalate cleared' "$home/watchdog.out" 2>/dev/null || true)
  c1=${c1:-0}
  for _ in $(seq 1 200); do
    [ "$(budget_count "$home")" = 5 ] && break
    sleep 0.1
  done
  [ "$(budget_count "$home")" = 5 ] \
    || fail "second exhaustion did not reach count=5: $(cat "$home/state/.monitor-watchdog-budget" 2>/dev/null) out=$(cat "$home/watchdog.out")"
  c2=$c1
  for _ in $(seq 1 150); do
    c2=$(grep -c 'escalate cleared' "$home/watchdog.out" 2>/dev/null || true)
    c2=${c2:-0}
    [ "$c2" -gt "$c1" ] && break
    sleep 0.1
  done
  [ "$c2" -gt "$c1" ] \
    || fail "pending exhaustion did not retry cleared after retry window: c1=$c1 out=$(cat "$home/watchdog.out")"
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "${pages:-0}" -eq 1 ] \
    || fail "second exhaustion paged before closure succeeded: pages=$pages log=$(cat "$home/escalate.log")"
  grep -q 'escalate budget-exhausted rc=0 send=none transition=none' "$home/watchdog.out" \
    && fail "second exhaustion was suppressed as the old incident: $(cat "$home/watchdog.out")"
  [ -f "$marker" ] && [ "$(cat "$marker")" = "$old_marker" ] \
    || fail "second exhaustion overwrote marker before paging: old=[$old_marker] now=[$(cat "$marker" 2>/dev/null)]"
  got=$(cat "$home/state/attempts" 2>/dev/null || echo 0)
  sleep 2
  c3=$(grep -c 'escalate cleared' "$home/watchdog.out" 2>/dev/null || true)
  c3=${c3:-0}
  [ "$c3" -eq "$c2" ] \
    || fail "pending exhaustion exceeded clearance retry limit: c2=$c2 c3=$c3 out=$(cat "$home/watchdog.out")"
  later=$(cat "$home/state/attempts" 2>/dev/null || echo 0)
  [ "$later" -eq "$got" ] \
    || fail "pending exhaustion kept re-arming while waiting for closure: $got then $later"
  : > "$home/state/.budget-cleared-ok"
  for _ in $(seq 1 150); do
    pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
    [ "${pages:-0}" -ge 2 ] && break
    sleep 0.1
  done
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "${pages:-0}" -eq 2 ] \
    || fail "second exhaustion did not page after closure succeeded: pages=$pages log=$(cat "$home/escalate.log") out=$(cat "$home/watchdog.out")"
  for _ in $(seq 1 50); do
    [ -f "$marker" ] && [ "$(cat "$marker")" != "$old_marker" ] && break
    sleep 0.1
  done
  [ -f "$marker" ] && [ "$(cat "$marker")" != "$old_marker" ] \
    || fail "new exhaustion did not persist a fresh marker: old=[$old_marker] now=[$(cat "$marker" 2>/dev/null)]"
  grep -q '^reason=exhausted$' "$marker" \
    || fail "new exhaustion marker missing reason: $(cat "$marker")"
  got=$(cat "$home/state/attempts" 2>/dev/null || echo 0)
  sleep 2
  later=$(cat "$home/state/attempts" 2>/dev/null || echo 0)
  stop_owner
  [ "$later" -eq "$got" ] \
    || fail "guard kept re-arming after new exhaustion paged: $got then $later"
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "${pages:-0}" -eq 2 ] \
    || fail "new exhaustion paged more than once: pages=$pages log=$(cat "$home/escalate.log")"
  grep -q 'state=cleared.*episode=e1' "$home/escalate.log" \
    || fail "old episode e1 was not closed: $(cat "$home/escalate.log")"
  grep -q 'state=budget-exhausted.*episode=e2' "$home/escalate.log" \
    || fail "new exhaustion did not open episode e2: $(cat "$home/escalate.log")"
  cleared_at=$(grep -n 'escalate cleared rc=0' "$home/watchdog.out" | head -n 1 | cut -d: -f1)
  page_at=$(grep -n 'escalate budget-exhausted rc=0' "$home/watchdog.out" | head -n 1 | cut -d: -f1)
  [ -n "$cleared_at" ] && [ -n "$page_at" ] && [ "$cleared_at" -lt "$page_at" ] \
    || fail "closure did not precede new exhaustion page: cleared=$cleared_at page=$page_at out=$(cat "$home/watchdog.out")"
  pass 'failed prior clearance defers new exhaustion without overwriting marker, respects retry limit, and pages after closure'
}

test_budget_failed_cleared_pending_exhaust_failed_send_not_retried() {
  local home arm stub extra_arm marker pid c1 c2 cleared_ok exhaust_fail e2_attempts
  home=$(make_case budget-cleared-fail-send)
  mkdir -p "$home/config"
  enable_restart_budget "$home"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  stub="$home/deliver-stub.sh"
  cat > "$stub" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "${FM_ESCALATE_LOG:-/dev/null}"
if [ -f "$FM_STATE_OVERRIDE/.deliver-fail" ]; then
  exit 1
fi
exit 0
SH
  chmod 0700 "$stub"
  : > "$home/escalate.log"
  FM_ESCALATE_DELIVER="$stub" FM_ESCALATE_LOG="$home/escalate.log" \
    FM_TEST_WATCHDOG_ARM="$arm" FM_TEST_REAL_ARM="$ROOT/bin/fm-watch-arm.sh" \
    start_owner "$home"
  marker="$home/state/.monitor-watchdog-escalated"
  wait_grep "$home/escalate.log" 'state=budget-exhausted' \
    || fail "first exhaustion did not page: $(cat "$home/escalate.log") $(cat "$home/watchdog.out")"
  for _ in $(seq 1 80); do
    [ -f "$marker" ] && break
    sleep 0.1
  done
  [ -f "$marker" ] || fail "first exhaustion left no marker"
  stop_owner
  rm -f -- "$home/state/attempts"
  : > "$home/watchdog.out"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 \
    FM_GUARD_GRACE=10 FM_ARM_CONFIRM_TIMEOUT=30 \
    bash "$ROOT/bin/fm-watch-arm.sh" >/dev/null 2>&1 &
  extra_arm=$!
  pid=$(wait_healthy "$home") \
    || fail "independent arm did not start a watcher"
  FM_BUDGET_REPORT_FAIL=cleared FM_BUDGET_CLEAR_RETRY_SECS=3 \
    FM_ESCALATE_DELIVER="$stub" FM_ESCALATE_LOG="$home/escalate.log" \
    FM_TEST_WATCHDOG_ARM="$arm" FM_TEST_REAL_ARM="$ROOT/bin/fm-watch-arm.sh" \
    start_owner "$home"
  wait_grep "$home/watchdog.out" 'could not close restart-budget incident' \
    || fail "failed cleared report was silent: $(cat "$home/watchdog.out")"
  kill -TERM "$extra_arm" "$pid" 2>/dev/null || true
  wait "$extra_arm" 2>/dev/null || true
  for _ in $(seq 1 50); do
    [ -z "$(healthy_pid "$home" 2>/dev/null || true)" ] && break
    sleep 0.1
  done
  c1=$(grep -c 'escalate cleared' "$home/watchdog.out" 2>/dev/null || true)
  c1=${c1:-0}
  for _ in $(seq 1 200); do
    [ "$(budget_count "$home")" = 5 ] && break
    sleep 0.1
  done
  [ "$(budget_count "$home")" = 5 ] \
    || fail "second exhaustion did not reach count=5: $(cat "$home/state/.monitor-watchdog-budget" 2>/dev/null) out=$(cat "$home/watchdog.out")"
  c2=$c1
  for _ in $(seq 1 150); do
    c2=$(grep -c 'escalate cleared' "$home/watchdog.out" 2>/dev/null || true)
    c2=${c2:-0}
    [ "$c2" -gt "$c1" ] && break
    sleep 0.1
  done
  [ "$c2" -gt "$c1" ] \
    || fail "pending exhaustion did not enter deferred closure retry: c1=$c1 out=$(cat "$home/watchdog.out")"
  grep -q 'episode=e2' "$home/escalate.log" \
    && fail "episode e2 opened before closure succeeded: $(cat "$home/escalate.log")"
  : > "$home/state/.deliver-fail"
  : > "$home/state/.budget-cleared-ok"
  wait_grep "$home/watchdog.out" 'escalate budget-exhausted rc=0 send=failed' \
    || fail "new exhaustion did not attempt delivery after closure: out=$(cat "$home/watchdog.out") log=$(cat "$home/escalate.log")"
  for _ in $(seq 1 50); do
    [ -f "$marker" ] && break
    sleep 0.1
  done
  sleep 4
  stop_owner
  cleared_ok=$(grep -c 'escalate cleared rc=0' "$home/watchdog.out" 2>/dev/null || true)
  exhaust_fail=$(grep -c 'escalate budget-exhausted rc=0 send=failed' "$home/watchdog.out" 2>/dev/null || true)
  e2_attempts=$(grep -c 'episode=e2' "$home/escalate.log" 2>/dev/null || true)
  [ "${cleared_ok:-0}" -eq 1 ] \
    || fail "failed closure send was retried: cleared_ok=$cleared_ok out=$(cat "$home/watchdog.out")"
  [ "${exhaust_fail:-0}" -eq 1 ] \
    || fail "failed exhaustion send was retried: exhaust_fail=$exhaust_fail out=$(cat "$home/watchdog.out")"
  [ "${e2_attempts:-0}" -eq 1 ] \
    || fail "expected one e2 delivery attempt, got $e2_attempts log=$(cat "$home/escalate.log")"
  [ -f "$marker" ] \
    || fail "failed exhaustion send did not persist marker"
  grep -q '^reason=exhausted$' "$marker" \
    || fail "failed exhaustion send marker missing reason: $(cat "$marker" 2>/dev/null)"
  pass 'failed notification sends after pending closure are recorded once and not retried'
}

test_budget_failed_cleared_pending_exhaust_healthy_cancels() {
  local home arm extra_arm marker pid c1 c2 pages
  home=$(make_case budget-cleared-pending-healthy)
  mkdir -p "$home/config"
  enable_restart_budget "$home"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  start_budget_owner "$home" "$arm"
  marker="$home/state/.monitor-watchdog-escalated"
  wait_grep "$home/escalate.log" 'state=budget-exhausted' \
    || fail "first exhaustion did not page: $(cat "$home/escalate.log") $(cat "$home/watchdog.out")"
  for _ in $(seq 1 80); do
    [ -f "$marker" ] && break
    sleep 0.1
  done
  [ -f "$marker" ] || fail "first exhaustion left no marker"
  stop_owner
  rm -f -- "$home/state/attempts"
  : > "$home/watchdog.out"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 \
    FM_GUARD_GRACE=10 FM_ARM_CONFIRM_TIMEOUT=30 \
    bash "$ROOT/bin/fm-watch-arm.sh" >/dev/null 2>&1 &
  extra_arm=$!
  pid=$(wait_healthy "$home") \
    || fail "independent arm did not start a watcher"
  FM_BUDGET_REPORT_FAIL=cleared FM_BUDGET_CLEAR_RETRY_SECS=3 \
    start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'could not close restart-budget incident' \
    || fail "failed cleared report was silent: $(cat "$home/watchdog.out")"
  kill -TERM "$extra_arm" "$pid" 2>/dev/null || true
  wait "$extra_arm" 2>/dev/null || true
  for _ in $(seq 1 50); do
    [ -z "$(healthy_pid "$home" 2>/dev/null || true)" ] && break
    sleep 0.1
  done
  c1=$(grep -c 'escalate cleared' "$home/watchdog.out" 2>/dev/null || true)
  c1=${c1:-0}
  for _ in $(seq 1 200); do
    [ "$(budget_count "$home")" = 5 ] && break
    sleep 0.1
  done
  [ "$(budget_count "$home")" = 5 ] \
    || fail "second exhaustion did not reach count=5: $(cat "$home/state/.monitor-watchdog-budget" 2>/dev/null) out=$(cat "$home/watchdog.out")"
  c2=$c1
  for _ in $(seq 1 150); do
    c2=$(grep -c 'escalate cleared' "$home/watchdog.out" 2>/dev/null || true)
    c2=${c2:-0}
    [ "$c2" -gt "$c1" ] && break
    sleep 0.1
  done
  [ "$c2" -gt "$c1" ] \
    || fail "pending exhaustion did not enter deferred closure retry: c1=$c1 out=$(cat "$home/watchdog.out")"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 \
    FM_GUARD_GRACE=10 FM_ARM_CONFIRM_TIMEOUT=30 \
    bash "$ROOT/bin/fm-watch-arm.sh" >/dev/null 2>&1 &
  extra_arm=$!
  wait_healthy "$home" >/dev/null \
    || fail "recovery arm did not start a healthy watcher"
  for _ in $(seq 1 80); do
    [ ! -f "$home/state/.monitor-watchdog-budget" ] && break
    sleep 0.1
  done
  [ ! -f "$home/state/.monitor-watchdog-budget" ] \
    || fail "healthy watcher did not cancel pending exhaustion budget"
  : > "$home/state/.budget-cleared-ok"
  wait_grep "$home/watchdog.out" 'escalate cleared rc=0' \
    || fail "cleared did not succeed after recovery: $(cat "$home/watchdog.out")"
  for _ in $(seq 1 50); do
    [ ! -f "$marker" ] && break
    sleep 0.1
  done
  sleep 2
  stop_owner
  kill -TERM "$extra_arm" 2>/dev/null || true
  wait "$extra_arm" 2>/dev/null || true
  [ ! -f "$marker" ] || fail "old marker remained after healthy closure"
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "${pages:-0}" -eq 1 ] \
    || fail "cancelled pending exhaustion still paged: pages=$pages log=$(cat "$home/escalate.log")"
  pass 'a healthy watcher cancels a pending exhaustion before delayed closure succeeds'
}

test_budget_corrupt_replay_preserves_one_incident() {
  local home arm marker pages cleared_count e2_count cleared_at page_at
  home=$(make_case budget-corrupt-replay)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'not-a-budget\n' > "$home/state/.monitor-watchdog-budget"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  marker="$home/state/.monitor-watchdog-escalated"
  FM_NOW=1800000000 FM_BUDGET_CRASH_AT=after-report start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'crash after exhaustion report' \
    || fail "corrupt crash seam did not fire: $(cat "$home/watchdog.out")"
  wait_grep "$home/escalate.log" 'state=budget-exhausted' \
    || fail "corrupt report before crash did not page: $(cat "$home/escalate.log")"
  stop_owner
  unset FM_BUDGET_CRASH_AT
  [ ! -f "$marker" ] \
    || fail "corrupt crash after report already wrote the marker"
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "${pages:-0}" -eq 1 ] \
    || fail "corrupt report before crash pages=$pages log=$(cat "$home/escalate.log")"
  grep -q 'state=budget-exhausted.*episode=e1' "$home/escalate.log" \
    || fail "corrupt report before crash did not open episode e1: $(cat "$home/escalate.log")"
  : > "$home/watchdog.out"
  FM_NOW=1800000000 start_budget_owner "$home" "$arm"
  for _ in $(seq 1 80); do
    [ -f "$marker" ] && break
    sleep 0.1
  done
  wait_grep "$home/watchdog.out" 'idling until' \
    || fail "corrupt replay did not idle after persisting marker: $(cat "$home/watchdog.out")"
  sleep 2
  stop_owner
  [ -f "$marker" ] \
    || fail "corrupt replay did not write the marker: $(cat "$home/watchdog.out")"
  grep -q '^reason=corrupt$' "$marker" \
    || fail "corrupt replay marker missing reason: $(cat "$marker")"
  [ ! -f "$home/state/.monitor-watchdog-corrupt-pending" ] \
    || fail "corrupt replay left pending marker behind"
  [ ! -f "$home/state/attempts" ] \
    || fail "corrupt replay re-armed: attempts=$(cat "$home/state/attempts")"
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "${pages:-0}" -eq 1 ] \
    || fail "corrupt replay paged again: pages=$pages log=$(cat "$home/escalate.log") out=$(cat "$home/watchdog.out")"
  cleared_count=$(grep -c 'state=cleared' "$home/escalate.log" 2>/dev/null || true)
  [ "${cleared_count:-0}" -eq 0 ] \
    || fail "corrupt replay closed the incident: log=$(cat "$home/escalate.log") out=$(cat "$home/watchdog.out")"
  e2_count=$(grep -c 'episode=e2' "$home/escalate.log" 2>/dev/null || true)
  [ "${e2_count:-0}" -eq 0 ] \
    || fail "corrupt replay opened a second episode: log=$(cat "$home/escalate.log")"
  grep -q 'escalate cleared' "$home/watchdog.out" \
    && fail "corrupt replay reported cleared: $(cat "$home/watchdog.out")"
  # Intentional manual clear must still close e1 and start a new incident e2.
  rm -f -- "$marker" "$home/state/.monitor-watchdog-budget"
  printf 'not-a-budget\n' > "$home/state/.monitor-watchdog-budget"
  : > "$home/watchdog.out"
  FM_NOW=1800000000 start_budget_owner "$home" "$arm"
  for _ in $(seq 1 80); do
    pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
    [ "${pages:-0}" -ge 2 ] && break
    sleep 0.1
  done
  wait_grep "$marker" '^reason=corrupt$' \
    || fail "manual clear after corrupt replay did not persist marker: $(cat "$home/watchdog.out")"
  stop_owner
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "${pages:-0}" -eq 2 ] \
    || fail "manual clear after corrupt replay pages=$pages log=$(cat "$home/escalate.log") out=$(cat "$home/watchdog.out")"
  grep -q 'state=cleared.*episode=e1' "$home/escalate.log" \
    || fail "manual clear after corrupt replay did not close e1: $(cat "$home/escalate.log")"
  grep -q 'state=budget-exhausted.*episode=e2' "$home/escalate.log" \
    || fail "manual clear after corrupt replay did not open e2: $(cat "$home/escalate.log")"
  cleared_at=$(grep -n 'escalate cleared' "$home/watchdog.out" | head -n 1 | cut -d: -f1)
  page_at=$(grep -n 'escalate budget-exhausted' "$home/watchdog.out" | head -n 1 | cut -d: -f1)
  [ -n "$cleared_at" ] && [ -n "$page_at" ] && [ "$cleared_at" -lt "$page_at" ] \
    || fail "manual clear did not close before paging: cleared=$cleared_at page=$page_at out=$(cat "$home/watchdog.out")"
  pass 'corrupt replay preserves one incident and one page; manual clear starts a new incident'
}

test_budget_corrupt_crash_manual_clear_starts_new_incident() {
  local home arm marker pages
  home=$(make_case budget-corrupt-crash-clear)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'not-a-budget\n' > "$home/state/.monitor-watchdog-budget"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  marker="$home/state/.monitor-watchdog-escalated"
  FM_NOW=1800000000 FM_BUDGET_CRASH_AT=after-report start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'crash after exhaustion report' \
    || fail "corrupt crash seam did not fire: $(cat "$home/watchdog.out")"
  wait_grep "$home/escalate.log" 'state=budget-exhausted' \
    || fail "corrupt report before crash did not page: $(cat "$home/escalate.log")"
  stop_owner
  unset FM_BUDGET_CRASH_AT
  [ ! -f "$marker" ] \
    || fail "corrupt crash after report already wrote the marker"
  rm -f -- "$marker" "$home/state/.monitor-watchdog-budget"
  : > "$home/watchdog.out"
  FM_NOW=1800000000 start_budget_owner "$home" "$arm"
  for _ in $(seq 1 400); do
    pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
    [ "${pages:-0}" -ge 2 ] && break
    sleep 0.1
  done
  wait_grep "$marker" '^reason=exhausted$' \
    || fail "manual clear after crash did not persist exhausted marker: $(cat "$home/watchdog.out")"
  stop_owner
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "${pages:-0}" -eq 2 ] \
    || fail "manual clear after corrupt crash pages=$pages log=$(cat "$home/escalate.log") out=$(cat "$home/watchdog.out")"
  grep -q 'state=cleared.*episode=e1' "$home/escalate.log" \
    || fail "manual clear after corrupt crash did not close e1: $(cat "$home/escalate.log")"
  grep -q 'state=budget-exhausted.*episode=e2' "$home/escalate.log" \
    || fail "manual clear after corrupt crash did not open e2: $(cat "$home/escalate.log")"
  [ ! -f "$home/state/.monitor-watchdog-corrupt-pending" ] \
    || fail "manual clear after corrupt crash left pending marker behind"
  pass 'intentional manual clear after a corrupt crash before marker persistence starts a new incident'
}

test_budget_relaunch_after_failed_cleared_rearms_and_throttles() {
  local home arm extra_arm marker pending old_marker pid lines cleared_n pages t0
  t0=1800000000
  home=$(make_case budget-cleared-relaunch-rearm)
  mkdir -p "$home/config"
  enable_restart_budget "$home"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  marker="$home/state/.monitor-watchdog-escalated"
  pending="$home/state/.monitor-watchdog-clear-pending"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  wait_grep "$home/escalate.log" 'state=budget-exhausted' \
    || fail "first exhaustion did not page: $(cat "$home/escalate.log") $(cat "$home/watchdog.out")"
  for _ in $(seq 1 80); do
    [ -f "$marker" ] && break
    sleep 0.1
  done
  [ -f "$marker" ] || fail "first exhaustion left no marker"
  stop_owner
  old_marker=$(cat "$marker")
  rm -f -- "$home/state/attempts"
  : > "$home/watchdog.out"

  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 \
    FM_GUARD_GRACE=10 FM_ARM_CONFIRM_TIMEOUT=30 \
    bash "$ROOT/bin/fm-watch-arm.sh" >/dev/null 2>&1 &
  extra_arm=$!
  pid=$(wait_healthy "$home") \
    || fail "independent arm did not start a watcher"
  FM_NOW=$((t0 + 10)) FM_BUDGET_REPORT_FAIL=cleared start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'could not close restart-budget incident' \
    || fail "failed cleared report was silent: $(cat "$home/watchdog.out")"
  for _ in $(seq 1 50); do
    [ ! -f "$home/state/.monitor-watchdog-budget" ] && [ -f "$pending" ] && break
    sleep 0.1
  done
  stop_owner
  kill -TERM "$extra_arm" "$pid" 2>/dev/null || true
  wait "$extra_arm" 2>/dev/null || true
  for _ in $(seq 1 50); do
    [ -z "$(healthy_pid "$home" 2>/dev/null || true)" ] && break
    sleep 0.1
  done
  [ -z "$(healthy_pid "$home" 2>/dev/null || true)" ] \
    || fail "watcher still healthy after stop"
  [ -f "$marker" ] && [ "$(cat "$marker")" = "$old_marker" ] \
    || fail "failed cleared report altered the old marker"
  [ ! -f "$home/state/.monitor-watchdog-budget" ] \
    || fail "healthy recovery left the budget file"
  [ -f "$pending" ] && [ ! -L "$pending" ] \
    || fail "failed cleared report did not persist pending clearance state"

  # Relaunch with no healthy watcher inside the 60s retry window: must re-arm
  # on the normal backoff schedule and must not retry cleared early.
  rm -f -- "$home/state/attempts"
  printf '2\n' > "$home/state/succeed-after"
  : > "$home/watchdog.out"
  FM_NOW=$((t0 + 40)) FM_BUDGET_REPORT_FAIL=cleared start_budget_owner "$home" "$arm"
  pid=$(wait_healthy "$home") \
    || fail "relaunch after failed clearance did not re-arm: $(cat "$home/watchdog.out")"
  for _ in $(seq 1 50); do
    [ ! -f "$home/state/.monitor-watchdog-budget" ] && break
    sleep 0.1
  done
  sleep 2
  stop_owner
  grep -q 'idling until' "$home/watchdog.out" \
    && fail "relaunch after failed clearance idled instead of re-arming: $(cat "$home/watchdog.out")"
  lines=$(grep 'restart backoff ' "$home/watchdog.out" | sed -n 's/.*restart backoff \([0-9][0-9]*\)s/\1/p')
  [ "$(printf '%s\n' "$lines" | tr '\n' ' ' | sed 's/ $//')" = '15 30' ] \
    || fail "relaunch did not preserve restart schedule 15 30: $(printf '%s' "$lines" | tr '\n' ',') out=$(cat "$home/watchdog.out")"
  cleared_n=$(grep -c 'escalate cleared' "$home/watchdog.out" 2>/dev/null || true)
  [ "${cleared_n:-0}" -eq 0 ] \
    || fail "relaunch retried cleared inside the 60s retry bound: count=$cleared_n out=$(cat "$home/watchdog.out")"
  [ -f "$marker" ] && [ "$(cat "$marker")" = "$old_marker" ] \
    || fail "throttled relaunch altered the old marker"
  [ ! -f "$home/state/.monitor-watchdog-budget" ] \
    || fail "re-armed healthy watcher left a budget file"

  # After the 60s retry window elapses, a still-failing cleared retries once
  # and updates the persisted retry timestamp.
  rm -f -- "$home/state/attempts"
  printf '0\n' > "$home/state/succeed-after"
  : > "$home/watchdog.out"
  FM_NOW=$((t0 + 70)) FM_BUDGET_REPORT_FAIL=cleared start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'could not close restart-budget incident' \
    || fail "relaunch after 60s bound did not retry cleared: $(cat "$home/watchdog.out")"
  sleep 2
  stop_owner
  cleared_n=$(grep -c 'escalate cleared' "$home/watchdog.out" 2>/dev/null || true)
  [ "${cleared_n:-0}" -eq 1 ] \
    || fail "expected one cleared retry at t0+70, got $cleared_n out=$(cat "$home/watchdog.out")"

  # A relaunch inside the updated 60s window stays throttled even once cleared
  # would succeed.
  : > "$home/state/.budget-cleared-ok"
  : > "$home/watchdog.out"
  FM_NOW=$((t0 + 100)) FM_BUDGET_REPORT_FAIL=cleared start_budget_owner "$home" "$arm"
  wait_healthy "$home" >/dev/null \
    || fail "relaunch at t0+100 did not re-arm: $(cat "$home/watchdog.out")"
  sleep 2
  stop_owner
  cleared_n=$(grep -c 'escalate cleared' "$home/watchdog.out" 2>/dev/null || true)
  [ "${cleared_n:-0}" -eq 0 ] \
    || fail "relaunch at t0+100 bypassed updated retry bound: count=$cleared_n out=$(cat "$home/watchdog.out")"
  [ -f "$marker" ] || fail "throttled relaunch at t0+100 removed the marker"

  # Once the updated 60s bound elapses, cleared succeeds and removes both files.
  : > "$home/watchdog.out"
  FM_NOW=$((t0 + 130)) FM_BUDGET_REPORT_FAIL=cleared start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'escalate cleared rc=0' \
    || fail "relaunch at t0+130 did not close incident: $(cat "$home/watchdog.out")"
  for _ in $(seq 1 50); do
    [ ! -f "$marker" ] && [ ! -f "$pending" ] && break
    sleep 0.1
  done
  stop_owner
  [ ! -f "$marker" ] || fail "successful clearance after relaunch kept the marker"
  [ ! -f "$pending" ] || fail "successful clearance after relaunch kept clear-pending"
  grep -q 'state=cleared.*episode=e1' "$home/escalate.log" \
    || fail "relaunch clearance did not close e1: $(cat "$home/escalate.log")"
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "${pages:-0}" -eq 1 ] \
    || fail "unexpected exhaustion pages=$pages log=$(cat "$home/escalate.log")"
  pass 'relaunch after healthy recovery and failed clearance preserves re-arm eligibility and retry bound'
}

test_budget_relaunch_after_failed_cleared_reexhaust_and_fail_closed() {
  local home arm extra_arm marker pending exhaust_pending old_marker pid lines cleared_n pages got later cleared_at page_at t0 fp
  t0=1800000000
  home=$(make_case budget-cleared-relaunch-exhaust)
  mkdir -p "$home/config"
  enable_restart_budget "$home"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  marker="$home/state/.monitor-watchdog-escalated"
  pending="$home/state/.monitor-watchdog-clear-pending"
  exhaust_pending="$home/state/.monitor-watchdog-exhaust-pending"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  wait_grep "$home/escalate.log" 'state=budget-exhausted' \
    || fail "first exhaustion did not page: $(cat "$home/escalate.log") $(cat "$home/watchdog.out")"
  for _ in $(seq 1 80); do
    [ -f "$marker" ] && break
    sleep 0.1
  done
  [ -f "$marker" ] || fail "first exhaustion left no marker"
  stop_owner
  old_marker=$(cat "$marker")
  rm -f -- "$home/state/attempts"
  : > "$home/watchdog.out"

  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 \
    FM_GUARD_GRACE=10 FM_ARM_CONFIRM_TIMEOUT=30 \
    bash "$ROOT/bin/fm-watch-arm.sh" >/dev/null 2>&1 &
  extra_arm=$!
  pid=$(wait_healthy "$home") \
    || fail "independent arm did not start a watcher"
  FM_NOW=$((t0 + 10)) FM_BUDGET_REPORT_FAIL=cleared start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'could not close restart-budget incident' \
    || fail "failed cleared report was silent: $(cat "$home/watchdog.out")"
  for _ in $(seq 1 50); do
    [ ! -f "$home/state/.monitor-watchdog-budget" ] && [ -f "$pending" ] && break
    sleep 0.1
  done
  stop_owner
  kill -TERM "$extra_arm" "$pid" 2>/dev/null || true
  wait "$extra_arm" 2>/dev/null || true
  for _ in $(seq 1 50); do
    [ -z "$(healthy_pid "$home" 2>/dev/null || true)" ] && break
    sleep 0.1
  done

  # Relaunch with a failing arm inside the 60s retry window: climbs the full
  # 15 30 60 120 240 schedule, defers exhaustion without overwriting the old
  # marker, and does not bypass the retry bound.
  rm -f -- "$home/state/attempts"
  : > "$home/watchdog.out"
  FM_NOW=$((t0 + 40)) FM_BUDGET_REPORT_FAIL=cleared start_budget_owner "$home" "$arm"
  for _ in $(seq 1 200); do
    [ "$(budget_count "$home")" = 5 ] && [ "$(cat "$home/state/attempts" 2>/dev/null || echo 0)" -ge 6 ] && break
    sleep 0.1
  done
  [ "$(budget_count "$home")" = 5 ] \
    || fail "relaunch re-exhaustion did not reach count=5: $(cat "$home/state/.monitor-watchdog-budget" 2>/dev/null) out=$(cat "$home/watchdog.out")"
  sleep 2
  got=$(cat "$home/state/attempts" 2>/dev/null || echo 0)
  sleep 2
  later=$(cat "$home/state/attempts" 2>/dev/null || echo 0)
  stop_owner
  [ "$got" -eq 6 ] && [ "$later" -eq "$got" ] \
    || fail "relaunch re-exhaustion did not stop after 6 attempts: got=$got later=$later out=$(cat "$home/watchdog.out")"
  lines=$(grep 'restart backoff ' "$home/watchdog.out" | sed -n 's/.*restart backoff \([0-9][0-9]*\)s/\1/p')
  [ "$(printf '%s\n' "$lines" | tr '\n' ' ' | sed 's/ $//')" = '15 30 60 120 240' ] \
    || fail "relaunch re-exhaustion schedule was not 15 30 60 120 240: $(printf '%s' "$lines" | tr '\n' ',')"
  cleared_n=$(grep -c 'escalate cleared' "$home/watchdog.out" 2>/dev/null || true)
  [ "${cleared_n:-0}" -eq 0 ] \
    || fail "relaunch re-exhaustion retried cleared inside 60s bound: count=$cleared_n out=$(cat "$home/watchdog.out")"
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "${pages:-0}" -eq 1 ] \
    || fail "relaunch re-exhaustion paged before closure: pages=$pages log=$(cat "$home/escalate.log")"
  [ -f "$marker" ] && [ "$(cat "$marker")" = "$old_marker" ] \
    || fail "relaunch re-exhaustion overwrote old marker before closure"

  # Once the retry bound elapses and cleared succeeds, relaunch closes e1,
  # pages e2, writes a fresh marker, and removes clear-pending.
  : > "$home/state/.budget-cleared-ok"
  : > "$home/watchdog.out"
  FM_NOW=$((t0 + 70)) FM_BUDGET_REPORT_FAIL=cleared start_budget_owner "$home" "$arm"
  for _ in $(seq 1 150); do
    pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
    [ "${pages:-0}" -ge 2 ] && break
    sleep 0.1
  done
  for _ in $(seq 1 50); do
    [ -f "$marker" ] && [ "$(cat "$marker")" != "$old_marker" ] && [ ! -f "$pending" ] && break
    sleep 0.1
  done
  stop_owner
  got=$(cat "$home/state/attempts" 2>/dev/null || echo 0)
  [ "$got" -eq 6 ] \
    || fail "relaunch re-exhaustion re-armed beyond 6 attempts: got=$got out=$(cat "$home/watchdog.out")"
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "${pages:-0}" -eq 2 ] \
    || fail "relaunch re-exhaustion did not page e2: pages=$pages log=$(cat "$home/escalate.log") out=$(cat "$home/watchdog.out")"
  [ -f "$marker" ] && [ "$(cat "$marker")" != "$old_marker" ] \
    || fail "relaunch re-exhaustion did not write a fresh marker"
  grep -q '^reason=exhausted$' "$marker" \
    || fail "relaunch re-exhaustion marker missing reason: $(cat "$marker")"
  [ ! -f "$pending" ] \
    || fail "relaunch re-exhaustion left clear-pending behind"
  [ ! -f "$exhaust_pending" ] \
    || fail "relaunch re-exhaustion left exhaust-pending behind"
  grep -q 'state=cleared.*episode=e1' "$home/escalate.log" \
    || fail "relaunch re-exhaustion did not close e1: $(cat "$home/escalate.log")"
  grep -q 'state=budget-exhausted.*episode=e2' "$home/escalate.log" \
    || fail "relaunch re-exhaustion did not open e2: $(cat "$home/escalate.log")"
  cleared_at=$(grep -n 'escalate cleared rc=0' "$home/watchdog.out" | head -n 1 | cut -d: -f1)
  page_at=$(grep -n 'escalate budget-exhausted rc=0' "$home/watchdog.out" | head -n 1 | cut -d: -f1)
  [ -n "$cleared_at" ] && [ -n "$page_at" ] && [ "$cleared_at" -lt "$page_at" ] \
    || fail "closure did not precede e2 page: cleared=$cleared_at page=$page_at out=$(cat "$home/watchdog.out")"

  # Fail-closed checks: corrupt, symlink, directory, mismatched, duplicate-key,
  # retry_at=0, blank-line padded, oversized, or symlinked marker must never
  # grant re-arm eligibility for an unexpired marker.
  home=$(make_case budget-clear-pending-corrupt)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'at=%s\nreason=exhausted\n' "$t0" > "$home/state/.monitor-watchdog-escalated"
  printf 'not-valid\n' > "$home/state/.monitor-watchdog-clear-pending"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  assert_kept_idle "$home" 'corrupt clear-pending'
  stop_owner

  home=$(make_case budget-clear-pending-symlink)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'at=%s\nreason=exhausted\n' "$t0" > "$home/state/.monitor-watchdog-escalated"
  fp=$(marker_fp "$home/state/.monitor-watchdog-escalated")
  printf 'marker=%s\nretry_at=%s\n' "$fp" "$t0" > "$home/state/real-pending"
  ln -s "$home/state/real-pending" "$home/state/.monitor-watchdog-clear-pending"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  assert_kept_idle "$home" 'symlink clear-pending'
  stop_owner

  home=$(make_case budget-clear-pending-dir)
  mkdir -p "$home/config" "$home/state/.monitor-watchdog-clear-pending"
  enable_restart_budget "$home"
  printf 'at=%s\nreason=exhausted\n' "$t0" > "$home/state/.monitor-watchdog-escalated"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  assert_kept_idle "$home" 'directory clear-pending'
  stop_owner
  [ -d "$home/state/.monitor-watchdog-clear-pending" ] \
    || fail "directory clear-pending was removed"

  home=$(make_case budget-clear-pending-mismatch)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'at=%s\nreason=exhausted\n' "$t0" > "$home/state/.monitor-watchdog-escalated"
  printf 'marker=0:0:0:0:0:0\nretry_at=%s\n' "$t0" > "$home/state/.monitor-watchdog-clear-pending"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  assert_kept_idle "$home" 'mismatched clear-pending'
  stop_owner

  home=$(make_case budget-clear-pending-dup)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'at=%s\nreason=exhausted\n' "$t0" > "$home/state/.monitor-watchdog-escalated"
  fp=$(marker_fp "$home/state/.monitor-watchdog-escalated")
  printf 'marker=%s\nretry_at=%s\nretry_at=1\n' "$fp" "$t0" > "$home/state/.monitor-watchdog-clear-pending"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  assert_kept_idle "$home" 'duplicate-key clear-pending'
  stop_owner

  home=$(make_case budget-clear-pending-zero-retry)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'at=%s\nreason=exhausted\n' "$t0" > "$home/state/.monitor-watchdog-escalated"
  fp=$(marker_fp "$home/state/.monitor-watchdog-escalated")
  printf 'marker=%s\nretry_at=0\n' "$fp" > "$home/state/.monitor-watchdog-clear-pending"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  assert_kept_idle "$home" 'zero-retry clear-pending'
  stop_owner

  home=$(make_case budget-clear-pending-blank-pad)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'at=%s\nreason=exhausted\n' "$t0" > "$home/state/.monitor-watchdog-escalated"
  fp=$(marker_fp "$home/state/.monitor-watchdog-escalated")
  printf '\nmarker=%s\nretry_at=%s\n' "$fp" "$t0" > "$home/state/.monitor-watchdog-clear-pending"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  assert_kept_idle "$home" 'blank-padded clear-pending'
  stop_owner

  home=$(make_case budget-clear-pending-symlink-marker)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'at=%s\nreason=exhausted\n' "$t0" > "$home/state/real-escalated"
  ln -s "$home/state/real-escalated" "$home/state/.monitor-watchdog-escalated"
  fp=$(marker_fp "$home/state/real-escalated")
  printf 'marker=%s\nretry_at=%s\n' "$fp" "$t0" > "$home/state/.monitor-watchdog-clear-pending"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  assert_kept_idle "$home" 'symlink escalated marker'
  stop_owner

  pass 'relaunch after failed clearance preserves schedule, pages subsequent exhaustion cleanly, and fails closed on invalid pending state'
}

test_budget_relaunch_after_failed_cleared_no_rearm_loop() {
  local home arm extra_arm marker pending exhaust_pending old_marker pid lines cleared_n pages got cleared_at page_at t0 dt
  t0=1800000000
  home=$(make_case budget-cleared-relaunch-loop)
  mkdir -p "$home/config"
  enable_restart_budget "$home"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  marker="$home/state/.monitor-watchdog-escalated"
  pending="$home/state/.monitor-watchdog-clear-pending"
  exhaust_pending="$home/state/.monitor-watchdog-exhaust-pending"

  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  wait_grep "$home/escalate.log" 'state=budget-exhausted' \
    || fail "first exhaustion did not page: $(cat "$home/escalate.log") $(cat "$home/watchdog.out")"
  for _ in $(seq 1 80); do
    [ -f "$marker" ] && break
    sleep 0.1
  done
  [ -f "$marker" ] || fail "first exhaustion left no marker"
  stop_owner
  old_marker=$(cat "$marker")
  rm -f -- "$home/state/attempts"
  : > "$home/watchdog.out"

  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 \
    FM_GUARD_GRACE=10 FM_ARM_CONFIRM_TIMEOUT=30 \
    bash "$ROOT/bin/fm-watch-arm.sh" >/dev/null 2>&1 &
  extra_arm=$!
  pid=$(wait_healthy "$home") \
    || fail "independent arm did not start a watcher"
  FM_NOW=$((t0 + 10)) FM_BUDGET_REPORT_FAIL=cleared start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'could not close restart-budget incident' \
    || fail "failed cleared report was silent: $(cat "$home/watchdog.out")"
  for _ in $(seq 1 50); do
    [ ! -f "$home/state/.monitor-watchdog-budget" ] && [ -f "$pending" ] && break
    sleep 0.1
  done
  stop_owner
  kill -TERM "$extra_arm" "$pid" 2>/dev/null || true
  wait "$extra_arm" 2>/dev/null || true
  for _ in $(seq 1 50); do
    [ -z "$(healthy_pid "$home" 2>/dev/null || true)" ] && break
    sleep 0.1
  done

  # Climb the full 15 30 60 120 240 schedule (6 arms total) and defer exhaustion.
  rm -f -- "$home/state/attempts"
  : > "$home/watchdog.out"
  FM_NOW=$((t0 + 40)) FM_BUDGET_REPORT_FAIL=cleared start_budget_owner "$home" "$arm"
  for _ in $(seq 1 200); do
    [ "$(budget_count "$home")" = 5 ] && [ "$(cat "$home/state/attempts" 2>/dev/null || echo 0)" -ge 6 ] \
      && [ -f "$exhaust_pending" ] && break
    sleep 0.1
  done
  sleep 1
  stop_owner
  got=$(cat "$home/state/attempts" 2>/dev/null || echo 0)
  [ "$got" -eq 6 ] \
    || fail "initial climb did not stop at 6 attempts: got=$got out=$(cat "$home/watchdog.out")"
  lines=$(grep 'restart backoff ' "$home/watchdog.out" | sed -n 's/.*restart backoff \([0-9][0-9]*\)s/\1/p')
  [ "$(printf '%s\n' "$lines" | tr '\n' ' ' | sed 's/ $//')" = '15 30 60 120 240' ] \
    || fail "initial climb schedule was not 15 30 60 120 240: $(printf '%s' "$lines" | tr '\n' ',')"
  [ -f "$exhaust_pending" ] && [ ! -L "$exhaust_pending" ] \
    || fail "deferred exhaustion did not persist exhaust-pending"

  # Repeated relaunches inside the throttle window must never re-arm.
  for dt in 45 50 55; do
    : > "$home/watchdog.out"
    FM_NOW=$((t0 + dt)) FM_BUDGET_REPORT_FAIL=cleared start_budget_owner "$home" "$arm"
    wait_grep "$home/watchdog.out" 'exhaustion deferred until clearance' \
      || fail "relaunch at t0+$dt did not enter throttled deferral: $(cat "$home/watchdog.out")"
    sleep 1
    stop_owner
    got=$(cat "$home/state/attempts" 2>/dev/null || echo 0)
    [ "$got" -eq 6 ] \
      || fail "relaunch at t0+$dt looped and re-armed: attempts=$got out=$(cat "$home/watchdog.out")"
    cleared_n=$(grep -c 'escalate cleared' "$home/watchdog.out" 2>/dev/null || true)
    [ "${cleared_n:-0}" -eq 0 ] \
      || fail "relaunch at t0+$dt retried cleared inside throttle window: count=$cleared_n out=$(cat "$home/watchdog.out")"
    pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
    [ "${pages:-0}" -eq 1 ] \
      || fail "relaunch at t0+$dt paged prematurely: pages=$pages log=$(cat "$home/escalate.log")"
    [ -f "$marker" ] && [ "$(cat "$marker")" = "$old_marker" ] \
      || fail "relaunch at t0+$dt altered the old marker"
  done

  # After the 60s window elapses with cleared still failing, retry cleared once
  # without re-arming and persist the updated retry timestamp.
  : > "$home/watchdog.out"
  FM_NOW=$((t0 + 70)) FM_BUDGET_REPORT_FAIL=cleared start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'could not close restart-budget incident' \
    || fail "relaunch at t0+70 did not retry cleared: $(cat "$home/watchdog.out")"
  sleep 2
  stop_owner
  got=$(cat "$home/state/attempts" 2>/dev/null || echo 0)
  [ "$got" -eq 6 ] \
    || fail "relaunch at t0+70 re-armed: attempts=$got out=$(cat "$home/watchdog.out")"
  cleared_n=$(grep -c 'escalate cleared' "$home/watchdog.out" 2>/dev/null || true)
  [ "${cleared_n:-0}" -eq 1 ] \
    || fail "expected one cleared retry at t0+70, got $cleared_n out=$(cat "$home/watchdog.out")"

  # A relaunch inside the updated 60s window stays throttled and does not re-arm
  # even once cleared would succeed.
  : > "$home/state/.budget-cleared-ok"
  : > "$home/watchdog.out"
  FM_NOW=$((t0 + 100)) FM_BUDGET_REPORT_FAIL=cleared start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'exhaustion deferred until clearance' \
    || fail "relaunch at t0+100 did not enter throttled deferral: $(cat "$home/watchdog.out")"
  sleep 1
  stop_owner
  got=$(cat "$home/state/attempts" 2>/dev/null || echo 0)
  [ "$got" -eq 6 ] \
    || fail "relaunch at t0+100 re-armed: attempts=$got out=$(cat "$home/watchdog.out")"
  cleared_n=$(grep -c 'escalate cleared' "$home/watchdog.out" 2>/dev/null || true)
  [ "${cleared_n:-0}" -eq 0 ] \
    || fail "relaunch at t0+100 bypassed updated retry bound: count=$cleared_n out=$(cat "$home/watchdog.out")"
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "${pages:-0}" -eq 1 ] \
    || fail "relaunch at t0+100 paged inside retry bound: pages=$pages"

  # Once the updated retry bound elapses, relaunch closes e1 and pages e2
  # without any extra arm.
  : > "$home/watchdog.out"
  FM_NOW=$((t0 + 130)) FM_BUDGET_REPORT_FAIL=cleared start_budget_owner "$home" "$arm"
  for _ in $(seq 1 150); do
    pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
    [ "${pages:-0}" -ge 2 ] && break
    sleep 0.1
  done
  for _ in $(seq 1 50); do
    [ -f "$marker" ] && [ "$(cat "$marker")" != "$old_marker" ] \
      && [ ! -f "$pending" ] && [ ! -f "$exhaust_pending" ] && break
    sleep 0.1
  done
  stop_owner
  got=$(cat "$home/state/attempts" 2>/dev/null || echo 0)
  [ "$got" -eq 6 ] \
    || fail "final closure relaunch re-armed: attempts=$got out=$(cat "$home/watchdog.out")"
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "${pages:-0}" -eq 2 ] \
    || fail "final closure relaunch pages=$pages log=$(cat "$home/escalate.log") out=$(cat "$home/watchdog.out")"
  [ ! -f "$pending" ] && [ ! -f "$exhaust_pending" ] \
    || fail "final closure left pending state behind"
  cleared_at=$(grep -n 'escalate cleared rc=0' "$home/watchdog.out" | head -n 1 | cut -d: -f1)
  page_at=$(grep -n 'escalate budget-exhausted rc=0' "$home/watchdog.out" | head -n 1 | cut -d: -f1)
  [ -n "$cleared_at" ] && [ -n "$page_at" ] && [ "$cleared_at" -lt "$page_at" ] \
    || fail "closure did not precede e2 page: cleared=$cleared_at page=$page_at out=$(cat "$home/watchdog.out")"

  # A further relaunch after e2 stays idle with zero additional arms.
  : > "$home/watchdog.out"
  FM_NOW=$((t0 + 135)) start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'idling until' \
    || fail "post-e2 relaunch did not idle: $(cat "$home/watchdog.out")"
  sleep 1
  stop_owner
  got=$(cat "$home/state/attempts" 2>/dev/null || echo 0)
  [ "$got" -eq 6 ] \
    || fail "post-e2 relaunch re-armed: attempts=$got out=$(cat "$home/watchdog.out")"
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "${pages:-0}" -eq 2 ] \
    || fail "post-e2 relaunch paged again: pages=$pages log=$(cat "$home/escalate.log")"
  pass 'repeated relaunches after failed clearance enforce the 15/30/60/120/240 stop invariant with no re-arm loop'
}

test_budget_exhaust_pending_persists_across_restart_and_fails_closed() {
  local home arm extra_arm marker pending exhaust_pending old_marker pid pages got before n fp t0 cleared_at page_at mode
  t0=1800000000

  # Part 1: Pending exhaustion with an existing escalated marker survives
  # restart even if clear-pending is absent (e.g. single-process recovery ->
  # re-exhaust -> restart).
  home=$(make_case budget-exhaust-pending-marker)
  mkdir -p "$home/config"
  enable_restart_budget "$home"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  marker="$home/state/.monitor-watchdog-escalated"
  pending="$home/state/.monitor-watchdog-clear-pending"
  exhaust_pending="$home/state/.monitor-watchdog-exhaust-pending"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  wait_grep "$home/escalate.log" 'state=budget-exhausted' \
    || fail "part1 first exhaustion did not page: $(cat "$home/escalate.log")"
  for _ in $(seq 1 80); do
    [ -f "$marker" ] && break
    sleep 0.1
  done
  [ -f "$marker" ] || fail "part1 first exhaustion left no marker"
  stop_owner
  old_marker=$(cat "$marker")
  rm -f -- "$home/state/attempts"
  : > "$home/watchdog.out"

  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 \
    FM_GUARD_GRACE=10 FM_ARM_CONFIRM_TIMEOUT=30 \
    bash "$ROOT/bin/fm-watch-arm.sh" >/dev/null 2>&1 &
  extra_arm=$!
  pid=$(wait_healthy "$home") \
    || fail "part1 independent arm did not start a watcher"
  FM_NOW=$((t0 + 10)) FM_BUDGET_REPORT_FAIL=cleared start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'could not close restart-budget incident' \
    || fail "part1 failed cleared report was silent: $(cat "$home/watchdog.out")"
  for _ in $(seq 1 50); do
    [ ! -f "$home/state/.monitor-watchdog-budget" ] && break
    sleep 0.1
  done
  kill -TERM "$extra_arm" "$pid" 2>/dev/null || true
  wait "$extra_arm" 2>/dev/null || true
  for _ in $(seq 1 50); do
    [ -z "$(healthy_pid "$home" 2>/dev/null || true)" ] && break
    sleep 0.1
  done
  for _ in $(seq 1 200); do
    [ "$(budget_count "$home")" = 5 ] && [ -f "$exhaust_pending" ] && break
    sleep 0.1
  done
  stop_owner
  [ -f "$exhaust_pending" ] && [ ! -L "$exhaust_pending" ] \
    || fail "part1 pending exhaustion was not persisted: out=$(cat "$home/watchdog.out")"
  got=$(cat "$home/state/attempts" 2>/dev/null || echo 0)
  rm -f -- "$pending"
  : > "$home/state/.budget-cleared-ok"
  : > "$home/watchdog.out"
  FM_NOW=$((t0 + 70)) FM_BUDGET_REPORT_FAIL=cleared start_budget_owner "$home" "$arm"
  for _ in $(seq 1 150); do
    pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
    [ "${pages:-0}" -ge 2 ] && break
    sleep 0.1
  done
  for _ in $(seq 1 50); do
    [ -f "$marker" ] && [ "$(cat "$marker")" != "$old_marker" ] && [ ! -f "$exhaust_pending" ] && break
    sleep 0.1
  done
  stop_owner
  [ "$(cat "$home/state/attempts" 2>/dev/null || echo 0)" -eq "$got" ] \
    || fail "part1 restart re-armed while pending exhaustion was active: before=$got after=$(cat "$home/state/attempts" 2>/dev/null || echo 0)"
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "${pages:-0}" -eq 2 ] \
    || fail "part1 restart lost pending exhaustion page: pages=$pages log=$(cat "$home/escalate.log") out=$(cat "$home/watchdog.out")"
  [ ! -f "$exhaust_pending" ] || fail "part1 restart left exhaust-pending behind"
  grep -q 'state=cleared.*episode=e1' "$home/escalate.log" \
    || fail "part1 restart did not close e1: $(cat "$home/escalate.log")"
  grep -q 'state=budget-exhausted.*episode=e2' "$home/escalate.log" \
    || fail "part1 restart did not open e2: $(cat "$home/escalate.log")"

  # Part 1b: Crash/TERM right after removing the old escalated marker (leaving
  # budget count=5 and an fp-bearing exhaust-pending file) must still complete
  # closure, page e2, write a fresh marker, and keep attempts unchanged.
  home=$(make_case budget-exhaust-pending-post-marker-rm)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  marker="$home/state/.monitor-watchdog-escalated"
  exhaust_pending="$home/state/.monitor-watchdog-exhaust-pending"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  wait_grep "$home/escalate.log" 'state=budget-exhausted' \
    || fail "part1b first exhaustion did not page: $(cat "$home/escalate.log")"
  for _ in $(seq 1 80); do
    [ -f "$marker" ] && break
    sleep 0.1
  done
  [ -f "$marker" ] || fail "part1b first exhaustion left no marker"
  stop_owner
  fp=$(marker_fp "$marker")
  rm -f -- "$marker"
  printf 'count=5\nwindow_start=%s\n' "$((t0 + 40))" > "$home/state/.monitor-watchdog-budget"
  printf 'reason=exhausted\nmarker=%s\nretry_at=%s\n' "$fp" "$((t0 + 10))" > "$exhaust_pending"
  printf '6\n' > "$home/state/attempts"
  : > "$home/watchdog.out"
  FM_NOW=$((t0 + 70)) start_budget_owner "$home" "$arm"
  for _ in $(seq 1 150); do
    pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
    [ "${pages:-0}" -ge 2 ] && break
    sleep 0.1
  done
  for _ in $(seq 1 50); do
    [ -f "$marker" ] && [ ! -f "$exhaust_pending" ] && break
    sleep 0.1
  done
  stop_owner
  [ "$(cat "$home/state/attempts" 2>/dev/null || echo 0)" -eq 6 ] \
    || fail "part1b post-marker-rm relaunch re-armed: attempts=$(cat "$home/state/attempts" 2>/dev/null || echo 0)"
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "${pages:-0}" -eq 2 ] \
    || fail "part1b post-marker-rm relaunch did not page e2: pages=$pages log=$(cat "$home/escalate.log") out=$(cat "$home/watchdog.out")"
  [ -f "$marker" ] || fail "part1b post-marker-rm relaunch did not write fresh marker"
  grep -q '^reason=exhausted$' "$marker" \
    || fail "part1b marker missing reason: $(cat "$marker")"
  [ ! -f "$exhaust_pending" ] || fail "part1b left exhaust-pending behind"
  cleared_at=$(grep -n 'escalate cleared rc=0' "$home/watchdog.out" | head -n 1 | cut -d: -f1)
  page_at=$(grep -n 'escalate budget-exhausted rc=0' "$home/watchdog.out" | head -n 1 | cut -d: -f1)
  [ -n "$cleared_at" ] && [ -n "$page_at" ] && [ "$cleared_at" -lt "$page_at" ] \
    || fail "part1b closure did not precede e2 page: cleared=$cleared_at page=$page_at out=$(cat "$home/watchdog.out")"

  # Part 2: Pending exhaustion with NO escalated marker (after a persist-hold
  # followed by failed hold cleared) survives restart and pages e2 after closure.
  home=$(make_case budget-exhaust-pending-hold)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  : > "$home/state/.budget-save-fail"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  marker="$home/state/.monitor-watchdog-escalated"
  exhaust_pending="$home/state/.monitor-watchdog-exhaust-pending"
  FM_NOW=$t0 FM_BUDGET_REPORT_FAIL=cleared start_budget_owner "$home" "$arm"
  wait_grep "$home/escalate.log" 'state=budget-exhausted' \
    || fail "part2 persist-hold did not page: $(cat "$home/escalate.log") $(cat "$home/watchdog.out")"
  before=$(grep -c 'escalate cleared' "$home/watchdog.out" 2>/dev/null || true)
  before=${before:-0}
  rm -f -- "$home/state/.budget-save-fail"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 \
    FM_GUARD_GRACE=10 FM_ARM_CONFIRM_TIMEOUT=30 \
    bash "$ROOT/bin/fm-watch-arm.sh" >/dev/null 2>&1 &
  extra_arm=$!
  pid=$(wait_healthy "$home") \
    || fail "part2 independent arm did not start a watcher"
  for _ in $(seq 1 80); do
    n=$(grep -c 'escalate cleared' "$home/watchdog.out" 2>/dev/null || true)
    [ "${n:-0}" -gt "$before" ] && break
    sleep 0.1
  done
  kill -TERM "$extra_arm" "$pid" 2>/dev/null || true
  wait "$extra_arm" 2>/dev/null || true
  for _ in $(seq 1 50); do
    [ -z "$(healthy_pid "$home" 2>/dev/null || true)" ] && break
    sleep 0.1
  done
  for _ in $(seq 1 200); do
    [ "$(budget_count "$home")" = 5 ] && [ -f "$exhaust_pending" ] && break
    sleep 0.1
  done
  stop_owner
  [ ! -f "$marker" ] || fail "part2 unexpectedly wrote escalated marker before closure"
  [ -f "$exhaust_pending" ] && [ ! -L "$exhaust_pending" ] \
    || fail "part2 did not persist markerless exhaust-pending: out=$(cat "$home/watchdog.out")"
  grep -q '^marker=none$' "$exhaust_pending" \
    || fail "part2 markerless exhaust-pending did not record marker=none: $(cat "$exhaust_pending")"
  got=$(cat "$home/state/attempts" 2>/dev/null || echo 0)

  # Inside the 60s throttle window, restart must stay throttled and not re-arm.
  : > "$home/state/.budget-cleared-ok"
  : > "$home/watchdog.out"
  FM_NOW=$((t0 + 30)) FM_BUDGET_REPORT_FAIL=cleared start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'exhaustion deferred until clearance' \
    || fail "part2 throttled restart did not enter deferral: $(cat "$home/watchdog.out")"
  sleep 1
  stop_owner
  [ "$(cat "$home/state/attempts" 2>/dev/null || echo 0)" -eq "$got" ] \
    || fail "part2 throttled restart re-armed: before=$got after=$(cat "$home/state/attempts" 2>/dev/null || echo 0)"
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "${pages:-0}" -eq 1 ] \
    || fail "part2 throttled restart paged early: pages=$pages log=$(cat "$home/escalate.log")"

  # After the 60s window elapses, restart closes e1 and pages e2 with zero extra arms.
  : > "$home/watchdog.out"
  FM_NOW=$((t0 + 60)) FM_BUDGET_REPORT_FAIL=cleared start_budget_owner "$home" "$arm"
  for _ in $(seq 1 150); do
    pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
    [ "${pages:-0}" -ge 2 ] && break
    sleep 0.1
  done
  for _ in $(seq 1 50); do
    [ -f "$marker" ] && [ ! -f "$exhaust_pending" ] && break
    sleep 0.1
  done
  stop_owner
  [ "$(cat "$home/state/attempts" 2>/dev/null || echo 0)" -eq "$got" ] \
    || fail "part2 closure restart re-armed: before=$got after=$(cat "$home/state/attempts" 2>/dev/null || echo 0)"
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "${pages:-0}" -eq 2 ] \
    || fail "part2 closure restart lost e2 page: pages=$pages log=$(cat "$home/escalate.log") out=$(cat "$home/watchdog.out")"
  [ -f "$marker" ] \
    || fail "part2 closure restart did not write marker"
  grep -q '^reason=exhausted$' "$marker" \
    || fail "part2 closure restart marker missing reason: $(cat "$marker" 2>/dev/null)"
  [ ! -f "$exhaust_pending" ] || fail "part2 closure restart left exhaust-pending behind"
  cleared_at=$(grep -n 'escalate cleared rc=0' "$home/watchdog.out" | head -n 1 | cut -d: -f1)
  page_at=$(grep -n 'escalate budget-exhausted rc=0' "$home/watchdog.out" | head -n 1 | cut -d: -f1)
  [ -n "$cleared_at" ] && [ -n "$page_at" ] && [ "$cleared_at" -lt "$page_at" ] \
    || fail "part2 closure did not precede e2 page: cleared=$cleared_at page=$page_at out=$(cat "$home/watchdog.out")"

  # Part 3: Manual hand-clear (removing both budget and escalated) cleans up
  # well-formed or corrupt non-directory exhaust-pending on restart and resumes
  # arming; window expiry also clears corrupt non-directory exhaust-pending; a
  # directory at exhaust-pending is never removed and stays fail-closed.
  home=$(make_case budget-exhaust-pending-hand-clear)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'reason=exhausted\nmarker=1:2:3:4:5:6\nretry_at=%s\n' "$t0" > "$home/state/.monitor-watchdog-exhaust-pending"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  wait_attempts "$home" 1 \
    || fail "manual hand-clear left exhaust-pending blocking arming: $(cat "$home/watchdog.out")"
  stop_owner
  [ ! -f "$home/state/.monitor-watchdog-exhaust-pending" ] \
    || fail "manual hand-clear did not remove stale exhaust-pending"

  home=$(make_case budget-exhaust-pending-hand-clear-corrupt)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'not-valid\n' > "$home/state/.monitor-watchdog-exhaust-pending"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  wait_attempts "$home" 1 \
    || fail "manual hand-clear left corrupt exhaust-pending blocking arming: $(cat "$home/watchdog.out")"
  stop_owner
  [ ! -f "$home/state/.monitor-watchdog-exhaust-pending" ] \
    || fail "manual hand-clear did not remove corrupt exhaust-pending"

  home=$(make_case budget-exhaust-pending-corrupt-expire)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'at=%s\nreason=exhausted\n' "$((t0 - 7200))" > "$home/state/.monitor-watchdog-escalated"
  printf 'not-valid\n' > "$home/state/.monitor-watchdog-exhaust-pending"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  wait_attempts "$home" 1 \
    || fail "expired marker did not clear corrupt exhaust-pending: $(cat "$home/watchdog.out")"
  stop_owner
  [ ! -f "$home/state/.monitor-watchdog-exhaust-pending" ] \
    || fail "window expiry left corrupt exhaust-pending behind"

  # MEDIUM-1(a): corrupt budget + expired marker + corrupt exhaust-pending expires.
  home=$(make_case budget-exhaust-pending-corrupt-budget-expire)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'not-a-budget\n' > "$home/state/.monitor-watchdog-budget"
  printf 'at=%s\nreason=exhausted\n' "$((t0 - 7200))" > "$home/state/.monitor-watchdog-escalated"
  printf 'not-valid\n' > "$home/state/.monitor-watchdog-exhaust-pending"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  wait_attempts "$home" 1 \
    || fail "expired marker with corrupt budget did not clear corrupt exhaust-pending: $(cat "$home/watchdog.out")"
  stop_owner
  [ ! -f "$home/state/.monitor-watchdog-exhaust-pending" ] \
    || fail "corrupt-budget expiry left corrupt exhaust-pending behind"

  # MEDIUM-1(c): corrupt budget + no marker + corrupt exhaust-pending pages corrupt.
  home=$(make_case budget-exhaust-pending-corrupt-budget-no-marker)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'not-a-budget\n' > "$home/state/.monitor-watchdog-budget"
  printf 'not-valid\n' > "$home/state/.monitor-watchdog-exhaust-pending"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  wait_grep "$home/escalate.log" 'state=budget-exhausted' \
    || fail "corrupt budget with no marker and corrupt exhaust-pending did not page: $(cat "$home/watchdog.out")"
  for _ in $(seq 1 80); do
    [ -f "$home/state/.monitor-watchdog-escalated" ] && [ ! -f "$home/state/.monitor-watchdog-exhaust-pending" ] && break
    sleep 0.1
  done
  stop_owner
  [ ! -f "$home/state/attempts" ] \
    || fail "corrupt budget with corrupt exhaust-pending armed: $(cat "$home/state/attempts")"
  grep -q '^reason=corrupt$' "$home/state/.monitor-watchdog-escalated" \
    || fail "corrupt budget fallback did not write reason=corrupt marker"
  [ ! -f "$home/state/.monitor-watchdog-exhaust-pending" ] \
    || fail "corrupt budget fallback left corrupt exhaust-pending behind"

  # LOW-3: symlink pointing at a directory is removed on hand-clear without
  # touching the target directory.
  home=$(make_case budget-exhaust-pending-symlink-dir)
  mkdir -p "$home/config" "$home/state" "$home/real-dir"
  enable_restart_budget "$home"
  ln -s "$home/real-dir" "$home/state/.monitor-watchdog-exhaust-pending"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  wait_attempts "$home" 1 \
    || fail "hand-clear did not remove symlink-to-directory exhaust-pending: $(cat "$home/watchdog.out")"
  stop_owner
  [ ! -L "$home/state/.monitor-watchdog-exhaust-pending" ] \
    || fail "hand-clear left symlink-to-directory exhaust-pending behind"
  [ -d "$home/real-dir" ] \
    || fail "hand-clear removed target directory of symlink"

  # LOW-4: max-merge of retry_at between exhaust-pending (t0) and clear-pending
  # (t0+70) must honor t0+70 and stay throttled at t0+100.
  home=$(make_case budget-exhaust-pending-retry-max)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'at=%s\nreason=exhausted\n' "$t0" > "$home/state/.monitor-watchdog-escalated"
  fp=$(marker_fp "$home/state/.monitor-watchdog-escalated")
  printf 'count=5\nwindow_start=%s\n' "$((t0 + 40))" > "$home/state/.monitor-watchdog-budget"
  printf 'reason=exhausted\nmarker=%s\nretry_at=%s\n' "$fp" "$t0" > "$home/state/.monitor-watchdog-exhaust-pending"
  printf 'marker=%s\nretry_at=%s\n' "$fp" "$((t0 + 70))" > "$home/state/.monitor-watchdog-clear-pending"
  : > "$home/state/.budget-cleared-ok"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  FM_NOW=$((t0 + 100)) FM_BUDGET_REPORT_FAIL=cleared start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'exhaustion deferred until clearance' \
    || fail "retry max-merge did not stay deferred at t0+100: $(cat "$home/watchdog.out")"
  sleep 1
  stop_owner
  [ ! -f "$home/state/attempts" ] \
    || fail "retry max-merge re-armed: $(cat "$home/state/attempts")"
  grep -q 'escalate cleared' "$home/watchdog.out" \
    && fail "retry max-merge ignored newer clear-pending retry_at: $(cat "$home/watchdog.out")"

  # LOW-4: persisted reason=corrupt survives restart and pages corrupt after closure.
  home=$(make_case budget-exhaust-pending-corrupt-relaunch)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  marker="$home/state/.monitor-watchdog-escalated"
  exhaust_pending="$home/state/.monitor-watchdog-exhaust-pending"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  wait_grep "$home/escalate.log" 'state=budget-exhausted' \
    || fail "corrupt relaunch first exhaustion did not page"
  for _ in $(seq 1 80); do
    [ -f "$marker" ] && break
    sleep 0.1
  done
  [ -f "$marker" ] || fail "corrupt relaunch first exhaustion left no marker"
  stop_owner
  old_marker=$(cat "$marker")
  fp=$(marker_fp "$marker")
  rm -f -- "$home/state/attempts"
  printf 'not-a-budget\n' > "$home/state/.monitor-watchdog-budget"
  printf 'reason=corrupt\nmarker=%s\nretry_at=%s\n' "$fp" "$((t0 + 10))" > "$exhaust_pending"
  : > "$home/watchdog.out"
  FM_NOW=$((t0 + 40)) FM_BUDGET_REPORT_FAIL=cleared start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'exhaustion deferred until clearance' \
    || fail "corrupt exhaust-pending did not stay deferred at t0+40: $(cat "$home/watchdog.out")"
  sleep 1
  stop_owner
  [ ! -f "$home/state/attempts" ] \
    || fail "corrupt exhaust-pending relaunch armed at t0+40"
  : > "$home/state/.budget-cleared-ok"
  : > "$home/watchdog.out"
  FM_NOW=$((t0 + 70)) FM_BUDGET_REPORT_FAIL=cleared start_budget_owner "$home" "$arm"
  for _ in $(seq 1 150); do
    pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
    [ "${pages:-0}" -ge 2 ] && break
    sleep 0.1
  done
  for _ in $(seq 1 50); do
    [ -f "$marker" ] && [ "$(cat "$marker")" != "$old_marker" ] && [ ! -f "$exhaust_pending" ] && break
    sleep 0.1
  done
  stop_owner
  [ ! -f "$home/state/attempts" ] \
    || fail "corrupt exhaust-pending closure armed"
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "${pages:-0}" -eq 2 ] \
    || fail "corrupt exhaust-pending relaunch did not page e2: pages=$pages log=$(cat "$home/escalate.log")"
  grep -q '^reason=corrupt$' "$marker" \
    || fail "corrupt exhaust-pending relaunch marker missing reason=corrupt: $(cat "$marker")"
  [ ! -f "$exhaust_pending" ] \
    || fail "corrupt exhaust-pending relaunch left exhaust-pending behind"

  # MEDIUM-2: valid persisted reason=corrupt exhaust-pending with a corrupt
  # budget and an expired marker expires cleanly even while cleared keeps failing.
  home=$(make_case budget-exhaust-pending-valid-corrupt-expire)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'not-a-budget\n' > "$home/state/.monitor-watchdog-budget"
  printf 'at=%s\nreason=exhausted\n' "$((t0 - 7200))" > "$home/state/.monitor-watchdog-escalated"
  fp=$(marker_fp "$home/state/.monitor-watchdog-escalated")
  printf 'reason=corrupt\nmarker=%s\nretry_at=%s\n' "$fp" "$((t0 - 10))" > "$home/state/.monitor-watchdog-exhaust-pending"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  FM_NOW=$t0 FM_BUDGET_REPORT_FAIL=cleared start_budget_owner "$home" "$arm"
  wait_attempts "$home" 1 \
    || fail "valid corrupt exhaust-pending did not expire on elapsed marker: $(cat "$home/watchdog.out")"
  stop_owner
  [ ! -f "$home/state/.monitor-watchdog-exhaust-pending" ] \
    || fail "valid corrupt exhaust-pending expiry left exhaust-pending behind"

  # LOW-5: expired symlinked marker expires safely (unlinks symlink without
  # touching target) with both valid and corrupt exhaust-pending files.
  for mode in valid corrupt; do
    home=$(make_case "budget-exhaust-pending-symlink-marker-expire-$mode")
    mkdir -p "$home/config" "$home/state"
    enable_restart_budget "$home"
    printf 'at=%s\nreason=exhausted\n' "$((t0 - 7200))" > "$home/state/real-escalated"
    ln -s "$home/state/real-escalated" "$home/state/.monitor-watchdog-escalated"
    if [ "$mode" = valid ]; then
      fp=$(marker_fp "$home/state/.monitor-watchdog-escalated")
      printf 'reason=exhausted\nmarker=%s\nretry_at=%s\n' "$fp" "$((t0 - 10))" > "$home/state/.monitor-watchdog-exhaust-pending"
    else
      printf 'not-valid\n' > "$home/state/.monitor-watchdog-exhaust-pending"
    fi
    arm="$home/failing-arm.sh"
    install_counting_arm "$arm"
    FM_NOW=$t0 start_budget_owner "$home" "$arm"
    wait_attempts "$home" 1 \
      || fail "expired symlinked marker ($mode exhaust-pending) did not arm: $(cat "$home/watchdog.out")"
    stop_owner
    [ ! -L "$home/state/.monitor-watchdog-escalated" ] \
      || fail "expired symlinked marker ($mode) kept symlink"
    [ -f "$home/state/real-escalated" ] \
      || fail "expired symlinked marker ($mode) removed target file"
    [ ! -f "$home/state/.monitor-watchdog-exhaust-pending" ] \
      || fail "expired symlinked marker ($mode) kept exhaust-pending"
  done

  home=$(make_case budget-exhaust-pending-dir-only)
  mkdir -p "$home/config" "$home/state/.monitor-watchdog-exhaust-pending"
  enable_restart_budget "$home"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  FM_NOW=$t0 start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'invalid directory state/.monitor-watchdog-exhaust-pending' \
    || fail "directory-only exhaust-pending did not log clear hint: $(cat "$home/watchdog.out")"
  sleep 1
  stop_owner
  [ -d "$home/state/.monitor-watchdog-exhaust-pending" ] \
    || fail "directory-only exhaust-pending was removed"
  [ ! -f "$home/state/attempts" ] \
    || fail "directory-only exhaust-pending armed: $(cat "$home/state/attempts")"

  # Part 4: Discriminating fail-closed checks on invalid exhaust-pending state.
  # Each marker fixture also carries a valid clear-pending file so merely
  # ignoring an invalid exhaust-pending would re-arm instead of failing closed.
  assert_exhaust_pending_fail_closed() {
    local why=$1
    FM_NOW=$((t0 + 100)) start_budget_owner "$home" "$arm"
    assert_kept_idle "$home" "$why"
    sleep 1
    stop_owner
    pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
    [ "${pages:-0}" -eq 0 ] \
      || fail "$why paged unexpectedly: pages=$pages log=$(cat "$home/escalate.log")"
    grep -q 'state=cleared' "$home/escalate.log" 2>/dev/null \
      && fail "$why sent cleared unexpectedly: $(cat "$home/escalate.log")"
  }

  setup_fail_closed_exhaust_case() {
    local name=$1
    home=$(make_case "$name")
    mkdir -p "$home/config" "$home/state"
    enable_restart_budget "$home"
    printf 'at=%s\nreason=exhausted\n' "$t0" > "$home/state/.monitor-watchdog-escalated"
    fp=$(marker_fp "$home/state/.monitor-watchdog-escalated")
    printf 'marker=%s\nretry_at=%s\n' "$fp" "$t0" > "$home/state/.monitor-watchdog-clear-pending"
    arm="$home/failing-arm.sh"
    install_counting_arm "$arm"
    : > "$home/escalate.log"
  }

  setup_fail_closed_exhaust_case budget-exhaust-pending-corrupt
  printf 'not-valid\n' > "$home/state/.monitor-watchdog-exhaust-pending"
  assert_exhaust_pending_fail_closed 'corrupt exhaust-pending with valid clear-pending'

  setup_fail_closed_exhaust_case budget-exhaust-pending-symlink
  printf 'reason=exhausted\nmarker=%s\nretry_at=%s\n' "$fp" "$t0" > "$home/state/real-exhaust-pending"
  ln -s "$home/state/real-exhaust-pending" "$home/state/.monitor-watchdog-exhaust-pending"
  assert_exhaust_pending_fail_closed 'symlink exhaust-pending with valid clear-pending'

  setup_fail_closed_exhaust_case budget-exhaust-pending-dir
  mkdir -p "$home/state/.monitor-watchdog-exhaust-pending"
  assert_exhaust_pending_fail_closed 'directory exhaust-pending with valid clear-pending'
  [ -d "$home/state/.monitor-watchdog-exhaust-pending" ] \
    || fail "directory exhaust-pending was removed"
  grep -q 'directory state/.monitor-watchdog-exhaust-pending' "$home/watchdog.out" \
    || fail "directory exhaust-pending idle note omitted directory hint: $(cat "$home/watchdog.out")"

  setup_fail_closed_exhaust_case budget-exhaust-pending-mismatch
  printf 'reason=exhausted\nmarker=0:0:0:0:0:0\nretry_at=%s\n' "$t0" > "$home/state/.monitor-watchdog-exhaust-pending"
  assert_exhaust_pending_fail_closed 'mismatched exhaust-pending with valid clear-pending'

  setup_fail_closed_exhaust_case budget-exhaust-pending-none-with-marker
  printf 'reason=exhausted\nmarker=none\nretry_at=%s\n' "$t0" > "$home/state/.monitor-watchdog-exhaust-pending"
  assert_exhaust_pending_fail_closed 'marker=none exhaust-pending with marker present'

  setup_fail_closed_exhaust_case budget-exhaust-pending-dup
  printf 'reason=exhausted\nmarker=%s\nretry_at=%s\nretry_at=1\n' "$fp" "$t0" > "$home/state/.monitor-watchdog-exhaust-pending"
  assert_exhaust_pending_fail_closed 'duplicate-key exhaust-pending with valid clear-pending'

  setup_fail_closed_exhaust_case budget-exhaust-pending-zero-retry
  printf 'reason=exhausted\nmarker=%s\nretry_at=0\n' "$fp" > "$home/state/.monitor-watchdog-exhaust-pending"
  assert_exhaust_pending_fail_closed 'zero-retry exhaust-pending with valid clear-pending'

  setup_fail_closed_exhaust_case budget-exhaust-pending-blank
  printf '\nreason=exhausted\nmarker=%s\nretry_at=%s\n' "$fp" "$t0" > "$home/state/.monitor-watchdog-exhaust-pending"
  assert_exhaust_pending_fail_closed 'blank-padded exhaust-pending with valid clear-pending'

  setup_fail_closed_exhaust_case budget-exhaust-pending-oversized
  printf 'reason=exhausted\nmarker=%s%0520d\nretry_at=%s\n' "$fp" 0 "$t0" > "$home/state/.monitor-watchdog-exhaust-pending"
  assert_exhaust_pending_fail_closed 'oversized 3-line exhaust-pending with valid clear-pending'

  setup_fail_closed_exhaust_case budget-exhaust-pending-bad-reason
  printf 'reason=bogus\nmarker=%s\nretry_at=%s\n' "$fp" "$t0" > "$home/state/.monitor-watchdog-exhaust-pending"
  assert_exhaust_pending_fail_closed 'invalid-reason exhaust-pending with valid clear-pending'

  home=$(make_case budget-exhaust-pending-symlink-marker)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'at=%s\nreason=exhausted\n' "$t0" > "$home/state/real-escalated"
  ln -s "$home/state/real-escalated" "$home/state/.monitor-watchdog-escalated"
  fp=$(marker_fp "$home/state/real-escalated")
  printf 'reason=exhausted\nmarker=%s\nretry_at=%s\n' "$fp" "$t0" > "$home/state/.monitor-watchdog-exhaust-pending"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  assert_exhaust_pending_fail_closed 'symlink-marker exhaust-pending'

  home=$(make_case budget-exhaust-pending-no-marker-corrupt)
  mkdir -p "$home/config" "$home/state"
  enable_restart_budget "$home"
  printf 'count=5\nwindow_start=%s\n' "$t0" > "$home/state/.monitor-watchdog-budget"
  printf 'not-valid\n' > "$home/state/.monitor-watchdog-exhaust-pending"
  arm="$home/failing-arm.sh"
  install_counting_arm "$arm"
  : > "$home/escalate.log"
  FM_NOW=$((t0 + 100)) start_budget_owner "$home" "$arm"
  wait_grep "$home/watchdog.out" 'invalid state/.monitor-watchdog-exhaust-pending; idling' \
    || fail "no-marker corrupt exhaust-pending did not log idle hint: $(cat "$home/watchdog.out")"
  sleep 1
  stop_owner
  [ ! -f "$home/state/attempts" ] \
    || fail "no-marker corrupt exhaust-pending armed: $(cat "$home/state/attempts")"
  pages=$(grep -c 'state=budget-exhausted' "$home/escalate.log" 2>/dev/null || true)
  [ "${pages:-0}" -eq 0 ] \
    || fail "no-marker corrupt exhaust-pending paged: pages=$pages log=$(cat "$home/escalate.log")"

  pass 'pending exhaustion state survives guard restarts and fails closed on invalid pending files'
}

test_failed_rearm_retries_pending_page() {
  local home arm alert i
  home=$(make_case retry-page)
  mkdir -p "$home/config"
  printf 'off\n' > "$home/config/wedge-alarm"
  arm="$home/failing-arm.sh"
  cat > "$arm" <<'SH'
#!/usr/bin/env bash
echo 'watcher: FAILED - fixture arm could not start'
exit 1
SH
  chmod 0700 "$arm"
  FM_TEST_WATCHDOG_ARM="$arm" FM_MONITOR_ALERT_RETRY_SECS=2 start_owner "$home"
  alert="$home/state/.monitor-watchdog-alert"
  for i in $(seq 1 80); do
    grep -q 'page=pending' "$alert" 2>/dev/null && break
    sleep 0.1
  done
  grep -q 'page=pending' "$alert" 2>/dev/null || fail 'initial pending page was not recorded'
  printf 'command:true\n' > "$home/config/wedge-alarm"
  for i in $(seq 1 80); do
    grep -q 'page=sent' "$alert" 2>/dev/null && break
    sleep 0.1
  done
  stop_owner
  grep -q 'page=sent' "$alert" 2>/dev/null || fail 'configured channel did not retry pending watcher page'
  pass 'failed rearm retries a pending page after channel configuration'
}

case "${1:-all}" in
  actionable) test_actionable_close_without_successor ;;
  unacked) test_unacked_actionable_close_stability ;;
  dead-lock) test_dead_owner_lock ;;
  healthy) test_healthy_owner_and_takeover ;;
  alert-clear) test_alert_clears_after_recovery ;;
  term) test_term_without_successor ;;
  page) test_page_channel_result ;;
  failure-page) test_failed_rearm_records_pending_page ;;
  two-home) test_two_home_term_isolation ;;
  stalled) test_stalled_watcher_bound ;;
  configured-page) test_configured_page_results ;;
  retry-page) test_failed_rearm_retries_pending_page ;;
  budget-off) test_budget_off_by_default ;;
  budget-delays) test_budget_delays_grow_and_sum ;;
  budget-persist) test_budget_persists_across_relaunch ;;
  budget-exhaust) test_budget_exhaustion_one_marker_one_page ;;
  budget-healthy) test_budget_resets_after_healthy ;;
  budget-comment) test_budget_comment_config_enables ;;
  budget-exhaust-healthy) test_budget_clears_after_exhaustion_when_healthy ;;
  budget-window) test_budget_window_expiry_resets ;;
  budget-fail-closed) test_budget_corrupt_and_unwritable_fail_closed ;;
  budget-hand-clear-corrupt) test_budget_hand_clear_corrupt_pages ;;
  budget-dir-budget) test_budget_directory_at_budget_file ;;
  budget-dir-healthy) test_budget_directory_healthy_does_not_storm ;;
  budget-save-fail) test_budget_save_failure_holds ;;
  budget-two-exhaust) test_budget_two_exhaustions_page_twice ;;
  budget-hold-then-exhaust) test_budget_hold_then_exhaust_still_pages ;;
  budget-marker-dir) test_budget_marker_directory_idles ;;
  budget-clock-back) test_budget_backward_clock_keeps_marker ;;
  budget-corrupt-healthy) test_budget_corrupt_healthy_clears_silently ;;
  budget-marker-expire) test_budget_marker_expires_without_budget_file ;;
  budget-crash-report) test_budget_crash_between_report_and_marker ;;
  budget-cleared-fail) test_budget_cleared_report_failure_keeps_marker ;;
  budget-cleared-retry) test_budget_cleared_report_retry_throttled ;;
  budget-crash-next) test_budget_crash_recovery_next_exhaust_pages ;;
  budget-hold-restart) test_budget_restart_after_persist_hold_pages ;;
  budget-cleared-hold-next) test_budget_failed_cleared_hold_next_exhaust_pages ;;
  budget-cleared-death-rearm) test_budget_failed_cleared_healthy_death_rearms ;;
  budget-future-window) test_budget_far_future_window_expires ;;
  budget-idle-healthy) test_budget_idle_after_healthy_then_exhaust ;;
  budget-expire-arm) test_budget_expired_cleared_fail_still_arms ;;
  budget-hold-later) test_budget_failed_cleared_hold_then_later_hold_pages ;;
  budget-octal) test_budget_leading_zeros_do_not_crash ;;
  budget-term) test_budget_term_during_backoff ;;
  budget-window-bounds) test_budget_window_bounds ;;
  budget-backoff-healthy) test_budget_healthy_during_backoff_recovers ;;
  budget-idle-note) test_budget_idle_note_once_per_throttle ;;
  budget-cleared-fail-exhaust) test_budget_failed_cleared_then_exhaust_pages_after_closure ;;
  budget-cleared-fail-send) test_budget_failed_cleared_pending_exhaust_failed_send_not_retried ;;
  budget-cleared-pending-healthy) test_budget_failed_cleared_pending_exhaust_healthy_cancels ;;
  budget-corrupt-replay) test_budget_corrupt_replay_preserves_one_incident ;;
  budget-corrupt-crash-clear) test_budget_corrupt_crash_manual_clear_starts_new_incident ;;
  budget-cleared-relaunch-rearm) test_budget_relaunch_after_failed_cleared_rearms_and_throttles ;;
  budget-cleared-relaunch-exhaust) test_budget_relaunch_after_failed_cleared_reexhaust_and_fail_closed ;;
  budget-cleared-relaunch-loop) test_budget_relaunch_after_failed_cleared_no_rearm_loop ;;
  budget-exhaust-pending-restart) test_budget_exhaust_pending_persists_across_restart_and_fails_closed ;;
  all)
    test_actionable_close_without_successor
    test_unacked_actionable_close_stability
    test_dead_owner_lock
    test_healthy_owner_and_takeover
    test_alert_clears_after_recovery
    test_term_without_successor
    test_page_channel_result
    test_failed_rearm_records_pending_page
    test_two_home_term_isolation
    test_stalled_watcher_bound
    test_configured_page_results
    test_failed_rearm_retries_pending_page
    test_budget_off_by_default
    test_budget_delays_grow_and_sum
    test_budget_persists_across_relaunch
    test_budget_exhaustion_one_marker_one_page
    test_budget_resets_after_healthy
    test_budget_comment_config_enables
    test_budget_clears_after_exhaustion_when_healthy
    test_budget_window_expiry_resets
    test_budget_corrupt_and_unwritable_fail_closed
    test_budget_hand_clear_corrupt_pages
    test_budget_directory_at_budget_file
    test_budget_directory_healthy_does_not_storm
    test_budget_save_failure_holds
    test_budget_two_exhaustions_page_twice
    test_budget_hold_then_exhaust_still_pages
    test_budget_marker_directory_idles
    test_budget_backward_clock_keeps_marker
    test_budget_corrupt_healthy_clears_silently
    test_budget_marker_expires_without_budget_file
    test_budget_crash_between_report_and_marker
    test_budget_cleared_report_failure_keeps_marker
    test_budget_cleared_report_retry_throttled
    test_budget_crash_recovery_next_exhaust_pages
    test_budget_restart_after_persist_hold_pages
    test_budget_failed_cleared_hold_next_exhaust_pages
    test_budget_failed_cleared_healthy_death_rearms
    test_budget_far_future_window_expires
    test_budget_idle_after_healthy_then_exhaust
    test_budget_expired_cleared_fail_still_arms
    test_budget_failed_cleared_hold_then_later_hold_pages
    test_budget_leading_zeros_do_not_crash
    test_budget_term_during_backoff
    test_budget_window_bounds
    test_budget_healthy_during_backoff_recovers
    test_budget_idle_note_once_per_throttle
    test_budget_failed_cleared_then_exhaust_pages_after_closure
    test_budget_failed_cleared_pending_exhaust_failed_send_not_retried
    test_budget_failed_cleared_pending_exhaust_healthy_cancels
    test_budget_corrupt_replay_preserves_one_incident
    test_budget_corrupt_crash_manual_clear_starts_new_incident
    test_budget_relaunch_after_failed_cleared_rearms_and_throttles
    test_budget_relaunch_after_failed_cleared_reexhaust_and_fail_closed
    test_budget_relaunch_after_failed_cleared_no_rearm_loop
    test_budget_exhaust_pending_persists_across_restart_and_fails_closed ;;
  *) fail "unknown case: $1" ;;
esac
