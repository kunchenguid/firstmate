#!/usr/bin/env bash
# tests/fm-watch-fork-budget.test.sh - an idle watcher poll stays inside a
# process-creation budget.
#
# Every lane on a machine pays for its watcher's polls in forked processes, so
# a regression that adds a command substitution or a pipeline to the per-poll
# or per-lane path multiplies across the fleet without changing any verdict.
# This test runs the real watcher over an idle home of busy-looking lanes and
# counts the processes it creates per poll.
#
# The count is exact rather than sampled: the test re-executes itself in a
# private user, PID, and mount namespace, where process ids are allocated in
# sequence and /proc/loadavg reports the last one, so the difference across a
# span of polls is the number of processes created in it. The measuring loop
# itself uses only shell builtins, and the lane panes run no loop of their own,
# so the watcher is the only source of new processes. /tmp is a private tmpfs
# inside the namespace, so the tmux server the test starts cannot reach any
# other server. Where such a namespace is unavailable - macOS, or a host that
# restricts unprivileged user namespaces - the test reports a skip.
#
# FM_FORK_BUDGET_LANES (default 4) sets the lane count and
# FM_FORK_BUDGET_POLLS (default 8) the measured span.
set -u

if [ "${FM_FORK_BUDGET_INNER:-}" != 1 ]; then
  if [ "$(uname)" != Linux ]; then
    printf 'skip: fork budget: needs a Linux PID namespace\n'
    exit 0
  fi
  for tool in unshare tmux git; do
    command -v "$tool" >/dev/null 2>&1 || {
      printf 'skip: fork budget: %s absent\n' "$tool"
      exit 0
    }
  done
  if ! unshare --map-root-user --pid --fork --mount-proc sh -c 'mount -t tmpfs tmpfs /tmp' >/dev/null 2>&1; then
    printf 'skip: fork budget: this host refuses an unprivileged user, PID, and mount namespace\n'
    exit 0
  fi
  # shellcheck disable=SC2016  # $0 belongs to the inner sh -c process.
  exec unshare --map-root-user --pid --fork --mount-proc \
    env FM_FORK_BUDGET_INNER=1 sh -c 'mount -t tmpfs tmpfs /tmp && exec bash "$0"' "${BASH_SOURCE[0]}"
fi

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

LANES=${FM_FORK_BUDGET_LANES:-4}
POLLS=${FM_FORK_BUDGET_POLLS:-8}
case "$LANES" in ''|*[!0-9]*|0) fail "FM_FORK_BUDGET_LANES must be a positive whole number, got '$LANES'" ;; esac
case "$POLLS" in ''|*[!0-9]*|0) fail "FM_FORK_BUDGET_POLLS must be a positive whole number, got '$POLLS'" ;; esac

# The budget per idle poll: a fixed home-wide part plus a part per lane. When
# this test was written the watcher measured about 136 + 38 per lane here (288
# for four lanes), down from about 246 + 147 per lane (833) before its per-poll
# and per-lane paths stopped forking for work a builtin can do. The budget
# leaves headroom for periodic work landing inside the measured span.
BUDGET_BASE=175
BUDGET_PER_LANE=55

fm_tmux_isolation_gate

HOME_DIR=$(fm_test_tmproot fm-watch-fork-budget) || fail "could not create the fixture home"
# The default socket the watcher's own tmux calls resolve under TMUX_TMPDIR.
TMUX_SOCKET="$HOME_DIR/tmux/tmux-$(id -u)/default"
STATE="$HOME_DIR/state"
OUT="$HOME_DIR/watch.out"
WAITER="$HOME_DIR/waiter.fifo"
WATCH_PID=

budget_cleanup() {
  [ -z "$WATCH_PID" ] || kill "$WATCH_PID" 2>/dev/null || true
  tmux -S "$TMUX_SOCKET" kill-server 2>/dev/null || true
}
trap 'budget_cleanup; fm_test_cleanup' EXIT

# A fork-free pause: read with a timeout on a FIFO opened read-write, which
# never delivers a line.
pause() {
  read -r -t 0.1 _ <> "$WAITER" || true
}

# The pid most recently allocated in this namespace, read without a fork.
last_pid_into() {  # <out-var>
  local _a _b _c _d _last
  read -r _a _b _c _d _last < /proc/loadavg || return 1
  printf -v "$1" '%s' "$_last"
}

# Wait, without forking, until the watcher has finished at least <n> polls.
wait_for_cycle() {  # <n> <limit-ticks>
  local want=$1 limit=$2 ticks=0 n
  while [ "$ticks" -lt "$limit" ]; do
    kill -0 "$WATCH_PID" 2>/dev/null || return 2
    n=0
    read -r n < "$STATE/.watcher-cycle" 2>/dev/null || n=0
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
    [ "$n" -lt "$want" ] || { CYCLE=$n; return 0; }
    pause
    ticks=$((ticks + 1))
  done
  return 1
}

make_home() {
  local i gen now
  mkdir -p "$STATE" "$HOME_DIR/config" "$HOME_DIR/data" "$HOME_DIR/projects" "$HOME_DIR/wt"
  mkdir -p "${TMUX_SOCKET%/*}"
  chmod 700 "${TMUX_SOCKET%/*}"
  mkfifo "$WAITER" || fail "could not create the pause FIFO"
  fm_git_init_commit "$HOME_DIR/wt" >/dev/null 2>&1 \
    || { git -C "$HOME_DIR/wt" init -q && git -C "$HOME_DIR/wt" -c user.name=test -c user.email=test@example.invalid \
      commit -q --allow-empty -m init; } || fail "could not create the lane worktree"
  export FM_HOME="$HOME_DIR" TMUX_TMPDIR="$HOME_DIR/tmux" FM_WORKTREE_CLEANUP=0
  unset TMUX TMUX_PANE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE FM_ROOT_OVERRIDE
  tmux -S "$TMUX_SOCKET" new-session -d -s lab -n keep 'exec sleep 100000' || fail "could not start the fixture tmux server"
  now=$(date +%s)
  i=1
  while [ "$i" -le "$LANES" ]; do
    tmux -S "$TMUX_SOCKET" new-window -d -t lab -n "fm-t$i" \
      "printf 'step %s done\n* Working... (5s - esc to interrupt)\n' $i; exec sleep 100000" \
      || fail "could not open lane $i"
    gen="g$now.$i.test"
    printf 'window=lab:fm-t%s\nkind=ship\nharness=claude\nworktree=%s\nendpoint_task_id=t%s\nmode=no-mistakes\nyolo=off\nbusy_gen=%s\n' \
      "$i" "$HOME_DIR/wt" "$i" "$gen" > "$STATE/t$i.meta"
    printf '%s\n' "$gen" > "$STATE/t$i.busy-gen"
    printf 'v1 gen=%s seq=1 state=busy source=claude-hook event=user-prompt-submit ts=%s\n' "$gen" "$now" > "$STATE/t$i.busy-state"
    printf 'working [at=%s]: fixture lane %s\n' "$now" "$i" > "$STATE/t$i.status"
    chmod 600 "$STATE/t$i.busy-gen" "$STATE/t$i.busy-state"
    i=$((i + 1))
  done
}

# Deliver and acknowledge whatever a first watcher run surfaces about the new
# home, so the measured watcher starts from a quiet queue.
settle_home() {
  local drain_out ack
  fm_run_timed 60 bash "$ROOT/bin/fm-watch.sh" > "$HOME_DIR/settle.out" 2>&1 || true
  drain_out=$(bash "$ROOT/bin/fm-wake-drain.sh" 2>&1) || true
  ack=$(printf '%s\n' "$drain_out" | sed -n 's/^WAKE_ACK_REQUIRED:.*fm-wake-drain\.sh //p' | tail -1)
  if [ -n "$ack" ]; then
    # shellcheck disable=SC2086 # The acknowledgement is the drain's own word list.
    bash "$ROOT/bin/fm-wake-drain.sh" $ack >/dev/null 2>&1 || fail "could not acknowledge the settling wake"
  fi
}

test_idle_poll_stays_inside_fork_budget() {
  local start_cycle start_pid end_cycle end_pid forks per_poll budget rc
  make_home
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$ROOT/bin/fm-timeout-lib.sh"
  settle_home
  FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_SECONDMATE_LIVENESS_SECS=99999999 \
    bash "$ROOT/bin/fm-watch.sh" > "$OUT" 2>&1 &
  WATCH_PID=$!
  # The first polls carry startup work; measure from the third.
  wait_for_cycle 3 1200; rc=$?
  [ "$rc" -eq 0 ] || fail "the watcher did not reach its third idle poll (rc=$rc): $(cat "$OUT")"
  start_cycle=$CYCLE
  last_pid_into start_pid || fail "could not read the last allocated pid"
  wait_for_cycle "$((start_cycle + POLLS))" 1200; rc=$?
  last_pid_into end_pid || fail "could not read the last allocated pid"
  [ "$rc" -eq 0 ] || fail "the watcher stopped polling an idle home (rc=$rc): $(cat "$OUT")"
  end_cycle=$CYCLE
  forks=$((end_pid - start_pid))
  per_poll=$((forks / (end_cycle - start_cycle)))
  budget=$((BUDGET_BASE + BUDGET_PER_LANE * LANES))
  [ "$per_poll" -le "$budget" ] \
    || fail "an idle poll over $LANES lanes created $per_poll processes, over the budget of $budget ($forks across polls $start_cycle-$end_cycle)"
  pass "an idle poll over $LANES lanes created $per_poll processes, inside the budget of $budget"
}

fm_test_run test_idle_poll_stays_inside_fork_budget
