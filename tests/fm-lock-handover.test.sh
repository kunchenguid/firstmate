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
      printf '%s\n' /usr/local/bin/grok
      exit 0
    fi
    ;;
  *args=*)
    if [ "$marked" -eq 1 ]; then
      printf '%s\n' grok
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
  local label=$2
  local dir=$home/sessions/$label
  mkdir -p "$dir"
  rm -f "$dir/stop" "$dir/job" "$dir/job.running" "$dir/out" "$dir/rc" "$dir/ready" "$dir/pid"
  (
    export FM_HOME="$home" FM_FAKE_LOCK_STATE="$home/state"
    export PATH="$home/fakebin:$BASE_PATH"
    unset CLAUDE_PID CLAUDE_CODE_SESSION_ID
    harness_pid=$(sh -c 'printf %s "$PPID"')
    : > "$home/state/harness-$harness_pid"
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
  FM_HOME="$home" "$LOCKBIN" --help >/dev/null
  [ ! -e "$home/state/.lock" ] || fail "help acquired a lock"
  FM_HOME="$home" "$LOCKBIN" nosuch >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 2 ] || fail "unknown argument exited $rc"
  [ ! -e "$home/state/.lock" ] || fail "unknown argument acquired a lock"
  wake_same "$home" "usage"
  pass "help and unknown arguments do not acquire the lock"
}

# --- named hand, hand back, and refusals -------------------------------------

test_named_hand_and_refusals() {
  local home a b before
  home=$(new_home named)
  start_session "$home" holder
  start_session "$home" acting
  a=$(session_pid "$home" holder)
  b=$(session_pid "$home" acting)

  session_exec "$home" holder <<EOF
"$LOCKBIN"
EOF
  assert_rc 0 "holder acquire"
  assert_out "lock acquired: harness pid $a"
  assert_out "home: $home"
  [ "$(lock_text "$home")" = "$a" ] || fail "holder is not the lock pid"
  before=$(lock_text "$home")

  session_exec "$home" acting <<EOF
"$LOCKBIN"
EOF
  assert_rc 1 "second acquire while a live holder has not parked"
  assert_out "another live firstmate session holds the lock"
  [ "$(lock_text "$home")" = "$before" ] || fail "refused acquire changed the lock"
  [ ! -e "$home/state/.lock-yield" ] || fail "a refused acquire published a yield"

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

  session_exec "$home" holder <<EOF
"$LOCKBIN" handover --to acting
EOF
  assert_rc 0 "named hand"
  assert_out "handed helm to acting pid $b"
  [ "$(lock_text "$home")" = "$b" ] || fail "named hand left pid $(lock_text "$home")"
  [ ! -e "$home/state/.lock-yield" ] || fail "named hand left a yield"
  [ ! -e "$home/state/.lock-attend/acting" ] || fail "named hand left the attend record"
  session_finish "$home" acting
  assert_rc 0 "attend after the hand"
  assert_out "helm is yours (pid $b)"
  assert_out "home: $home"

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
  session_exec "$home" acting <<EOF
"$LOCKBIN" handover --to primary
EOF
  assert_rc 0 "hand back"
  assert_out "handed helm to primary pid $a"
  [ "$(lock_text "$home")" = "$a" ] || fail "hand back left pid $(lock_text "$home")"
  session_finish "$home" holder
  assert_rc 0 "primary attend"
  assert_out "helm is yours (pid $a)"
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
  start_session "$home" holder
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
  session_exec "$home" holder <<EOF
FM_LOCK_HANDOVER_ABORT=after-stop "$LOCKBIN" handover --to acting
EOF
  assert_rc 1 "aborted handover"
  assert_out "handover aborted before the helm changed"
  assert_out "re-arm with bin/fm-watch-arm.sh"
  [ "$(lock_text "$home")" = "$a" ] || fail "aborted handover changed the lock"
  [ ! -e "$home/state/.lock-yield" ] || fail "aborted handover published a yield"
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

# --- park, takeover, and one winner ------------------------------------------

test_park_takeover_and_single_winner() {
  local home a b lease n i wins winner
  home=$(new_home park)
  start_session "$home" holder
  start_session "$home" acting
  a=$(session_pid "$home" holder)
  b=$(session_pid "$home" acting)
  session_exec "$home" holder <<EOF
"$LOCKBIN"
EOF
  assert_rc 0 "park fixture acquire"
  printf 'main\t%s\t1\n' "$a" > "$home/state/.lease-task1"
  session_exec "$home" holder <<EOF
"$LOCKBIN" handover --park
EOF
  assert_rc 0 "park"
  assert_out "parked:"
  assert_out "home: $home"
  [ "$(lock_text "$home")" = "$a" ] || fail "park changed the lock pid"
  [ -f "$home/state/.lock-yield" ] || fail "park did not publish a yield"
  session_exec "$home" holder <<EOF
"$LOCKBIN"
EOF
  assert_rc 1 "parker acquire"
  assert_out "this session parked the helm"
  [ "$(lock_text "$home")" = "$a" ] || fail "refused parker changed the lock"
  [ -f "$home/state/.lock-yield" ] || fail "refused parker consumed the yield"

  session_exec "$home" acting <<EOF
"$LOCKBIN" attend acting
EOF
  assert_rc 0 "attend sees a park"
  assert_out "helm is parked"
  [ "$(lock_text "$home")" = "$a" ] || fail "attend took the parked lock"
  [ -f "$home/state/.lock-yield" ] || fail "attend consumed the yield"

  session_exec "$home" acting <<EOF
"$LOCKBIN"
EOF
  assert_rc 0 "takeover"
  assert_out "lock acquired: harness pid $b"
  [ "$(lock_text "$home")" = "$b" ] || fail "takeover left pid $(lock_text "$home")"
  [ ! -e "$home/state/.lock-yield" ] || fail "takeover left the yield"
  lease=$(awk -F '\t' 'NR==1 { print $2 }' "$home/state/.lease-task1")
  [ "$lease" = "$b" ] || fail "takeover left the lease on pid $lease"
  wake_same "$home" "park takeover"

  # Park again from the new holder and let several sessions race the acquire.
  session_exec "$home" acting <<EOF
"$LOCKBIN" handover --park
EOF
  assert_rc 0 "second park"
  wins=0
  winner=
  n=1
  while [ "$n" -le 8 ]; do
    start_session "$home" "r$n"
    session_begin "$home" "r$n" <<EOF
while [ ! -f "$home/go" ]; do sleep 0.05; done
"$LOCKBIN"
EOF
    n=$((n + 1))
  done
  n=1
  while [ "$n" -le 8 ]; do
    i=0
    while [ ! -f "$home/sessions/r$n/job.running" ] && [ ! -f "$home/sessions/r$n/rc" ] && [ "$i" -lt 200 ]; do
      sleep 0.05
      i=$((i + 1))
    done
    n=$((n + 1))
  done
  : > "$home/go"
  n=1
  while [ "$n" -le 8 ]; do
    session_finish "$home" "r$n" 400
    if [ "$SESSION_RC" -eq 0 ]; then
      wins=$((wins + 1))
      winner=$(session_pid "$home" "r$n")
    fi
    n=$((n + 1))
  done
  [ "$wins" -eq 1 ] || fail "park takeover admitted $wins winners"
  [ "$(lock_text "$home")" = "$winner" ] || fail "winner pid is not the lock"
  [ ! -e "$home/state/.lock-yield" ] || fail "the race left a yield"
  [ "$(grep -c . "$home/state/.lock")" -eq 1 ] || fail "the lock is not one pid"
  n=1
  while [ "$n" -le 8 ]; do
    stop_session "$home" "r$n"
    n=$((n + 1))
  done
  stop_session "$home" holder
  stop_session "$home" acting
  wake_same "$home" "race"
  pass "a park is taken by one later session and refused to the parker"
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

# --- an implicit linked worktree is not a home ------------------------------

test_implicit_worktree_names_and_refuses() {
  local repo wt out rc
  repo=$TMP_ROOT/implicit-repo
  wt=$TMP_ROOT/implicit-wt
  fm_git_worktree "$repo" "$wt" fm/implicit-home
  out=$(env -u FM_HOME -u FM_STATE_OVERRIDE FM_ROOT_OVERRIDE="$wt" "$LOCKBIN" attend acting 2>&1)
  rc=$?
  [ "$rc" -eq 1 ] || fail "implicit attend exited $rc: $out"
  case "$out" in
    *"FM_HOME is unset"*"$wt"*) ;;
    *) fail "implicit attend did not name the worktree: $out" ;;
  esac
  [ ! -d "$wt/state" ] || fail "implicit attend created $wt/state"
  out=$(env -u FM_HOME -u FM_STATE_OVERRIDE FM_ROOT_OVERRIDE="$wt" "$ROOT/bin/fm-session-start.sh" 2>&1)
  rc=$?
  [ "$rc" -eq 0 ] || fail "implicit session start exited $rc: $out"
  case "$out" in
    *"home: $wt"*) ;;
    *) fail "implicit session start did not name the home: $out" ;;
  esac
  case "$out" in
    *"not an operational home"*) ;;
    *) fail "implicit session start did not refuse the worktree: $out" ;;
  esac
  [ ! -d "$wt/state" ] || fail "implicit session start created $wt/state"
  printf 'sm-implicit\n' > "$wt/.fm-secondmate-home"
  out=$(env -u FM_HOME -u FM_STATE_OVERRIDE FM_ROOT_OVERRIDE="$wt" "$LOCKBIN" status 2>&1)
  rc=$?
  [ "$rc" -eq 0 ] || fail "secondmate status exited $rc: $out"
  case "$out" in
    *"not an operational home"*) fail "a secondmate home was refused: $out" ;;
  esac
  case "$out" in
    *"home: $wt"*) ;;
    *) fail "secondmate status did not name the home: $out" ;;
  esac
  pass "an implicit linked worktree is refused and a secondmate home is named"
}

# --- a session that does not hold the helm is not told to repair ------------

test_readonly_turnend_stays_quiet() {
  local fixture pid fakebin out status
  fixture=$TMP_ROOT/guard-primary
  fakebin=$fixture/fakebin
  mkdir -p "$fixture/state" "$fixture/bin" "$fakebin"
  git -C "$fixture" init -q -b main
  git -C "$fixture" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -q --allow-empty -m init
  : > "$fixture/AGENTS.md"
  : > "$fixture/state/task1.meta"
  out=$(printf '%s' '{"stop_hook_active":false}' | env -u FM_TASK_ID -u FM_STATE_OVERRIDE \
    -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID \
    FM_HOME="$fixture" FM_ROOT_OVERRIDE="$fixture" \
    bash "$ROOT/bin/fm-turnend-guard.sh" 2>&1)
  status=$?
  [ "$status" -eq 2 ] || fail "holder guard exited $status: $out"
  case "$out" in
    *"TURN WOULD END BLIND"*) ;;
    *) fail "holder guard did not ask for repair: $out" ;;
  esac
  sleep 300 &
  pid=$!
  printf '%s\n' "$pid" >> "$TMP_ROOT/live-pids"
  : > "$fixture/state/harness-$pid"
  printf '%s\n' "$pid" > "$fixture/state/.lock"
  install_ps "$fakebin"
  out=$(printf '%s' '{"stop_hook_active":false}' | env -u FM_TASK_ID -u FM_STATE_OVERRIDE \
    -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID \
    FM_HOME="$fixture" FM_ROOT_OVERRIDE="$fixture" FM_FAKE_LOCK_STATE="$fixture/state" \
    PATH="$fakebin:$BASE_PATH" \
    bash "$ROOT/bin/fm-turnend-guard.sh" 2>&1)
  status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  [ "$status" -eq 0 ] || fail "read-only guard exited $status: $out"
  case "$out" in
    *"TURN WOULD END BLIND"*) fail "read-only guard urged repair: $out" ;;
  esac
  [ -z "$out" ] || fail "read-only guard was not quiet: $out"
  pass "a session that does not hold the helm is not told to repair supervision"
}

fm_test_run \
  test_usage_does_not_acquire \
  test_named_hand_and_refusals \
  test_abort_after_stop_leaves_holder \
  test_park_takeover_and_single_winner \
  test_dead_successor_is_reclaimed \
  test_implicit_worktree_names_and_refuses \
  test_readonly_turnend_stays_quiet
