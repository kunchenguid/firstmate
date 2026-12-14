#!/usr/bin/env bash
# tests/fm-pane-label.test.sh - the lane pane label "<task-id> <short-model>"
# (bin/fm-backend.sh "pane labels", bin/backends/tmux.sh, bin/backends/herdr.sh).
#
# Lanes are deliberately pinned to different models, so a pane that only says
# "pi" hides the one thing that now differs between them. These tests pin the
# four properties the label contract rests on:
#   1. Composition: the provider prefix and the inference host's quantisation /
#      multi-token-prediction tags are dropped, and an unpinned model resolves to
#      the harness rather than the literal "default".
#   2. A spawn sets the label on the endpoint it just created, using the model it
#      resolved.
#   3. A label that is already in place is left alone (no second retitle), which
#      is what keeps a relaunch from re-issuing a write on every replacement.
#   4. A backend with no rename path, or a retitle that fails, never fails the
#      launch: it logs one line and the spawn completes.
#
# The relaunch-side case (a replacement that pins a DIFFERENT model re-sets the
# label) lives in tests/fm-control-relaunch.test.sh, beside the relaunch
# fixtures it needs.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-backend.sh"

TMP_ROOT=$(fm_test_tmproot fm-pane-label-tests)

# --- 1. composition ---------------------------------------------------------

test_label_composition() {
  local label

  # The reference this fleet actually records for a pinned lane.
  label=$(fm_backend_pane_label_text fm-api-fix pi 'oMLX/DeepSeek-V4.1-Flash-1017-oQ4e-mtp')
  assert_equals 'fm-api-fix DeepSeek-V4.1-Flash-1017' "$label" \
    'the provider prefix and the -oQ4e-mtp tags must be dropped, leaving the model name'

  # Provider prefix only.
  assert_equals 'fm-api-fix kimi-for-coding' \
    "$(fm_backend_pane_label_text fm-api-fix pi 'kimi-code/kimi-for-coding')" \
    'a provider prefix must be dropped from a model that carries no tags'

  # Quantisation tag only, in the shapes inference hosts write.
  assert_equals 'fm-api-fix qwen3-32b' \
    "$(fm_backend_pane_label_text fm-api-fix pi 'qwen3-32b-Q8_0')" \
    'a trailing quantisation tag must be dropped'
  assert_equals 'fm-api-fix qwen3-32b' \
    "$(fm_backend_pane_label_text fm-api-fix pi 'qwen3-32b-q4_k_m-mtp')" \
    'a quantisation tag and a multi-token-prediction tag must both be dropped'

  # Ordinary model-name segments are never tags.
  assert_equals 'fm-api-fix gpt-5.6-sol' \
    "$(fm_backend_pane_label_text fm-api-fix codex 'openai/gpt-5.6-sol')" \
    'a model-name segment that merely starts with a letter must be kept'
  assert_equals 'fm-api-fix DeepSeek-V4.1-Flash-1017' \
    "$(fm_backend_pane_label_text fm-api-fix pi 'DeepSeek-V4.1-Flash-1017')" \
    'a plain model name must survive composition unchanged'

  # An unpinned model names the harness, never the literal "default".
  assert_equals 'fm-api-fix claude' \
    "$(fm_backend_pane_label_text fm-api-fix claude default)" \
    'model=default must resolve to the harness, not print "default"'
  assert_equals 'fm-api-fix claude' \
    "$(fm_backend_pane_label_text fm-api-fix claude '')" \
    'an empty model must resolve to the harness'
  case "$(fm_backend_pane_label_text fm-api-fix claude default)" in
    *default*) fail 'the composed label must never contain the literal "default"' ;;
  esac

  # A label is one line or nothing.
  [ -z "$(fm_backend_pane_label_text '' pi 'oMLX/DeepSeek-V4.1')" ] \
    || fail 'a label without a task id must compose nothing'
  [ -z "$(fm_backend_pane_label_text "$(printf 'fm-x\ty')" pi 'oMLX/DeepSeek-V4.1')" ] \
    || fail 'a label carrying a control character must compose nothing'

  pass 'pane label composition: short model name, and model=default resolves to the harness'
}

# --- 2. a spawn labels the endpoint it created -------------------------------

# make_spawn_case <name> <id>: echoes "<case-dir>|<home>|<project>|<worktree>|<fakebin>".
make_spawn_case() {
  local name=$1 id=$2 dir home proj wt fakebin
  dir="$TMP_ROOT/spawn-$name"
  home="$dir/home"
  proj="$dir/project"
  wt="$dir/wt"
  fakebin=$(fm_test_make_spawn_fakebin "$dir/fake")
  fm_test_spawn_home "$home" codex
  fm_git_worktree "$proj" "$wt" "wt-$name"
  fm_test_spawn_brief "$home" "$id"
  printf '%s\n' "$dir|$home|$proj|$wt|$fakebin"
}

# run_spawn_case <record> <id> [fm-spawn args...]: runs the spawn; sets
# SPAWN_OUT, SPAWN_STATUS and LABEL_LOG, and the case globals.
run_spawn_case() {
  local rec=$1 id=$2
  shift 2
  IFS='|' read -r CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR <<EOF
$rec
EOF
  LABEL_LOG="$CASE_DIR/pane-labels.log"
  : > "$LABEL_LOG"
  SPAWN_OUT=$(FM_FAKE_PANE_LABEL_LOG="$LABEL_LOG" FM_FAKE_PANE_TITLE="${FM_FAKE_PANE_TITLE:-}" \
    fm_test_run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$PROJ_DIR" --mode no-mistakes --yolo off "$@")
  SPAWN_STATUS=$?
}

test_spawn_sets_the_pane_label() {
  local rec
  rec=$(make_spawn_case model pl-a1)
  FM_FAKE_PANE_TITLE=
  run_spawn_case "$rec" pl-a1 --model 'oMLX/DeepSeek-V4.1-Flash-1017-oQ4e-mtp'
  expect_code 0 "$SPAWN_STATUS" "a spawn with a pinned model should succeed: $SPAWN_OUT"
  assert_contains "$SPAWN_OUT" 'spawned pl-a1' 'the spawn should report success'
  assert_equals 'pl-a1 DeepSeek-V4.1-Flash-1017' "$(cat "$LABEL_LOG")" \
    'the spawn must retitle its pane to the task id plus the short model name'

  # An unpinned lane names the harness it runs.
  rec=$(make_spawn_case default pl-a2)
  FM_FAKE_PANE_TITLE=
  run_spawn_case "$rec" pl-a2
  expect_code 0 "$SPAWN_STATUS" "an unpinned spawn should succeed: $SPAWN_OUT"
  assert_equals 'pl-a2 codex' "$(cat "$LABEL_LOG")" \
    'an unpinned lane must be labelled with its harness, never with "default"'

  pass 'fm-spawn: labels the lane pane with the task id and the model it resolved'
}

# --- 3. an already-matching label is left alone ------------------------------

test_matching_label_is_not_rewritten() {
  local rec
  rec=$(make_spawn_case same pl-b1)
  # The pane already carries exactly the label this launch would write.
  FM_FAKE_PANE_TITLE='pl-b1 DeepSeek-V4.1-Flash-1017'
  run_spawn_case "$rec" pl-b1 --model 'oMLX/DeepSeek-V4.1-Flash-1017-oQ4e-mtp'
  expect_code 0 "$SPAWN_STATUS" "the spawn should succeed: $SPAWN_OUT"
  [ ! -s "$LABEL_LOG" ] \
    || fail "a pane already labelled with the same text must not be retitled, but it was: $(cat "$LABEL_LOG")"

  # A DIFFERENT model on the same pane is a real change and is written. (The
  # full relaunch path is covered in tests/fm-control-relaunch.test.sh.)
  : > "$LABEL_LOG"
  FM_FAKE_PANE_TITLE='pl-b1 DeepSeek-V3.2' FM_FAKE_PANE_LABEL_LOG="$LABEL_LOG" \
    PATH="$FAKEBIN_DIR:$PATH" \
    fm_backend_pane_label_apply tmux 'firstmate:fm-pl-b1' pl-b1 pi 'oMLX/DeepSeek-V4.1-Flash-1017-oQ4e-mtp'
  assert_equals 'pl-b1 DeepSeek-V4.1-Flash-1017' "$(cat "$LABEL_LOG")" \
    'a pane labelled for another model must be retitled to the model now running'

  pass 'pane labels: a matching label is left alone, a changed model is re-written'
}

# --- 4. no rename path, or a failed retitle, never fails the launch ----------

test_unsupported_backend_and_failed_retitle_never_fail_the_launch() {
  local out rc rec
  # A backend with no rename path is an ordinary no-op with one logged line.
  out=$(fm_backend_pane_label_apply zellij 'sess:pane' pl-c1 pi 'oMLX/DeepSeek-V4.1' 2>&1)
  rc=$?
  expect_code 0 "$rc" 'an unsupported backend must not be an error for the caller'
  assert_contains "$out" 'notice: the zellij backend cannot label a live endpoint' \
    'an unsupported backend should log exactly one explanatory line'
  fm_backend_set_pane_label zellij 'sess:pane' 'pl-c1 DeepSeek-V4.1'
  expect_code 2 "$?" 'the low-level setter must report "unsupported" for such a backend'

  # A supported backend whose write fails is logged and swallowed too.
  rec=$(make_spawn_case fail pl-c2)
  FM_FAKE_PANE_TITLE=
  FM_FAKE_PANE_LABEL_FAIL=1 run_spawn_case "$rec" pl-c2 --model 'oMLX/DeepSeek-V4.1'
  expect_code 0 "$SPAWN_STATUS" "a failed retitle must never fail the spawn: $SPAWN_OUT"
  assert_contains "$SPAWN_OUT" 'spawned pl-c2' 'the spawn should still report success'
  assert_contains "$SPAWN_OUT" 'warning: could not label' 'the failed retitle should be logged'
  [ -f "$HOME_DIR/state/pl-c2.meta" ] || fail 'the spawn should still publish the task record'

  pass 'pane labels: an unsupported backend or a failed retitle logs one line and never fails a launch'
}

# --- 5. the herdr adapter reads and writes the pane label -------------------

# install_fake_herdr <fakebin>: a `herdr` stand-in for the pane-label surface
# only - `pane get` answers from $FM_FAKE_HERDR_LABEL and `pane rename` records
# its argument and stores it. Everything else fails loudly.
install_fake_herdr() {
  cat > "$1/herdr" <<'SH'
#!/usr/bin/env bash
set -u
state=${FM_FAKE_HERDR_STATE:?}
mkdir -p "$state"
{ printf 'herdr'; for a in "$@"; do printf ' %s' "$a"; done; printf '\n'; } >> "$state/calls"
case "${1:-} ${2:-}" in
  'pane get')
    label=$(cat "$state/label" 2>/dev/null || true)
    if [ -n "$label" ]; then
      printf '{"id":"cli:pane:get","result":{"pane":{"pane_id":"%s","label":"%s"},"type":"pane_info"}}\n' "${3:-}" "$label"
    else
      printf '{"id":"cli:pane:get","result":{"pane":{"pane_id":"%s"},"type":"pane_info"}}\n' "${3:-}"
    fi
    ;;
  'pane rename') printf '%s' "${4:-}" > "$state/label" ;;
  *) exit 1 ;;
esac
exit 0
SH
  chmod +x "$1/herdr"
}

test_herdr_pane_label_round_trip() {
  local dir state
  dir="$TMP_ROOT/herdr-label"
  state="$dir/state"
  mkdir -p "$dir/fakebin"
  install_fake_herdr "$dir/fakebin"

  # No label yet: the read is empty and the write lands.
  out=$(FM_FAKE_HERDR_STATE="$state" PATH="$dir/fakebin:$PATH" \
    fm_backend_pane_label_apply herdr 'default:w1:p2' pl-d1 pi 'oMLX/DeepSeek-V4.1-oQ4e-mtp')
  expect_code 0 "$?" 'the herdr label write should succeed'
  [ -z "$out" ] || fail "a successful label write should be silent, got: $out"
  assert_equals 'pl-d1 DeepSeek-V4.1' "$(cat "$state/label")" \
    'herdr pane rename must receive the composed label'
  assert_grep 'pane get' "$state/calls" 'the write must first read the label already on the pane'
  assert_grep 'pane rename' "$state/calls" 'the write must retitle the pane'

  # The same label again: read, decide, and write nothing more.
  : > "$state/calls"
  FM_FAKE_HERDR_STATE="$state" PATH="$dir/fakebin:$PATH" \
    fm_backend_pane_label_apply herdr 'default:w1:p2' pl-d1 pi 'oMLX/DeepSeek-V4.1-oQ4e-mtp'
  expect_code 0 "$?" 'a repeat label write should succeed'
  assert_no_grep 'pane rename' "$state/calls" \
    'a pane already carrying the label must not be retitled again'

  pass 'herdr adapter: reads the existing pane label, writes only a real change'
}

fm_test_run \
  test_label_composition \
  test_spawn_sets_the_pane_label \
  test_matching_label_is_not_rewritten \
  test_unsupported_backend_and_failed_retitle_never_fail_the_launch \
  test_herdr_pane_label_round_trip
