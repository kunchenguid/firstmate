#!/usr/bin/env bash
# tests/fm-spawn-compact-adviser-disable.test.sh - every agent this fleet
# launches must start with COMPACT_ADVISER_DISABLE=1 in its environment.
#
# The assertions never read bin/fm-spawn.sh's source. They drive the real spawn
# against a fake pane and a real isolated git worktree, then EXECUTE the launch
# command the pane actually received, under a synthetic pane environment, with
# the harness binary replaced by a probe that prints the environment it was
# started with. What the probe prints is what a real agent would have received.
#
# The remote second-mate route never reaches this path; its coverage lives in
# tests/fm-spawn-compact-adviser-disable-remote.test.sh.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

CONTROL="$ROOT/bin/fm-control.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-compact-adviser)

# A synthetic pane value the launch must override rather than inherit: the
# switch is a floor, so a pane that already carries the wrong value still has to
# start its agent with 1. Likewise a shared tmux session may carry another
# home's FM_HOME, which the worker pane and launch must both override.
CONTRARY=0
FOREIGN_HOME="$TMP_ROOT/foreign-main-home"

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
  fakebin=$(fm_test_make_spawn_fakebin "$case_dir/fake")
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

# Replace the harness binary with a probe that reports the single environment
# fact under test, so executing the emitted launch answers "what would the agent
# have seen" rather than "what does the command text look like".
install_env_probe() {  # <fakebin> <harness> [variable]
  cat > "$1/$2" <<SH
#!/bin/sh
printf '%s\n' "\${${3:-COMPACT_ADVISER_DISABLE}-unset}"
SH
  chmod +x "$1/$2"
}

# Run the emitted launch command in a synthetic pane shell. The pane carries the
# CONTRARY value, so a launch that merely forwarded the ambient environment
# would be caught here rather than reported as a pass.
#   emitted_launch_env <fakebin> <launch-log> <pane-log>
emitted_launch_env() {
  local fakebin=$1 launchlog=$2 panelog=$3 launch preamble
  launch=$(cat "$launchlog")
  # The pane exports run before the launch command in the real pane shell, so
  # replay them here in the same order: the filtered launch environment retains
  # what the pane holds, and dropping them would test a pane that never existed.
  preamble=$(grep '^export ' "$panelog")
  env -i HOME="$TMP_ROOT/pane-home" PATH="$fakebin:$PATH" TERM=xterm \
    TMUX=synthetic-pane COMPACT_ADVISER_DISABLE="$CONTRARY" FM_HOME="$FOREIGN_HOME" \
    /bin/sh -c "$preamble
$launch"
}

pane_export_lines() { grep -c '^export COMPACT_ADVISER_DISABLE=1$' "$1" || true; }

assert_pane_export_precedes_launch() {  # <pane-log> <label>
  local panelog=$1 label=$2
  [ "$(pane_export_lines "$panelog")" = 1 ] \
    || fail "$label: the pane shell should receive exactly one compact-adviser export, got $(pane_export_lines "$panelog")"
  # Ordering: the export must ride the same pre-launch site as GOTMPDIR, which
  # is what makes it set before the agent process starts.
  local gotmp switch
  gotmp=$(grep -n '^export GOTMPDIR=' "$panelog" | tail -1 | cut -d: -f1)
  switch=$(grep -n '^export COMPACT_ADVISER_DISABLE=1$' "$panelog" | tail -1 | cut -d: -f1)
  [ -n "$gotmp" ] && [ -n "$switch" ] \
    || fail "$label: the pane log is missing the pre-launch exports"
  [ "$switch" -gt "$gotmp" ] \
    || fail "$label: the compact-adviser export must ride the GOTMPDIR pre-launch site (gotmp=$gotmp switch=$switch)"
}

test_ship_allowlist_absent() {
  local rec out status seen
  rec=$(make_case ship-open codex ship-open-a1)
  read_case "$rec"
  out=$(run_case_spawn ship-open-a1 "$PROJ_DIR" --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "ship spawn without an allowlist should succeed: $out"
  assert_pane_export_precedes_launch "$PANE_LOG" "ship, allowlist absent"
  install_env_probe "$FAKEBIN_DIR" codex
  seen=$(emitted_launch_env "$FAKEBIN_DIR" "$LAUNCH_LOG" "$PANE_LOG") \
    || fail "ship, allowlist absent: the emitted launch failed to run"
  assert_equals 1 "$seen" \
    "a ship worker launched with the ambient environment must start with the compact adviser disabled"
  pass "ship launch with no allowlist starts its agent with the compact-adviser switch on"
}

test_ship_allowlist_enabled() {
  local rec out status seen launch
  rec=$(make_case ship-filtered codex ship-filtered-a1)
  read_case "$rec"
  # An empty file is the strictest opt-in: the launch keeps Firstmate's own
  # operational floor and nothing else, so it is where a floor either holds or
  # is lost.
  : > "$HOME_DIR/config/launch-env-allowlist"
  out=$(run_case_spawn ship-filtered-a1 "$PROJ_DIR" --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "ship spawn under an allowlist should succeed: $out"
  assert_pane_export_precedes_launch "$PANE_LOG" "ship, allowlist enabled"
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" '/usr/bin/env -i' \
    "an enabled allowlist should launch under a cleared environment"
  install_env_probe "$FAKEBIN_DIR" codex
  seen=$(emitted_launch_env "$FAKEBIN_DIR" "$LAUNCH_LOG" "$PANE_LOG") \
    || fail "ship, allowlist enabled: the emitted launch failed to run"
  assert_equals 1 "$seen" \
    "a ship worker launched under the cleared allowlisted environment must still start with the compact adviser disabled"
  pass "ship launch under an enabled allowlist keeps the compact-adviser switch through the cleared environment"
}

# The floor must not depend on the pane export having landed: a pane whose
# export was lost still has to launch its agent with the switch on. Replaying
# the launch alone, with a contrary ambient value, is that case.
test_launch_command_carries_the_switch_without_the_pane_export() {
  local setting rec out status seen launch
  for setting in absent enabled; do
    rec=$(make_case "ship-nopane-$setting" codex "ship-nopane-$setting-a1")
    read_case "$rec"
    [ "$setting" = absent ] || : > "$HOME_DIR/config/launch-env-allowlist"
    out=$(run_case_spawn "ship-nopane-$setting-a1" "$PROJ_DIR" --mode no-mistakes --yolo off)
    status=$?
    expect_code 0 "$status" "allowlist=$setting spawn should succeed: $out"
    install_env_probe "$FAKEBIN_DIR" codex
    launch=$(cat "$LAUNCH_LOG")
    seen=$(env -i HOME="$TMP_ROOT/pane-home" PATH="$FAKEBIN_DIR:$PATH" TERM=xterm \
      TMUX=synthetic-pane COMPACT_ADVISER_DISABLE="$CONTRARY" \
      /bin/sh -c "$launch") \
      || fail "allowlist=$setting: the emitted launch failed to run without the pane exports"
    assert_equals 1 "$seen" \
      "allowlist=$setting: the launch command alone must set the compact-adviser switch, overriding a contrary pane value"
  done
  pass "the launch command sets the switch on its own, whichever allowlist posture is in force"
}

test_secondmate_launch() {
  local setting rec sm out status seen
  for setting in absent enabled; do
    rec=$(make_case "secondmate-$setting" codex "sm-$setting")
    read_case "$rec"
    [ "$setting" = absent ] || : > "$HOME_DIR/config/launch-env-allowlist"
    sm="$CASE_DIR/secondmate-home"
    mkdir -p "$sm/bin" "$sm/data"
    printf '# Firstmate\n' > "$sm/AGENTS.md"
    printf '%s\n' "sm-$setting" > "$sm/.fm-secondmate-home"
    printf 'charter for sm-%s\n' "$setting" > "$sm/data/charter.md"
    printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$sm/.gitignore"
    git -C "$sm" init -q -b main
    out=$(run_case_spawn "sm-$setting" "$sm" --secondmate)
    status=$?
    expect_code 0 "$status" "secondmate spawn with allowlist=$setting should succeed: $out"
    assert_pane_export_precedes_launch "$PANE_LOG" "secondmate, allowlist $setting"
    install_env_probe "$FAKEBIN_DIR" codex
    seen=$(emitted_launch_env "$FAKEBIN_DIR" "$LAUNCH_LOG" "$PANE_LOG") \
      || fail "secondmate, allowlist $setting: the emitted launch failed to run"
    assert_equals 1 "$seen" \
      "a secondmate launched with allowlist=$setting must start with the compact adviser disabled"
  done
  pass "a secondmate launch carries the compact-adviser switch in both allowlist postures"
}

# The steering doorbell names "$FM_TASK_INBOX" rather than a path, so every
# launch must hand its agent the absolute path of the task's own inbox. For a
# secondmate that inbox lives in the launching home's state, not its own. The
# cleared allowlist environment is where an ambient forward would be lost.
test_launch_exports_task_inbox() {
  local kind rec id sm out status seen want
  for kind in ship secondmate; do
    id="inbox-$kind-a1"
    rec=$(make_case "inbox-$kind" codex "$id")
    read_case "$rec"
    : > "$HOME_DIR/config/launch-env-allowlist"
    if [ "$kind" = ship ]; then
      out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off)
    else
      sm="$CASE_DIR/secondmate-home"
      mkdir -p "$sm/bin" "$sm/data"
      printf '# Firstmate\n' > "$sm/AGENTS.md"
      printf '%s\n' "$id" > "$sm/.fm-secondmate-home"
      printf 'charter for %s\n' "$id" > "$sm/data/charter.md"
      printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$sm/.gitignore"
      git -C "$sm" init -q -b main
      out=$(run_case_spawn "$id" "$sm" --secondmate)
    fi
    status=$?
    expect_code 0 "$status" "$kind spawn should succeed: $out"
    install_env_probe "$FAKEBIN_DIR" codex FM_TASK_INBOX
    seen=$(emitted_launch_env "$FAKEBIN_DIR" "$LAUNCH_LOG" "$PANE_LOG") \
      || fail "$kind: the emitted launch failed to run"
    want="$(cd "$HOME_DIR/state" && pwd -P)/$id.inbox"
    assert_equals "$want" "$seen" \
      "a $kind agent must start with FM_TASK_INBOX set to its absolute steering inbox"
  done
  pass "ship and secondmate launches export their absolute steering inbox as FM_TASK_INBOX"
}

# A shared tmux session or pane-owning daemon may carry another home's FM_HOME
# (or none at all), so every launch must export FM_HOME into both the pane shell
# and the launch command: ships and scouts get the spawner's active home, which
# here differs from both the code root and FOREIGN_HOME, and a secondmate gets
# its own home. Without it a worker's pane or bin/*.sh scripts would inherit a
# foreign home or fall back to their code root.
test_launch_exports_active_home() {
  local setting kind rec id sm out status seen pane_seen nopane_seen want gotmp fmhome launch preamble
  for setting in absent enabled; do
    for kind in ship scout secondmate; do
      id="home-$setting-$kind-a1"
      rec=$(make_case "home-$setting-$kind" codex "$id")
      read_case "$rec"
      [ "$setting" = absent ] || : > "$HOME_DIR/config/launch-env-allowlist"
      want=$HOME_DIR
      case "$kind" in
      ship) out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off) ;;
      scout) out=$(run_case_spawn "$id" "$PROJ_DIR" --scout) ;;
      secondmate)
        sm="$CASE_DIR/secondmate-home"
        mkdir -p "$sm/bin" "$sm/data"
        printf '# Firstmate\n' > "$sm/AGENTS.md"
        printf '%s\n' "$id" > "$sm/.fm-secondmate-home"
        printf 'charter for %s\n' "$id" > "$sm/data/charter.md"
        printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$sm/.gitignore"
        git -C "$sm" init -q -b main
        want=$sm
        out=$(run_case_spawn "$id" "$sm" --secondmate)
        ;;
      esac
      status=$?
      expect_code 0 "$status" "$kind (allowlist=$setting) spawn should succeed: $out"
      gotmp=$(grep -n '^export GOTMPDIR=' "$PANE_LOG" | tail -1 | cut -d: -f1)
      fmhome=$(grep -n '^export FM_HOME=' "$PANE_LOG" | tail -1 | cut -d: -f1)
      [ -n "$gotmp" ] && [ -n "$fmhome" ] \
        || fail "$kind (allowlist=$setting): pane log is missing pre-launch FM_HOME export"
      [ "$fmhome" -gt "$gotmp" ] \
        || fail "$kind (allowlist=$setting): FM_HOME export must ride the GOTMPDIR pre-launch site (gotmp=$gotmp fmhome=$fmhome)"
      preamble=$(grep '^export ' "$PANE_LOG")
      pane_seen=$(env -i HOME="$TMP_ROOT/pane-home" PATH="$FAKEBIN_DIR:$PATH" TERM=xterm \
        TMUX=synthetic-pane FM_HOME="$FOREIGN_HOME" \
        /bin/sh -c "$preamble
printf '%s\n' \"\${FM_HOME-unset}\"") \
        || fail "$kind (allowlist=$setting): pane pre-launch exports failed to run"
      assert_equals "$want" "$pane_seen" \
        "a $kind pane shell (allowlist=$setting) must override an inherited foreign FM_HOME before launch"
      install_env_probe "$FAKEBIN_DIR" codex FM_HOME
      seen=$(emitted_launch_env "$FAKEBIN_DIR" "$LAUNCH_LOG" "$PANE_LOG") \
        || fail "$kind (allowlist=$setting): the emitted launch failed to run"
      [ "$seen" != "$ROOT" ] || fail "$kind (allowlist=$setting): FM_HOME must not be the code root"
      assert_equals "$want" "$seen" "a $kind agent (allowlist=$setting) must start with FM_HOME set to its home"
      launch=$(cat "$LAUNCH_LOG")
      nopane_seen=$(env -i HOME="$TMP_ROOT/pane-home" PATH="$FAKEBIN_DIR:$PATH" TERM=xterm \
        TMUX=synthetic-pane COMPACT_ADVISER_DISABLE="$CONTRARY" FM_HOME="$FOREIGN_HOME" \
        /bin/sh -c "$launch") \
        || fail "$kind (allowlist=$setting): launch alone failed without pane exports"
      assert_equals "$want" "$nopane_seen" \
        "a $kind launch alone (allowlist=$setting) must still override an inherited foreign FM_HOME"
    done
  done
  pass "ship, scout, and secondmate launches export FM_HOME into the pane and launch environment, overriding any inherited value"
}

# --- relaunch ---------------------------------------------------------------
#
# bin/fm-control.sh relaunch stops the agent and rebuilds the launch through
# bin/fm-spawn.sh --relaunch, so this drives the operator-facing verb rather
# than the rebuild alone. The stub below models just enough pane lifecycle for
# that transaction: the harness exit command leaves a bare shell behind, and the
# launch literal starts the harness again.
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
          printf '%s\n' "$staged" > "$D/staged-path"
          printf '%s\n' ". '$staged'" >> "$D/source-lines"
          [ "${FM_FAKE_CONSUME_LAUNCH:-0}" != 1 ] || rm -f -- "$staged"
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

test_relaunch_rebuilds_the_switch() {
  local setting dir home proj wt id out status seen launch preamble
  for setting in absent enabled; do
    id="relaunch-$setting-a1"
    dir="$TMP_ROOT/relaunch-$setting"
    home="$dir/home"
    proj="$dir/proj"
    wt="$dir/wt"
    mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$dir/fake"
    touch "$home/state/.last-watcher-beat"
    [ "$setting" = absent ] || : > "$home/config/launch-env-allowlist"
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
    expect_code 0 "$status" "relaunch with allowlist=$setting should succeed: $out"

    grep -qx 'export COMPACT_ADVISER_DISABLE=1' "$dir/fake/keys" \
      || fail "relaunch with allowlist=$setting did not re-export the compact-adviser switch into the pane"
    grep -Fqx -- "export FM_HOME='$home'" "$dir/fake/keys" \
      || fail "relaunch with allowlist=$setting did not re-export FM_HOME into the pane"
    launch=$(cat "$dir/fake/launch" 2>/dev/null)
    [ -n "$launch" ] || fail "relaunch with allowlist=$setting sent no replacement launch command"
    cat > "$dir/fakebin/codex" <<'SH'
#!/bin/sh
printf '%s\n%s\n' "${COMPACT_ADVISER_DISABLE-unset}" "${FM_HOME-unset}"
SH
    chmod +x "$dir/fakebin/codex"
    preamble=$(grep '^export ' "$dir/fake/keys")
    seen=$(env -i HOME="$dir/user-home" PATH="$dir/fakebin:$PATH" TERM=xterm \
      TMUX=synthetic-pane COMPACT_ADVISER_DISABLE="$CONTRARY" FM_HOME="$FOREIGN_HOME" \
      /bin/sh -c "$preamble
$launch") \
      || fail "relaunch with allowlist=$setting: the replacement launch failed to run"
    assert_equals "1
$home" "$seen" \
      "a relaunched agent with allowlist=$setting must start with COMPACT_ADVISER_DISABLE=1 and active FM_HOME, overriding any inherited value"
  done
  pass "relaunch rebuilds the compact-adviser switch for the replacement agent in both allowlist postures"
}

# config/launch-env-forward on a relaunch: the rebuilt launch file carries the
# caller's value on its own export line, the pane input never does, and the
# stub pane unlinks the file as a sourcing shell would.
test_relaunch_carries_forwarded_value() {
  local dir home proj wt id=relaunch-forward-a1 out status launch preamble seen secret=fm-relaunch-secret-88
  dir="$TMP_ROOT/relaunch-forward"
  home="$dir/home"
  proj="$dir/proj"
  wt="$dir/wt"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$dir/fake" "$dir/user-home"
  touch "$home/state/.last-watcher-beat"
  printf 'FWD_RELAUNCH_VALUE\n' > "$home/config/launch-env-forward"
  make_relaunch_stub "$dir"
  fm_git_worktree "$proj" "$wt" wt-relaunch-forward
  fm_test_spawn_brief "$home" "$id"
  : > "$dir/fake/literal"
  : > "$dir/fake/keys"
  printf 'codex' > "$dir/fake/command"
  printf '%s\n' "fm-$id" > "$dir/fake/windows"
  printf '%s' "$wt" > "$dir/fake/cwd"
  printf '%s\n' "window=fmses:fm-$id" "endpoint_task_id=$id" "worktree=$wt" "project=$proj" \
    harness=codex kind=ship mode=no-mistakes yolo=off "tasktmp=$dir/tasktmp" model=default effort=default \
    > "$home/state/$id.meta"
  out=$(env PATH="$dir/fakebin:$PATH" FM_HOME="$home" FM_FAKE_DIR="$dir/fake" FM_FAKE_CONSUME_LAUNCH=1 \
    HOME="$dir/user-home" CLAUDE_CONFIG_DIR='' FM_SPAWN_NO_GUARD=1 FWD_RELAUNCH_VALUE="$secret" \
    FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 FM_CONTROL_LAUNCH_WAIT=0.05 \
    "$CONTROL" "$id" relaunch --note 'replacement continues the same task' 2>&1)
  status=$?
  expect_code 0 "$status" "relaunch with launch-env-forward should succeed: $out"
  # The stub logs the staged file's content as the literal it stands for, so
  # check the real pane input: the source line and the keys.
  assert_not_contains "$(cat "$dir/fake/source-lines" "$dir/fake/keys")" "$secret" "the forwarded value reached pane input on relaunch"
  launch=$(cat "$dir/fake/launch" 2>/dev/null)
  case "$launch" in
    "command rm -- '"*) ;;
    *) fail "the relaunch launch file does not unlink itself first: $launch" ;;
  esac
  [ ! -e "$(cat "$dir/fake/staged-path")" ] || fail "the relaunch launch file survived"
  install_env_probe "$dir/fakebin" codex FWD_RELAUNCH_VALUE
  preamble=$(grep '^export ' "$dir/fake/keys")
  seen=$(env -i HOME="$dir/user-home" PATH="$dir/fakebin:$PATH" TERM=xterm TMUX=synthetic-pane \
    /bin/sh -c "$preamble
$(printf '%s\n' "$launch" | sed 1d)") || fail "the relaunch launch failed to run"
  assert_equals "$secret" "$seen" "a relaunched agent must receive the forwarded value"
  pass "relaunch carries a forwarded value through the private launch file only"
}

# A command-prefix assignment only covers the first simple command. A raw
# compound launch such as `cd <dir> && <probe>` must still start the probe with
# both required environment values, so execute the pane's launch under a
# contrary ambient compact-adviser value.
test_raw_compound_launch_command_carries_the_switch() {
  local rec out status seen launch probe_dir
  rec=$(make_case raw-compound claude raw-compound-a1)
  read_case "$rec"
  printf '%s\n' '{"rules":[{"when":"current events","use":{"harness":"grok","model":"grok-4","effort":"high"}}],"default":{"harness":"codex","model":"gpt-5","effort":"medium"}}' \
    > "$HOME_DIR/config/crew-dispatch.json"
  mkdir -p "$HOME_DIR/data/raw-compound-a1"
  printf '%s\n' '{"task":"raw-compound-a1","status":"off","profile":null}' > "$HOME_DIR/data/raw-compound-a1/dispatch-resolution.json"

  probe_dir="$CASE_DIR/agent-cwd"
  mkdir -p "$probe_dir"
  cat > "$probe_dir/probe" <<'SH'
#!/bin/sh
printf '%s\n%s\n' "${COMPACT_ADVISER_DISABLE-unset}" "${FM_HOME-unset}"
SH
  chmod +x "$probe_dir/probe"

  out=$(run_case_spawn raw-compound-a1 "$PROJ_DIR" --mode no-mistakes --yolo off \
    "cd $probe_dir && ./probe")
  status=$?
  expect_code 0 "$status" "raw compound launch spawn should succeed: $out"
  launch=$(cat "$LAUNCH_LOG")
  [ -n "$launch" ] || fail "raw compound launch spawn sent no launch command"
  seen=$(env -i HOME="$TMP_ROOT/pane-home" PATH="$FAKEBIN_DIR:$PATH" TERM=xterm \
    TMUX=synthetic-pane COMPACT_ADVISER_DISABLE="$CONTRARY" \
    /bin/sh -c "$launch") \
    || fail "raw compound launch: the emitted launch failed to run"
  assert_equals "1
$HOME_DIR" "$seen" \
    "a raw compound launch must start with COMPACT_ADVISER_DISABLE=1 and active FM_HOME, even after cd"
  pass "a compound raw launch carries COMPACT_ADVISER_DISABLE=1 and active FM_HOME"
}

test_launch_preserves_literal_home_and_brief_paths() {
  local name rec id out status seen want brief
  for name in normal literal; do
    id="path-$name-a1"
    rec=$(make_case "path-$name" codex "$id")
    read_case "$rec"
    if [ "$name" = literal ]; then
      mv "$HOME_DIR" "$CASE_DIR/R&D \"double\" 'single' home"
      HOME_DIR="$CASE_DIR/R&D \"double\" 'single' home"
    fi
    out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off)
    status=$?
    expect_code 0 "$status" "$name path spawn should succeed: $out"
    # Capture the environment and final prompt received by the fake agent.
    cat > "$FAKEBIN_DIR/codex" <<'SH'
#!/bin/sh
printf '%s\n' "$FM_TASK_INBOX"
for arg do :; done
printf '%s\n' "$arg"
SH
    chmod +x "$FAKEBIN_DIR/codex"
    seen=$(emitted_launch_env "$FAKEBIN_DIR" "$LAUNCH_LOG" "$PANE_LOG") \
      || fail "$name path: the emitted launch failed to run"
    brief=$("$ROOT/bin/fm-operational-input.sh" encode launch-brief < "$HOME_DIR/data/$id/launch-brief.md")
    want="$(cd "$HOME_DIR/state" && pwd -P)/$id.inbox
$brief"
    assert_equals "$want" "$seen" "$name path: launch changed the home or brief bytes"
  done
  pass "launch preserves literal ampersands, quotes and spaces in home and brief paths"
}

test_launch_preserves_literal_home_and_brief_paths
test_ship_allowlist_absent
test_ship_allowlist_enabled
test_launch_command_carries_the_switch_without_the_pane_export
test_secondmate_launch
test_launch_exports_task_inbox
test_launch_exports_active_home
test_relaunch_rebuilds_the_switch
test_relaunch_carries_forwarded_value
test_raw_compound_launch_command_carries_the_switch
