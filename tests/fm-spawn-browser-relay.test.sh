#!/usr/bin/env bash
# tests/fm-spawn-browser-relay.test.sh - ship and scout workers must start with
# PI_BROWSER_RELAY=0, omp's kill switch for its relay into the operator's own
# signed-in Chrome, while a secondmate keeps whatever the operator chose.
#
# The assertions never read bin/fm-spawn.sh's source. They drive the real spawn
# against a fake pane and a real isolated git worktree, then EXECUTE the launch
# command the pane actually received, under a synthetic pane environment that
# carries the relay grant, with the harness binary replaced by a probe that
# prints the value it was started with. What the probe prints is what a real
# agent, and every omp process it starts, would have received.
#
# The denial is one kind-gated export ahead of every launch shape, so the cases
# pair kind, launch shape (omp template, compound raw command, and the codex
# template on relaunch), and allowlist posture: each value of each is exercised
# once, without paying a spawn for every combination. The T3 Code harness
# environment is covered in tests/fm-backend-t3code.test.sh, and
# tests/fm-spawn-browser-relay-live-e2e.test.sh is the live guard.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

CONTROL="$ROOT/bin/fm-control.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-browser-relay)

# fm-spawn stages each task's launch under /tmp/fm-<id>, outside the fixture
# roots fm_test_cleanup removes, so every id spawned here is removed on exit.
SPAWNED_IDS=()
# Run-specific id token: concurrent runs from other worktrees never share a
# /tmp/fm-<id> directory, so this cleanup removes only what this run staged.
RUN_TOKEN="r$$"
cleanup_task_tmp() {
  local id
  for id in "${SPAWNED_IDS[@]:-}"; do
    [ -n "$id" ] || continue
    rm -rf "/tmp/fm-$id" /tmp/fm-"$id"+* 2>/dev/null
  done
  fm_test_cleanup
}
trap cleanup_task_tmp EXIT

# The synthetic relay grant every pane below carries. A launch that merely
# forwarded the ambient environment would hand it to the worker.
GRANT=1

# make_case <name> <harness> <id>...
# Echoes "<case-dir>|<home>|<project>|<worktree>|<fakebin>|<launch-log>|<pane-log>".
make_case() {
  local name=$1 harness=$2 case_dir home proj wt fakebin launchlog panelog id
  shift 2
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  launchlog="$case_dir/launch.log"
  panelog="$case_dir/pane.log"
  fakebin=$(fm_test_make_spawn_fakebin "$case_dir/fake" omp)
  fm_test_fake_sleep_noop "$fakebin"
  fm_test_spawn_home "$home" "$harness"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  for id in "$@"; do
    fm_test_spawn_brief "$home" "$id"
  done
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin|$launchlog|$panelog"
}

read_case() {
  IFS='|' read -r CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR LAUNCH_LOG PANE_LOG <<EOF
$1
EOF
}

run_case_spawn() {
  : > "$LAUNCH_LOG"
  : > "$PANE_LOG"
  FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" FM_FAKE_PANE_LOG="$PANE_LOG" \
    fm_test_run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$@"
}

# Replace the harness binary with a probe that reports the relay switch it was
# started with.
install_relay_probe() {  # <fakebin> <harness>
  cat > "$1/$2" <<'SH'
#!/bin/sh
printf '%s\n' "${PI_BROWSER_RELAY-unset}"
SH
  chmod +x "$1/$2"
}

# Allowlist the grant itself, so the cleared launch environment forwards it:
# an operator who passes the relay through on purpose still must not hand it
# to a worker.
allowlist_grant() {  # <home>
  printf '%s\n' PI_BROWSER_RELAY > "$1/config/launch-env-allowlist"
}

# Run the emitted launch command in a synthetic pane shell carrying the grant.
# The pane exports run first, as they do in the real pane shell.
#   emitted_launch_relay <fakebin> <launch-log> <pane-log>
emitted_launch_relay() {
  local fakebin=$1 launchlog=$2 panelog=$3 launch preamble
  launch=$(cat "$launchlog")
  preamble=$(grep '^export ' "$panelog")
  env -i HOME="$TMP_ROOT/pane-home" PATH="$fakebin:$PATH" TERM=xterm \
    TMUX=synthetic-pane PI_BROWSER_RELAY="$GRANT" \
    /bin/sh -c "$preamble
$launch"
}

make_secondmate_home() {  # <dir> <id>
  local sm=$1 id=$2
  mkdir -p "$sm/bin" "$sm/data"
  printf '# Firstmate\n' > "$sm/AGENTS.md"
  printf '%s\n' "$id" > "$sm/.fm-secondmate-home"
  printf 'charter for %s\n' "$id" > "$sm/data/charter.md"
  printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$sm/.gitignore"
  git -C "$sm" init -q -b main
}

# A command-prefix assignment only covers the first simple command, so the
# compound raw launch `cd <dir> && ./probe` must still start the probe with the
# relay denied.
test_ship_and_scout_launches_deny_the_relay() {
  local spec kind shape setting name id rec out status seen
  # <kind>:<launch shape>:<allowlist posture>; see the header for the pairing.
  for spec in ship:omp:absent scout:raw-compound:allowlisted; do
    IFS=: read -r kind shape setting <<EOF
$spec
EOF
    name="$kind-$shape-$setting"
    id="$name-$RUN_TOKEN-a1"
    SPAWNED_IDS+=("$id")
    rec=$(make_case "$name" omp "$id")
    read_case "$rec"
    [ "$setting" = absent ] || allowlist_grant "$HOME_DIR"
    set --
    if [ "$shape" = raw-compound ]; then
      mkdir -p "$CASE_DIR/agent-cwd"
      install_relay_probe "$CASE_DIR/agent-cwd" probe
      set -- "cd $CASE_DIR/agent-cwd && ./probe"
    fi
    if [ "$kind" = ship ]; then
      out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off "$@")
    else
      out=$(run_case_spawn "$id" "$PROJ_DIR" --scout "$@")
    fi
    status=$?
    expect_code 0 "$status" "$name spawn should succeed: $out"
    install_relay_probe "$FAKEBIN_DIR" omp
    seen=$(emitted_launch_relay "$FAKEBIN_DIR" "$LAUNCH_LOG" "$PANE_LOG") \
      || fail "$name: the emitted launch failed to run"
    assert_equals 0 "$seen" \
      "a $kind worker ($shape launch, allowlist $setting) must start with the operator's browser relay denied"
  done
  pass "ship and scout launches deny the browser relay through the omp template and a compound raw launch, with and without an allowlisted grant"
}

# The allowlisted grant is the posture that would carry the operator's relay
# through the cleared launch environment, so the secondmate must still see it.
test_secondmate_keeps_the_operator_relay() {
  local id="sm-allowlisted-$RUN_TOKEN" rec out status seen
  SPAWNED_IDS+=("$id")
  rec=$(make_case secondmate-allowlisted omp "$id")
  read_case "$rec"
  allowlist_grant "$HOME_DIR"
  make_secondmate_home "$CASE_DIR/secondmate-home" "$id"
  out=$(run_case_spawn "$id" "$CASE_DIR/secondmate-home" --secondmate)
  status=$?
  expect_code 0 "$status" "secondmate spawn with an allowlisted grant should succeed: $out"
  install_relay_probe "$FAKEBIN_DIR" omp
  seen=$(emitted_launch_relay "$FAKEBIN_DIR" "$LAUNCH_LOG" "$PANE_LOG") \
    || fail "secondmate: the emitted launch failed to run"
  assert_equals "$GRANT" "$seen" "a secondmate must keep the operator's relay choice"
  pass "a secondmate launch keeps the operator's browser relay choice"
}

# --- relaunch ---------------------------------------------------------------
#
# bin/fm-control.sh relaunch stops the agent and rebuilds the launch through
# bin/fm-spawn.sh --relaunch, so this drives the operator-facing verb. The stub
# models just enough pane lifecycle for that transaction: the harness exit
# command leaves a bare shell behind, and the launch literal starts the harness
# again.
make_relaunch_stub() {  # <case-dir>
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
case "${1:-}" in
  send-keys)
    shift
    literal=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    payload=${1:-}
    if [ "$literal" = 1 ]; then
      case "$payload" in
        ". '"*"'")
          staged=${payload#". '"}
          staged=${staged%"'"}
          [ ! -f "$staged" ] || { payload=$(cat "$staged"); printf '%s\n' "$payload" > "$D/launch"; }
          ;;
      esac
      printf '%s\n' "$payload" >> "$D/literal"
      case "$payload" in
        /exit|/quit) printf 'zsh' > "$D/command" ;;
        *'encode launch-brief'*) printf 'codex' > "$D/command" ;;
      esac
    else
      printf '%s\n' "$payload" >> "$D/keys"
    fi
    exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *cursor_y*) printf '1\n'; exit 0 ;;
        *pane_current_command*) cat "$D/command"; printf '\n'; exit 0 ;;
        *pane_current_path*) cat "$D/cwd"; printf '\n'; exit 0 ;;
      esac
    done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane) printf '╭────╮\n│    │\n╰────╯\n'; exit 0 ;;
  list-windows) [ -f "$D/windows" ] && cat "$D/windows"; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  cat > "$fb/sleep" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fb/sleep"
}

# The relaunch runs with the grant allowlisted: a rebuilt launch that lost the
# export would forward the grant through the cleared environment.
test_relaunch_rebuilds_the_denial() {
  local dir home proj wt id="relaunch-$RUN_TOKEN-a1" out status seen launch preamble
  SPAWNED_IDS+=("$id")
  dir="$TMP_ROOT/relaunch"
  home="$dir/home"
  proj="$dir/proj"
  wt="$dir/wt"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$dir/fake"
  touch "$home/state/.last-watcher-beat"
  allowlist_grant "$home"
  make_relaunch_stub "$dir"
  fm_git_worktree "$proj" "$wt" wt-relaunch
  fm_test_spawn_brief "$home" "$id"
  : > "$dir/fake/literal"
  : > "$dir/fake/keys"
  printf 'codex' > "$dir/fake/command"
  printf '%s\n' "fm-$id" > "$dir/fake/windows"
  printf '%s' "$wt" > "$dir/fake/cwd"
  {
    echo "window=fmses:fm-$id"
    echo "endpoint_task_id=$id"
    echo "worktree=$wt"
    echo "project=$proj"
    echo "harness=codex"
    echo "kind=ship"
    echo "mode=no-mistakes"
    echo "yolo=off"
    echo "tasktmp=$dir/tasktmp"
    echo "model=default"
    echo "effort=default"
  } > "$home/state/$id.meta"

  mkdir -p "$dir/user-home"
  out=$(env PATH="$dir/fakebin:$PATH" FM_HOME="$home" FM_FAKE_DIR="$dir/fake" \
    HOME="$dir/user-home" CLAUDE_CONFIG_DIR='' FM_SPAWN_NO_GUARD=1 \
    FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 FM_CONTROL_LAUNCH_WAIT=0.05 \
    "$CONTROL" "$id" relaunch --note 'replacement continues the same task' 2>&1)
  status=$?
  expect_code 0 "$status" "relaunch should succeed: $out"

  launch=$(cat "$dir/fake/launch" 2>/dev/null)
  [ -n "$launch" ] || fail "relaunch sent no replacement launch command"
  install_relay_probe "$dir/fakebin" codex
  preamble=$(grep '^export ' "$dir/fake/keys")
  seen=$(env -i HOME="$dir/user-home" PATH="$dir/fakebin:$PATH" TERM=xterm \
    TMUX=synthetic-pane PI_BROWSER_RELAY="$GRANT" \
    /bin/sh -c "$preamble
$launch") \
    || fail "relaunch: the replacement launch failed to run"
  assert_equals 0 "$seen" \
    "a relaunched worker must start with the browser relay denied, exactly as a fresh spawn does"
  pass "relaunch rebuilds the browser relay denial for the replacement worker"
}

test_ship_and_scout_launches_deny_the_relay
test_secondmate_keeps_the_operator_relay
test_relaunch_rebuilds_the_denial
