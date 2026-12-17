#!/usr/bin/env bash
# Live guard for the worker browser relay denial (live-harness-optin family).
#
# omp's browser relay drives the operator's own signed-in Chrome when
# PI_BROWSER_RELAY=1 or the browser.relay setting is on, and omp reads the
# environment value before the setting. bin/fm-spawn.sh starts every ship and
# scout with PI_BROWSER_RELAY=0. tests/fm-spawn-browser-relay.test.sh runs the
# emitted launch against a probe; this guard runs the real bin/fm-spawn.sh
# against a private tmux server, lets it start the real omp binary, and reads
# the environment of the omp process it started.
#
# Nothing here reaches the operator's browser, profile, or credentials. The
# tmux server and the spawn start under env -i with an isolated HOME, whose omp
# settings turn browser.relay on, and the server environment carries the grant
# PI_BROWSER_RELAY=1. That HOME holds no model credentials, so the brief the
# worker receives never reaches a model and no tool call runs.
# A control omp started in the same server the way an operator starts a
# primary keeps the grant, which proves the grant was live there and that the
# spawn left the backend's environment alone.
#
# Refresh docs/verification/runtime-backends.md ("Worker browser relay denial")
# from this guard after an omp or tmux upgrade.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

fm_live_gate opt-in FM_SPAWN_BROWSER_RELAY_LIVE tmux omp git

REAL_TMUX=$(command -v tmux)
OMP_BIN=$(command -v omp)
SOCKET="fm-relay-live-$$"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-browser-relay-live.XXXXXX")
LAB=$(cd -P "$LAB" && pwd)
SHIP_ID="relay-live-ship-$$"
SCOUT_ID="relay-live-scout-$$"
GRANT=1

lab_tmux() {
  env -u TMUX -u TMUX_PANE -u TMUX_TMPDIR "$REAL_TMUX" -L "$SOCKET" "$@"
}

cleanup_all() {
  local id pane pid pids="" alive i=0
  for pane in $(lab_tmux list-panes -a -F '#{pane_pid}' 2>/dev/null); do
    pid=$(omp_pid_under "$pane") && pids="$pids $pid"
  done
  lab_tmux kill-server >/dev/null 2>&1 || true
  rm -f "/tmp/tmux-$(id -u)/$SOCKET" 2>/dev/null || true
  # omp writes state under the lab HOME as it exits, so the lab is removed
  # only once every omp the server started is gone.
  while [ -n "${pids// /}" ]; do
    alive=
    for pid in $pids; do
      kill -0 "$pid" 2>/dev/null && alive="$alive $pid"
    done
    pids=$alive
    [ -n "${pids// /}" ] || break
    if [ "$i" -ge 50 ]; then
      # shellcheck disable=SC2086 # one argument per pid
      kill -KILL $pids 2>/dev/null || true
      sleep 0.2
      break
    fi
    sleep 0.1
    i=$((i + 1))
  done
  for id in "$SHIP_ID" "$SCOUT_ID"; do
    rm -rf "/tmp/fm-$id" /tmp/fm-"$id"+* 2>/dev/null || true
  done
  if [ -n "${LAB:-}" ]; then
    # fm-spawn leaves each task's per-task git hooks directory read-only.
    chmod -R u+w "$LAB" 2>/dev/null || true
    rm -rf "$LAB"
  fi
  fm_test_cleanup
}
trap cleanup_all EXIT

note() { printf '# %s\n' "$1"; }

USER_HOME="$LAB/user-home"
HOME_DIR="$LAB/home"
PROJ_DIR="$LAB/project"
SHIM_DIR="$LAB/shim"
OPERATOR_DIR="$LAB/operator"
mkdir -p "$USER_HOME/.omp/agent" "$SHIM_DIR" "$OPERATOR_DIR"
printf 'browser:\n  relay: true\n' > "$USER_HOME/.omp/agent/config.yml"

# The spawn's tmux calls reach the private server only.
cat > "$SHIM_DIR/tmux" <<SH
#!/usr/bin/env bash
exec env -u TMUX_TMPDIR "$REAL_TMUX" -L "$SOCKET" "\$@"
SH
chmod +x "$SHIM_DIR/tmux"

# The pane types `treehouse get` and then waits for the pane to stand in an
# isolated worktree. This one opens the same kind of nested shell there.
install_treehouse() {  # <dir> <worktree>
  mkdir -p "$1"
  cat > "$1/treehouse" <<SH
#!/bin/sh
for arg in "\$@"; do
  [ "\$arg" = get ] || continue
  cd $(printf '%q' "$2") && exec /bin/bash --noprofile --norc -i
done
exit 0
SH
  chmod +x "$1/treehouse"
}

# Start the private server the way an operator's terminal would carry the
# grant: in the environment every new pane inherits. Panes run a bare bash so
# no profile rewrites PATH ahead of the fake treehouse.
start_server() {  # <pane-path>
  env -i HOME="$USER_HOME" PATH="$1" TERM=xterm-256color SHELL=/bin/bash \
    LANG="${LANG:-en_US.UTF-8}" USER="${USER:-}" LOGNAME="${LOGNAME:-${USER:-}}" \
    GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
    PI_BROWSER_RELAY="$GRANT" \
    "$REAL_TMUX" -L "$SOCKET" -f /dev/null new-session -d -s firstmate -n base -x 200 -y 50 \
    'exec /bin/bash --noprofile --norc -i' \
    || fail "could not start the private tmux server"
  lab_tmux set-option -g default-shell /bin/bash >/dev/null
  lab_tmux set-option -g default-command 'exec /bin/bash --noprofile --norc -i' >/dev/null
}

run_spawn() {  # <pane-path> <spawn-args...>
  local pane_path=$1
  shift
  env -i HOME="$USER_HOME" PATH="$SHIM_DIR:$pane_path" TERM=xterm-256color SHELL=/bin/bash \
    LANG="${LANG:-en_US.UTF-8}" USER="${USER:-}" LOGNAME="${LOGNAME:-${USER:-}}" \
    GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
    FM_TEST_SEAM=1 FM_GATE_REFUSE_BYPASS=1 \
    PI_BROWSER_RELAY="$GRANT" \
    FM_BACKEND=tmux FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" CLAUDE_CONFIG_DIR='' \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$@" 2>&1
}

# The first omp process under a pane, breadth first.
omp_pid_under() {  # <root-pid>
  local queue=$1 next pid comm
  while [ -n "${queue// /}" ]; do
    next=
    for pid in $queue; do
      comm=$(ps -o comm= -p "$pid" 2>/dev/null) || continue
      case "${comm##*/}" in
        omp)
          printf '%s\n' "$pid"
          return 0
          ;;
      esac
      next="$next $(pgrep -P "$pid" 2>/dev/null | tr '\n' ' ')"
    done
    queue=$next
  done
  return 1
}

# The environment a process was started with, one NAME=value per line.
process_environment() {  # <pid>
  if [ -r "/proc/$1/environ" ]; then
    tr '\0' '\n' < "/proc/$1/environ"
  else
    # BSD ps appends the environment to the command words.
    ps -E -o command= -p "$1" 2>/dev/null | tr ' ' '\n'
  fi
}

# Prints the PI_BROWSER_RELAY value the omp in <window> started with, or
# "unset". Waits for omp to appear and fails when its environment is unreadable.
window_relay_value() {  # <window> <label>
  local window=$1 label=$2 pane_pid pid="" i=0 environment value
  while [ "$i" -lt 60 ]; do
    pane_pid=$(lab_tmux display-message -p -t "firstmate:$window" '#{pane_pid}' 2>/dev/null || true)
    if [ -n "$pane_pid" ] && pid=$(omp_pid_under "$pane_pid"); then
      break
    fi
    pid=
    sleep 0.5
    i=$((i + 1))
  done
  [ -n "$pid" ] || fail "$label: no omp process started in window $window: $(lab_tmux capture-pane -p -t "firstmate:$window" -S -20 2>/dev/null)"
  environment=$(process_environment "$pid")
  case "$environment" in
    *"HOME=$USER_HOME"*) ;;
    *) fail "$label: could not read the environment of omp process $pid on this host" ;;
  esac
  value=$(printf '%s\n' "$environment" | sed -n 's/^PI_BROWSER_RELAY=//p' | tail -1)
  printf '%s\n' "${value:-unset}"
}

OMP_VERSION=$("$OMP_BIN" --version 2>/dev/null | head -1 | tr -d '\r')
TMUX_VERSION=$("$REAL_TMUX" -V 2>/dev/null)

fm_test_spawn_home "$HOME_DIR" omp
fm_git_worktree "$PROJ_DIR" "$LAB/wt-ship" "wt-relay-live-ship"
git -C "$PROJ_DIR" worktree add -q -b wt-relay-live-scout "$LAB/wt-scout" >/dev/null 2>&1 \
  || fail "could not add the scout worktree"

check_worker() {  # <kind> <id> <worktree>
  local kind=$1 id=$2 wt=$3 fake="$LAB/fake-$1" pane_path out value
  fm_test_spawn_brief "$HOME_DIR" "$id" "browser relay live guard $kind"
  install_treehouse "$fake" "$wt"
  pane_path="$fake:$PATH"
  lab_tmux has-session -t firstmate 2>/dev/null || start_server "$pane_path"
  lab_tmux set-environment -g PATH "$pane_path" >/dev/null
  if [ "$kind" = ship ]; then
    out=$(run_spawn "$pane_path" "$id" "$PROJ_DIR" --mode no-mistakes --yolo off) \
      || fail "$kind spawn failed: $out"
  else
    out=$(run_spawn "$pane_path" "$id" "$PROJ_DIR" --scout) \
      || fail "$kind spawn failed: $out"
  fi
  value=$(window_relay_value "fm-$id" "$kind worker") || exit 1
  assert_equals 0 "$value" "a real $kind omp started by fm-spawn must run with the browser relay denied"
  note "$kind worker: omp $OMP_VERSION started by bin/fm-spawn.sh on $TMUX_VERSION has PI_BROWSER_RELAY=$value"
}

check_worker ship "$SHIP_ID" "$LAB/wt-ship"
check_worker scout "$SCOUT_ID" "$LAB/wt-scout"

lab_tmux new-window -d -t firstmate: -n operator -c "$OPERATOR_DIR" \
  "OMP_SKIP_SETUP=1 exec $(printf '%q' "$OMP_BIN") --cwd $(printf '%q' "$OPERATOR_DIR")" \
  || fail "could not start the operator control omp"
control=$(window_relay_value operator "operator control") || exit 1
assert_equals "$GRANT" "$control" "an omp the operator starts in the same server must keep the relay grant"
note "operator control: omp started directly in the same server has PI_BROWSER_RELAY=$control"

pass "real ship and scout omp workers start with the browser relay denied while the operator's own omp keeps it"
