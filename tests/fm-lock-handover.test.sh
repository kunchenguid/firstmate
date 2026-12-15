#!/usr/bin/env bash
# tests/fm-lock-handover.test.sh - live helm handover between two sessions
# in one home. Sessions are real processes whose harness identity is the
# subshell that runs the command, reported as grok by a ps shim, so the walk
# stops before the suite's own parent harness.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

LOCKBIN="$ROOT/bin/fm-lock.sh"
BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-lock-handover)
unset CLAUDE_PID CLAUDE_CODE_SESSION_ID
: > "$TMP_ROOT/live-pids"

kill_tree() {
  local pid=$1 child
  [ -n "$pid" ] || return 0
  for child in $(ps -ax -o pid= -o ppid= 2>/dev/null | awk -v p="$pid" '$2 == p { print $1 }'); do
    kill_tree "$child"
  done
  kill "$pid" 2>/dev/null || true
}

stop_all_sessions() {
  local pid
  [ -f "$TMP_ROOT/live-pids" ] || return 0
  while IFS= read -r pid; do
    [ -n "$pid" ] || continue
    kill_tree "$pid"
  done < "$TMP_ROOT/live-pids"
  while IFS= read -r pid; do
    [ -n "$pid" ] || continue
    wait "$pid" 2>/dev/null || true
  done < "$TMP_ROOT/live-pids"
  : > "$TMP_ROOT/live-pids"
}

finish() {
  stop_all_sessions
  fm_test_cleanup
}
trap finish EXIT
trap 'finish; exit 130' INT
trap 'finish; exit 143' TERM
trap 'finish; exit 129' HUP
trap 'finish; exit 131' QUIT

install_ps() {
  local fakebin=$1
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
pid=
previous=
for argument in "$@"; do
  [ "$previous" = -p ] && pid=$argument
  previous=$argument
done
marked=0
if [ -n "${pid:-}" ] && [ -n "${FM_FAKE_LOCK_STATE:-}" ] \
  && [ -f "$FM_FAKE_LOCK_STATE/harness-$pid" ]; then
  marked=1
fi
case "$*" in
  *comm=*)
    if [ "$marked" -eq 1 ]; then
      printf '/usr/local/bin/%s\n' "$(cat "$FM_FAKE_LOCK_STATE/harness-$pid")"
      exit 0
    fi
    ;;
  *args=*)
    if [ "$marked" -eq 1 ]; then
      cat "$FM_FAKE_LOCK_STATE/harness-$pid"
      exit 0
    fi
    ;;
esac
exec /bin/ps "$@"
SH
  chmod +x "$fakebin/ps"
}

new_home() {
  local label=$1
  local home=$TMP_ROOT/$label
  mkdir -p "$home/state" "$home/fakebin" "$home/sessions"
  install_ps "$home/fakebin"
  printf 'sentinel-wake\n' > "$home/state/.wake-queue"
  cp "$home/state/.wake-queue" "$home/state/.wake-queue.snap"
  printf '%s\n' "$home"
}

wake_same() {
  cmp -s "$1/state/.wake-queue" "$1/state/.wake-queue.snap" \
    || fail "$2: durable wake queue changed"
}

lock_text() {
  cat "$1/state/.lock" 2>/dev/null || true
}

start_session() {
  local home=$1
  local label=$2 harness=${3:-grok}
  local dir=$home/sessions/$label
  mkdir -p "$dir"
  rm -f "$dir/stop" "$dir/job" "$dir/job.running" "$dir/out" "$dir/rc" "$dir/ready" "$dir/pid"
  (
    export FM_HOME="$home" FM_FAKE_LOCK_STATE="$home/state"
    export PATH="$home/fakebin:$BASE_PATH"
    unset CLAUDE_PID CLAUDE_CODE_SESSION_ID
    harness_pid=$(sh -c 'printf %s "$PPID"')
    printf '%s\n' "$harness" > "$home/state/harness-$harness_pid"
    if [ "$harness" = claude ]; then
      export CLAUDE_PID="$harness_pid" CLAUDE_CODE_SESSION_ID="$label-session"
    fi
    printf '%s\n' "$harness_pid" > "$dir/pid"
    : > "$dir/ready"
    while [ ! -f "$dir/stop" ]; do
      if [ -f "$dir/job" ]; then
        mv "$dir/job" "$dir/job.running"
        bash "$dir/job.running" >"$dir/out" 2>&1
        printf '%s\n' "$?" > "$dir/rc"
        rm -f "$dir/job.running"
      fi
      sleep 0.05
    done
  ) &
  printf '%s\n' "$!" > "$dir/wrapper"
  printf '%s\n' "$!" >> "$TMP_ROOT/live-pids"
  local i=0
  while [ ! -s "$dir/pid" ] && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -s "$dir/pid" ] || fail "session $label did not start"
  [ "$(cat "$dir/pid")" = "$(cat "$dir/wrapper")" ] \
    || fail "session $label harness pid is not the live process"
}

session_pid() {
  cat "$1/sessions/$2/pid"
}

session_begin() {
  local home=$1
  local label=$2
  local dir=$home/sessions/$label
  rm -f "$dir/rc" "$dir/out"
  cat > "$dir/job.new"
  mv "$dir/job.new" "$dir/job"
}

session_finish() {
  local home=$1
  local label=$2
  local tries=${3:-400}
  local dir=$home/sessions/$label
  local i=0
  while [ ! -f "$dir/rc" ] && [ "$i" -lt "$tries" ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -f "$dir/rc" ] || fail "session $label timed out"
  SESSION_RC=$(cat "$dir/rc")
  SESSION_OUT=$(cat "$dir/out" 2>/dev/null || true)
  rm -f "$dir/rc"
}

session_exec() {
  local home=$1 name=$2
  session_begin "$home" "$name"
  session_finish "$home" "$name" "${3:-400}"
}

stop_session() {
  local home=$1
  local label=$2
  local dir=$home/sessions/$label
  local pid i=0
  [ -f "$dir/wrapper" ] || return 0
  pid=$(cat "$dir/wrapper")
  : > "$dir/stop"
  kill_tree "$pid"
  while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 50 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  wait "$pid" 2>/dev/null || true
}

assert_rc() {
  [ "$SESSION_RC" -eq "$1" ] || fail "$2 (rc=$SESSION_RC): $SESSION_OUT"
}

assert_out() {
  case "$SESSION_OUT" in
    *"$1"*) ;;
    *) fail "$2: $SESSION_OUT" ;;
  esac
}

# --- usage does not acquire ---------------------------------------------------

test_usage_does_not_acquire() {
  local home rc
  home=$(new_home usage)
  FM_HOME="$home" "$LOCKBIN" nosuch >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 2 ] || fail "unknown argument exited $rc"
  [ ! -e "$home/state/.lock" ] || fail "unknown argument acquired a lock"
  FM_HOME="$home" "$LOCKBIN" handover --park >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 2 ] || fail "park exited $rc"
  FM_HOME="$home" "$LOCKBIN" handover --to '' >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 2 ] || fail "empty target exited $rc"
  [ ! -e "$home/state/.lock" ] || fail "invalid handover acquired a lock"
  wake_same "$home" "usage"
  pass "invalid commands and unnamed transfers do not acquire the lock"
}

# --- named hand, hand back, and refusals -------------------------------------

test_named_hand_and_refusals() {
  local home a b before host_pid
  home=$(new_home named)
  start_session "$home" holder claude
  start_session "$home" acting
  a=$(session_pid "$home" holder)
  b=$(session_pid "$home" acting)

  session_exec "$home" holder <<EOF
"$LOCKBIN"
EOF
  assert_rc 0 "holder acquire"
  assert_out "lock acquired: harness pid $a"
  [ "$SESSION_OUT" = "lock acquired: harness pid $a" ] || fail "ordinary acquire changed its output"
  [ "$(lock_text "$home")" = "$a" ] || fail "holder is not the lock pid"
  before=$(lock_text "$home")
  printf 'main\t%s\t1\n' "$a" > "$home/state/.lease-task1"

  session_exec "$home" acting <<EOF
"$LOCKBIN"
EOF
  assert_rc 1 "second acquire while another session holds the lock"
  assert_out "another live firstmate session holds the lock"
  [ "$(lock_text "$home")" = "$before" ] || fail "refused acquire changed the lock"

  session_exec "$home" holder <<EOF
"$LOCKBIN" handover --to 'not a name'
EOF
  assert_rc 2 "invalid name"
  [ "$(lock_text "$home")" = "$before" ] || fail "invalid name changed the lock"

  session_exec "$home" holder <<EOF
"$LOCKBIN" handover --to acting
EOF
  assert_rc 1 "missing waiter"
  assert_out "no session is waiting"
  [ "$(lock_text "$home")" = "$before" ] || fail "missing waiter changed the lock"

  mkdir -p "$home/state/.lock-attend"
  printf 'pid=999999\nsession=-\nidentity=dead\n' > "$home/state/.lock-attend/acting"
  session_exec "$home" holder <<EOF
"$LOCKBIN" handover --to acting
EOF
  assert_rc 1 "dead waiter"
  assert_out "not a live harness"
  [ "$(lock_text "$home")" = "$before" ] || fail "dead waiter changed the lock"

  printf 'pid=%s\nsession=-\nidentity=self\n' "$a" > "$home/state/.lock-attend/acting"
  session_exec "$home" holder <<EOF
"$LOCKBIN" handover --to acting
EOF
  assert_rc 1 "self waiter"
  [ "$(lock_text "$home")" = "$before" ] || fail "self hand changed the lock"

  session_exec "$home" acting <<EOF
"$LOCKBIN" handover --to acting
EOF
  assert_rc 1 "non-holder"
  assert_out "does not hold the helm"
  [ "$(lock_text "$home")" = "$before" ] || fail "non-holder changed the lock"

  rm -rf "$home/state/.lock-attend"
  session_begin "$home" acting <<EOF
"$LOCKBIN" attend acting
EOF
  local i=0
  while [ "$i" -lt 200 ]; do
    if [ -f "$home/state/.lock-attend/acting" ] \
      && grep -q "^pid=$b$" "$home/state/.lock-attend/acting"; then
      break
    fi
    sleep 0.05
    i=$((i + 1))
  done
  [ -f "$home/state/.lock-attend/acting" ] || fail "acting did not register"
  grep -q "^pid=$b$" "$home/state/.lock-attend/acting" || fail "acting registration is not acting"

  cat > "$home/host-fixture" <<'SH'
. "$1/bin/fm-wake-lib.sh"
. "$1/bin/fm-supervision-engine-lib.sh"
trap '"$1/bin/fm-wake-grant.sh" deactivate "$$" fixture || exit 90; touch "$STATE/host-ended"; exit 0' TERM
printf 'host\t%s\t%s\n' "$$" "$(_fm_engine_identity "$$")" > "$STATE/.supervision-host"
"$1/bin/fm-wake-grant.sh" activate "$$" fixture || exit 91
touch "$STATE/host-ready"
while :; do sleep 0.05; done
SH
  FM_HOME="$home" bash "$home/host-fixture" "$ROOT" &
  host_pid=$!
  printf '%s\n' "$host_pid" >> "$TMP_ROOT/live-pids"
  i=0
  while [ ! -e "$home/state/host-ready" ] && [ "$i" -lt 200 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -e "$home/state/host-ready" ] || fail "supervision host did not publish its grant"
  session_exec "$home" holder <<EOF
"$LOCKBIN" handover --to acting
EOF
  assert_rc 0 "named hand"
  [ -e "$home/state/host-ended" ] || fail "the helm moved before the host finished cleaning up"
  wait "$host_pid" || fail "host failed to release its grant"
  [ ! -e "$home/state/.branch-eligible-owner" ] || fail "handover left the host grant active"
  assert_out "handed helm to acting pid $b"
  [ "$(lock_text "$home")" = "$b" ] || fail "named hand left pid $(lock_text "$home")"
  session_finish "$home" acting
  assert_rc 0 "attend after the hand"
  assert_out "helm is yours (pid $b)"
  [ ! -e "$home/state/.lock-attend/acting" ] || fail "named hand left the attend record"
  [ "$(cat "$home/state/.lease-task1")" = "$(printf 'main\t%s\t1' "$b")" ] || fail "lease did not follow the helm"
  [ ! -e "$home/state/.lock-session" ] || fail "Grok inherited the outgoing trusted id"
  assert_out "home: $home"
  assert_out "lock: $home/state/.lock"

  session_exec "$home" holder <<EOF
"$LOCKBIN"
EOF
  assert_rc 1 "former holder acquire"
  assert_out "another live firstmate session holds the lock"

  session_begin "$home" holder <<EOF
"$LOCKBIN" attend primary
EOF
  i=0
  while [ "$i" -lt 200 ]; do
    if [ -f "$home/state/.lock-attend/primary" ] \
      && grep -q "^pid=$a$" "$home/state/.lock-attend/primary"; then
      break
    fi
    sleep 0.05
    i=$((i + 1))
  done
  grep -q "^pid=$a$" "$home/state/.lock-attend/primary" || fail "primary did not register"
  cat > "$home/fakebin/mv" <<'SH'
#!/usr/bin/env bash
if [ "$#" -eq 3 ] && [ "$3" = "$FM_HOME/state/.lock" ]; then
  waiter=$(sed -n 's/^wait_pid=//p' "$FM_HOME/state/.lock-attend/primary")
  kill -TERM "$waiter" || exit 90
  /bin/mv "$@" || exit $?
  kill -TERM "$PPID"
else
  exec /bin/mv "$@"
fi
SH
  chmod +x "$home/fakebin/mv"
  session_exec "$home" acting <<EOF
"$LOCKBIN" handover --to primary
EOF
  rm -f "$home/fakebin/mv"
  assert_rc 0 "hand back"
  assert_out "handed helm to primary pid $a"
  [ "$(lock_text "$home")" = "$a" ] || fail "hand back left pid $(lock_text "$home")"
  session_finish "$home" holder
  assert_rc 0 "primary attend"
  assert_out "helm is yours (pid $a)"
  [ "$(cat "$home/state/.lease-task1")" = "$(printf 'main\t%s\t1' "$a")" ] || fail "lease did not return with the helm"
  [ "$(head -n 1 "$home/state/.lock-session")" = holder-session ] || fail "Claude trusted id did not return"
  session_exec "$home" acting <<EOF
"$LOCKBIN"
EOF
  assert_rc 1 "acting after hand back"
  wake_same "$home" "named hand"
  stop_session "$home" holder
  stop_session "$home" acting
  pass "named handover refuses a bad waiter and hands the helm both ways"
}

# --- abort after supervision stops leaves the holder --------------------------

test_abort_after_stop_leaves_holder() {
  local home a b
  home=$(new_home abort)
  start_session "$home" holder claude
  start_session "$home" acting
  a=$(session_pid "$home" holder)
  b=$(session_pid "$home" acting)
  session_exec "$home" holder <<EOF
"$LOCKBIN"
EOF
  assert_rc 0 "abort fixture acquire"
  session_begin "$home" acting <<EOF
"$LOCKBIN" attend acting
EOF
  local i=0
  while [ "$i" -lt 200 ]; do
    grep -q "^pid=$b$" "$home/state/.lock-attend/acting" 2>/dev/null && break
    sleep 0.05
    i=$((i + 1))
  done
  grep -q "^pid=$b$" "$home/state/.lock-attend/acting" || fail "abort waiter did not register"
  printf 'main\t%s\t1\n' "$a" > "$home/state/.lease-first"
  printf 'branch\t%s\t2\n' "$a" > "$home/state/.lease-second"
  cat > "$home/fakebin/mv" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *'/new/.lease-second '*) [ "${FAIL_SECOND_LEASE:-0}" -eq 0 ] || exit 1 ;;
esac
if [ "$#" -eq 3 ] && [ "$3" = "$FM_HOME/state/.lock" ]; then
  kill -TERM "$PPID"
  exit 1
fi
exec /bin/mv "$@"
SH
  chmod +x "$home/fakebin/mv"
  session_exec "$home" holder <<EOF
FAIL_SECOND_LEASE=1 "$LOCKBIN" handover --to acting
EOF
  assert_rc 1 "partial lease migration refused"
  assert_out "cannot transfer task leases"
  [ "$(lock_text "$home")" = "$a" ] || fail "partial lease move changed the helm"
  [ "$(cat "$home/state/.lease-first")" = "$(printf 'main\t%s\t1' "$a")" ] || fail "partial move lost the first lease"
  [ "$(cat "$home/state/.lease-second")" = "$(printf 'branch\t%s\t2' "$a")" ] || fail "partial move lost the second lease"
  session_exec "$home" holder <<EOF
"$LOCKBIN" handover --to acting
EOF
  rm -f "$home/fakebin/mv"
  assert_rc 1 "interrupted handover"
  [ "$(cat "$home/state/.lease-first")" = "$(printf 'main\t%s\t1' "$a")" ] || fail "interruption lost the first lease"
  [ "$(cat "$home/state/.lease-second")" = "$(printf 'branch\t%s\t2' "$a")" ] || fail "interruption lost the second lease"
  assert_out "re-arm with bin/fm-watch-arm.sh"
  [ "$(lock_text "$home")" = "$a" ] || fail "aborted handover changed the lock"
  [ "$(cat "$home/state/.lock-session")" = holder-session ] || fail "interruption lost the original trusted session"
  session_exec "$home" holder <<EOF
"$LOCKBIN"
EOF
  assert_rc 0 "holder still confirms after an abort"
  assert_out "lock acquired: harness pid $a"
  # The waiter is still blocked in attend. Stopping it ends that command.
  stop_session "$home" acting
  stop_session "$home" holder
  wake_same "$home" "abort"
  pass "an interrupted handover leaves the original holder"
}

test_cancelled_attendance() {
  local home a wait_pid i=0
  home=$(new_home cancelled)
  start_session "$home" holder
  start_session "$home" acting
  a=$(session_pid "$home" holder)
  session_exec "$home" holder <<EOF
"$LOCKBIN"
EOF
  assert_rc 0 "holder acquire before cancellation"
  session_begin "$home" acting <<EOF
"$LOCKBIN" attend acting
EOF
  while [ ! -f "$home/state/.lock-attend/acting" ] && [ "$i" -lt 200 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  wait_pid=$(sed -n 's/^wait_pid=//p' "$home/state/.lock-attend/acting")
  [ -n "$wait_pid" ] || fail "attendance has no live command to cancel"
  kill -TERM "$wait_pid" || fail "could not cancel attendance"
  session_finish "$home" acting
  assert_rc 1 "cancelled attendance"
  [ ! -e "$home/state/.lock-attend/acting" ] || fail "cancelled attendance left its registration"
  session_exec "$home" holder <<EOF
"$LOCKBIN" handover --to acting
EOF
  assert_rc 1 "transfer to a cancelled waiter"
  [ "$(lock_text "$home")" = "$a" ] || fail "cancelled waiter received the helm"
  session_exec "$home" acting <<EOF
"$LOCKBIN" status
EOF
  assert_rc 0 "cancelled waiter session still runs commands"
  assert_out "lock: held by live harness pid $a"
  wake_same "$home" "cancelled attendance"
  stop_session "$home" holder
  stop_session "$home" acting
  pass "cancelling the command leaves its session open and removes its registration"
}

# --- a dead successor is the ordinary stale reclaim ---------------------------

test_dead_successor_is_reclaimed() {
  local home a b c
  home=$(new_home reclaim)
  start_session "$home" holder
  start_session "$home" acting
  start_session "$home" third
  a=$(session_pid "$home" holder)
  b=$(session_pid "$home" acting)
  c=$(session_pid "$home" third)
  session_exec "$home" holder <<EOF
"$LOCKBIN"
EOF
  assert_rc 0 "reclaim fixture acquire"
  session_begin "$home" acting <<EOF
"$LOCKBIN" attend acting
EOF
  local i=0
  while [ "$i" -lt 200 ]; do
    grep -q "^pid=$b$" "$home/state/.lock-attend/acting" 2>/dev/null && break
    sleep 0.05
    i=$((i + 1))
  done
  grep -q "^pid=$b$" "$home/state/.lock-attend/acting" || fail "reclaim waiter missing"
  session_exec "$home" holder <<EOF
"$LOCKBIN" handover --to acting
EOF
  assert_rc 0 "hand before reclaim"
  [ "$(lock_text "$home")" = "$b" ] || fail "hand before reclaim left $(lock_text "$home")"
  session_finish "$home" acting
  stop_session "$home" acting
  i=0
  while kill -0 "$b" 2>/dev/null && [ "$i" -lt 50 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  kill -0 "$b" 2>/dev/null && fail "successor $b is still alive"
  session_exec "$home" third <<EOF
"$LOCKBIN"
EOF
  assert_rc 0 "stale reclaim"
  assert_out "lock acquired: harness pid $c"
  [ "$(lock_text "$home")" = "$c" ] || fail "reclaim left $(lock_text "$home")"
  stop_session "$home" holder
  stop_session "$home" third
  wake_same "$home" "reclaim"
  # a is unused except as the original holder; keep it referenced
  [ -n "$a" ] || fail "missing original holder"
  pass "a dead successor is reclaimed by the ordinary stale path"
}

test_handover_requires_explicit_home() {
  local wt out rc
  wt=$TMP_ROOT/implicit-wt
  fm_git_worktree "$TMP_ROOT/implicit-repo" "$wt" fm/implicit-home
  out=$(env -u FM_HOME -u FM_STATE_OVERRIDE FM_ROOT_OVERRIDE="$wt" "$LOCKBIN" attend acting 2>&1)
  rc=$?
  [ "$rc" -eq 1 ] || fail "implicit attend exited $rc: $out"
  out=$(env -u FM_HOME -u FM_STATE_OVERRIDE FM_ROOT_OVERRIDE="$wt" "$LOCKBIN" handover --to acting 2>&1)
  rc=$?
  [ "$rc" -eq 1 ] || fail "implicit handover exited $rc: $out"
  [ ! -d "$wt/state" ] || fail "implicit handover or attendance created state"
  out=$(env -u FM_HOME -u FM_STATE_OVERRIDE FM_ROOT_OVERRIDE="$wt" "$LOCKBIN" status 2>&1)
  rc=$?
  [ "$rc" -eq 0 ] && [ "$out" = "lock: free" ] || fail "ordinary status failed: $out"
  out=$(FM_HOME="$wt" FM_STATE_OVERRIDE="$TMP_ROOT/runtime" "$LOCKBIN" handover --to acting 2>&1)
  case "$out" in
    *"home: $wt"*"lock: $TMP_ROOT/runtime/.lock"*) ;;
    *) fail "handover hid the effective lock path: $out" ;;
  esac
  out=$(FM_HOME="$wt" FM_STATE_OVERRIDE="$TMP_ROOT/runtime" "$LOCKBIN" attend acting 2>&1)
  case "$out" in
    *"home: $wt"*"lock: $TMP_ROOT/runtime/.lock"*) ;;
    *) fail "attendance hid the effective lock path: $out" ;;
  esac
  pass "attendance and handover require an explicit home"
}

# --- a session that does not hold the helm is not told to repair ------------

test_readonly_turnend_stays_quiet() {
  local fixture
  fixture=$(new_home guard-primary)
  mkdir "$fixture/bin"
  rm -f "$fixture/state/.wake-queue"
  git -C "$fixture" init -q -b main
  git -C "$fixture" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -q --allow-empty -m init
  : > "$fixture/AGENTS.md"
  : > "$fixture/state/task1.meta"
  start_session "$fixture" holder
  start_session "$fixture" former
  session_exec "$fixture" holder <<EOF
"$LOCKBIN"
EOF
  assert_rc 0 "guard fixture acquire"
  session_exec "$fixture" holder <<EOF
printf '%s' '{"stop_hook_active":false}' | env -u FM_TASK_ID -u FM_STATE_OVERRIDE \
    FM_ROOT_OVERRIDE="$fixture" bash "$ROOT/bin/fm-turnend-guard.sh"
EOF
  assert_rc 2 "holder guard"
  assert_out "TURN WOULD END BLIND"
  session_exec "$fixture" former <<EOF
printf '%s' '{"stop_hook_active":false}' | env -u FM_TASK_ID -u FM_STATE_OVERRIDE \
    FM_ROOT_OVERRIDE="$fixture" bash "$ROOT/bin/fm-turnend-guard.sh"
EOF
  assert_rc 0 "read-only guard"
  [ -z "$SESSION_OUT" ] || fail "read-only guard was not quiet: $SESSION_OUT"
  session_exec "$fixture" former <<EOF
bash "$ROOT/bin/fm-guard.sh"
EOF
  assert_rc 0 "read-only pull guard"
  assert_out "Watcher repair belongs to the session holding the fleet lock"
  [ ! -e "$fixture/state/.guard-watcher-stale-banner" ] || fail "read-only pull guard claimed the repair warning"
  stop_session "$fixture" holder
  stop_session "$fixture" former
  pass "a verified foreign session gets read-only supervision guidance"
}

fm_test_run \
  test_usage_does_not_acquire \
  test_named_hand_and_refusals \
  test_abort_after_stop_leaves_holder \
  test_cancelled_attendance \
  test_dead_successor_is_reclaimed \
  test_handover_requires_explicit_home \
  test_readonly_turnend_stays_quiet
