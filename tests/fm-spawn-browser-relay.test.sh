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
# The T3 Code harness environment is covered in tests/fm-backend-t3code.test.sh,
# and tests/fm-spawn-browser-relay-live-e2e.test.sh is the live guard.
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

test_ship_and_scout_launches_deny_the_relay() {
  local kind harness setting name id rec out status seen
  for kind in ship scout; do
    for harness in omp codex; do
      for setting in absent allowlisted; do
        name="$kind-$harness-$setting"
        id="$name-$RUN_TOKEN-a1"
        SPAWNED_IDS+=("$id")
        rec=$(make_case "$name" "$harness" "$id")
        read_case "$rec"
        [ "$setting" = absent ] || allowlist_grant "$HOME_DIR"
        if [ "$kind" = ship ]; then
          out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off)
        else
          out=$(run_case_spawn "$id" "$PROJ_DIR" --scout)
        fi
        status=$?
        expect_code 0 "$status" "$name spawn should succeed: $out"
        install_relay_probe "$FAKEBIN_DIR" "$harness"
        seen=$(emitted_launch_relay "$FAKEBIN_DIR" "$LAUNCH_LOG" "$PANE_LOG") \
          || fail "$name: the emitted launch failed to run"
        assert_equals 0 "$seen" \
          "a $kind $harness worker (allowlist $setting) must start with the operator's browser relay denied"
      done
    done
  done
  pass "ship and scout launches deny the browser relay for omp and non-omp workers, with and without an allowlisted grant"
}

test_secondmate_keeps_the_operator_relay() {
  local setting id rec out status seen
  for setting in absent allowlisted; do
    id="sm-$setting-$RUN_TOKEN"
    SPAWNED_IDS+=("$id")
    rec=$(make_case "secondmate-$setting" omp "$id")
    read_case "$rec"
    [ "$setting" = absent ] || allowlist_grant "$HOME_DIR"
    make_secondmate_home "$CASE_DIR/secondmate-home" "$id"
    out=$(run_case_spawn "$id" "$CASE_DIR/secondmate-home" --secondmate)
    status=$?
    expect_code 0 "$status" "secondmate spawn with allowlist $setting should succeed: $out"
    install_relay_probe "$FAKEBIN_DIR" omp
    seen=$(emitted_launch_relay "$FAKEBIN_DIR" "$LAUNCH_LOG" "$PANE_LOG") \
      || fail "secondmate, allowlist $setting: the emitted launch failed to run"
    assert_equals "$GRANT" "$seen" \
      "a secondmate (allowlist $setting) must keep the operator's relay choice"
  done
  pass "a secondmate launch keeps the operator's browser relay choice in both allowlist postures"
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

test_relaunch_rebuilds_the_denial() {
  local setting dir home proj wt id out status seen launch preamble
  for setting in absent allowlisted; do
    id="relaunch-$setting-$RUN_TOKEN-a1"
    SPAWNED_IDS+=("$id")
    dir="$TMP_ROOT/relaunch-$setting"
    home="$dir/home"
    proj="$dir/proj"
    wt="$dir/wt"
    mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$dir/fake"
    touch "$home/state/.last-watcher-beat"
    [ "$setting" = absent ] || allowlist_grant "$home"
    make_relaunch_stub "$dir"
    fm_git_worktree "$proj" "$wt" "wt-relaunch-$setting"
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
    expect_code 0 "$status" "relaunch with allowlist $setting should succeed: $out"

    launch=$(cat "$dir/fake/launch" 2>/dev/null)
    [ -n "$launch" ] || fail "relaunch with allowlist $setting sent no replacement launch command"
    install_relay_probe "$dir/fakebin" codex
    preamble=$(grep '^export ' "$dir/fake/keys")
    seen=$(env -i HOME="$dir/user-home" PATH="$dir/fakebin:$PATH" TERM=xterm \
      TMUX=synthetic-pane PI_BROWSER_RELAY="$GRANT" \
      /bin/sh -c "$preamble
$launch") \
      || fail "relaunch with allowlist $setting: the replacement launch failed to run"
    assert_equals 0 "$seen" \
      "a relaunched worker (allowlist $setting) must start with the browser relay denied, exactly as a fresh spawn does"
  done
  pass "relaunch rebuilds the browser relay denial for the replacement worker in both allowlist postures"
}

# A command-prefix assignment only covers the first simple command, so a raw
# compound launch such as `cd <dir> && <probe>` must still start the probe with
# the relay denied.
test_raw_compound_launch_denies_the_relay() {
  local rec out status seen launch probe_dir RAW_ID="raw-compound-$RUN_TOKEN-a1"
  SPAWNED_IDS+=("$RAW_ID")
  rec=$(make_case raw-compound codex "$RAW_ID")
  read_case "$rec"
  probe_dir="$CASE_DIR/agent-cwd"
  mkdir -p "$probe_dir"
  install_relay_probe "$probe_dir" probe
  out=$(run_case_spawn "$RAW_ID" "$PROJ_DIR" --mode no-mistakes --yolo off \
    "cd $probe_dir && ./probe")
  status=$?
  expect_code 0 "$status" "raw compound launch spawn should succeed: $out"
  launch=$(cat "$LAUNCH_LOG")
  [ -n "$launch" ] || fail "raw compound launch spawn sent no launch command"
  seen=$(env -i HOME="$TMP_ROOT/pane-home" PATH="$FAKEBIN_DIR:$PATH" TERM=xterm \
    TMUX=synthetic-pane PI_BROWSER_RELAY="$GRANT" \
    /bin/sh -c "$launch") \
    || fail "raw compound launch: the emitted launch failed to run"
  assert_equals 0 "$seen" "a raw compound launch must start its command with the browser relay denied, even after cd"
  pass "a compound raw launch denies the browser relay"
}

test_ship_and_scout_launches_deny_the_relay
test_secondmate_keeps_the_operator_relay
test_relaunch_rebuilds_the_denial
test_raw_compound_launch_denies_the_relay
