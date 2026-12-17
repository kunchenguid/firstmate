#!/usr/bin/env bash
# tests/fm-backend-hc-smoke.test.sh - real herdr-core smoke test for the hc
# session-provider adapter (bin/backends/hc.sh, docs/hc-backend.md).
# Every other hc suite fakes the CLI; this one drives the REAL hc binary, but
# only inside a lab session provisioned by bin/fm-hc-lab.sh: a unique
# fm-hclab-* HC_SESSION, scratch XDG roots, a pinned FM_HC_SOCKET, a
# real-fleet tripwire, and a teardown that sweeps the session's serve/hold
# daemons by their HC_SESSION env marker. tests/hc-test-safety.sh owns the
# only sanctioned teardown path and teardown failures propagate through the
# EXIT trap.
#
# Covers one task lifecycle through the bin/fm-backend.sh dispatcher: binary
# and generation gates, container ensure, create, submitted input, cwd
# tracking, capture, agent state for a shell and for an agent-named process,
# and a proven close.
#
# Skips cleanly (exit 0, "skip: hc not found ...") when no herdr-core binary
# is installed (optional-binary gate); to pin a specific binary run
# `FM_HC_BIN=/path/to/hc bash tests/fm-backend-hc-smoke.test.sh`. Once the
# binary is present, a provisioning or teardown failure is a FAIL, not a
# skip.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# The relaunch proof needs a readable process inventory. Run the smoke and
# its lab together on hosted Linux so unrelated runner processes stay outside
# their /proc. setpriv restores the CI user. Orphan fixtures from outside
# this namespace cannot have their owner PIDs checked here.
if [ "${RUNNER_ENVIRONMENT:-}" = github-hosted ] && [ "$(uname -s)" = Linux ]; then
  exec sudo -n unshare --pid --mount-proc --kill-child -- \
    setpriv --reuid "$UID" --regid "$(id -g)" --init-groups --reset-env -- \
    env HOME="$HOME" PATH="$PATH" TMPDIR="${TMPDIR:-/tmp}" FM_HC_BIN="${FM_HC_BIN:-}" \
    FM_TEST_SKIP_ORPHAN_REAP=1 bash "$ROOT/tests/fm-backend-hc-smoke.test.sh" --private-proc
fi

# shellcheck source=tests/lib.sh
. "$ROOT/tests/lib.sh"

# Binary resolution identical to the adapter, installer, and lab: FM_HC_BIN
# wins, then herdr-core, then the hc alias.
HC_BIN=${FM_HC_BIN:-}
[ -n "$HC_BIN" ] || HC_BIN=$(command -v herdr-core 2>/dev/null || true)
[ -n "$HC_BIN" ] || HC_BIN=$(command -v hc 2>/dev/null || true)
if [ -z "$HC_BIN" ] || [ ! -x "$HC_BIN" ]; then
  echo "skip: hc not found (install via bin/fm-install-hc.sh or set FM_HC_BIN)"
  exit 0
fi
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found (required by the hc adapter)"; exit 0; }
export FM_HC_BIN=$HC_BIN

# shellcheck source=tests/hc-test-safety.sh
. "$ROOT/tests/hc-test-safety.sh"

TMP_ROOT=$(fm_test_tmproot fm-backend-hc-smoke)
if [ "${1:-}" = --private-proc ]; then
  # A private runtime directory makes hc start its server and holders here.
  # The host systemd user manager would start them outside this PID namespace.
  export XDG_RUNTIME_DIR="$TMP_ROOT/runtime"
  mkdir -m 700 "$XDG_RUNTIME_DIR" || fail "could not create the lab runtime directory"
fi
relaunch_supported=false
case "$(uname -s)" in
  Linux|Darwin) relaunch_supported=true ;;
esac

STANDIN=$(fm_agent_standin "$TMP_ROOT/standin") || fail "no agent stand-in survives a foreign name here"
if "$relaunch_supported"; then
  mkdir -p "$TMP_ROOT/fakebin" "$TMP_ROOT/agent"
  cp "$STANDIN" "$TMP_ROOT/agent/codex"
  cat > "$TMP_ROOT/fakebin/codex" <<EOF
#!/bin/sh
case "\${1:-}" in
  --version) echo 'codex-cli 0.155.1'; exit 0 ;;
  --help) echo '--disable'; exit 0 ;;
esac
[ -n "\${FM_TASK_ID:-}" ] && [ -n "\${FM_TASK_INBOX:-}" ] || exit 42
printf '%s\n' "\$FM_TASK_ID" "\$HC_TERMINAL_ID" "\$PWD" > "\$PWD/launch-proof"
[ ! -e '$TMP_ROOT/codex-exit' ] || exit 0
exec '$TMP_ROOT/agent/codex' 60
EOF
  chmod +x "$TMP_ROOT/fakebin/codex"
  # Treehouse stand-in for a pooled slot: status reports the slot from a state
  # file (dirty, in-use, or leased:<holder>; dirty is the default because the
  # fixture slot carries uncommitted edits), and lease refuses only a slot
  # another holder leased, as the real command also leases an in-use slot.
  # status lists processes in the slot from treehouse.procs.
  cat > "$TMP_ROOT/fakebin/treehouse" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> '$TMP_ROOT/treehouse.log'
state=\$(cat '$TMP_ROOT/treehouse.state' 2>/dev/null || echo dirty)
slot=\$(cat '$TMP_ROOT/treehouse.slot' 2>/dev/null)
procs='[]'
[ ! -e '$TMP_ROOT/treehouse.procs' ] || procs='[{"pid":1}]'
case "\$1" in
  status)
    case "\$state" in
      leased:*)
        [ ! -e '$TMP_ROOT/treehouse.scanwarn' ] || echo 'warning: could not enumerate processes' >&2
        printf '[{"path":"%s","status":"leased","lease_holder":"%s","processes":%s}]\n' "\$slot" "\${state#leased:}" "\$procs" ;;
      *) printf '[{"path":"%s","status":"%s","processes":%s}]\n' "\$slot" "\$state" "\$procs" ;;
    esac ;;
  lease)
    [ "\$2" = 1 ] || exit 1
    case "\$state" in leased:*) exit 1 ;; esac
    # treehouse.race stands in for another home's get entering the slot just
    # before this lease, which Treehouse still grants.
    if [ -e '$TMP_ROOT/treehouse.race' ]; then
      rm -f '$TMP_ROOT/treehouse.race'
      : > '$TMP_ROOT/treehouse.procs'
    fi
    if [ -e '$TMP_ROOT/treehouse.rehome' ]; then
      printf 'task=%s\nhome=%s\n' "\$4" '$TMP_ROOT/other-home' > "\$(dirname "\$slot")/.fm-slot-owner"
    fi
    printf 'leased:%s\n' "\$4" > '$TMP_ROOT/treehouse.state'
    echo "\$slot" ;;
  *) exit 1 ;;
esac
EOF
  chmod +x "$TMP_ROOT/fakebin/treehouse"
  export PATH="$TMP_ROOT/fakebin:$PATH"
fi

HC_TEST_SES=$("$ROOT/bin/fm-hc-lab.sh" name smoke)

# The teardown's own result propagates: a fleet-tripwire failure or surviving
# session processes keep this run nonzero even on an otherwise-clean pass.
# Armed before provision so a half-provisioned session is still swept when
# the lab helper left a tripwire behind.
FIXTURE_DIRS=()
RUN_TAG="$$-$(date +%s)-$RANDOM"
home_launch_token() {
  local root
  root=$(cd "$FM_HOME_DIR" && pwd -P) || return 1
  printf '%s' "$root" | { sha256sum 2>/dev/null || shasum -a 256; } | awk '{print $1}'
}
cleanup_lab() {
  local rc=$?
  trap - EXIT
  # Keep the sweep's scan commands from inheriting the lab's process marker.
  unset HC_SESSION
  if hc_test_safe_teardown "$ROOT" "$HC_TEST_SES"; then
    for fixture_dir in "${FIXTURE_DIRS[@]}"; do
      rm -rf -- "$fixture_dir"
    done
  else
    rc=1
    echo "hc smoke: lab teardown did not confirm the lab stopped; retained task directories:" >&2
    printf '  %s\n' "${FIXTURE_DIRS[@]}" >&2
    echo "hc smoke: retained fixture root: $TMP_ROOT" >&2
    exit "$rc"
  fi
  fm_test_cleanup
  exit "$rc"
}
trap cleanup_lab EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
trap 'exit 131' QUIT

"$ROOT/bin/fm-hc-lab.sh" provision "$HC_TEST_SES" \
  || fail "hc lab could not provision with $HC_BIN"
HC_TEST_SOCK=$("$ROOT/bin/fm-hc-lab.sh" socket "$HC_TEST_SES")
[ -n "$HC_TEST_SOCK" ] || fail "hc lab provisioned without a socket"

hc_test_refuse_if_unsafe "$HC_TEST_SES" \
  || fail "provisioned session '$HC_TEST_SES' does not satisfy the lab safety contract"

HC_LAB_DIR=$(hc_test_lab_dir)/$HC_TEST_SES
export HC_SESSION=$HC_TEST_SES FM_HC_SOCKET=$HC_TEST_SOCK
export XDG_STATE_HOME="$HC_LAB_DIR/env/xdg-state" \
  XDG_CONFIG_HOME="$HC_LAB_DIR/env/xdg-config" \
  XDG_DATA_HOME="$HC_LAB_DIR/env/xdg-data"
unset HC_TERMINAL_ID HC_TERMINAL_SOCKET HC_SCOPE HC_SOCKET

FM_HOME_DIR=$TMP_ROOT/home
WORK_DIR=$TMP_ROOT/work
mkdir -p "$FM_HOME_DIR" "$WORK_DIR"
WORK_DIR=$(cd "$WORK_DIR" && pwd -P)
export FM_HOME=$FM_HOME_DIR FM_ROOT_OVERRIDE=$ROOT

# shellcheck source=/dev/null
. "$ROOT/bin/fm-backend.sh"
fm_backend_source hc || fail "could not source the hc adapter"

# wait_for <seconds> <cmd...>: poll a condition without a fixed sleep budget.
wait_for() {
  local tries=$(( $1 * 10 ))
  shift
  while [ "$tries" -gt 0 ]; do
    "$@" && return 0
    tries=$((tries - 1))
    sleep 0.1
  done
  return 1
}

LABEL=fm-smoke1
SES=$(fm_backend_hc_container_ensure) || fail "container_ensure failed"
assert_equals "$SES" "$HC_TEST_SES" "container_ensure names the lab session"
ADDR=$(fm_backend_hc_create_task "$SES" "$LABEL" "$WORK_DIR" "$WORK_DIR") || fail "create_task failed"
T="$SES:$ADDR"
fm_backend_target_exists hc "$T" "$LABEL" || fail "the new terminal must exist under its label"
pass "hc smoke: create_task started $T"

mkdir -p "$WORK_DIR/sub"
fm_backend_hc_send_text_line "$T" "cd sub" "$LABEL" || fail "send_text_line failed"
path_is_sub() { [ "$(fm_backend_hc_current_path "$T" "$LABEL")" = "$WORK_DIR/sub" ]; }
wait_for 10 path_is_sub || fail "current_path did not follow cd (got $(fm_backend_hc_current_path "$T" "$LABEL"))"
pass "hc smoke: current_path follows the shell's cwd"

fm_backend_hc_send_text_line "$T" "echo Smoke-Line-42" "$LABEL" || fail "send_text_line failed"
captured() { fm_backend_capture hc "$T" 50 "$LABEL" | grep -qx 'Smoke-Line-42'; }
wait_for 10 captured || fail "capture did not show the submitted command's output"
pass "hc smoke: send_text_line ran the command and capture shows its output"

verdict=$(fm_backend_hc_send_text_submit "$T" "echo Sub-Line-7" 1 0.4 0 "$LABEL")
case "$verdict" in
  empty|pending|pending-unproven|unknown) ;;
  *) fail "send_text_submit returned '$verdict', outside its vocabulary" ;;
esac
sub_captured() { fm_backend_capture hc "$T" 50 "$LABEL" | grep -qx 'Sub-Line-7'; }
wait_for 10 sub_captured || fail "send_text_submit's text never reached the terminal (verdict $verdict)"
pass "hc smoke: send_text_submit delivers through send --wait (verdict $verdict)"

assert_equals "$(fm_backend_agent_state hc "$T")" dead "an idle shell is dead"
if "$relaunch_supported"; then
  assert_equals "$(fm_backend_hc_relaunch_probe "$T" smoke1 "$FM_HOME_DIR")" idle \
    "relaunch proves the idle shell through the recorded core and local process table"
  assert_equals "$(fm_backend_hc_relaunch_probe "$T" wrong-task "$FM_HOME_DIR")" foreign \
    "matching process evidence cannot authorize another task's terminal"

  # Retain TUI keyboard modes in hc, and try the raw relaunch line in the shell.
  fm_backend_hc_send_text_line "$T" "printf '\\033[?2004h\\033[>1u'" "$LABEL" || fail "could not set TUI modes"
  # shellcheck disable=SC2016 # The lab shell expands the variable.
  assert_equals "$(fm_backend_hc_relaunch_probe "$T" smoke1 "$FM_HOME_DIR" 'printf "%s\n" "Raw-Line-$HC_TERMINAL_ID"')" submitted \
    "relaunch submits literal bytes without paste wrappers or CSI-u Enter"
  raw_captured() { fm_backend_capture hc "$T" 50 "$LABEL" | grep -qx "Raw-Line-$ADDR"; }
  wait_for 10 raw_captured || fail "the staged input did not run in the lab terminal"
  pass "hc smoke: relaunch input executes with stale TUI keyboard modes"

  assert_equals "$(FM_HC_SOCKET=/nonexistent/core.sock fm_backend_hc_relaunch_probe "$T" smoke1 "$FM_HOME_DIR")" unreadable \
    "an unavailable core cannot authorize relaunch"
fi

mkdir -p "$TMP_ROOT/bin/claude"
cp "$STANDIN" "$TMP_ROOT/bin/claude/claude"
if "$relaunch_supported"; then
  assert_equals "$(fm_backend_hc_relaunch_probe "$T" smoke1 "$FM_HOME_DIR" "exec $TMP_ROOT/bin/claude/claude 600")" submitted \
    "raw relaunch input starts the harness"
else
  fm_backend_hc_send_text_line "$T" "exec $TMP_ROOT/bin/claude/claude 600" "$LABEL" || fail "agent launch send failed"
fi
is_alive() { [ "$(fm_backend_agent_state hc "$T")" = alive ]; }
wait_for 10 is_alive || fail "agent_state did not report the agent-named foreground (got $(fm_backend_agent_state hc "$T"))"
if "$relaunch_supported"; then
  assert_equals "$(fm_backend_hc_relaunch_probe "$T" smoke1 "$FM_HOME_DIR")" occupied \
    "the running harness prevents relaunch"
fi
pass "hc smoke: agent_state reads dead for a shell and alive for an agent-named foreground"

fm_backend_kill hc "$T" || fail "kill failed"
assert_equals "$(fm_backend_agent_state hc "$T")" missing "a closed terminal is missing"
fm_backend_kill hc "$T" || fail "closing an already-closed terminal must be a silent success"
pass "hc smoke: kill closes and removes the terminal"

relaunch_fixture() {  # <id> <program...>
  ID=$1; shift
  PROJECT="$TMP_ROOT/project-$ID"
  WT="$TMP_ROOT/work-$ID"
  BRIEF="$FM_HOME_DIR/data/$ID/brief.md"
  META="$FM_HOME_DIR/state/$ID.meta"
  mkdir -p "${BRIEF%/*}" "${META%/*}" "$FM_HOME_DIR/projects" "$TMP_ROOT/user-home"
  FIXTURE_DIRS+=("/tmp/fm-$ID" "/tmp/fm-$ID+$(home_launch_token)")
  fm_git_init_commit "$PROJECT"
  if [ -n "${FIXTURE_POOL:-}" ]; then
    # A Treehouse pool slot claimed by this task and home.
    WT="$TMP_ROOT/pool-$ID/1/repo"
    mkdir -p "${WT%/repo}"
    git -C "$PROJECT" worktree add -q -b "task-$ID" "$WT" || fail "could not create fixture slot"
    printf '{}\n' > "$TMP_ROOT/pool-$ID/treehouse-state.json"
    printf 'task=%s\nhome=%s\n' "$ID" "$FM_HOME_DIR" > "$TMP_ROOT/pool-$ID/1/.fm-slot-owner"
    WT=$(cd "$WT" && pwd -P)
  else
    git clone --quiet "$PROJECT" "$WT" || fail "could not create fixture checkout"
    WT=$(cd "$WT" && pwd -P)
    git -C "$WT" checkout -qb "task-$ID" || fail "could not create fixture branch"
  fi
  fm_git_identity
  git -C "$WT" commit --allow-empty -qm 'Local unpublished work' || fail "could not create fixture commit"
  HEAD_BEFORE=$(git -C "$WT" rev-parse HEAD)
  printf 'preserved local edits\n' >> "$WT/README.md"
  printf '# Task\n\nContinue existing work.\n' > "$BRIEF"
  ADDR=$(fm_backend_hc_cli "$SES" run --bg --json --no-parent --no-notify ${FIXTURE_KEEP:+--keep} --cwd "$WT" \
    --label "firstmate.task=fm-$ID" --label "firstmate.home=$(fm_backend_hometag)" -- "$@" | jq -er .address) \
    || fail "could not start the relaunch fixture"
  T="$SES:$ADDR"
  fm_write_meta "$META" "window=$T" "endpoint_task_id=$ID" "worktree=$WT" "project=$PROJECT" \
    harness=codex kind=ship mode=local-only yolo=off "branch=task-$ID" backend=hc \
    "hc_session=$SES" "hc_terminal=$ADDR" ${FIXTURE_KEEP:+hc_keep=1}
}

run_relaunch() {  # <fm-control.sh|fm-spawn.sh> <args...>
  local script=$1; shift
  env -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_DATA_OVERRIDE \
    -u FM_PROJECTS_OVERRIDE FM_HOME="$FM_HOME_DIR" HOME="$TMP_ROOT/user-home" FM_SPAWN_NO_GUARD=1 \
    FM_CONTROL_POLL=0.1 FM_CONTROL_LAUNCH_WAIT=10 "$ROOT/bin/$script" "$ID" "$@"
}

refuses_relaunch() {  # <unreadable|occupied>
  local verdict=$1 out before
  before=$(cat "$META")
  if out=$(run_relaunch fm-control.sh relaunch --note 'Preserve working tree' 2>&1); then
    fail "fm-control accepted an hc terminal with state $verdict"
  fi
  assert_contains "$out" "terminal reads '$verdict'" "fm-control names the refused state"
  if out=$(run_relaunch fm-spawn.sh --relaunch 2>&1); then
    fail "fm-spawn accepted an hc terminal with state $verdict"
  fi
  assert_contains "$out" "terminal reads '$verdict'" "fm-spawn names the refused state"
  assert_equals "$(cat "$META")" "$before" "a refusal preserves the task record"
  [ ! -e "$WT/launch-proof" ] || fail "a refusal launched a new worker"
}

prove_replacement() {
  local endpoint=${1:-$ADDR}
  launch_exists() { [ -s "$WT/launch-proof" ]; }
  wait_for 10 launch_exists || fail "the replacement did not execute with its task environment"
  assert_equals "$(cat "$WT/launch-proof")" "$ID"$'\n'"$endpoint"$'\n'"$WT" "replacement identity and cwd"
  assert_equals "$(git -C "$WT" rev-parse HEAD)" "$HEAD_BEFORE" "relaunch keeps the unpublished commit"
  assert_contains "$(cat "$WT/README.md")" 'preserved local edits' 'relaunch keeps uncommitted work'
  assert_equals "$(fm_meta_get "$META" hc_terminal)" "$endpoint" "task record follows the replacement endpoint"
}

start_detached_worker() {  # <inbox>
  FM_TASK_ID=$ID FM_TASK_INBOX=$1 python3 -c '
import os
import sys
import time
from pathlib import Path

os.setsid()
Path(f"{sys.argv[1]}{os.getpid()}").touch()
time.sleep(60)
' "$TMP_ROOT/detached-" &
  survivor=$!
  wait_for 10 test -f "$TMP_ROOT/detached-$survivor" || fail "the worker did not enter a separate OS session"
}

if "$relaunch_supported"; then
  relaunch_fixture "hcidle-$RUN_TAG" /bin/sh
  idle_shell() { [ "$(fm_backend_hc_relaunch_probe "$T" "$ID" "$FM_HOME_DIR/state")" = idle ]; }
  wait_for 10 idle_shell || fail "plain sh never became an idle relaunch target"
  FM_HC_SOCKET=/nonexistent/core.sock refuses_relaunch unreadable
  start_detached_worker "$FM_HOME_DIR/state/$ID.inbox"
  refuses_relaunch occupied
  kill -0 "$survivor" || fail "relaunch stopped the surviving worker process"
  kill "$survivor" && wait "$survivor" 2>/dev/null || true
  # A home owns its inbox namespace even if another home uses the same task ID.
  mkdir -p "$TMP_ROOT/other-home/state"
  start_detached_worker "$TMP_ROOT/other-home/state/$ID.inbox"
  fm_backend_hc_send_text_line "$T" "printf '\\033[?2004h\\033[>1u'" "fm-$ID" || fail "could not seed stale TUI modes"
  out=$(run_relaunch fm-control.sh relaunch --note 'Continue from the local commit' 2>&1) || fail "$out"
  kill -0 "$survivor" || fail "relaunch stopped the other home's worker process"
  kill "$survivor" && wait "$survivor" 2>/dev/null || true
  assert_contains "$out" "relaunched $ID" "fm-control verified the running replacement"
  prove_replacement
  pass "hc smoke: both relaunch commands refuse unreadable and occupied targets, and control relaunches bare sh in place"

  relaunch_fixture "hcpane-$RUN_TAG" /bin/sh
  wait_for 10 idle_shell || fail "plain sh never became an idle relaunch target"
  mkdir -p "$FM_HOME_DIR/config"
  : > "$FM_HOME_DIR/config/launch-env-allowlist"
  : > "$TMP_ROOT/codex-exit"
  fm_backend_hc_send_text_line "$T" "export FM_HOME=/stale/home FM_TASK_ID=stale-task" "fm-$ID" || fail "could not seed the pane environment"
  out=$(run_relaunch fm-spawn.sh --relaunch 2>&1) || fail "$out"
  prove_replacement
  # The stand-in reads the exit sentinel after writing its proof, so keep it until the worker is gone.
  wait_for 10 idle_shell || fail "the worker did not exit back to the pane shell"
  rm -f "$TMP_ROOT/codex-exit" "$FM_HOME_DIR/config/launch-env-allowlist" "$TMP_ROOT/pane-env"
  fm_backend_hc_send_text_line "$T" "printf '%s\\n' \"\$FM_HOME\" \"\$FM_TASK_ID\" > '$TMP_ROOT/pane-env'" "fm-$ID" || fail "could not query the pane environment"
  wait_for 10 test -s "$TMP_ROOT/pane-env" || fail "the pane did not report its environment"
  assert_equals "$(cat "$TMP_ROOT/pane-env")" "$FM_HOME_DIR"$'\n'"$ID" "the pane shell keeps this home and task with the launch allowlist on"
  pass "hc smoke: relaunch with the launch allowlist leaves the pane shell on this home and task"

  relaunch_fixture "hcread-$RUN_TAG" /bin/sh
  wait_for 10 idle_shell || fail "plain sh never became an idle relaunch target"
  # The shell waits in read, which still looks like an idle shell.
  fm_backend_hc_send_text_line "$T" "read swallowed" "fm-$ID" || fail "could not start read in the shell"
  sleep 0.5
  idle_shell || fail "a shell blocked in read should still read as an idle shell"
  if out=$(run_relaunch fm-spawn.sh --relaunch 2>&1); then
    fail "relaunch reported success for a launch line the shell never ran"
  fi
  assert_contains "$out" "did not run it" "relaunch names the unexecuted launch line"
  case "$out" in *"worker may have started"*|*"a worker may still start"*) fail "a reclaimed launch file also warned that a worker may have started: $out" ;; esac
  [ ! -e "$WT/launch-proof" ] || fail "the swallowed launch line started a worker"
  for launch_file in "/tmp/fm-$ID+$(home_launch_token)"/launch.*.sh; do
    [ ! -e "$launch_file" ] || fail "the unexecuted launch file $launch_file was left behind"
  done
  out=$(run_relaunch fm-control.sh relaunch --note 'Continue after the refused launch' 2>&1) || fail "$out"
  prove_replacement
  pass "hc smoke: relaunch refuses a launch line a shell in read took as data, and a retry then launches"

  relaunch_fixture "hcfinished-$RUN_TAG" /bin/sh -c 'exit 0'
  terminal_finished() { [ "$(fm_backend_hc_relaunch_probe "$T" "$ID" "$FM_HOME_DIR/state")" = finished ]; }
  wait_for 10 terminal_finished || fail "the terminal did not prove it was finished"
  out=$(run_relaunch fm-spawn.sh --relaunch 2>&1) || fail "$out"
  replacement=$(fm_meta_get "$META" hc_terminal)
  [ "$replacement" != "$ADDR" ] || fail "a finished terminal should be rebound"
  prove_replacement "$replacement"
  assert_equals "$(fm_backend_hc_relaunch_probe "$T" "$ID" "$FM_HOME_DIR/state")" occupied \
    "finished terminal proof still sees surviving worker identity after rebinding"
  pass "hc smoke: direct relaunch rebinds a finished terminal while preserving the checkout"

  FIXTURE_POOL=1 relaunch_fixture "hcpool-$RUN_TAG" /bin/sh -c 'exit 0'
  printf '%s\n' "$WT" > "$TMP_ROOT/treehouse.slot"
  wait_for 10 terminal_finished || fail "the pooled terminal did not prove it was finished"
  before=$(cat "$META")
  for taken in leased:other-task in-use; do
    printf '%s\n' "$taken" > "$TMP_ROOT/treehouse.state"
    if out=$(run_relaunch fm-spawn.sh --relaunch 2>&1); then
      fail "relaunch rebound a pool slot reported as $taken"
    fi
    assert_contains "$out" "could not be leased durably" "relaunch names the lost slot lease ($taken)"
    assert_equals "$(cat "$META")" "$before" "a refused slot ($taken) preserves the task record"
    assert_equals "$(cat "$TMP_ROOT/treehouse.state")" "$taken" "a refused slot ($taken) is left untouched"
    [ ! -e "$WT/launch-proof" ] || fail "a refused slot ($taken) launched a new worker"
    if [ "$taken" = in-use ]; then
      ! grep -q '^lease ' "$TMP_ROOT/treehouse.log" || fail "relaunch asked Treehouse to lease an in-use slot"
    fi
  done
  rm -f "$TMP_ROOT/treehouse.state" "$TMP_ROOT/treehouse.log"
  # Another home's get enters the free slot between the status read and the lease.
  : > "$TMP_ROOT/treehouse.race"
  if out=$(run_relaunch fm-spawn.sh --relaunch 2>&1); then
    fail "relaunch rebound a pool slot another home entered before the lease"
  fi
  assert_contains "$out" "could not be verified as exclusively held" "relaunch names the slot another holder entered"
  assert_equals "$(cat "$META")" "$before" "a slot entered before the lease preserves the task record"
  assert_equals "$(cat "$TMP_ROOT/treehouse.state")" "leased:$ID" "the lease taken over another holder stays held"
  [ ! -e "$WT/launch-proof" ] || fail "a slot entered before the lease launched a new worker"
  # A retry that finds the lease already held still sees the other holder.
  if out=$(run_relaunch fm-spawn.sh --relaunch 2>&1); then
    fail "a retry rebound a pool slot another holder is still using"
  fi
  assert_contains "$out" "could not be verified as exclusively held" "a retry still names the slot another holder is using"
  [ ! -e "$WT/launch-proof" ] || fail "a retry launched into a slot another holder is using"
  rm -f "$TMP_ROOT/treehouse.state" "$TMP_ROOT/treehouse.log" "$TMP_ROOT/treehouse.procs"
  : > "$TMP_ROOT/treehouse.scanwarn"
  if out=$(run_relaunch fm-spawn.sh --relaunch 2>&1); then
    fail "relaunch trusted a lease check whose Treehouse process scan warned"
  fi
  assert_contains "$out" "could not be verified as exclusively held" "an unverified process scan refuses the slot"
  assert_equals "$(cat "$META")" "$before" "an unverified process scan preserves the task record"
  [ ! -e "$WT/launch-proof" ] || fail "an unverified process scan launched a new worker"
  rm -f "$TMP_ROOT/treehouse.scanwarn" "$TMP_ROOT/treehouse.state" "$TMP_ROOT/treehouse.log"
  claim_file="$(dirname "$WT")/.fm-slot-owner"
  claim_before=$(cat "$claim_file")
  : > "$TMP_ROOT/treehouse.rehome"
  if out=$(run_relaunch fm-spawn.sh --relaunch 2>&1); then
    fail "relaunch rebound a slot claimed for the same task by another home during the lease"
  fi
  assert_contains "$out" "could no longer be verified as this task's and home's" "a claim moved to another home during the lease is refused"
  assert_equals "$(cat "$META")" "$before" "a claim moved to another home preserves the task record"
  [ ! -e "$WT/launch-proof" ] || fail "a claim moved to another home launched a new worker"
  rm -f "$TMP_ROOT/treehouse.rehome" "$TMP_ROOT/treehouse.state" "$TMP_ROOT/treehouse.log"
  printf '%s\n' "$claim_before" > "$claim_file"
  for homeless in "task=$ID" "task=$ID
home="; do
    printf '%s\n' "$homeless" > "$claim_file"
    if out=$(cd "$FM_HOME_DIR" && run_relaunch fm-spawn.sh --relaunch 2>&1); then
      fail "relaunch rebound a slot whose claim names no home"
    fi
    assert_contains "$out" "no longer has a verifiable claim" "a claim without a recorded home is refused"
    assert_equals "$(cat "$META")" "$before" "a claim without a home preserves the task record"
    [ ! -e "$WT/launch-proof" ] || fail "a claim without a home launched a new worker"
    rm -f "$TMP_ROOT/treehouse.state" "$TMP_ROOT/treehouse.log"
  done
  printf '%s\n' "$claim_before" > "$claim_file"
  out=$(run_relaunch fm-spawn.sh --relaunch 2>&1) || fail "$out"
  assert_equals "$(cat "$TMP_ROOT/treehouse.state")" "leased:$ID" "relaunch left the slot leased to the task in Treehouse state"
  prove_replacement "$(fm_meta_get "$META" hc_terminal)"
  pass "hc smoke: a pooled rebind leases its slot in Treehouse and refuses a slot another holder took or entered before the lease"

  keep_of() { fm_backend_hc_cli "$SES" get --json "$1" | jq -r '.keep // false'; }
  relaunch_fixture "hcplain-$RUN_TAG" /bin/sh -c 'exit 0'
  wait_for 10 terminal_finished || fail "the plain terminal did not prove it was finished"
  out=$(FM_HC_KEEP_TASKS=1 run_relaunch fm-spawn.sh --relaunch 2>&1) || fail "$out"
  replacement=$(fm_meta_get "$META" hc_terminal)
  [ "$replacement" != "$ADDR" ] || fail "a finished terminal should be rebound"
  assert_equals "$(keep_of "$replacement")" false "an ordinary task ignores the ambient keep variable"
  assert_equals "$(fm_meta_get "$META" hc_keep)" "" "the record stays without hc_keep"
  pass "hc smoke: relaunch of an ordinary task ignores the ambient keep variable"

  if bash -c '. "$1/bin/fm-backend.sh"; fm_backend_source hc && fm_backend_hc_version_check 0.1.15' _ "$ROOT" 2>/dev/null; then
    FIXTURE_KEEP=1 relaunch_fixture "hckept-$RUN_TAG" /bin/sh -c 'exit 0'
    wait_for 10 terminal_finished || fail "the kept terminal did not prove it was finished"
    out=$(unset FM_HC_KEEP_TASKS; run_relaunch fm-spawn.sh --relaunch 2>&1) || fail "$out"
    replacement=$(fm_meta_get "$META" hc_terminal)
    [ "$replacement" != "$ADDR" ] || fail "a finished kept terminal should be rebound"
    assert_equals "$(keep_of "$replacement")" true "a recorded kept task stays kept without the ambient variable"
    assert_equals "$(fm_meta_get "$META" hc_keep)" 1 "the record keeps hc_keep"
    pass "hc smoke: relaunch keeps a recorded kept task kept"
  fi
fi
echo FM_TEST_COMPLETE
