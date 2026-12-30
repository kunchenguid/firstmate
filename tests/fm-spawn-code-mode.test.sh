#!/usr/bin/env bash
# tests/fm-spawn-code-mode.test.sh - `fm-spawn.sh --code-mode` starts exactly
# one claude worker with Claude Code Mode on, and a relaunch keeps it on.
#
# The spawn runs against a fake pane and a real isolated git worktree; the
# launch command the pane received is then EXECUTED with the claude binary
# replaced by a probe that prints the Code Mode variable and its arguments.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-spawn-code-mode)

make_case() {  # <name> <harness> <id>
  local name=$1 harness=$2 id=$3 case_dir
  case_dir="$TMP_ROOT/$name"
  HOME_DIR="$case_dir/home"
  PROJ_DIR="$case_dir/project"
  WT_DIR="$case_dir/wt"
  LAUNCH_LOG="$case_dir/launch.log"
  PANE_LOG="$case_dir/pane.log"
  FAKEBIN_DIR=$(fm_test_make_spawn_fakebin "$case_dir/fake")
  fm_test_spawn_home "$HOME_DIR" "$harness"
  fm_git_worktree "$PROJ_DIR" "$WT_DIR" "wt-$name"
  fm_test_spawn_brief "$HOME_DIR" "$id"
}

run_case_spawn() {
  : > "$LAUNCH_LOG"
  : > "$PANE_LOG"
  FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" FM_FAKE_PANE_LOG="$PANE_LOG" \
    fm_test_run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$@"
}

install_claude_probe() {  # <fakebin>
  cat > "$1/claude" <<'SH'
#!/bin/sh
printf 'code_mode=%s\n' "${CLAUDE_CODE_EXPERIMENTAL_CODE_MODE-unset}"
printf 'args=%s\n' "$*"
SH
  chmod +x "$1/claude"
}

run_emitted_launch() {  # <fakebin> <launch-file> [pane-preamble-file]
  local preamble=
  [ -z "${3:-}" ] || preamble=$(grep '^export ' "$3")
  env -i HOME="$TMP_ROOT/pane-home" PATH="$1:$PATH" TERM=xterm TMUX=synthetic-pane \
    /bin/sh -c "$preamble
$(cat "$2")"
}

test_code_mode_spawn_sets_variable_and_keeps_alias() {
  local out status seen meta
  make_case on claude cm-on-a1
  out=$(run_case_spawn cm-on-a1 "$PROJ_DIR" --mode local-only --yolo off --model opus --code-mode)
  status=$?
  expect_code 0 "$status" "claude --code-mode spawn should succeed: $out"
  assert_contains "$out" "no accepted Code Mode confirmation" \
    "a store without the accepted confirmation should be called out"
  install_claude_probe "$FAKEBIN_DIR"
  seen=$(run_emitted_launch "$FAKEBIN_DIR" "$LAUNCH_LOG" "$PANE_LOG") \
    || fail "code mode: the emitted launch failed to run"
  assert_contains "$seen" "code_mode=1" "the worker must start with Code Mode on"
  assert_contains "$seen " "--model opus " "the worker must launch on the alias as given"
  meta="$HOME_DIR/state/cm-on-a1.meta"
  grep -qx 'code_mode=1' "$meta" || fail "the task record must carry code_mode=1"
  grep -qx 'model=opus' "$meta" || fail "the task record must carry the alias as given"
  pass "--code-mode launches the claude worker with Code Mode on and the model alias as given"
}

test_full_model_name_passes_through() {
  local out status seen
  make_case full claude cm-full-a1
  out=$(run_case_spawn cm-full-a1 "$PROJ_DIR" --mode local-only --yolo off --model claude-example-model --code-mode)
  status=$?
  expect_code 0 "$status" "claude --code-mode spawn on a full model name should succeed: $out"
  install_claude_probe "$FAKEBIN_DIR"
  seen=$(run_emitted_launch "$FAKEBIN_DIR" "$LAUNCH_LOG" "$PANE_LOG") \
    || fail "full name: the emitted launch failed to run"
  assert_contains "$seen " "--model claude-example-model " "the worker must launch on the full model name as given"
  grep -qx 'model=claude-example-model' "$HOME_DIR/state/cm-full-a1.meta" \
    || fail "the task record must carry the full model name"
  pass "--code-mode launches on an explicit full model name as given"
}

test_accepted_store_is_quiet() {
  local out status
  make_case accepted claude cm-acc-a1
  mkdir -p "$HOME_DIR/user-home"
  printf '{\n  "codeModeCaveatsAcceptedV1": true\n}\n' > "$HOME_DIR/user-home/.claude.json"
  out=$(run_case_spawn cm-acc-a1 "$PROJ_DIR" --mode local-only --yolo off --model haiku --code-mode)
  status=$?
  expect_code 0 "$status" "claude --code-mode spawn with an accepted store should succeed: $out"
  case "$out" in
    *"no accepted Code Mode confirmation"*) fail "an accepted store must not raise the confirmation notice" ;;
  esac
  pass "an already accepted Code Mode confirmation raises no notice"
}

test_default_spawn_stays_off() {
  local out status seen
  make_case off claude cm-off-a1
  out=$(run_case_spawn cm-off-a1 "$PROJ_DIR" --mode local-only --yolo off)
  status=$?
  expect_code 0 "$status" "plain claude spawn should succeed: $out"
  install_claude_probe "$FAKEBIN_DIR"
  seen=$(run_emitted_launch "$FAKEBIN_DIR" "$LAUNCH_LOG" "$PANE_LOG") \
    || fail "default: the emitted launch failed to run"
  assert_contains "$seen" "code_mode=unset" "a worker without --code-mode must not get Code Mode"
  ! grep -q '^code_mode=' "$HOME_DIR/state/cm-off-a1.meta" \
    || fail "a plain spawn must not record code_mode"
  pass "a claude spawn without --code-mode leaves Code Mode off"
}

test_other_harness_refused() {
  local out status
  make_case codex codex cm-codex-a1
  out=$(run_case_spawn cm-codex-a1 "$PROJ_DIR" --mode local-only --yolo off --code-mode)
  status=$?
  [ "$status" -ne 0 ] || fail "--code-mode on codex must be refused: $out"
  assert_contains "$out" "--code-mode requires the canonical --harness claude launch" \
    "the refusal should name the claude requirement"
  [ ! -e "$HOME_DIR/state/cm-codex-a1.meta" ] || fail "a refused spawn must not publish a task record"
  pass "--code-mode is refused on a non-claude harness"
}

test_t3code_backend_refused() {
  local out status
  make_case t3code claude cm-t3-a1
  out=$(run_case_spawn cm-t3-a1 "$PROJ_DIR" --mode local-only --yolo off --backend t3code --code-mode)
  status=$?
  [ "$status" -ne 0 ] || fail "--code-mode on backend t3code must be refused: $out"
  assert_contains "$out" "backend=t3code starts the agent itself" \
    "the refusal should name the t3code backend"
  [ ! -e "$HOME_DIR/state/cm-t3-a1.meta" ] || fail "a refused spawn must not publish a task record"
  [ ! -s "$LAUNCH_LOG" ] || fail "a refused spawn must not launch anything"
  pass "--code-mode is refused on backend t3code before anything is created"
}

test_custom_config_dir_in_accept_command() {
  local out status store
  make_case store claude cm-store-a1
  store="$TMP_ROOT/store/claude account"
  mkdir -p "$store"
  out=$(FM_TEST_CLAUDE_CONFIG_DIR="$store" run_case_spawn cm-store-a1 "$PROJ_DIR" --mode local-only --yolo off --code-mode)
  status=$?
  expect_code 0 "$status" "claude --code-mode spawn on a custom store should succeed: $out"
  assert_contains "$out" "Accept it once beforehand with: CLAUDE_CONFIG_DIR='$store' CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1 claude" \
    "the acceptance command must target the worker's config dir"
  pass "the Code Mode acceptance command names a non-default config dir"
}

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
        *'claude '*) printf 'claude' > "$D/command" ;;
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

relaunch_case() {  # <name> <id> <kind>
  local name=$1 id=$2 kind=$3 home proj wt
  dir="$TMP_ROOT/$name"
  home="$dir/home"
  proj="$dir/proj"
  wt="$dir/wt"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$dir/fake" "$dir/user-home"
  touch "$home/state/.last-watcher-beat"
  make_relaunch_stub "$dir"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  fm_test_spawn_brief "$home" "$id"
  : > "$dir/fake/literal"
  : > "$dir/fake/keys"
  printf 'zsh' > "$dir/fake/command"
  printf '%s\n' "fm-$id" > "$dir/fake/windows"
  printf '%s' "$wt" > "$dir/fake/cwd"
  {
    echo "window=fmses:fm-$id"
    echo "endpoint_task_id=$id"
    echo "worktree=$wt"
    echo "project=$proj"
    echo "home=$wt"
    echo "harness=claude"
    echo "kind=$kind"
    echo "tasktmp=$dir/tasktmp"
  } > "$home/state/$id.meta"
}

test_secondmate_relaunch_refused() {
  local dir id out status
  id=cm-sm-a1
  relaunch_case sm-relaunch "$id" secondmate
  out=$(env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    HOME="$dir/user-home" CLAUDE_CONFIG_DIR='' FM_SPAWN_NO_GUARD=1 \
    FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 FM_CONTROL_LAUNCH_WAIT=0.05 \
    "$ROOT/bin/fm-spawn.sh" "$id" --relaunch --code-mode 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "a secondmate --relaunch --code-mode must be refused: $out"
  assert_contains "$out" "--code-mode is for crewmate/scout launches, never a secondmate" \
    "the refusal should name the secondmate restriction"
  [ ! -e "$dir/fake/launch" ] || fail "a refused secondmate relaunch must not launch anything"
  ! grep -q '^code_mode=' "$dir/home/state/$id.meta" || fail "a refused relaunch must not record code_mode"
  pass "--code-mode is refused on a secondmate relaunch"
}

test_relaunch_keeps_code_mode() {
  local dir home proj wt id out status seen
  id=cm-relaunch-a1
  dir="$TMP_ROOT/relaunch"
  home="$dir/home"
  proj="$dir/proj"
  wt="$dir/wt"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$dir/fake" "$dir/user-home"
  touch "$home/state/.last-watcher-beat"
  make_relaunch_stub "$dir"
  fm_git_worktree "$proj" "$wt" "wt-relaunch"
  fm_test_spawn_brief "$home" "$id"
  : > "$dir/fake/literal"
  : > "$dir/fake/keys"
  printf 'zsh' > "$dir/fake/command"
  printf '%s\n' "fm-$id" > "$dir/fake/windows"
  printf '%s' "$wt" > "$dir/fake/cwd"
  {
    echo "window=fmses:fm-$id"
    echo "endpoint_task_id=$id"
    echo "worktree=$wt"
    echo "project=$proj"
    echo "harness=claude"
    echo "kind=ship"
    echo "mode=local-only"
    echo "yolo=off"
    echo "tasktmp=$dir/tasktmp"
    echo "model=sonnet"
    echo "effort=default"
    echo "code_mode=1"
  } > "$home/state/$id.meta"

  out=$(env PATH="$dir/fakebin:$PATH" FM_HOME="$home" FM_FAKE_DIR="$dir/fake" \
    HOME="$dir/user-home" CLAUDE_CONFIG_DIR='' FM_SPAWN_NO_GUARD=1 \
    FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 FM_CONTROL_LAUNCH_WAIT=0.05 \
    "$ROOT/bin/fm-spawn.sh" "$id" --relaunch 2>&1)
  status=$?
  expect_code 0 "$status" "relaunch of a Code Mode task should succeed: $out"
  [ -s "$dir/fake/launch" ] || fail "relaunch sent no replacement launch command"
  install_claude_probe "$dir/fakebin"
  seen=$(run_emitted_launch "$dir/fakebin" "$dir/fake/launch" "$dir/fake/keys") \
    || fail "relaunch: the replacement launch failed to run"
  assert_contains "$seen" "code_mode=1" "the replacement must resume with Code Mode on"
  grep -qx 'code_mode=1' "$home/state/$id.meta" || fail "the relaunched record must keep code_mode=1"
  pass "relaunch keeps Code Mode on for a task that started in it"
}

test_code_mode_spawn_sets_variable_and_keeps_alias
test_full_model_name_passes_through
test_accepted_store_is_quiet
test_default_spawn_stays_off
test_other_harness_refused
test_t3code_backend_refused
test_custom_config_dir_in_accept_command
test_secondmate_relaunch_refused
test_relaunch_keeps_code_mode
