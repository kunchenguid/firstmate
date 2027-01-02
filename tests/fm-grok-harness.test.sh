#!/usr/bin/env bash
# Behavior tests for Grok-harness hook authentication, teardown cleanup,
# session-lock holder detection, and the post-launch folder-trust gate.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TEARDOWN="$ROOT/bin/fm-teardown.sh"
TMP_ROOT=$(fm_test_tmproot fm-grok-harness)

make_spawn_case() {
  local name=$1 case_dir home proj wt fakebin grok_home id
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  fakebin=$(make_spawn_fakebin "$case_dir/fake" gh-axi gh)
  grok_home="$case_dir/grok"
  id="grok-$name-x1"
  mkdir -p "$grok_home"
  fm_test_spawn_home "$home"
  fm_test_spawn_brief "$home" "$id" brief
  fm_git_worktree "$proj" "$wt" "fm/$id"
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin|$grok_home|$id"
}

run_grok_spawn() {
  local home=$1 proj=$2 wt=$3 fakebin=$4 grok_home=$5 id=$6
  GROK_HOME="$grok_home" \
    fm_test_run_spawn "$home" "$wt" "$fakebin" \
    "$id" "$proj" grok --mode no-mistakes --yolo off
}

test_grok_hook_requires_registered_token() {
  local rec case_dir home proj wt fakebin grok_home id out status hook token target evil evil_target
  rec=$(make_spawn_case hook-auth)
  IFS='|' read -r case_dir home proj wt fakebin grok_home id <<EOF
$rec
EOF
  out=$(run_grok_spawn "$home" "$proj" "$wt" "$fakebin" "$grok_home" "$id")
  status=$?
  expect_code 0 "$status" "grok spawn should succeed"
  assert_contains "$out" "spawned $id harness=grok" "grok spawn did not report success"

  hook="$grok_home/hooks/fm-turn-end.sh"
  assert_present "$hook" "grok hook script was not installed"
  assert_grep 'token=' "$wt/.fm-grok-turnend" "grok pointer did not contain a token"
  target="$home/state/$id.turn-ended"
  assert_no_grep "$target" "$wt/.fm-grok-turnend" "grok pointer exposed the turn-end path"
  token=$(sed -n 's/^token=//p' "$wt/.fm-grok-turnend")
  assert_present "$grok_home/hooks/fm-turn-end.d/$token" "grok auth registry entry was not written"

  evil="$case_dir/evil"
  evil_target="$case_dir/evil-target.turn-ended"
  mkdir -p "$evil"
  printf '%s\n' "$evil_target" > "$evil/.fm-grok-turnend"
  GROK_WORKSPACE_ROOT="$evil" bash "$hook"
  assert_absent "$evil_target" "old-style grok pointer touched an arbitrary target"

  {
    printf '%s\n' 'ignored'
    printf 'token=%s\n' "$token"
  } > "$wt/.fm-grok-turnend"
  GROK_WORKSPACE_ROOT="$wt" bash "$hook"
  assert_absent "$target" "grok pointer accepted token outside the first line"

  printf 'token=%s\n' "$token" > "$wt/.fm-grok-turnend"
  GROK_WORKSPACE_ROOT="$wt" bash "$hook"
  assert_present "$target" "registered grok pointer did not touch the task turn-end file"
  pass "grok global hook requires a firstmate registry token"
}

test_grok_teardown_removes_pointer_and_token() {
  local rec case_dir home proj wt fakebin grok_home id out status token
  rec=$(make_spawn_case teardown)
  IFS='|' read -r case_dir home proj wt fakebin grok_home id <<EOF
$rec
EOF
  out=$(run_grok_spawn "$home" "$proj" "$wt" "$fakebin" "$grok_home" "$id")
  status=$?
  expect_code 0 "$status" "grok spawn should succeed before teardown"
  token=$(sed -n 's/^token=//p' "$wt/.fm-grok-turnend")

  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    GROK_HOME="$grok_home" PATH="$fakebin:$PATH" \
    "$TEARDOWN" "$id" --force >/dev/null 2>&1 \
    || fail "grok teardown failed"

  assert_absent "$wt/.fm-grok-turnend" "grok pointer survived teardown"
  assert_absent "$grok_home/hooks/fm-turn-end.d/$token" "grok auth token survived teardown"
  assert_absent "$home/state/$id.grok-turnend-token" "grok state token survived teardown"
  pass "grok teardown removes pointer and token state"
}

test_fm_lock_recognizes_grok_holder() {
  local home fakebin out
  home="$TMP_ROOT/lock-home"
  fakebin=$(fm_fakebin "$TMP_ROOT/lock-fake")
  mkdir -p "$home/state"
  printf '%s\n' "$$" > "$home/state/.lock"
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *"comm="*) printf '%s\n' '/usr/local/bin/grok'; exit 0 ;;
  *"args="*) printf '%s\n' 'grok'; exit 0 ;;
esac
exit 1
SH
  chmod +x "$fakebin/ps"
  out=$(FM_HOME="$home" PATH="$fakebin:$PATH" "$ROOT/bin/fm-lock.sh" status)
  assert_contains "$out" "lock: held by live harness pid" "fm-lock did not recognize grok as a live holder"
  pass "fm-lock recognizes grok harness processes"
}

count_bare_enters() {  # <enter-log>
  grep -c '^enter$' "$1" 2>/dev/null || true
}

enable_grok_trust_autoanswer() {  # <home>
  mkdir -p "$1/config"
  : > "$1/config/grok-trust-autoanswer"
}

run_grok_gate() {
  local home=$1 proj=$2 wt=$3 fakebin=$4 grok_home=$5 id=$6 enters=$7
  shift 7
  enable_grok_trust_autoanswer "$home"
  : > "$enters"
  GROK_HOME="$grok_home" \
    FM_FAKE_ENTER_LOG="$enters" \
    FM_GROK_READY_POLLS=6 \
    FM_GROK_POLL_INTERVAL=0 \
    fm_test_run_spawn "$home" "$wt" "$fakebin" \
    "$id" "$proj" "$@"
}

assert_no_trust_store() {  # <grok-home> <user-home>
  assert_absent "$1/trusted_folders.toml" "spawn wrote GROK_HOME/trusted_folders.toml"
  assert_absent "$2/.grok/trusted_folders.toml" "spawn wrote the throwaway HOME trust store"
}

test_grok_gate_absent_launch_succeeds() {
  local rec case_dir home proj wt fakebin grok_home id out status enters
  rec=$(make_spawn_case gate-absent)
  IFS='|' read -r case_dir home proj wt fakebin grok_home id <<EOF
$rec
EOF
  enters="$case_dir/enters"
  out=$(run_grok_gate "$home" "$proj" "$wt" "$fakebin" "$grok_home" "$id" "$enters" \
    grok --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "a grok launch with no folder-trust dialog should succeed"
  assert_contains "$out" "spawned $id harness=grok" "gate-absent grok spawn did not report success"
  [ "$(count_bare_enters "$enters")" -eq 1 ] \
    || fail "a gate-absent launch must send only the launch Enter, got $(count_bare_enters "$enters")"
  assert_no_trust_store "$grok_home" "$home/user-home"
  [ -s "$fakebin/.spawn-window" ] || fail "a successful grok spawn closed its endpoint"
  pass "grok spawn with no folder-trust dialog succeeds and sends no answer key"
}

test_grok_gate_dialog_is_answered_once_then_clears() {
  local rec case_dir home proj wt fakebin grok_home id out status enters
  rec=$(make_spawn_case gate-dialog)
  IFS='|' read -r case_dir home proj wt fakebin grok_home id <<EOF
$rec
EOF
  enters="$case_dir/enters"
  out=$(FM_FAKE_GROK_TRUST=dialog run_grok_gate "$home" "$proj" "$wt" "$fakebin" "$grok_home" "$id" "$enters" \
    grok --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "a grok launch whose folder-trust dialog renders should succeed ($out)"
  assert_contains "$out" "spawned $id harness=grok" "dialog grok spawn did not report success"
  [ "$(count_bare_enters "$enters")" -eq 2 ] \
    || fail "expected the launch Enter plus one trust-dialog Enter, got $(count_bare_enters "$enters")"
  [ "$(cat "$fakebin/.grok-pane")" = training ] \
    || fail "the spawn returned before the answered dialog cleared"
  [ -s "$fakebin/.spawn-window" ] || fail "a spawn whose answered dialog cleared into the training opt-in closed its endpoint"
  assert_no_trust_store "$grok_home" "$home/user-home"
  pass "grok spawn answers the folder-trust dialog once and succeeds once it clears, leaving the opt-in unanswered"
}

test_grok_gate_late_dialog_gets_its_own_clear_window() {
  local rec case_dir home proj wt fakebin grok_home id out status enters
  rec=$(make_spawn_case gate-late)
  IFS='|' read -r case_dir home proj wt fakebin grok_home id <<EOF
$rec
EOF
  enters="$case_dir/enters"
  status=0
  out=$(FM_FAKE_GROK_TRUST=late FM_FAKE_GROK_LATE_READS=5 \
    run_grok_gate "$home" "$proj" "$wt" "$fakebin" "$grok_home" "$id" "$enters" \
    grok --mode no-mistakes --yolo off) || status=$?
  expect_code 0 "$status" "a folder-trust dialog first shown on the last poll should still get time to clear ($out)"
  assert_contains "$out" "spawned $id harness=grok" "a late-dialog grok spawn did not report success"
  [ "$(count_bare_enters "$enters")" -eq 2 ] \
    || fail "expected the launch Enter plus one trust-dialog Enter, got $(count_bare_enters "$enters")"
  [ "$(cat "$fakebin/.grok-pane")" = training ] \
    || fail "the spawn returned before the late answered dialog cleared"
  [ -s "$fakebin/.spawn-window" ] || fail "a late dialog that cleared closed the endpoint"
  pass "a grok folder-trust dialog that renders on the last poll gets its own window to clear"
}

test_grok_gate_stuck_dialog_fails_without_hammering_enter() {
  local rec case_dir home proj wt fakebin grok_home id out status enters
  rec=$(make_spawn_case gate-stuck)
  IFS='|' read -r case_dir home proj wt fakebin grok_home id <<EOF
$rec
EOF
  enters="$case_dir/enters"
  status=0
  out=$(FM_FAKE_GROK_TRUST=stuck run_grok_gate "$home" "$proj" "$wt" "$fakebin" "$grok_home" "$id" "$enters" \
    grok --mode no-mistakes --yolo off) || status=$?
  [ "$status" -ne 0 ] || fail "a folder-trust dialog that never clears must fail the spawn"
  assert_contains "$out" "folder-trust dialog did not clear after it was answered" \
    "a stuck folder-trust dialog failed without its concrete reason"
  [ "$(count_bare_enters "$enters")" -eq 2 ] \
    || fail "the gate must answer the dialog exactly once, got $(count_bare_enters "$enters") Enter sends"
  [ ! -s "$fakebin/.spawn-window" ] || fail "a failed grok readiness gate left its endpoint running"
  assert_grep 'failed: grok folder-trust dialog did not clear after it was answered' \
    <(sed -E 's/ \[at=[0-9]+\]//' "$home/state/$id.status") \
    "a stuck folder-trust dialog did not record the failure"
  pass "a grok folder-trust dialog that never clears fails the spawn and closes the endpoint"
}

test_grok_gate_training_opt_in_receives_no_key() {
  local rec case_dir home proj wt fakebin grok_home id out status enters
  rec=$(make_spawn_case gate-training)
  IFS='|' read -r case_dir home proj wt fakebin grok_home id <<EOF
$rec
EOF
  enters="$case_dir/enters"
  out=$(FM_FAKE_GROK_TRUST=training run_grok_gate "$home" "$proj" "$wt" "$fakebin" "$grok_home" "$id" "$enters" \
    grok --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "a lone training opt-in should not fail the spawn ($out)"
  [ "$(count_bare_enters "$enters")" -eq 1 ] \
    || fail "the training opt-in must receive no key, got $(count_bare_enters "$enters") Enter sends"
  [ -s "$fakebin/.spawn-window" ] || fail "a lone training opt-in closed the endpoint the supervisor needs"
  pass "grok spawn leaves a lone training opt-in unanswered and its window open"
}

test_grok_gate_training_opt_in_beside_the_dialog_sends_no_key() {
  local rec case_dir home proj wt fakebin grok_home id out status enters
  rec=$(make_spawn_case gate-both)
  IFS='|' read -r case_dir home proj wt fakebin grok_home id <<EOF
$rec
EOF
  enters="$case_dir/enters"
  status=0
  out=$(FM_FAKE_GROK_TRUST=both run_grok_gate "$home" "$proj" "$wt" "$fakebin" "$grok_home" "$id" "$enters" \
    grok --mode no-mistakes --yolo off) || status=$?
  [ "$status" -ne 0 ] || fail "a folder-trust dialog sharing the screen with the training opt-in must not be answered"
  assert_contains "$out" "training opt-in together" \
    "a combined trust dialog and training opt-in failed without its concrete reason"
  [ "$(count_bare_enters "$enters")" -eq 1 ] \
    || fail "a combined trust dialog and training opt-in must receive no answer key, got $(count_bare_enters "$enters")"
  pass "grok spawn sends no key when the folder-trust dialog and the training opt-in share the screen"
}

test_grok_gate_project_picker_receives_no_key() {
  local rec case_dir home proj wt fakebin grok_home id out status enters
  rec=$(make_spawn_case gate-picker)
  IFS='|' read -r case_dir home proj wt fakebin grok_home id <<EOF
$rec
EOF
  enters="$case_dir/enters"
  out=$(FM_FAKE_GROK_TRUST=picker run_grok_gate "$home" "$proj" "$wt" "$fakebin" "$grok_home" "$id" "$enters" \
    grok --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "a project picker with no folder-trust dialog should not fail the spawn ($out)"
  [ "$(count_bare_enters "$enters")" -eq 1 ] \
    || fail "the project picker must receive no key, got $(count_bare_enters "$enters") Enter sends"
  pass "grok spawn does not answer the project picker"
}

test_grok_gate_brief_quote_is_not_the_dialog() {
  local rec case_dir home proj wt fakebin grok_home id out status enters
  rec=$(make_spawn_case gate-brief)
  IFS='|' read -r case_dir home proj wt fakebin grok_home id <<EOF
$rec
EOF
  enters="$case_dir/enters"
  out=$(FM_FAKE_GROK_TRUST=brief run_grok_gate "$home" "$proj" "$wt" "$fakebin" "$grok_home" "$id" "$enters" \
    grok --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "a pane that only quotes the trust question should still succeed ($out)"
  [ "$(count_bare_enters "$enters")" -eq 1 ] \
    || fail "a brief quote of the trust question must not be answered, got $(count_bare_enters "$enters") Enter sends"
  pass "grok spawn does not treat a one-line quote of the trust question as the dialog"
}

test_grok_gate_quoted_dialog_beside_the_busy_footer_is_a_running_turn() {
  local rec case_dir home proj wt fakebin grok_home id out status enters
  rec=$(make_spawn_case gate-quoted)
  IFS='|' read -r case_dir home proj wt fakebin grok_home id <<EOF
$rec
EOF
  enters="$case_dir/enters"
  out=$(FM_FAKE_GROK_TRUST=quoted run_grok_gate "$home" "$proj" "$wt" "$fakebin" "$grok_home" "$id" "$enters" \
    grok --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "a running turn whose output quotes every dialog line should succeed ($out)"
  assert_contains "$out" "spawned $id harness=grok" "quoted-dialog grok spawn did not report success"
  [ "$(count_bare_enters "$enters")" -eq 1 ] \
    || fail "a dialog quoted beside the busy footer must not be answered, got $(count_bare_enters "$enters") Enter sends"
  pass "grok spawn treats a quoted dialog beside the busy footer as a running turn"
}

test_grok_raw_launch_skips_the_gate() {
  local rec case_dir home proj wt fakebin grok_home id out status enters
  rec=$(make_spawn_case gate-raw)
  IFS='|' read -r case_dir home proj wt fakebin grok_home id <<EOF
$rec
EOF
  enters="$case_dir/enters"
  out=$(FM_FAKE_GROK_TRUST=stuck run_grok_gate "$home" "$proj" "$wt" "$fakebin" "$grok_home" "$id" "$enters" \
    'grok --always-approve --no-memory' --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "a raw grok launch should succeed as before the gate ($out)"
  assert_contains "$out" "spawned $id harness=grok" "raw grok spawn did not report success"
  [ "$(count_bare_enters "$enters")" -eq 1 ] \
    || fail "a raw grok launch must leave its folder-trust dialog to the supervisor, got $(count_bare_enters "$enters") Enter sends"
  [ -s "$fakebin/.spawn-window" ] || fail "a raw grok spawn closed its endpoint"
  pass "a raw grok launch command skips the folder-trust gate"
}

test_grok_gate_scout_answers_the_dialog() {
  local rec case_dir home proj wt fakebin grok_home id out status enters
  rec=$(make_spawn_case gate-scout)
  IFS='|' read -r case_dir home proj wt fakebin grok_home id <<EOF
$rec
EOF
  enters="$case_dir/enters"
  out=$(FM_FAKE_GROK_TRUST=dialog run_grok_gate "$home" "$proj" "$wt" "$fakebin" "$grok_home" "$id" "$enters" \
    --scout grok)
  status=$?
  expect_code 0 "$status" "a grok scout whose folder-trust dialog renders should succeed ($out)"
  assert_contains "$out" "spawned $id harness=grok kind=scout" "grok scout did not report its kind"
  [ "$(count_bare_enters "$enters")" -eq 2 ] \
    || fail "a grok scout must answer the folder-trust dialog once, got $(count_bare_enters "$enters") Enter sends"
  pass "grok scout answers the folder-trust dialog"
}

test_grok_gate_secondmate_answers_the_dialog() {
  local rec case_dir home proj wt fakebin grok_home id out status enters sm_home
  rec=$(make_spawn_case gate-secondmate)
  IFS='|' read -r case_dir home proj wt fakebin grok_home id <<EOF
$rec
EOF
  sm_home="$case_dir/sm-home"
  mkdir -p "$sm_home/bin" "$sm_home/data" "$sm_home/state" "$sm_home/config" "$sm_home/projects"
  : > "$sm_home/AGENTS.md"
  printf '%s\n' "$id" > "$sm_home/.fm-secondmate-home"
  printf '# Charter\n\nSecondmate charter for %s.\n' "$id" > "$sm_home/data/charter.md"
  printf 'projects/\nstate/\ndata/\nconfig/\n.no-mistakes/\n' > "$sm_home/.gitignore"
  git -C "$sm_home" init -q -b main
  enters="$case_dir/enters"
  : > "$enters"
  enable_grok_trust_autoanswer "$home"
  status=0
  out=$(GROK_HOME="$grok_home" \
    FM_FAKE_GROK_TRUST=dialog \
    FM_FAKE_ENTER_LOG="$enters" \
    FM_GROK_READY_POLLS=6 \
    FM_GROK_POLL_INTERVAL=0 \
    FM_SKIP_SECONDMATE_SYNC=1 \
    fm_test_run_spawn "$home" "$sm_home" "$fakebin" \
    "$id" "$sm_home" --secondmate grok) || status=$?
  expect_code 0 "$status" "a grok secondmate whose folder-trust dialog renders should succeed ($out)"
  assert_contains "$out" "spawned $id harness=grok kind=secondmate" "grok secondmate did not report its kind"
  [ "$(count_bare_enters "$enters")" -eq 2 ] \
    || fail "a grok secondmate must answer the folder-trust dialog once, got $(count_bare_enters "$enters") Enter sends"
  assert_no_trust_store "$grok_home" "$home/user-home"
  pass "grok secondmate answers the folder-trust dialog"
}

test_grok_gate_never_busy_launch_without_a_dialog_succeeds() {
  local rec case_dir home proj wt fakebin grok_home id out status enters
  rec=$(make_spawn_case gate-blank)
  IFS='|' read -r case_dir home proj wt fakebin grok_home id <<EOF
$rec
EOF
  enters="$case_dir/enters"
  out=$(FM_FAKE_GROK_TRUST=blank run_grok_gate "$home" "$proj" "$wt" "$fakebin" "$grok_home" "$id" "$enters" \
    grok --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "a grok launch that shows no dialog should succeed as before the gate, busy or not ($out)"
  assert_contains "$out" "spawned $id harness=grok" "a never-busy grok spawn did not report success"
  [ "$(count_bare_enters "$enters")" -eq 1 ] \
    || fail "a launch with no dialog must not send an extra Enter, got $(count_bare_enters "$enters")"
  [ -s "$fakebin/.spawn-window" ] || fail "a never-busy grok spawn with no dialog closed its endpoint"
  pass "grok spawn with no dialog succeeds even when the brief turn never shows busy"
}

test_grok_gate_failed_read_before_any_dialog_succeeds() {
  local rec case_dir home proj wt fakebin grok_home id out status enters
  rec=$(make_spawn_case gate-readfail)
  IFS='|' read -r case_dir home proj wt fakebin grok_home id <<EOF
$rec
EOF
  enters="$case_dir/enters"
  out=$(FM_FAKE_GROK_TRUST=readfail run_grok_gate "$home" "$proj" "$wt" "$fakebin" "$grok_home" "$id" "$enters" \
    grok --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "a transient viewport read failure before any dialog should not fail the spawn ($out)"
  assert_contains "$out" "spawned $id harness=grok" "a grok spawn with one failed viewport read did not report success"
  [ "$(count_bare_enters "$enters")" -eq 1 ] \
    || fail "a failed viewport read must not send an answer key, got $(count_bare_enters "$enters")"
  [ -s "$fakebin/.spawn-window" ] || fail "a transient viewport read failure closed the endpoint"
  pass "a transient grok viewport read failure before any dialog only costs its poll"
}

test_grok_gate_off_by_default_leaves_a_stuck_dialog() {
  local rec case_dir home proj wt fakebin grok_home id out status enters
  rec=$(make_spawn_case gate-off)
  IFS='|' read -r case_dir home proj wt fakebin grok_home id <<EOF
$rec
EOF
  enters="$case_dir/enters"
  : > "$enters"
  [ ! -e "$home/config/grok-trust-autoanswer" ] \
    || fail "the default home must not already opt in to folder-trust auto-answer"
  status=0
  out=$(GROK_HOME="$grok_home" \
    FM_FAKE_GROK_TRUST=stuck \
    FM_FAKE_ENTER_LOG="$enters" \
    FM_GROK_READY_POLLS=6 \
    FM_GROK_POLL_INTERVAL=0 \
    fm_test_run_spawn "$home" "$wt" "$fakebin" \
    "$id" "$proj" grok --mode no-mistakes --yolo off) || status=$?
  expect_code 0 "$status" "with auto-answer off, a stuck folder-trust dialog must stay for the supervisor ($out)"
  assert_contains "$out" "spawned $id harness=grok" "a default-off grok spawn did not report success"
  [ "$(count_bare_enters "$enters")" -eq 1 ] \
    || fail "with auto-answer off the dialog must get no answer key, got $(count_bare_enters "$enters") Enter sends"
  [ -s "$fakebin/.spawn-window" ] || fail "with auto-answer off the spawn closed the endpoint the supervisor needs"
  assert_no_trust_store "$grok_home" "$home/user-home"
  pass "grok spawn leaves the folder-trust dialog for the supervisor unless the home opts in"
}

test_grok_hook_requires_registered_token
test_grok_teardown_removes_pointer_and_token
test_fm_lock_recognizes_grok_holder
test_grok_gate_absent_launch_succeeds
test_grok_gate_dialog_is_answered_once_then_clears
test_grok_gate_late_dialog_gets_its_own_clear_window
test_grok_gate_stuck_dialog_fails_without_hammering_enter
test_grok_gate_training_opt_in_receives_no_key
test_grok_gate_training_opt_in_beside_the_dialog_sends_no_key
test_grok_gate_project_picker_receives_no_key
test_grok_gate_brief_quote_is_not_the_dialog
test_grok_gate_quoted_dialog_beside_the_busy_footer_is_a_running_turn
test_grok_raw_launch_skips_the_gate
test_grok_gate_scout_answers_the_dialog
test_grok_gate_secondmate_answers_the_dialog
test_grok_gate_never_busy_launch_without_a_dialog_succeeds
test_grok_gate_failed_read_before_any_dialog_succeeds
test_grok_gate_off_by_default_leaves_a_stuck_dialog
