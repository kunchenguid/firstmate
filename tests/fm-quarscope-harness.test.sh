#!/usr/bin/env bash
# Portable QuarScope Harness (quarscope) worker adapter regression. Uses no
# installed QuarScope binary: a fake tmux-triggered launcher runs a fake
# quarscope-harness that invokes the real lifecycle hook, so identity, launch
# shape, busy state, refusals, and teardown are exercised without a model.
set -u
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$ROOT/bin/fm-control-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$ROOT/bin/fm-busy-lib.sh"
# shellcheck source=bin/fm-agent-process-lib.sh
. "$ROOT/bin/fm-agent-process-lib.sh"
# shellcheck source=bin/fm-quarscope-process-lib.sh
. "$ROOT/bin/fm-quarscope-process-lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-quarscope-harness)
HARNESS="$ROOT/bin/fm-harness.sh"
unset CLAUDECODE PI_CODING_AGENT GROK_AGENT CURSOR_AGENT CURSOR_INVOKED_AS GEMINI_CLI FM_OMP_HARNESS ATLASSIAN_AGENT_TYPE ROVODEV_CLI QUARSCOPE_HARNESS

# --- identity -----------------------------------------------------------------
mkdir -p "$TMP_ROOT/names"
for name in quarscope quarscope-helper; do ln -s /bin/bash "$TMP_ROOT/names/$name"; done
# shellcheck disable=SC2016
out=$(CLAUDECODE=1 "$TMP_ROOT/names/quarscope" -c '"$1"; :' _ "$HARNESS")
[ "$out" = quarscope ] || fail "native quarscope ancestry must beat an inherited CLAUDECODE: $out"
# shellcheck disable=SC2016
out=$("$TMP_ROOT/names/quarscope-helper" -c '"$1" ancestry "$$"; :' _ "$HARNESS")
[ "$out" != 'comm quarscope' ] || fail 'unrelated quarscope-helper claimed the adapter'
[ "$(fm_agent_process_classify_name quarscope)" = agent ] || fail 'liveness lost quarscope'
[ "$(fm_agent_process_classify_name quarscope-harness)" = agent ] || fail 'liveness lost quarscope-harness'
[ "$(fm_agent_process_classify_name quarscope-helper)" = other ] || fail 'liveness claims an unrelated helper'
fm_quarscope_process_matches node /usr/bin/node "node /x/quarscope-harness/src/index.js --tui" || fail 'node entry not matched'
fm_quarscope_process_matches "" "" "node /x/bin/quarscope-harness --tui" || fail 'npm bin shim not matched'
fm_quarscope_process_matches node /usr/bin/node "node /x/other/src/index.js --quarscope" && fail 'unrelated node claimed the adapter'
fm_quarscope_process_matches "" "" "node /x/other.js /tmp/quarscope-harness/src/index.js" && fail 'later node argument claimed the adapter'
spaced_entry="$TMP_ROOT/spaced dir/quarscope-harness/src/index.js"
spaced_shim="$TMP_ROOT/spaced bin/bin/quarscope-harness"
mkdir -p "$(dirname "$spaced_entry")" "$(dirname "$spaced_shim")"
: > "$spaced_entry"
: > "$spaced_shim"
fm_quarscope_process_matches "" "" "node $spaced_entry --tui" || fail 'spaced node entry not matched'
fm_quarscope_process_matches "" "" "node $spaced_shim --tui" || fail 'spaced npm bin shim not matched'
ln -s /bin/bash "$TMP_ROOT/names/node"
printf 'sleep 30\n' > "$TMP_ROOT/other.js"
"$TMP_ROOT/names/node" "$TMP_ROOT/other.js" &
structured_pid=$!
for _ in $(seq 1 100); do [ -r "/proc/$structured_pid/cmdline" ] && break; sleep 0.01; done
if [ -r "/proc/$structured_pid/cmdline" ]; then
  fm_quarscope_process_matches "" "" "node /x/other.js /tmp/quarscope-harness/src/index.js" "$structured_pid" \
    && fail 'flattened suffix overturned structured argv result'
fi
kill "$structured_pid" 2>/dev/null
wait "$structured_pid" 2>/dev/null || true
# The exported marker identifies tool subprocesses and outranks a retained Claude marker.
fakebin=$(fm_fakebin "$TMP_ROOT/marker-ordering")
fm_fake_blind_ancestry "$fakebin"
base_path=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
out=$(PATH="$fakebin:$base_path" QUARSCOPE_HARNESS=1 CLAUDECODE=1 "$HARNESS")
[ "$out" = quarscope ] || fail "QuarScope marker lost to retained CLAUDECODE: $out"
pass "identity: native ancestry and marker beat leaked markers; anchored liveness"

# --- lifecycle capabilities ----------------------------------------------------
[ "$(fm_control_interrupt_key quarscope)" = Escape ] || fail 'wrong interrupt key'
[ "$(fm_control_interrupt_repeat quarscope)" = 1 ] || fail 'quarscope interrupts on a single Escape'
[ -z "$(fm_control_interrupt_clear_key quarscope)" ] || fail 'quarscope must not erase a composer draft'
[ -z "$(fm_control_interrupt_hazard_signal quarscope)" ] || fail 'quarscope must not claim an interrupt picker'
[ "$(fm_control_interrupt_ack_source quarscope)" = none ] || fail 'wrong ack source'
[ "$(fm_control_exit_command quarscope)" = /exit ] || fail 'wrong exit command'
[ "$(fm_control_harness_family quarscope)" = quarscope ] || fail 'family lost'
fm_control_harness_supports_kind quarscope ship || fail 'ship refused'
fm_control_harness_supports_kind quarscope scout || fail 'scout refused'
! fm_control_harness_supports_kind quarscope secondmate || fail 'secondmate accepted'
! fm_control_harness_supports_kind quarscope primary || fail 'primary accepted'
if out=$("$ROOT/bin/fm-supervision-instructions.sh" --harness quarscope 2>&1); then
  fail 'primary supervision accepted'
fi
assert_contains "$out" 'quarscope is a crewmate/scout adapter only; primary supervision is unsupported' "wrong primary supervision refusal: $out"
case " $(fm_busy_sources_for_harness quarscope) " in *' quarscope-hook '*) ;; *) fail 'quarscope-hook is not trusted' ;; esac
pass "worker-only resolution and lifecycle capabilities"

# --- lifecycle hook receiver ----------------------------------------------------
hook_state="$TMP_ROOT/hook-state"
mkdir -p "$hook_state"
hook_id=hook-case
gen=$("$ROOT/bin/fm-busy-event.sh" arm "$hook_state" "$hook_id")
run_hook() {  # <event> <reason> <gen>
  FM_QUARSCOPE_STATE="$hook_state" FM_QUARSCOPE_ID="$hook_id" FM_QUARSCOPE_GEN="$3" \
    QUARSCOPE_HOOK_EVENT="$1" QUARSCOPE_HOOK_REASON="$2" \
    "$ROOT/bin/fm-quarscope-hook.sh" <<<'{"harness":"quarscope"}'
}
run_hook turn_start '' "$gen"
[ "$(fm_busy_classify tmux fake:w quarscope "$hook_id" "$hook_state")" = 'busy quarscope-hook' ] || fail 'turn_start did not open busy'
run_hook turn_end complete "$gen"
[ "$(fm_busy_classify tmux fake:w quarscope "$hook_id" "$hook_state")" = 'idle quarscope-hook' ] || fail 'complete turn_end did not close idle'
[ -f "$hook_state/$hook_id.turn-ended" ] || fail 'complete turn_end did not touch turn-ended'
rm -f "$hook_state/$hook_id.turn-ended"
run_hook turn_start '' "$gen"
run_hook turn_end cancelled "$gen"
[ "$(fm_busy_classify tmux fake:w quarscope "$hook_id" "$hook_state")" = 'idle quarscope-hook' ] || fail 'cancelled turn_end did not close idle'
[ ! -e "$hook_state/$hook_id.turn-ended" ] || fail 'cancelled turn_end touched turn-ended'
old_gen=$gen
gen=$("$ROOT/bin/fm-busy-event.sh" arm "$hook_state" "$hook_id")
run_hook turn_start '' "$old_gen"
[ "$(fm_busy_classify tmux fake:w quarscope "$hook_id" "$hook_state")" = 'busy fm-spawn' ] || fail 'stale-gen hook event was accepted'
pass "lifecycle hook: turn_start opens; complete and cancelled close; stale generation rejected"

# --- spawn launch shape and fake lifecycle -------------------------------------
home="$TMP_ROOT/home"
fm_test_spawn_home "$home" quarscope
fakebin=$(make_spawn_fakebin "$TMP_ROOT/fake")
mv "$fakebin/tmux" "$fakebin/tmux.stub"
cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
"$(dirname "$0")/tmux.stub" "$@" || exit $?
if [ "${1:-}" = send-keys ]; then
  prev=
  for a in "$@"; do
    if [ "$prev" = -l ]; then
      case "$a" in
        ". '"*"'")
          staged=${a#". '"}
          staged=${staged%"'"}
          if [ -f "$staged" ]; then ( . "$staged" ) >/dev/null 2>&1 || true; fi
          ;;
      esac
    fi
    prev=$a
  done
fi
exit 0
SH
cat > "$fakebin/quarscope-harness" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "${FM_FAKE_QS_ARGS:?}"
[ "${FM_FAKE_QS_NO_HOOK:-0}" = 1 ] && exit 0
[ -n "${FM_QUARSCOPE_STATE:-}" ] || exit 0
[ -n "${QUARSCOPE_LIFECYCLE_HOOK:-}" ] || exit 0
QUARSCOPE_HOOK_EVENT=turn_start QUARSCOPE_HOOK_REASON= "$QUARSCOPE_LIFECYCLE_HOOK" </dev/null >/dev/null 2>&1 || true
if [ -n "${FM_FAKE_QS_END:-complete}" ]; then
  QUARSCOPE_HOOK_EVENT=turn_end QUARSCOPE_HOOK_REASON="${FM_FAKE_QS_END:-complete}" "$QUARSCOPE_LIFECYCLE_HOOK" </dev/null >/dev/null 2>&1 || true
fi
exit 0
SH
chmod +x "$fakebin/tmux" "$fakebin/quarscope-harness"

spawn_qs() {  # <id> <worktree> <project> [fm-spawn args...]
  local id=$1 wt=$2 proj=$3
  shift 3
  fm_test_spawn_brief "$home" "$id"
  FM_FAKE_QS_ARGS="$home/state/$id.args" FM_FAKE_LAUNCH_LOG="$home/state/$id.launch" \
    FM_QUARSCOPE_READY_POLLS=6 FM_QUARSCOPE_POLL_INTERVAL=0 \
    fm_test_run_spawn "$home" "$wt" "$fakebin" "$id" "$proj" --scout --harness quarscope "$@"
}

proj="$TMP_ROOT/project"; wt="$TMP_ROOT/wt"; id=qs-ok
fm_git_worktree "$proj" "$wt" "$id"
if ! out=$(spawn_qs "$id" "$wt" "$proj" --model mock-model --effort high 2>&1); then
  fail "spawn failed: $out"
fi
launch=$(fm_test_launch_unframe "$(cat "$home/state/$id.launch")")
assert_contains "$launch" "'$fakebin/quarscope-harness' --tui --model 'mock-model' --allow-shell --no-auto-skills" 'launch prefix or flags missing'
assert_contains "$launch" "QUARSCOPE_HARNESS=1 QUARSCOPE_LIFECYCLE_HOOK='$ROOT/bin/fm-quarscope-hook.sh' FM_QUARSCOPE_STATE='$home/state' FM_QUARSCOPE_ID='$id' FM_QUARSCOPE_GEN=" 'lifecycle hook environment missing'
assert_contains "$launch" "QUARSCOPE_DATA_DIR='$home/state/$id.quarscope-data'" 'isolated data dir missing'
assert_contains "$launch" "--allow-shell --no-auto-skills --add-dir '$home/state/operational-inbox' --add-dir '$home/state/$id.inbox' --add-dir '$home/data/$id'" 'task-channel grants missing'
assert_contains "$launch" "--add-dir '$(cd "$ROOT" && pwd -P)/.agents/skills'" 'skills grant missing'
brief_real=$(cd "$home/data/$id" && pwd -P)/launch-brief.md
case "$launch" in *"Read the brief at $brief_real and follow it exactly."*) ;; *) fail "brief pointer prompt missing: $launch" ;; esac
case "$launch" in *--effort*) fail "effort leaked into the launch: $launch" ;; esac
assert_contains "$out" 'notice: quarscope has no effort setting; effort=high is recorded but not passed' 'missing effort omission notice'
assert_grep 'model=mock-model' "$home/state/$id.meta" 'model not recorded'
assert_grep 'effort=high' "$home/state/$id.meta" 'effort not recorded'
[ -d "$home/state/$id.quarscope-data" ] || fail 'per-task QuarScope data dir missing'
[ "$(fm_busy_classify tmux fake:w quarscope "$id" "$home/state")" = 'idle quarscope-hook' ] || fail 'launch hook did not settle idle'
[ -f "$home/state/$id.turn-ended" ] || fail 'completed launch did not touch turn-ended'
grep -q 'QUARSCOPE_LIFECYCLE_HOOK' "$home/state/$id.args" && fail 'hook environment leaked as argv'
home_link="$TMP_ROOT/home-link"
ln -s "$home" "$home_link"
id_link=qs-link
fm_git_worktree "$TMP_ROOT/project-link" "$TMP_ROOT/wt-link" "$id_link"
fm_test_spawn_brief "$home" "$id_link"
if ! out=$(FM_FAKE_QS_ARGS="$home/state/$id_link.args" FM_FAKE_LAUNCH_LOG="$home/state/$id_link.launch" \
  FM_QUARSCOPE_READY_POLLS=6 FM_QUARSCOPE_POLL_INTERVAL=0 \
  fm_test_run_spawn "$home_link" "$TMP_ROOT/wt-link" "$fakebin" "$id_link" "$TMP_ROOT/project-link" --scout --harness quarscope 2>&1); then
  fail "symlinked-home spawn failed: $out"
fi
launch_link=$(fm_test_launch_unframe "$(cat "$home/state/$id_link.launch")")
brief_link_real=$(cd "$home/data/$id_link" && pwd -P)/launch-brief.md
case "$launch_link" in *"Read the brief at $brief_link_real and follow it exactly."*) ;; *) fail "symlinked brief pointer is not physical: $launch_link" ;; esac
data_link_real=$(cd "$home/data" && pwd -P)
case "$launch_link" in *"--add-dir '$data_link_real/$id_link'"*) ;; *) fail "symlinked data grant is not physical: $launch_link" ;; esac
pass "canonical launch: isolated data root, task grants, shell/auto-skill flags, brief pointer, hook busy state"

# A launch whose hook never reports a turn fails the gate and rolls back cleanly.
id_nohook=qs-nohook
fm_git_worktree "$TMP_ROOT/project-nohook" "$TMP_ROOT/wt-nohook" "$id_nohook"
if out=$(FM_FAKE_QS_NO_HOOK=1 spawn_qs "$id_nohook" "$TMP_ROOT/wt-nohook" "$TMP_ROOT/project-nohook" 2>&1); then
  fail 'a launch whose lifecycle hook never fired was accepted'
fi
assert_contains "$out" 'did not start the brief turn' "wrong readiness refusal: $out"
assert_absent "$home/state/$id_nohook.meta" 'failed launch left a task record'
assert_absent "$home/state/$id_nohook.quarscope-data" 'failed launch left its data directory'
pass "launch gate requires the lifecycle turn_start event and rolls back on failure"

# Refusals: secondmate, non-tmux backend, env -i allowlist, and absent executable.
for refusal_id in qs-sm qs-backend qs-envi qs-nobin; do fm_test_spawn_brief "$home" "$refusal_id"; done
if out=$(fm_test_run_spawn "$home" "$wt" "$fakebin" qs-sm "$proj" --secondmate --harness quarscope 2>&1); then
  fail 'quarscope secondmate launch accepted'
fi
assert_contains "$out" 'crewmate/scout adapter only' 'wrong secondmate refusal'
if out=$(FM_FAKE_LAUNCH_LOG="$TMP_ROOT/qs-backend.launch" fm_test_run_spawn "$home" "$wt" "$fakebin" qs-backend "$proj" --scout --harness quarscope --backend zellij 2>&1); then
  fail 'quarscope launch on zellij accepted'
fi
assert_contains "$out" 'quarscope is verified on the tmux backend only; backend=zellij' "wrong backend refusal: $out"
assert_absent "$TMP_ROOT/qs-backend.launch" 'quarscope launched on an unsupported backend'
printf 'HOME\nPATH\n' > "$home/config/launch-env-allowlist"
if out=$(FM_FAKE_LAUNCH_LOG="$TMP_ROOT/qs-envi.launch" fm_test_run_spawn "$home" "$wt" "$fakebin" qs-envi "$proj" --scout --harness quarscope 2>&1); then
  fail 'quarscope launch accepted under config/launch-env-allowlist'
fi
assert_contains "$out" 'quarscope cannot launch under config/launch-env-allowlist' "wrong env -i refusal: $out"
assert_absent "$TMP_ROOT/qs-envi.launch" 'quarscope launched under env -i'
rm -f "$home/config/launch-env-allowlist"
no_qh_path=
IFS=: read -r -a path_dirs <<< "$PATH"
for d in "${path_dirs[@]}"; do
  [ -e "$d/quarscope-harness" ] || [ -e "$d/quarscope" ] && continue
  no_qh_path="$no_qh_path${no_qh_path:+:}$d"
done
mv "$fakebin/quarscope-harness" "$TMP_ROOT/fake/quarscope-harness.saved"
if out=$(PATH="$no_qh_path" FM_FAKE_LAUNCH_LOG="$TMP_ROOT/qs-nobin.launch" fm_test_run_spawn "$home" "$wt" "$fakebin" qs-nobin "$proj" --scout --harness quarscope 2>&1); then
  fail 'quarscope launch with no executable accepted'
fi
mv "$TMP_ROOT/fake/quarscope-harness.saved" "$fakebin/quarscope-harness"
assert_contains "$out" 'quarscope-harness executable not found on PATH' "wrong missing-binary refusal: $out"
assert_absent "$TMP_ROOT/qs-nobin.launch" 'quarscope launched without its executable'
pass "secondmate, non-tmux backend, env -i allowlist, and missing executable are refused before launch"

# --- control-plane relaunch preflight -------------------------------------------
preflight_dir="$TMP_ROOT/preflight"
preflight_home="$preflight_dir/home"
preflight_fake="$preflight_dir/fake"
mkdir -p "$preflight_fake"
fm_test_spawn_home "$preflight_home"
fm_test_spawn_brief "$preflight_home" qs-relaunch
fm_git_worktree "$preflight_dir/project" "$preflight_dir/wt" qs-relaunch
cat > "$preflight_fake/tmux" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_PREFLIGHT_TMUX_LOG:-/dev/null}"
exit 1
SH
chmod +x "$preflight_fake/tmux"
write_preflight_meta() {  # <backend>
  local backend=$1 window=fmses:fm-qs-relaunch
  [ "$backend" = tmux ] || window=hs:p1
  {
    echo "window=$window"
    echo "endpoint_task_id=qs-relaunch"
    echo "worktree=$preflight_dir/wt"
    echo "project=$preflight_dir/project"
    echo "harness=claude"
    echo "kind=scout"
    echo "mode=no-mistakes"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    if [ "$backend" = herdr ]; then
      echo "backend=herdr"
      echo "herdr_session=hs"
      echo "herdr_workspace_id=w1"
      echo "herdr_tab_id=t1"
      echo "herdr_pane_id=p1"
    fi
  } > "$preflight_home/state/qs-relaunch.meta"
}
run_preflight_control() {
  env PATH="${FM_PREFLIGHT_PATH:-$preflight_fake:$PATH}" FM_HOME="$preflight_home" \
    FM_CONFIG_OVERRIDE="$preflight_home/config" \
    FM_CONTROL_POLL=0.01 FM_CONTROL_SETTLE_WAIT=0.05 \
    FM_CONTROL_EXIT_WAIT=0.05 FM_CONTROL_LAUNCH_WAIT=0.05 \
    FM_PREFLIGHT_TMUX_LOG="$preflight_dir/tmux.log" \
    "$ROOT/bin/fm-control.sh" "$@" 2>&1
}
assert_preflight_refused() {  # <description> <expected> <meta-before> <brief-before>
  local description=$1 expected=$2 meta_before=$3 brief_before=$4 out
  if out=$(run_preflight_control qs-relaunch relaunch --harness quarscope --note x); then
    fail "$description was accepted"
  fi
  assert_contains "$out" "$expected" "$description wrong refusal: $out"
  [ "$(cat "$preflight_home/state/qs-relaunch.meta")" = "$meta_before" ] \
    || fail "$description changed the task record"
  [ "$(cat "$preflight_home/data/qs-relaunch/brief.md")" = "$brief_before" ] \
    || fail "$description changed the old worker instructions"
  [ ! -e "$preflight_home/state/qs-relaunch.control-relaunch" ] \
    || fail "$description opened a relaunch transaction"
  assert_absent "$preflight_dir/tmux.log" "$description touched the endpoint"
}
write_preflight_meta herdr
preflight_meta=$(cat "$preflight_home/state/qs-relaunch.meta")
preflight_brief=$(cat "$preflight_home/data/qs-relaunch/brief.md")
assert_preflight_refused 'quarscope relaunch on herdr' \
  'quarscope is verified on the tmux backend only; backend=herdr' "$preflight_meta" "$preflight_brief"
write_preflight_meta tmux
printf 'HOME\nPATH\n' > "$preflight_home/config/launch-env-allowlist"
preflight_meta=$(cat "$preflight_home/state/qs-relaunch.meta")
preflight_brief=$(cat "$preflight_home/data/qs-relaunch/brief.md")
assert_preflight_refused 'quarscope relaunch under config/launch-env-allowlist' \
  'quarscope cannot launch under config/launch-env-allowlist' "$preflight_meta" "$preflight_brief"
rm -f "$preflight_home/config/launch-env-allowlist"
preflight_path=
IFS=: read -r -a preflight_path_dirs <<< "$PATH"
for d in "${preflight_path_dirs[@]}"; do
  if [ -e "$d/quarscope-harness" ] || [ -e "$d/quarscope" ]; then
    continue
  fi
  preflight_path="$preflight_path${preflight_path:+:}$d"
done
preflight_path="$preflight_fake${preflight_path:+:$preflight_path}"
preflight_meta=$(cat "$preflight_home/state/qs-relaunch.meta")
preflight_brief=$(cat "$preflight_home/data/qs-relaunch/brief.md")
FM_PREFLIGHT_PATH="$preflight_path" assert_preflight_refused 'quarscope relaunch without an executable' \
  'quarscope-harness executable not found on PATH' "$preflight_meta" "$preflight_brief"
pass "control relaunch preflight: backend, env -i allowlist, and missing executable refuse before stopping the old worker"

# Teardown removes the per-task data directory with the task.
if ! out=$(HOME="$home/user-home" FM_ROOT_OVERRIDE='' FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
  FM_DATA_OVERRIDE="$home/data" FM_PROJECTS_OVERRIDE="$home/projects" FM_CONFIG_OVERRIDE="$home/config" \
  PATH="$fakebin:$PATH" "$ROOT/bin/fm-teardown.sh" "$id" --force 2>&1); then
  fail "teardown failed: $out"
fi
assert_absent "$home/state/$id.quarscope-data" 'teardown left the QuarScope data directory'
pass "teardown removes the firstmate-owned QuarScope data root"
