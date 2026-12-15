#!/usr/bin/env bash
# tests/fm-footprint-spawn.test.sh - in a home whose config/footprint says
# "enabled on", a ship or scout spawn creates the task's scratch area, records
# it, and hands the worker FM_TASK_SCRATCH, the Docker label set, and (for a
# verified tool) the redirected temp directory; without that line a spawn
# makes, records, and exports none of it; a malformed config/footprint refuses
# before launch; a secondmate gets none.
#
# The assertions drive the real bin/fm-spawn.sh against a fake pane and a real
# isolated git worktree, then EXECUTE the launch command the pane received with
# the harness replaced by a probe that prints its environment, so what the
# probe prints is what a real agent would have started with.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-footprint-spawn)
SHORT=$(mktemp -d /tmp/fmfs.XXXXXX) || fail "cannot create a short scratch root"
SHORT=$(cd -P "$SHORT" && pwd -P) || fail "cannot resolve the short scratch root"
FM_TEST_CLEANUP_DIRS+=("$SHORT")
export FM_SCRATCH_ROOT_OVERRIDE="$SHORT"

make_case() {  # <name> <harness> <id>
  CASE_DIR="$TMP_ROOT/$1"
  HOME_DIR="$CASE_DIR/home"
  PROJ_DIR="$CASE_DIR/project"
  WT_DIR="$CASE_DIR/wt"
  LAUNCH_LOG="$CASE_DIR/launch.log"
  PANE_LOG="$CASE_DIR/pane.log"
  FAKEBIN_DIR=$(fm_test_make_spawn_fakebin "$CASE_DIR/fake")
  fm_test_spawn_home "$HOME_DIR" "$2"
  fm_git_worktree "$PROJ_DIR" "$WT_DIR" "wt-$1"
  fm_test_spawn_brief "$HOME_DIR" "$3"
  : > "$LAUNCH_LOG"
  : > "$PANE_LOG"
}

run_spawn() {
  FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" FM_FAKE_PANE_LOG="$PANE_LOG" \
    fm_test_run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$@"
}

install_env_probe() {  # <harness>
  cat > "$FAKEBIN_DIR/$1" <<'SH'
#!/bin/sh
printf 'scratch=%s\ntmpdir=%s\nlabel=%s\ncompose=%s\n' "${FM_TASK_SCRATCH-unset}" "${TMPDIR-unset}" "${FM_DOCKER_LABEL-unset}" "${COMPOSE_PROJECT_NAME-unset}"
SH
  chmod +x "$FAKEBIN_DIR/$1"
}

emitted_launch_env() {  # [<ambient NAME=value>...]
  local preamble
  preamble=$(grep '^export ' "$PANE_LOG")
  env -i HOME="$TMP_ROOT/pane-home" PATH="$FAKEBIN_DIR:$PATH" TERM=xterm TMUX=synthetic-pane \
    TMPDIR=/ambient/tmp "$@" /bin/sh -c "$preamble
$(cat "$LAUNCH_LOG")"
}

home_key() {
  bash -c '. "$1/bin/fm-footprint-lib.sh"; fm_footprint_home_key "$2"' _ "$ROOT" "$HOME_DIR"
}

test_ship_spawn_exports_scratch_for_a_verified_tool() {
  local out status key scratch seen allow
  for allow in absent enabled; do
    make_case "ship-$allow" codex "fp-ship-$allow"
    printf 'enabled on\n' > "$HOME_DIR/config/footprint"
    [ "$allow" = absent ] || : > "$HOME_DIR/config/launch-env-allowlist"
    out=$(run_spawn "fp-ship-$allow" "$PROJ_DIR" --mode no-mistakes --yolo off)
    status=$?
    expect_code 0 "$status" "ship spawn ($allow allowlist) should succeed: $out"
    key=$(home_key)
    scratch="$SHORT/$key/fp-ship-$allow"
    assert_grep "scratch=$scratch" "$HOME_DIR/state/fp-ship-$allow.meta" "the task record must name its scratch area"
    [ -d "$scratch/tmp" ] || fail "the scratch area and its temp directory must exist"
    assert_grep "export FM_TASK_SCRATCH=" "$PANE_LOG" "the pane must receive the scratch export before launch"
    install_env_probe codex
    seen=$(emitted_launch_env) || fail "the emitted launch failed to run"
    assert_equals "scratch=$scratch
tmpdir=$scratch/tmp
label=firstmate.task=$key/fp-ship-$allow/$(cat "$scratch/.fm-generation")
compose=fm-$key-fp-ship-$allow-$(cat "$scratch/.fm-generation")" "$seen" "a codex ship ($allow allowlist) must start with its scratch area, temp, and labels"
  done
  pass "a ship spawn records its scratch area and the worker starts with it, its temp, and its labels"
}

test_scout_spawn_respects_switches() {
  local out status seen key
  make_case scout-off claude fp-scout
  printf 'enabled on\ntask-tmpdir off\ndocker-labels off\n' > "$HOME_DIR/config/footprint"
  out=$(run_spawn fp-scout "$PROJ_DIR" --scout)
  status=$?
  expect_code 0 "$status" "scout spawn should succeed: $out"
  key=$(home_key)
  install_env_probe claude
  seen=$(emitted_launch_env) || fail "the emitted launch failed to run"
  assert_equals "scratch=$SHORT/$key/fp-scout
tmpdir=/ambient/tmp
label=unset
compose=unset" "$seen" "switched-off temp and labels must leave the worker's inherited values"
  assert_contains "$out" "note: task-tmpdir off" "the spawn must say temp stays where it is"
  # Under a launch-env allowlist the cleared environment forwards only the
  # footprint names this spawn exported, so docker-labels off keeps an ambient
  # compose name or label out of the worker.
  make_case scout-off-allowlist claude fp-scout-al
  printf 'enabled on\ntask-tmpdir off\ndocker-labels off\n' > "$HOME_DIR/config/footprint"
  : > "$HOME_DIR/config/launch-env-allowlist"
  out=$(run_spawn fp-scout-al "$PROJ_DIR" --scout)
  status=$?
  expect_code 0 "$status" "scout spawn under an allowlist should succeed: $out"
  key=$(home_key)
  install_env_probe claude
  seen=$(emitted_launch_env FM_DOCKER_LABEL=ambient-label COMPOSE_PROJECT_NAME=ambient-project) || fail "the emitted launch failed to run"
  assert_equals "scratch=$SHORT/$key/fp-scout-al
tmpdir=/ambient/tmp
label=unset
compose=unset" "$seen" "docker-labels off under an allowlist must keep ambient labels out of the worker"
  pass "a scout spawn gets its scratch area and honours task-tmpdir and docker-labels off"
}

# The feature is opt-in: with no config/footprint, or one that does not say
# "enabled on", a spawn behaves exactly as it did before the feature existed.
test_unconfigured_spawn_makes_no_scratch_area() {
  local out status seen key config id kind
  # allowlist-ambient: with a launch-env allowlist the worker starts from a
  # cleared environment, so footprint values already in the pane's environment
  # must stay out of it, as they did before the feature.
  local -a ambient
  for config in absent off-explicit settings-only allowlist-ambient; do
    for kind in ship scout; do
      id="fp-plain-$kind-$config"
      make_case "plain-$kind-$config" codex "$id"
      ambient=()
      case "$config" in
        off-explicit) printf 'enabled off\n' > "$HOME_DIR/config/footprint" ;;
        settings-only) printf 'task-tmpdir on\ndocker-labels on\n' > "$HOME_DIR/config/footprint" ;;
        allowlist-ambient)
          : > "$HOME_DIR/config/launch-env-allowlist"
          ambient=(FM_TASK_SCRATCH=/ambient/scratch FM_DOCKER_LABEL=ambient-label COMPOSE_PROJECT_NAME=ambient-project) ;;
      esac
      if [ "$kind" = ship ]; then
        out=$(run_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off)
      else
        out=$(run_spawn "$id" "$PROJ_DIR" --scout)
      fi
      status=$?
      expect_code 0 "$status" "an unconfigured $kind spawn ($config) should succeed: $out"
      key=$(home_key)
      assert_no_regex '^scratch=' "$HOME_DIR/state/$id.meta" "an unconfigured $kind spawn ($config) must record no scratch area"
      [ ! -e "$SHORT/$key/$id" ] || fail "an unconfigured $kind spawn ($config) must create no scratch area"
      assert_no_grep 'FM_TASK_SCRATCH' "$PANE_LOG" "an unconfigured $kind pane ($config) must receive no scratch export"
      assert_no_grep 'FM_DOCKER_LABEL' "$PANE_LOG" "an unconfigured $kind pane ($config) must receive no Docker label"
      assert_no_grep 'COMPOSE_PROJECT_NAME' "$PANE_LOG" "an unconfigured $kind pane ($config) must receive no compose name"
      assert_no_grep 'COMPOSE_PROJECT_NAME' "$LAUNCH_LOG" "an unconfigured $kind launch ($config) must not forward a compose name"
      assert_no_grep 'FM_TASK_SCRATCH' "$LAUNCH_LOG" "an unconfigured $kind launch ($config) must not forward a scratch area"
      install_env_probe codex
      seen=$(emitted_launch_env "${ambient[@]+"${ambient[@]}"}") || fail "the emitted launch failed to run"
      assert_equals "scratch=unset
tmpdir=/ambient/tmp
label=unset
compose=unset" "$seen" "an unconfigured $kind worker ($config) must start with its inherited temp and no footprint variables"
    done
  done
  pass "without \"enabled on\" in config/footprint a ship or scout spawn makes, records, and exports no scratch area or labels"
}

# A relaunch follows the task's own record, not the live switch: a task
# spawned with a scratch area keeps it, its exports, and its record after the
# home opts out, and a task spawned without one gets none after the home opts
# in. A malformed config/footprint still refuses.
# The pane a relaunch adopts must read as agent-free, so the fake pane reports
# a bare shell as its foreground command and defers everything else to the
# shared spawn fake.
relaunch_spawn() {  # <id>
  : > "$LAUNCH_LOG"
  : > "$PANE_LOG"
  if [ ! -e "$FAKEBIN_DIR/tmux.spawn" ]; then
    mv "$FAKEBIN_DIR/tmux" "$FAKEBIN_DIR/tmux.spawn"
    cat > "$FAKEBIN_DIR/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}:$*" in
  display-message:*pane_current_command*) printf 'zsh\n'; exit 0 ;;
esac
exec "$(dirname "$0")/tmux.spawn" "$@"
SH
    chmod +x "$FAKEBIN_DIR/tmux"
  fi
  printf 'fm-%s\n' "$1" > "$FAKEBIN_DIR/.spawn-window"
  run_spawn "$1" --relaunch
}

test_relaunch_follows_the_task_record_not_the_live_switch() {
  local out status key scratch gen seen optout id
  for optout in removed enabled-off; do
    id="fp-rl-$optout"
    make_case "relaunch-$optout" codex "$id"
    printf 'enabled on\n' > "$HOME_DIR/config/footprint"
    out=$(run_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off)
    status=$?
    expect_code 0 "$status" "the enabled ship spawn ($optout) should succeed: $out"
    key=$(home_key)
    scratch="$SHORT/$key/$id"
    gen=$(cat "$scratch/.fm-generation")
    printf 'work in progress\n' > "$scratch/notes"
    if [ "$optout" = removed ]; then
      rm "$HOME_DIR/config/footprint"
    else
      printf 'enabled off\n' > "$HOME_DIR/config/footprint"
    fi
    out=$(relaunch_spawn "$id")
    status=$?
    expect_code 0 "$status" "a relaunch after the home opts out ($optout) should succeed: $out"
    assert_grep "scratch=$scratch" "$HOME_DIR/state/$id.meta" "a relaunch after the home opts out ($optout) must keep the scratch= record"
    assert_grep 'work in progress' "$scratch/notes" "a relaunch after the home opts out ($optout) must keep the recorded area's work"
    install_env_probe codex
    seen=$(emitted_launch_env) || fail "the emitted relaunch failed to run"
    assert_equals "scratch=$scratch
tmpdir=$scratch/tmp
label=firstmate.task=$key/$id/$gen
compose=fm-$key-$id-$gen" "$seen" "a relaunch after the home opts out ($optout) must start the worker with its recorded scratch area, temp, and labels"
    printf 'cache-cap-gb lots\n' > "$HOME_DIR/config/footprint"
    out=$(relaunch_spawn "$id")
    status=$?
    [ "$status" -ne 0 ] || fail "a relaunch under a malformed config/footprint ($optout) must refuse"
    assert_contains "$out" "cache-cap-gb' must be a number of GB" "the relaunch refusal ($optout) must name the bad line"
    assert_equals "" "$(cat "$LAUNCH_LOG")" "nothing may be relaunched after the refusal ($optout)"
  done

  # A home that opted in with its own scratch-root and docker-labels off, then
  # removed the file: the relaunch takes the area and the exported names from
  # the task record, not from the defaults an absent file would give.
  id=fp-rl-custom
  make_case relaunch-custom codex "$id"
  printf 'enabled on\nscratch-root %s\ndocker-labels off\n' "$SHORT/custom" > "$HOME_DIR/config/footprint"
  out=$(unset FM_SCRATCH_ROOT_OVERRIDE; run_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "the custom scratch-root ship spawn should succeed: $out"
  key=$(home_key)
  scratch="$SHORT/custom/$key/$id"
  assert_grep "scratch=$scratch" "$HOME_DIR/state/$id.meta" "the custom scratch-root spawn must record its area"
  printf 'work in progress\n' > "$scratch/notes"
  rm "$HOME_DIR/config/footprint"
  out=$(unset FM_SCRATCH_ROOT_OVERRIDE; relaunch_spawn "$id")
  status=$?
  expect_code 0 "$status" "a relaunch after removing a config/footprint with a custom scratch-root should succeed: $out"
  assert_grep "scratch=$scratch" "$HOME_DIR/state/$id.meta" "a relaunch after removing a custom scratch-root must keep the scratch= record"
  assert_grep 'work in progress' "$scratch/notes" "a relaunch after removing a custom scratch-root must keep the recorded area's work"
  install_env_probe codex
  seen=$(emitted_launch_env) || fail "the emitted relaunch failed to run"
  assert_equals "scratch=$scratch
tmpdir=$scratch/tmp
label=unset
compose=unset" "$seen" "a relaunch after removing the file must keep the recorded area and temp and add no Docker label or compose name"
  out=$(unset FM_SCRATCH_ROOT_OVERRIDE; relaunch_spawn "$id")
  status=$?
  expect_code 0 "$status" "a second relaunch after the opt-out should succeed: $out"
  install_env_probe codex
  seen=$(emitted_launch_env) || fail "the emitted second relaunch failed to run"
  assert_equals "scratch=$scratch
tmpdir=$scratch/tmp
label=unset
compose=unset" "$seen" "a second relaunch after the opt-out must keep the same exports"
  chmod 777 "$scratch"
  out=$(unset FM_SCRATCH_ROOT_OVERRIDE; relaunch_spawn "$id")
  status=$?
  chmod 700 "$scratch"
  [ "$status" -ne 0 ] || fail "a relaunch whose recorded area is writable by others must refuse"
  assert_contains "$out" "is not a private directory owned by this user" "the refusal must say the recorded area failed the ownership proof"
  assert_equals "" "$(cat "$LAUNCH_LOG")" "nothing may be relaunched into an area that fails the ownership proof"

  id=fp-rl-optin
  make_case relaunch-optin codex "$id"
  out=$(run_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "the unconfigured ship spawn should succeed: $out"
  printf 'enabled on\n' > "$HOME_DIR/config/footprint"
  out=$(relaunch_spawn "$id")
  status=$?
  expect_code 0 "$status" "a relaunch after the home opts in should succeed: $out"
  key=$(home_key)
  assert_no_regex '^scratch=' "$HOME_DIR/state/$id.meta" "a relaunch of a task with no scratch= record must record none after the home opts in"
  [ ! -e "$SHORT/$key/$id" ] || fail "a relaunch of a task with no scratch= record must create no scratch area"
  install_env_probe codex
  seen=$(emitted_launch_env) || fail "the emitted relaunch failed to run"
  assert_equals "scratch=unset
tmpdir=/ambient/tmp
label=unset
compose=unset" "$seen" "a relaunch of a task with no scratch= record must start with its inherited temp and no footprint variables"
  pass "a relaunch keeps a recorded scratch area after the home opts out and gives none to a task recorded without one"
}

test_malformed_footprint_config_refuses_before_launch() {
  local out status
  make_case bad-config codex fp-bad
  printf 'cache-cap-gb lots\n' > "$HOME_DIR/config/footprint"
  out=$(run_spawn fp-bad "$PROJ_DIR" --mode no-mistakes --yolo off)
  status=$?
  [ "$status" -ne 0 ] || fail "a malformed config/footprint must refuse the spawn"
  assert_contains "$out" "cache-cap-gb' must be a number of GB" "the refusal must name the bad line"
  assert_equals "" "$(cat "$LAUNCH_LOG")" "nothing may be launched after the refusal"
  pass "a malformed config/footprint refuses the spawn before any launch"
}

test_secondmate_gets_no_scratch() {
  local out status sm
  make_case secondmate codex sm-fp
  sm="$CASE_DIR/secondmate-home"
  mkdir -p "$sm/bin" "$sm/data"
  printf '# Firstmate\n' > "$sm/AGENTS.md"
  printf '%s\n' sm-fp > "$sm/.fm-secondmate-home"
  printf 'charter\n' > "$sm/data/charter.md"
  printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$sm/.gitignore"
  git -C "$sm" init -q -b main
  out=$(run_spawn sm-fp "$sm" --secondmate)
  status=$?
  expect_code 0 "$status" "secondmate spawn should succeed: $out"
  assert_no_regex '^scratch=' "$HOME_DIR/state/sm-fp.meta" "a secondmate must not get a task scratch area"
  assert_no_grep 'FM_TASK_SCRATCH' "$PANE_LOG" "a secondmate pane must not receive scratch exports"
  pass "a secondmate spawn gets no task scratch area"
}

fm_test_run \
  test_ship_spawn_exports_scratch_for_a_verified_tool \
  test_scout_spawn_respects_switches \
  test_unconfigured_spawn_makes_no_scratch_area \
  test_relaunch_follows_the_task_record_not_the_live_switch \
  test_malformed_footprint_config_refuses_before_launch \
  test_secondmate_gets_no_scratch
