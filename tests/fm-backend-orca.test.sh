#!/usr/bin/env bash
# tests/fm-backend-orca.test.sh - fake-Orca-CLI unit tests for the Orca
# terminal adapter primitives in bin/backends/orca.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-busy-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-backend-orca-tests)
# A claude spawn writes workspace trust into the launching user's own store,
# and the script resolves it as ${CLAUDE_CONFIG_DIR:-${HOME:-}}, so the value
# is pinned EMPTY beside the throwaway HOME: an inherited one would beat that
# HOME and reach the developer's real store, while empty falls through to it
# and adds no launch prefix, since fm-spawn only prefixes a non-empty value.
SPAWN_HOME="$TMP_ROOT/user-home"
mkdir -p "$SPAWN_HOME"

write_spawn_brief() {  # <data-dir> <id>
  local data=$1 id=$2
  cat > "$data/$id/brief.md" <<'EOF'
# Task
## Captain's intent
Exercise Orca dispatch.

## Firstmate spec
Verify the Orca lifecycle behavior under test.
EOF
}

make_orca_fakebin() {  # <dir> -> echoes fakebin dir
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/orca" <<'SH'
#!/usr/bin/env bash
set -u
LOG="${FM_ORCA_LOG:?}"
RESP="${FM_ORCA_RESPONSES:?}"
COUNT_FILE="$RESP/.count"
next=$(( $(cat "$COUNT_FILE" 2>/dev/null || echo 0) + 1 ))
{
  printf 'orca'
  for a in "$@"; do printf '\x1f%s' "$a"; done
  printf '\n'
} >> "$LOG"
# Orca 1.4.310 rejects an empty --text value; mirror that refusal so an
# Enter-only send cannot regress to --text "".
_prev=
for _a in "$@"; do
  if [ "$_prev" = --text ] && [ -z "$_a" ]; then
    printf 'invalid_argument: Missing value for --text\n' >&2
    exit 1
  fi
  _prev=$_a
done
if [ -n "${FM_ORCA_DROID_EVENT_STATE:-}" ] && [ "${1:-}" = terminal ] && [ "${2:-}" = send ]; then
  for arg in "$@"; do
    if [ "$arg" = --enter ]; then
      if [ "${FM_ORCA_DROID_EVENT_ONCE:-0}" != 1 ] || [ ! -e "$RESP/.event-fired" ]; then
        if [ -n "${FM_ORCA_DROID_PROMPT_HOOK_BIN:-}" ]; then
          jq -cn --arg prompt "${FM_ORCA_DROID_HOOK_PROMPT:-}" \
            '{hook_event_name:"UserPromptSubmit",prompt:$prompt}' \
            | "$FM_ORCA_DROID_PROMPT_HOOK_BIN" "$FM_ORCA_DROID_EVENT_STATE" \
                "$FM_ORCA_DROID_EVENT_ID" "$FM_ORCA_DROID_EVENT_GEN" >/dev/null
        else
          event=${FM_ORCA_DROID_EVENT_NAME:-user-prompt-submit}
          state=busy
          [ "$event" != stop ] || state=idle
          "$FM_ORCA_DROID_EVENT_BIN" apply "$FM_ORCA_DROID_EVENT_STATE" "$FM_ORCA_DROID_EVENT_ID" "$state" \
            --gen "$FM_ORCA_DROID_EVENT_GEN" --source droid-hook --event "$event" >/dev/null
        fi
        touch "$RESP/.event-fired"
      fi
      break
    fi
  done
fi
if [ "${1:-} ${2:-}" = 'worktree set' ]; then
  case "${FM_ORCA_CARD_BEHAVIOR:-ok}" in
    fail) echo 'fake Orca failure' >&2; exit 1 ;;
    hang) sleep 30 ;;
    error-json) printf '{"ok":false,"error":{"message":"card missing"}}\n'; exit 0 ;;
  esac
fi
if [ "${1:-}" = status ] && [ "${FM_ORCA_STATUS_RESPONSE:-ready}" != sequence ]; then
  printf '{"ok":true,"result":{"runtime":{"reachable":true,"state":"ready"}}}\n'
  exit 0
fi
n=$next
echo "$n" > "$COUNT_FILE"
[ -f "$RESP/$n.out" ] && cat "$RESP/$n.out"
if [ -f "$RESP/$n.exit" ]; then
  exit "$(cat "$RESP/$n.exit")"
fi
exit 0
SH
  chmod +x "$fb/orca"
  printf '%s\n' "$fb"
}

orca_case() {  # <name> -> sets CASE_DIR LOG RESP FB
  CASE_DIR="$TMP_ROOT/$1"
  mkdir -p "$CASE_DIR/responses"
  LOG="$CASE_DIR/log"
  RESP="$CASE_DIR/responses"
  : > "$LOG"
  FB=$(make_orca_fakebin "$CASE_DIR")
}

neutral_fm_root() {  # <dir> -> echoes a minimal root with a quiet guard
  local root="$1/root"
  mkdir -p "$root/bin"
  cat > "$root/bin/fm-guard.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$root/bin/fm-guard.sh"
  printf '%s\n' "$root"
}

add_tmux_fake() {
  local fb=$1
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
LOG="${FM_ORCA_LOG:?}"
{
  printf 'tmux'
  for a in "$@"; do printf '\x1f%s' "$a"; done
  printf '\n'
} >> "$LOG"
exit 0
SH
  chmod +x "$fb/tmux"
}

test_capture_reads_terminal_tail_json() {
  local out
  orca_case capture-tail
  printf '{"result":{"terminal":{"tail":["line one","line two"]}}}\n' > "$RESP/1.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_capture term-123 40' "$ROOT" )
  [ "$out" = $'line one\nline two' ] || fail "capture should print result.terminal.tail joined by newlines, got '$out'"
  assert_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''read'$'\x1f''--terminal'$'\x1f''term-123'$'\x1f''--limit'$'\x1f''40'$'\x1f''--json' \
    "capture did not call orca terminal read with terminal/limit/json"
  pass "fm_backend_orca_capture: parses result.terminal.tail and calls terminal read"
}

test_capture_falls_back_to_text_fields() {
  local out
  orca_case capture-text
  printf '{"result":{"text":"plain text output"}}\n' > "$RESP/1.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_capture term-abc 5' "$ROOT" )
  [ "$out" = "plain text output" ] || fail "capture should fall back to result.text, got '$out'"
  pass "fm_backend_orca_capture: falls back to result text fields"
}

test_capture_fails_on_orca_error_json() {
  local out status
  orca_case capture-error-json
  printf '{"ok":false,"error":{"code":"terminal_handle_stale","message":"terminal handle stale"}}\n' > "$RESP/1.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_capture term-stale 5' "$ROOT" 2>&1 )
  status=$?
  [ "$status" -ne 0 ] || fail "capture should fail on Orca ok:false read JSON"
  assert_contains "$out" "terminal handle stale" "capture should surface the Orca read error message"
  pass "fm_backend_orca_capture: fails closed on Orca read error JSON"
}

test_visible_capture_requires_a_real_screen() {
  local home state out rc
  home="$TMP_ROOT/droid-viewport-home"; state="$home/state"
  mkdir -p "$state"
  fm_write_meta "$state/droid1.meta" 'harness=droid' 'terminal=term-123'
  orca_case viewport
  printf '{"ok":true,"result":{"terminal":{"source":"screen","tail":["Droid TUI","firstmate"]}}}\n' >"$RESP/1.out"
  out=$(PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    bash -c '. "$0/bin/fm-backend.sh"; fm_backend_source orca; fm_backend_orca_visible_capture term-123 fm-droid1' "$ROOT")
  [ "$out" = $'Droid TUI\nfirstmate' ] || fail "Orca viewport read lost the rendered rows: $out"
  assert_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''read'$'\x1f''--terminal'$'\x1f''term-123'$'\x1f''--screen'$'\x1f''--json' \
    "viewport read did not request Orca's rendered screen"
  orca_case viewport-unavailable
  printf '{"ok":true,"result":{"terminal":{"source":"screen-unavailable","tail":["stale trust dialog"]}}}\n' >"$RESP/1.out"
  out=$(PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    bash -c '. "$0/bin/fm-backend.sh"; fm_backend_source orca; fm_backend_orca_visible_capture term-123 fm-droid1' "$ROOT" 2>&1) && rc=0 || rc=$?
  [ "$rc" -ne 0 ] || fail "Orca must not return history when a screen is unavailable"
  assert_contains "$out" 'screen-unavailable' "Orca viewport refusal lacked its source"
  orca_case viewport-missing-tail
  printf '{"ok":true,"result":{"terminal":{"source":"screen","text":"stale trust dialog"}}}\n' >"$RESP/1.out"
  out=$(PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    bash -c '. "$0/bin/fm-backend.sh"; fm_backend_source orca; fm_backend_orca_visible_capture term-123 fm-droid1' "$ROOT" 2>&1) && rc=0 || rc=$?
  [ "$rc" -ne 0 ] || fail "Orca must not accept screen metadata without rendered rows"
  assert_contains "$out" 'no rendered tail' "Orca malformed screen refusal lacked its cause"
  pass "Orca trusts only source=screen for viewport decisions"
}

test_visible_capture_is_scoped_to_the_recorded_droid_terminal() {
  local home state out rc
  orca_case viewport-scope
  home="$CASE_DIR/home"; state="$home/state"
  mkdir -p "$state"
  fm_write_meta "$state/droid1.meta" 'harness=droid' 'terminal=term-123'
  fm_write_meta "$state/kimi1.meta" 'harness=kimi' 'terminal=term-123'
  printf '{"ok":true,"result":{"terminal":{"source":"screen","tail":["Droid TUI"]}}}\n' >"$RESP/1.out"
  out=$(PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    bash -c '. "$0/bin/fm-backend.sh"; fm_backend_visible_capture_supported orca' "$ROOT" 2>&1) && rc=0 || rc=$?
  [ "$rc" -ne 0 ] || fail "Orca must not become a shared viewport capability"
  for label in '' fm-kimi1 fm-droid2; do
    out=$(PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
      bash -c '. "$0/bin/fm-backend.sh"; fm_backend_visible_capture orca term-123 "$1"' "$ROOT" "$label" 2>&1) && rc=0 || rc=$?
    [ "$rc" -ne 0 ] || fail "Orca viewport accepted an unrecorded or non-Droid task label '$label'"
  done
  out=$(PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    bash -c '. "$0/bin/fm-backend.sh"; fm_backend_visible_capture orca term-other fm-droid1' "$ROOT" 2>&1) && rc=0 || rc=$?
  [ "$rc" -ne 0 ] || fail "Orca viewport accepted a terminal outside the recorded Droid task"
  out=$(PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    bash -c '. "$0/bin/fm-backend.sh"; fm_backend_source orca; fm_backend_orca_visible_capture term-123' "$ROOT" 2>&1) && rc=0 || rc=$?
  [ "$rc" -ne 0 ] || fail "direct Orca viewport capture bypassed the recorded Droid task check"
  [ ! -s "$LOG" ] || fail "a refused Orca viewport read reached the CLI"
  out=$(PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    bash -c '. "$0/bin/fm-backend.sh"; fm_backend_visible_capture orca term-123 fm-droid1' "$ROOT")
  [ "$out" = 'Droid TUI' ] || fail "recorded Droid task lost its Orca viewport: $out"
  assert_contains "$(cat "$LOG")" $'--screen\x1f--json' "Droid viewport read did not use Orca's current screen"
  pass "Orca viewport reads only the exact recorded Droid terminal"
}

test_orca_droid_keys_are_raw_controls() {
  local home state out
  orca_case droid-keys
  home="$CASE_DIR/home"; state="$home/state"
  mkdir -p "$state"
  fm_write_meta "$state/droid1.meta" 'harness=droid' 'terminal=term-123'
  printf '{"ok":true,"result":{"send":{"accepted":true}}}\n' >"$RESP/1.out"
  cp "$RESP/1.out" "$RESP/2.out"
  out=$(PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    bash -c '. "$0/bin/fm-backend.sh"; fm_backend_source orca; fm_backend_orca_send_key term-123 Escape fm-droid1; fm_backend_orca_send_key term-123 C-u fm-droid1' "$ROOT")
  assert_contains "$(cat "$LOG")" $'--text\x1f\033' "Orca Escape did not send the verified control byte"
  assert_contains "$(cat "$LOG")" $'--text\x1f\025' "Orca Ctrl+U did not send the verified control byte"
  pass "Orca sends a recorded Droid task Escape and Ctrl+U as exact PTY bytes"
}

test_orca_non_droid_keys_still_refuse() {
  local home state key out rc
  orca_case non-droid-keys
  home="$CASE_DIR/home"; state="$home/state"
  mkdir -p "$state"
  fm_write_meta "$state/claude1.meta" 'harness=claude' 'terminal=term-123'
  fm_write_meta "$state/droid1.meta" 'harness=droid' 'terminal=term-other'
  for key in Escape C-u; do
    rc=0
    out=$(PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
      FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
      bash -c '. "$0/bin/fm-backend.sh"; fm_backend_source orca; fm_backend_orca_send_key term-123 "$1" fm-claude1' "$ROOT" "$key" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "Orca $key must refuse a recorded non-Droid task"
    assert_contains "$out" "requires this terminal's recorded Droid task" "Orca $key refusal lost its task boundary"
    rc=0
    out=$(PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
      FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
      bash -c '. "$0/bin/fm-backend.sh"; fm_backend_source orca; fm_backend_orca_send_key term-123 "$1" fm-droid1' "$ROOT" "$key" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "Orca $key must refuse a Droid record bound to another terminal"
  done
  [ ! -s "$LOG" ] || fail "refused Orca keys must not reach the terminal API"
  pass "Orca Escape and Ctrl+U stay unavailable to non-Droid or mismatched tasks"
}

test_orca_droid_composer_requires_exact_task_binding() {
  local home state out
  orca_case droid-composer
  home="$CASE_DIR/home"; state="$home/state"
  mkdir -p "$state"
  fm_write_meta "$state/droid1.meta" 'harness=droid' 'terminal=term-123'
  jq -Rn '{ok:true,result:{terminal:{source:"screen",tail:[inputs]}}}' \
    <"$ROOT/tests/fixtures/droid/idle-orca-0.230.0.txt" >"$RESP/1.out"
  cp "$RESP/1.out" "$RESP/2.out"
  out=$(PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    bash -c '. "$0/bin/fm-backend.sh"; fm_backend_composer_state orca term-123 fm-droid1' "$ROOT")
  [ "$out" = empty ] || fail "recorded Droid Orca composer should read empty, got '$out'"
  out=$(PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    bash -c '. "$0/bin/fm-backend.sh"; fm_backend_composer_state orca term-123 fm-other' "$ROOT")
  [ "$out" = unknown ] || fail "an unbound Orca target must not borrow Droid's composer proof"
  # A copied pointer into another home's metadata must not confer ownership.
  mkdir -p "$CASE_DIR/foreign"
  mv "$state/droid1.meta" "$CASE_DIR/foreign/droid1.meta"
  ln -s "$CASE_DIR/foreign/droid1.meta" "$state/droid1.meta"
  rm -f "$RESP/.count"
  out=$(PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    bash -c '. "$0/bin/fm-backend.sh"; fm_backend_composer_state orca term-123 fm-droid1' "$ROOT")
  [ "$out" = unknown ] || fail "foreign metadata must not authorize the Droid composer"
  : > "$LOG"
  if PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    bash -c '. "$0/bin/fm-backend.sh"; fm_backend_source orca; fm_backend_orca_send_key term-123 Escape fm-droid1' "$ROOT"; then
    fail "foreign metadata must not authorize interrupting a Droid terminal"
  fi
  [ ! -s "$LOG" ] || fail "the refused foreign-terminal interrupt reached Orca"
  pass "Orca Droid composer proof requires an exact task and terminal binding"
}

test_orca_droid_typed_send_ignores_a_concurrent_doorbell() {
  local home state gen out n
  orca_case droid-typed-doorbell
  home="$CASE_DIR/home"; state="$home/state"
  mkdir -p "$state"
  fm_write_meta "$state/droid1.meta" 'harness=droid' 'terminal=term-123'
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" droid1)
  "$ROOT/bin/fm-busy-event.sh" apply "$state" droid1 idle --gen "$gen" --source droid-hook --event stop >/dev/null
  # A matching receipt from before this send is stale; the new hook carries
  # only the unrelated inbox doorbell payload.
  printf '{"hook_event_name":"UserPromptSubmit","prompt":"hello"}\n' \
    | "$ROOT/bin/fm-droid-prompt-hook.sh" "$state" droid1 "$gen" >/dev/null
  "$ROOT/bin/fm-busy-event.sh" apply "$state" droid1 idle --gen "$gen" --source droid-hook --event stop >/dev/null
  # Every Orca response reads accepted and shows the typed text still in the
  # composer, while each Enter also lands an unrelated task-wide
  # UserPromptSubmit, as a concurrent inbox doorbell would.
  sed 's/│ >      /│ > hello/' "$ROOT/tests/fixtures/droid/idle-orca-0.230.0.txt" \
    | jq -Rn '{ok:true,result:{send:{accepted:true},terminal:{source:"screen",tail:[inputs]}}}' >"$RESP/1.out"
  for n in $(seq 2 20); do cp "$RESP/1.out" "$RESP/$n.out"; done
  out=$(PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_ORCA_DROID_EVENT_STATE="$state" FM_ORCA_DROID_EVENT_ID=droid1 \
    FM_ORCA_DROID_EVENT_GEN="$gen" FM_ORCA_DROID_EVENT_ONCE=1 \
    FM_ORCA_DROID_PROMPT_HOOK_BIN="$ROOT/bin/fm-droid-prompt-hook.sh" \
    FM_ORCA_DROID_HOOK_PROMPT='Firstmate instruction waiting: read the inbox' \
    bash -c '. "$0/bin/fm-backend.sh"; fm_backend_source orca; fm_backend_orca_send_text_submit term-123 hello 3 0.1 0 fm-droid1' "$ROOT")
  case "$(fm_busy_record_read "$state" droid1)" in
    'busy droid-hook user-prompt-submit '*) ;;
    *) fail "fake doorbell did not land a task-wide UserPromptSubmit" ;;
  esac
  [ "$out" != empty ] || fail "an unrelated UserPromptSubmit confirmed a typed send whose text is still pending"
  [ "$out" = pending ] || fail "a still-pending Droid composer must stay unconfirmed, got '$out'"
  pass "Orca Droid typed send is never confirmed by a concurrent doorbell's UserPromptSubmit"
}

test_orca_droid_typed_send_confirms_its_own_prompt_receipt() {
  local home state gen out n
  orca_case droid-typed-matching-prompt
  home="$CASE_DIR/home"; state="$home/state"
  mkdir -p "$state"
  fm_write_meta "$state/droid1.meta" 'harness=droid' 'terminal=term-123'
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" droid1)
  "$ROOT/bin/fm-busy-event.sh" apply "$state" droid1 idle --gen "$gen" --source droid-hook --event stop >/dev/null
  # The viewport still shows the old typed text during the worker's turn.
  # Only Droid's new hook payload can prove that this exact text submitted.
  sed 's/│ >      /│ > hello/' "$ROOT/tests/fixtures/droid/idle-orca-0.230.0.txt" \
    | jq -Rn '{ok:true,result:{send:{accepted:true},terminal:{source:"screen",tail:[inputs]}}}' >"$RESP/1.out"
  for n in $(seq 2 20); do cp "$RESP/1.out" "$RESP/$n.out"; done
  out=$(PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_ORCA_DROID_EVENT_STATE="$state" FM_ORCA_DROID_EVENT_ID=droid1 \
    FM_ORCA_DROID_EVENT_GEN="$gen" FM_ORCA_DROID_EVENT_ONCE=1 \
    FM_ORCA_DROID_PROMPT_HOOK_BIN="$ROOT/bin/fm-droid-prompt-hook.sh" \
    FM_ORCA_DROID_HOOK_PROMPT=hello \
    bash -c '. "$0/bin/fm-backend.sh"; fm_backend_source orca; fm_backend_orca_send_text_submit term-123 hello 3 0.1 0 fm-droid1' "$ROOT")
  [ "$out" = empty ] || fail "the matching post-Enter prompt was not confirmed, got '$out'"
  pass "Orca Droid confirms a typed send only when its own prompt hook matches"
}

test_orca_droid_typed_send_ignores_a_late_stop() {
  local home state gen out
  orca_case droid-typed-late-stop
  home="$CASE_DIR/home"; state="$home/state"
  mkdir -p "$state"
  fm_write_meta "$state/droid1.meta" 'harness=droid' 'terminal=term-123'
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" droid1)
  "$ROOT/bin/fm-busy-event.sh" apply "$state" droid1 idle --gen "$gen" --source droid-hook --event idle-prompt >/dev/null
  printf '{"ok":true,"result":{"send":{"accepted":true}}}\n' >"$RESP/1.out"
  cp "$RESP/1.out" "$RESP/2.out"
  printf '{"ok":true,"result":{"terminal":{"source":"screen","tail":["transient repaint"]}}}\n' >"$RESP/3.out"
  out=$(PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_ORCA_DROID_EVENT_STATE="$state" FM_ORCA_DROID_EVENT_ID=droid1 \
    FM_ORCA_DROID_EVENT_GEN="$gen" FM_ORCA_DROID_EVENT_BIN="$ROOT/bin/fm-busy-event.sh" \
    FM_ORCA_DROID_EVENT_NAME=stop \
    bash -c '. "$0/bin/fm-backend.sh"; fm_backend_source orca; fm_backend_orca_send_text_submit term-123 hello 1 0.1 0 fm-droid1' "$ROOT")
  [ "$out" = unknown ] || fail "a late Stop without a new UserPromptSubmit must not confirm typed delivery, got '$out'"
  pass "Orca Droid typed send ignores an unrelated late Stop event"
}

test_runtime_check_accepts_ready_orca_status() {
  local out
  orca_case runtime-ready
  printf '{"ok":true,"result":{"runtime":{"reachable":true,"state":"ready"}}}\n' > "$RESP/1.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" FM_ORCA_STATUS_RESPONSE=sequence \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_runtime_check' "$ROOT" )
  [ -z "$out" ] || fail "runtime_check should be quiet on ready status, got '$out'"
  assert_contains "$(cat "$LOG")" $'orca\x1f''status'$'\x1f''--json' \
    "runtime_check did not call orca status --json"
  pass "fm_backend_orca_runtime_check: accepts reachable ready runtime"
}

test_runtime_check_refuses_unready_orca_status() {
  local out status
  orca_case runtime-unready
  printf '{"ok":true,"result":{"runtime":{"reachable":false,"state":"starting"}}}\n' > "$RESP/1.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" FM_ORCA_STATUS_RESPONSE=sequence \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_runtime_check' "$ROOT" 2>&1 )
  status=$?
  [ "$status" -ne 0 ] || fail "runtime_check should fail when Orca runtime is not ready"
  assert_contains "$out" "requires a ready Orca runtime" "runtime_check should explain the readiness requirement"
  pass "fm_backend_orca_runtime_check: fails closed when runtime is not ready"
}

test_send_text_submit_verifies_empty_composer_after_enter() {
  local out
  orca_case send-submit
  printf '{"ok":true,"result":{"send":{"handle":"term-123","accepted":true}}}\n' > "$RESP/1.out"
  printf '{"ok":true,"result":{"send":{"handle":"term-123","accepted":true}}}\n' > "$RESP/2.out"
  printf '{"ok":true,"result":{"terminal":{"tail":["╭───╮","│ > │","╰───╯"]}}}\n' > "$RESP/3.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_send_text_submit term-123 "hello captain" 3 0.01 0.01' "$ROOT" )
  [ "$out" = empty ] || fail "send_text_submit should report empty on successful Orca send, got '$out'"
  assert_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''send'$'\x1f''--terminal'$'\x1f''term-123'$'\x1f''--text'$'\x1f''hello captain'$'\x1f''--json' \
    "send_text_submit did not type the text literally before Enter"
  assert_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''send'$'\x1f''--terminal'$'\x1f''term-123'$'\x1f''--enter'$'\x1f''--json' \
    "send_text_submit did not send Enter after typing"
  # The composer read is ONE bounded tail read: the old backward paging
  # (--cursor follow-ups on a limited page) is deleted, because paging into
  # scrollback is what let a stale startup banner compete with the live
  # composer (audit fm-composer-consolidation-audit-s1, section 3.3).
  assert_not_contains "$(cat "$LOG")" $'\x1f''--cursor'$'\x1f' \
    "the composer read must never page backward into scrollback"
  pass "fm_backend_orca_send_text_submit: verifies empty composer after Enter with one bounded read"
}

test_send_text_submit_borderless_claude_confirms() {
  # The #2029 analogue this adapter never received: a borderless claude
  # composer (bare `❯` row between horizontal rules) must confirm a submit.
  # Before consolidation orca knew only the bordered shape, so every steer to
  # a borderless harness exited unconfirmed and --resolve-key never closed.
  local out
  orca_case send-submit-borderless
  printf '{"ok":true,"result":{"send":{"handle":"term-123","accepted":true}}}\n' > "$RESP/1.out"
  printf '{"ok":true,"result":{"send":{"handle":"term-123","accepted":true}}}\n' > "$RESP/2.out"
  printf '{"ok":true,"result":{"terminal":{"tail":["────────────────","❯","────────────────"]}}}\n' > "$RESP/3.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_send_text_submit term-123 "hello captain" 3 0.01 0.01' "$ROOT" )
  [ "$out" = empty ] || fail "a borderless claude composer should confirm the submit, got '$out'"
  pass "fm_backend_orca_send_text_submit: a borderless claude composer confirms delivery (the missing #2029 shape)"
}

test_composer_state_stale_banner_never_wins() {
  # The audit's confidently-wrong case (section 3.3): codex's startup banner
  # (`│ permissions: YOLO mode │` inside a rounded box) classified as the
  # composer, reading `pending` for a row that is not a composer at all. With
  # the full shape catalogue the live bare row below the banner wins; with a
  # plain capture its trailing hint text is unreadable, so the verdict is
  # `unknown` (defer) - never the banner's false `pending`.
  local out
  orca_case composer-stale-banner
  printf '{"ok":true,"result":{"terminal":{"tail":["╭────────────────────────╮","│ permissions: YOLO mode │","╰────────────────────────╯","› Use /skills to list available skills"]}}}\n' > "$RESP/1.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_composer_state term-123' "$ROOT" )
  [ "$out" != pending ] || fail "a stale startup banner must never classify as pending composer text"
  [ "$out" = unknown ] || fail "the plain-capture codex hint should defer as unknown, got '$out'"
  pass "fm_backend_orca_composer_state: a stale startup banner cannot outrank the live composer row"
}

test_send_text_submit_retries_when_composer_stays_pending() {
  local out log_text enter_count
  orca_case send-submit-pending
  printf '{"ok":true,"result":{"send":{"handle":"term-123","accepted":true}}}\n' > "$RESP/1.out"
  printf '{"ok":true,"result":{"send":{"handle":"term-123","accepted":true}}}\n' > "$RESP/2.out"
  printf '{"ok":true,"result":{"terminal":{"tail":["╭─────────────────╮","│ > hello captain │","╰─────────────────╯"]}}}\n' > "$RESP/3.out"
  printf '{"ok":true,"result":{"send":{"handle":"term-123","accepted":true}}}\n' > "$RESP/4.out"
  printf '{"ok":true,"result":{"terminal":{"tail":["╭─────────────────╮","│ >               │","╰─────────────────╯"]}}}\n' > "$RESP/5.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_send_text_submit term-123 "hello captain" 3 0.01 0.01' "$ROOT" )
  [ "$out" = empty ] || fail "send_text_submit should retry Enter until the composer clears, got '$out'"
  log_text=$(cat "$LOG")
  enter_count=$(printf '%s\n' "$log_text" | grep -c $'orca\x1fterminal\x1fsend\x1f--terminal\x1fterm-123\x1f--enter\x1f--json')
  [ "$enter_count" -eq 2 ] || fail "send_text_submit should send Enter twice when the first read is pending, got $enter_count"
  pass "fm_backend_orca_send_text_submit: retries Enter while composer remains pending"
}

test_composer_state_popup_placeholder_fill_is_pending() {
  local out
  orca_case composer-popup-placeholder
  printf '{"ok":true,"result":{"terminal":{"tail":["  ╭──────────────────────────────────────╮","  │ ❯ /compact compaction instructions   │","  ╰──────────────── Composer ────────────╯","","  Enter:send"]}}}\n' > "$RESP/1.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_composer_state term-123' "$ROOT" )
  [ "$out" = pending ] || fail "a popup-close-with-placeholder-fill must still read as pending (not yet submitted), got '$out'"
  pass "fm_backend_orca_composer_state: a slash-command popup's argument-hint placeholder still reads pending"
}

# Grok 1.0.62 joins its bottom-border title with a middle dot; the idle box
# read unknown, so fm-control refused to relaunch or exit every Grok worker.
test_composer_state_grok_middle_dot_title() {
  local out
  orca_case composer-grok-middle-dot
  printf '{"ok":true,"result":{"terminal":{"tail":["  ╭──────────────────────────────────────────────────────────────────╮","  │ ❯                                                                │","  ╰─────────────────────────────── Grok 4.7 (high) · always-approve ─╯","","  Shift+Tab:mode  │  Ctrl+x:shortcuts"]}}}\n' > "$RESP/1.out"
  printf '{"ok":true,"result":{"terminal":{"tail":["  ╭──────────────────────────────────────────────────────────────────╮","  │ ❯ fix the bug                                                    │","  ╰─────────────────────────────── Grok 4.7 (high) · always-approve ─╯","","  Enter:send  │  Opt+Enter:newline  │  Shift+Tab:mode  │  Ctrl+x:"]}}}\n' > "$RESP/2.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_composer_state term-123' "$ROOT" )
  [ "$out" = empty ] || fail "an idle Grok 1.0.62 composer should read empty, got '$out'"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_composer_state term-123' "$ROOT" )
  [ "$out" = pending ] || fail "typed text in a Grok 1.0.62 composer should read pending, got '$out'"
  pass "fm_backend_orca_composer_state: Grok 1.0.62's middle-dot title reads empty when idle and pending when typed"
}

# Idle codex-cli 0.162.1 read live through `orca terminal read`: the bare `›`
# row holds only codex's placeholder and its footer sits directly beneath it.
# That exact row is the empty composer; anything else typed there still defers.
test_composer_state_idle_codex_placeholder_is_empty() {
  local out row want
  local footer='"  GPT-6.1-Sol medium · fm/branch · Context 77% left · 33.8M in · 37.8K out · weekly 0% left","  ? for shortcuts                                    ⚠ 3 warnings · f2 to view"'
  for row in 'Ask Codex to do anything' 'fix the login bug' 'Ask Codex to do anything now'; do
    want=unknown
    [ "$row" != 'Ask Codex to do anything' ] || want=empty
    orca_case "composer-codex-idle-${want}-${#row}"
    printf '{"ok":true,"result":{"terminal":{"tail":["• Worked for 14m 25s","› %s",%s]}}}\n' "$row" "$footer" > "$RESP/1.out"
    out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
      bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_composer_state term-123' "$ROOT" )
    [ "$out" = "$want" ] || fail "codex composer '› $row' on Orca should read $want, got '$out'"
  done
  pass "fm_backend_orca_composer_state: idle codex's placeholder reads empty; other text after the glyph stays unknown"
}

# Idle claude's bare composer is `❯` plus U+00A0, which a plain capture already
# distinguishes from typed text; its rotating suggestion still defers.
test_composer_state_idle_claude_is_empty() {
  local out
  orca_case composer-claude-idle
  printf '{"ok":true,"result":{"terminal":{"tail":["transcript line","────────────","❯\xc2\xa0","────────────","  ⏵⏵ bypass permissions on (shift+tab to cycle)"]}}}\n' > "$RESP/1.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_composer_state term-123' "$ROOT" )
  [ "$out" = empty ] || fail "idle claude's bare composer on Orca should read empty, got '$out'"
  orca_case composer-claude-suggestion
  printf '{"ok":true,"result":{"terminal":{"tail":["transcript line","────────────","❯ Try \\"fix lint errors\\"","────────────"]}}}\n' > "$RESP/1.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_composer_state term-123' "$ROOT" )
  [ "$out" = unknown ] || fail "claude's rotating suggestion on Orca must stay unknown, got '$out'"
  pass "fm_backend_orca_composer_state: idle claude reads empty; its unstyled suggestion stays unknown"
}

# A 120-column Orca capture of Grok 1.0.62 (2026-10-20) drew the key-hint row
# directly under the box; the idle box read unknown and fm-control refused to
# type /exit into it.
test_composer_state_grok_flush_hint_row() {
  local out
  orca_case composer-grok-flush-hint
  printf '{"ok":true,"result":{"terminal":{"tail":["     Worked for 50s                                                                                                    █","                                                                                                                       █","  ╭──────────────────────────────────────────────────────────────────────────────────────────────────────────────────╮","  │ ❯                                                                                                                │","  ╰─────────────────────────────────────────────────────────────────────────────── Grok 4.7 (high) · always-approve ─╯","  Shift+Tab:mode  │  Ctrl+x:shortcuts"]}}}\n' > "$RESP/1.out"
  printf '{"ok":true,"result":{"terminal":{"tail":["     Worked for 50s                                                                                                    █","                                                                                                                       █","  ╭──────────────────────────────────────────────────────────────────────────────────────────────────────────────────╮","  │ ❯ fix the bug                                                                                                    │","  ╰─────────────────────────────────────────────────────────────────────────────── Grok 4.7 (high) · always-approve ─╯","  Enter:send  │  Opt+Enter:newline  │  Shift+Tab:mode  │  Ctrl+x:"]}}}\n' > "$RESP/2.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_composer_state term-123' "$ROOT" )
  [ "$out" = empty ] || fail "an idle Grok composer with its hint row flush under the box should read empty, got '$out'"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_composer_state term-123' "$ROOT" )
  [ "$out" = pending ] || fail "typed text in that Grok composer should read pending, got '$out'"
  pass "fm_backend_orca_composer_state: Grok's flush key-hint row reads empty when idle and pending when typed"
}

# Dead-shell injection safety (task fm-composer-shellglyph-safety): a pane whose
# agent has exited to a bare login shell has no bordered composer row, so the
# classifier finds nothing and reports `unknown` - NOT a safe (empty) injection
# target. Covers the same guarantee herdr/cmux/tmux tests pin for their backends.
test_composer_state_bare_shell_prompt_is_unknown() {
  local out
  orca_case composer-bare-shell
  printf '{"ok":true,"result":{"terminal":{"tail":["some earlier output","kunchen@mac firstmate $ "]}}}\n' > "$RESP/1.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_composer_state term-123' "$ROOT" )
  [ "$out" = unknown ] || fail "a bare dead-shell prompt (no bordered composer row) must read unknown, got '$out'"
  pass "fm_backend_orca_composer_state: a bare dead-shell prompt reads unknown (unsafe-for-injection), never empty"
}

test_send_text_submit_popup_autocomplete_requires_second_enter() {
  local out log_text enter_count
  orca_case send-submit-popup-autocomplete
  # 1: literal send "/compact"
  # 2: Enter #1 closes the popup and fills the placeholder
  # 3: read - composer still holds real pending text
  printf '{"ok":true,"result":{"send":{"handle":"term-123","accepted":true}}}\n' > "$RESP/1.out"
  printf '{"ok":true,"result":{"send":{"handle":"term-123","accepted":true}}}\n' > "$RESP/2.out"
  printf '{"ok":true,"result":{"terminal":{"tail":["  ╭──────────────────────────────────────╮","  │ ❯ /compact compaction instructions   │","  ╰──────────────── Composer ────────────╯","","  Enter:send"]}}}\n' > "$RESP/3.out"
  # 4: Enter #2 actually submits
  # 5: read - composer is empty
  printf '{"ok":true,"result":{"send":{"handle":"term-123","accepted":true}}}\n' > "$RESP/4.out"
  printf '{"ok":true,"result":{"terminal":{"tail":["  ╭────────────────────────╮","  │ ❯                      │","  ╰──────── Composer ──────╯","","  Shift+Tab:mode"]}}}\n' > "$RESP/5.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_send_text_submit term-123 "/compact" 3 0.01 1.2' "$ROOT" )
  [ "$out" = empty ] || fail "send_text_submit should eventually report empty once the SECOND Enter actually clears the composer, got '$out'"
  log_text=$(cat "$LOG")
  enter_count=$(printf '%s\n' "$log_text" | grep -c $'orca\x1fterminal\x1fsend\x1f--terminal\x1fterm-123\x1f--enter\x1f--json')
  [ "$enter_count" -eq 2 ] || fail "send_text_submit must send a SECOND Enter after the popup-placeholder fill still reads pending, got $enter_count Enter(s)"
  pass "fm_backend_orca_send_text_submit: a slash-command popup's placeholder fill on Enter #1 does not short-circuit as submitted; Enter #2 is retried and lands it"
}

test_send_literal_constructs_non_enter_send() {
  orca_case send-literal
  PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_send_literal term-123 "typed only"' "$ROOT"
  expect_code 0 $? "send_literal should succeed"
  assert_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''send'$'\x1f''--terminal'$'\x1f''term-123'$'\x1f''--text'$'\x1f''typed only'$'\x1f''--json' \
    "send_literal did not send text without --enter"
  assert_not_contains "$(cat "$LOG")" $'\x1f''--enter' "send_literal should not submit Enter"
  pass "fm_backend_orca_send_literal: sends text without submitting"
}

test_send_text_submit_reports_send_failed() {
  local out
  orca_case send-fail
  printf '1\n' > "$RESP/1.exit"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_send_text_submit term-123 "hello" 1 0.01 0.01' "$ROOT" )
  [ "$out" = send-failed ] || fail "failed Orca send should report send-failed, got '$out'"
  pass "fm_backend_orca_send_text_submit: reports send-failed when Orca send fails"
}

test_send_helpers_reject_orca_error_json() {
  local out status
  orca_case send-error-json
  printf '{"ok":false,"error":{"code":"terminal_handle_stale","message":"terminal handle stale"}}\n' > "$RESP/1.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_send_text_line term-stale "hello"' "$ROOT" 2>&1 )
  status=$?
  [ "$status" -ne 0 ] || fail "send_text_line should fail on Orca ok:false JSON"
  assert_contains "$out" "terminal handle stale" "send_text_line should surface the Orca send error"
  printf '{"ok":false,"error":{"code":"terminal_handle_stale","message":"terminal handle stale"}}\n' > "$RESP/2.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_send_literal term-stale "typed"' "$ROOT" 2>&1 )
  status=$?
  [ "$status" -ne 0 ] || fail "send_literal should fail on Orca ok:false JSON"
  printf '{"ok":false,"error":{"code":"terminal_handle_stale","message":"terminal handle stale"}}\n' > "$RESP/3.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_send_key term-stale Enter' "$ROOT" 2>&1 )
  status=$?
  [ "$status" -ne 0 ] || fail "send_key should fail on Orca ok:false JSON"
  printf '{"ok":false,"error":{"code":"terminal_handle_stale","message":"terminal handle stale"}}\n' > "$RESP/4.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_send_text_submit term-stale "hello" 1 0.01 0.01' "$ROOT" 2>/dev/null )
  [ "$out" = send-failed ] || fail "send_text_submit should report send-failed on Orca ok:false JSON, got '$out'"
  pass "Orca send helpers: fail closed on ok:false JSON"
}

test_send_key_enter_and_interrupt() {
  orca_case send-key
  PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_send_key term-123 Enter' "$ROOT"
  expect_code 0 $? "send_key Enter should succeed when Orca refuses an empty --text"
  assert_not_contains "$(cat "$LOG")" "--text" "send_key Enter must omit --text"
  PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_send_key term-123 C-c' "$ROOT"
  expect_code 0 $? "send_key C-c should succeed"
  assert_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''send'$'\x1f''--terminal'$'\x1f''term-123'$'\x1f''--enter'$'\x1f''--json' \
    "send_key Enter did not send --enter without --text"
  assert_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''send'$'\x1f''--terminal'$'\x1f''term-123'$'\x1f''--interrupt'$'\x1f''--json' \
    "send_key C-c did not send --interrupt"
  pass "fm_backend_orca_send_key: Enter maps to enter without text, C-c maps to interrupt"
}

test_send_key_refuses_unknown_key() {
  local out status
  orca_case send-key-unknown
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_send_key term-123 F12' "$ROOT" 2>&1 )
  status=$?
  [ "$status" -ne 0 ] || fail "send_key should refuse unsupported Orca keys"
  assert_contains "$out" "unsupported Orca key 'F12'" "send_key did not name the unsupported key"
  pass "fm_backend_orca_send_key: refuses unsupported keys loudly"
}

test_kill_is_best_effort_close() {
  orca_case kill
  printf '1\n' > "$RESP/1.exit"
  PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_kill term-123' "$ROOT"
  expect_code 0 $? "kill should stay best-effort when Orca close fails"
  assert_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''close'$'\x1f''--terminal'$'\x1f''term-123'$'\x1f''--json' \
    "kill did not call orca terminal close"
  pass "fm_backend_orca_kill: calls terminal close and stays best-effort"
}

# The paired direction - an `orca` stub present, a close command that exits
# nonzero, still 0 - is test_kill_is_best_effort_close above. This case is the
# distinction that arm exists to make, so the two are read together.
test_kill_refuses_when_the_orca_cli_is_absent() {
  local out status orca_free
  orca_case kill-no-cli
  orca_free=$(fm_test_base_path_sans "$PATH" orca)
  ! PATH="$orca_free" command -v orca >/dev/null 2>&1 \
    || fail "the orca-free search path still resolved orca"
  PATH="$orca_free" command -v bash >/dev/null 2>&1 \
    || fail "the orca-free search path lost bash, so this case would pass vacuously"
  out=$( PATH="$orca_free" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_kill term-123' "$ROOT" 2>&1 )
  status=$?
  [ "$status" -ne 0 ] || fail "kill reported success for a close its missing CLI never attempted"
  assert_contains "$out" "backend=orca selected but the 'orca' CLI is not installed" \
    "kill did not name the missing CLI as the reason the close never happened"
  [ ! -s "$LOG" ] || fail "kill invoked orca despite the CLI being absent"
  pass "fm_backend_orca_kill: a close its missing CLI never attempted reports the failure instead of a success"
}

test_close_worktree_terminals_counts_across_environments() {
  orca_case sweep
  local wt="$CASE_DIR/wt" fb2="$CASE_DIR/sweepbin" out status
  mkdir -p "$wt" "$fb2"
  cat > "$fb2/orca" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_SWEEP_LOG:?}"
closed_file="${FM_SWEEP_LOG:?}.closed"
case "$1 $2" in
  "environment list")
    [ "${FM_SWEEP_ENV_RC:-0}" = 0 ] || exit 1
    printf '{"ok":true,"result":{"environments":[{"id":"env-remote"}]}}\n' ;;
  "terminal list")
    case "$*" in
      *--environment*)
        if [ -f "$closed_file" ] && grep -qx 'env-remote term-remote-own' "$closed_file"; then
          printf '{"ok":true,"result":{"terminals":[{"handle":"term-remote","worktreePath":"%s"}],"truncated":false}}\n' "${FM_SWEEP_WT:?}"
        else
          printf '{"ok":true,"result":{"terminals":[{"handle":"term-remote","worktreePath":"%s"},{"handle":"term-remote-own","worktreePath":"%s"}],"truncated":false}}\n' "${FM_SWEEP_WT:?}" "${FM_SWEEP_WT:?}"
        fi ;;
      *)
        if [ -f "$closed_file" ] && grep -qx 'local term-local' "$closed_file"; then
          printf '{"ok":true,"result":{"terminals":[{"handle":"term-hosted","executionHostId":"ssh-host","worktreePath":"%s"},{"handle":"term-other","worktreePath":"/elsewhere"}],"truncated":false}}\n' "${FM_SWEEP_WT:?}"
        else
          printf '{"ok":true,"result":{"terminals":[{"handle":"term-local","worktreePath":"%s"},{"handle":"term-hosted","executionHostId":"ssh-host","worktreePath":"%s"},{"handle":"term-other","worktreePath":"/elsewhere"}],"truncated":false}}\n' "${FM_SWEEP_WT:?}" "${FM_SWEEP_WT:?}"
        fi ;;
    esac ;;
  "terminal show")
    printf '{"ok":true,"result":{"terminal":{"handle":"%s","connected":false,"writable":false,"executionHostId":"local","ptyId":"","worktreePath":"%s","exitCause":{"kind":"exited"}}}}\n' "$4" "${FM_SWEEP_WT:?}" ;;
  "terminal close")
    env=local
    [ "${5:-}" != --environment ] || env=$6
    printf '%s %s\n' "$env" "$4" >> "$closed_file"
    printf '{"ok":true,"result":{}}\n' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fb2/orca"
  out=$( PATH="$fb2:$PATH" FM_SWEEP_LOG="$CASE_DIR/sweep.log" FM_SWEEP_WT="$wt" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_close_worktree_terminals "$1"' "$ROOT" "$wt" 2>&1 )
  status=$?
  [ "$status" -eq 0 ] || fail "the sweep should succeed, got $status: $out"
  [ "$out" = "closed=1 environments=2 remote_matched=3" ] \
    || fail "without a recorded handle the sweep should close locally and only count remote path matches, got '$out'"
  grep -q 'terminal close --terminal term-local --json' "$CASE_DIR/sweep.log" || fail "the local terminal was not closed"
  ! grep -q 'terminal close --terminal term-remote' "$CASE_DIR/sweep.log" || fail "a path-only terminal on another host was closed from here"
  ! grep -q 'terminal close --terminal term-hosted' "$CASE_DIR/sweep.log" \
    || fail "a locally listed terminal hosted on another execution host was closed by path alone"
  ! grep -q 'term-other' "$CASE_DIR/sweep.log" || fail "a terminal in another worktree was closed"
  rm -f "$CASE_DIR/sweep.log" "$CASE_DIR/sweep.log.closed"
  out=$( PATH="$fb2:$PATH" FM_SWEEP_LOG="$CASE_DIR/sweep.log" FM_SWEEP_WT="$wt" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_close_worktree_terminals "$1" term-remote-own' "$ROOT" "$wt" 2>&1 )
  status=$?
  [ "$status" -eq 0 ] || fail "the sweep with a recorded handle should succeed, got $status: $out"
  [ "$out" = "closed=2 environments=2 remote_matched=2" ] \
    || fail "the recorded remote terminal should close and the path-only one stay counted, got '$out'"
  grep -q 'terminal close --terminal term-remote-own --environment env-remote --json' "$CASE_DIR/sweep.log" \
    || fail "the task's recorded terminal on the paired environment was left open"
  ! grep -q 'terminal close --terminal term-remote --' "$CASE_DIR/sweep.log" \
    || fail "a path-only terminal on another host was closed from here"
  pass "fm_backend_orca_close_worktree_terminals: closes local and recorded remote terminals, counts path-only remote matches"
}

# A recorded handle that the local list hosts on another execution host is
# closed by the re-list proof. A local dead-session read cannot prove it:
# that read returns unreadable for any host other than local, and the
# terminal is not listed on a paired environment either.
test_close_worktree_terminals_closes_a_recorded_handle_hosted_elsewhere() {
  orca_case sweep-hosted
  local wt="$CASE_DIR/wt" fb2="$CASE_DIR/sweepbin" out status
  mkdir -p "$wt" "$fb2"
  cat > "$fb2/orca" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_SWEEP_LOG:?}"
closed_file="${FM_SWEEP_LOG:?}.closed"
case "$1 $2" in
  "environment list")
    printf '{"ok":true,"result":{"environments":[]}}\n' ;;
  "terminal list")
    terms=
    if ! grep -qx 'local term-local' "$closed_file" 2>/dev/null; then
      terms='{"handle":"term-local","executionHostId":"local","worktreePath":"'"${FM_SWEEP_WT:?}"'"}'
    fi
    if ! grep -qx 'local term-hosted' "$closed_file" 2>/dev/null; then
      [ -z "$terms" ] || terms="$terms,"
      terms="$terms"'{"handle":"term-hosted","executionHostId":"ssh-host","worktreePath":"'"${FM_SWEEP_WT:?}"'"}'
    fi
    [ -z "$terms" ] || terms="$terms,"
    terms="$terms"'{"handle":"term-path","executionHostId":"ssh-host","worktreePath":"'"${FM_SWEEP_WT:?}"'"},{"handle":"term-other","worktreePath":"/elsewhere"}'
    printf '{"ok":true,"result":{"terminals":[%s],"truncated":false}}\n' "$terms" ;;
  "terminal show")
    if [ "$4" = term-hosted ]; then
      printf '{"ok":true,"result":{"terminal":{"handle":"%s","connected":true,"writable":true,"executionHostId":"ssh-host","ptyId":"pty-hosted","worktreePath":"%s"}}}\n' "$4" "${FM_SWEEP_WT:?}"
    else
      printf '{"ok":true,"result":{"terminal":{"handle":"%s","connected":false,"writable":false,"executionHostId":"local","ptyId":"","worktreePath":"%s","exitCause":{"kind":"exited"}}}}\n' "$4" "${FM_SWEEP_WT:?}"
    fi ;;
  "terminal close")
    printf '%s %s\n' local "$4" >> "$closed_file"
    printf '{"ok":true,"result":{}}\n' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fb2/orca"
  out=$( PATH="$fb2:$PATH" FM_SWEEP_LOG="$CASE_DIR/sweep.log" FM_SWEEP_WT="$wt" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_close_worktree_terminals "$1" term-hosted' "$ROOT" "$wt" 2>&1 )
  status=$?
  [ "$status" -eq 0 ] || fail "a recorded terminal hosted on another machine should close on the re-list proof, got $status: $out"
  [ "$out" = "closed=2 environments=1 remote_matched=1" ] \
    || fail "the recorded hosted terminal should close and the path-only one stay counted, got '$out'"
  grep -q 'terminal close --terminal term-hosted --json' "$CASE_DIR/sweep.log" \
    || fail "the recorded terminal hosted on another machine was left open"
  if grep -q 'terminal close --terminal term-hosted --environment' "$CASE_DIR/sweep.log"; then
    fail "the locally listed hosted terminal was closed through a paired environment"
  fi
  grep -q 'terminal close --terminal term-local --json' "$CASE_DIR/sweep.log" \
    || fail "a dead terminal hosted on this machine was left open"
  if grep -q 'terminal close --terminal term-path' "$CASE_DIR/sweep.log"; then
    fail "a path-only terminal hosted on another machine was closed"
  fi
  if grep -q 'term-other' "$CASE_DIR/sweep.log"; then
    fail "a terminal in another worktree was closed"
  fi
  pass "fm_backend_orca_close_worktree_terminals: a recorded handle hosted on another machine closes on the re-list proof"
}

test_close_worktree_terminals_refuses_a_failed_close() {
  orca_case sweep-fail
  local wt="$CASE_DIR/wt" fb2="$CASE_DIR/sweepbin" out status
  mkdir -p "$wt" "$fb2"
  cat > "$fb2/orca" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "environment list") printf '{"ok":true,"result":{"environments":[]}}\n' ;;
  "terminal list")
    printf '{"ok":true,"result":{"terminals":[{"handle":"term-fail","worktreePath":"%s"}]}}\n' "${FM_SWEEP_WT:?}" ;;
  "terminal show")
    printf '{"ok":true,"result":{"terminal":{"handle":"%s","connected":false,"writable":false,"executionHostId":"local","ptyId":"","worktreePath":"%s","exitCause":{"kind":"exited"}}}}\n' "$4" "${FM_SWEEP_WT:?}" ;;
  "terminal close") printf '%s\n' "$*" >> "${FM_SWEEP_LOG:?}"; exit 1 ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fb2/orca"
  out=$( PATH="$fb2:$PATH" FM_SWEEP_WT="$wt" FM_SWEEP_LOG="$CASE_DIR/sweep-fail.log" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_close_worktree_terminals "$1"' "$ROOT" "$wt" 2>&1 )
  status=$?
  grep -q 'terminal close --terminal term-fail' "$CASE_DIR/sweep-fail.log" 2>/dev/null \
    || fail "the dead local terminal was never closed, so the failed-close path did not run"
  [ "$status" -eq 1 ] || fail "a failed close should exit 1, got $status: $out"
  [ "$out" = "closed=0 environments=1 remote_matched=0" ] || fail "with no paired environment only the local Orca should count, got '$out'"
  cat > "$fb2/orca" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "environment list") printf '{"ok":true,"result":{"environments":[{"id":"env-broken"}]}}\n' ;;
  "terminal list")
    case "$*" in *--environment*) exit 1 ;; esac
    printf '{"ok":true,"result":{"terminals":[{"handle":"term-fail","worktreePath":"%s"}]}}\n' "${FM_SWEEP_WT:?}" ;;
  "terminal show")
    printf '{"ok":true,"result":{"terminal":{"handle":"%s","connected":false,"writable":false,"executionHostId":"local","ptyId":"","worktreePath":"%s","exitCause":{"kind":"exited"}}}}\n' "$4" "${FM_SWEEP_WT:?}" ;;
  "terminal close") printf '%s\n' "$*" >> "${FM_SWEEP_LOG:?}"; exit 1 ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fb2/orca"
  out=$( PATH="$fb2:$PATH" FM_SWEEP_WT="$wt" FM_SWEEP_LOG="$CASE_DIR/sweep-fail-env.log" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_close_worktree_terminals "$1"' "$ROOT" "$wt" 2>&1 )
  status=$?
  grep -q 'terminal close --terminal term-fail' "$CASE_DIR/sweep-fail-env.log" 2>/dev/null \
    || fail "the dead local terminal was never closed before the paired environment failed"
  [ "$out" = "closed=0 environments=2 remote_matched=0" ] || fail "a failed close should count nothing as closed, got '$out'"
  [ "$status" -eq 1 ] || fail "a failed close should still refuse when a later environment cannot be listed, got $status: $out"
  cat > "$fb2/orca" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "environment list") exit 1 ;;
  "terminal list")
    if [ -f "${FM_SWEEP_LOG:?}.closed" ]; then
      printf '{"ok":true,"result":{"terminals":[]}}\n'
    else
      printf '{"ok":true,"result":{"terminals":[{"handle":"term-local","worktreePath":"%s"}]}}\n' "${FM_SWEEP_WT:?}"
    fi ;;
  "terminal show")
    printf '{"ok":true,"result":{"terminal":{"handle":"%s","connected":false,"writable":false,"executionHostId":"local","ptyId":"","worktreePath":"%s","exitCause":{"kind":"exited"}}}}\n' "$4" "${FM_SWEEP_WT:?}" ;;
  "terminal close") printf '%s\n' "$*" >> "${FM_SWEEP_LOG:?}"; : > "${FM_SWEEP_LOG:?}.closed"; printf '{"ok":true,"result":{}}\n' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fb2/orca"
  out=$( PATH="$fb2:$PATH" FM_SWEEP_WT="$wt" FM_SWEEP_LOG="$CASE_DIR/sweep-noenv.log" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_close_worktree_terminals "$1"' "$ROOT" "$wt" 2>&1 )
  status=$?
  [ "$status" -eq 2 ] || fail "an unreadable environment list should exit 2, got $status: $out"
  [ "$out" = "closed=1 environments=1 remote_matched=0" ] || fail "an unreadable environment list should still sweep the local Orca, got '$out'"
  grep -q 'terminal close --terminal term-local' "$CASE_DIR/sweep-noenv.log" \
    || fail "the local terminal was left open when the environment list could not be read"
  cat > "$fb2/orca" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "environment list") printf '{"ok":true,"result":{"environments":[]}}\n' ;;
  "terminal list")
    printf '{"ok":true,"result":{"terminals":[{"handle":"term-local","worktreePath":"%s"}],"truncated":true}}\n' "${FM_SWEEP_WT:?}" ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fb2/orca"
  out=$( PATH="$fb2:$PATH" FM_SWEEP_WT="$wt" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_close_worktree_terminals "$1"' "$ROOT" "$wt" 2>&1 )
  status=$?
  [ "$status" -eq 2 ] || fail "a truncated terminal list should exit 2, got $status: $out"
  pass "fm_backend_orca_close_worktree_terminals: a failed close refuses and unreadable lists are distinct"
}

test_close_worktree_terminals_keeps_a_live_local_session() {
  orca_case sweep-live
  local wt="$CASE_DIR/wt" fb2="$CASE_DIR/sweepbin" out status live_pid
  mkdir -p "$wt" "$fb2"
  sleep 60 &
  live_pid=$!
  cat > "$fb2/orca" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_SWEEP_LOG:?}"
case "$1 $2" in
  "environment list") printf '{"ok":true,"result":{"environments":[]}}\n' ;;
  "terminal list")
    printf '{"ok":true,"result":{"terminals":[{"handle":"term-live","worktreePath":"%s"}],"truncated":false}}\n' "${FM_SWEEP_WT:?}" ;;
  "terminal show")
    printf '{"ok":true,"result":{"terminal":{"handle":"%s","connected":true,"writable":true,"executionHostId":"local","ptyId":"pty-live","worktreePath":"%s"}}}\n' "$4" "${FM_SWEEP_WT:?}" ;;
  "diagnostics memory")
    printf '{"ok":true,"result":{"worktrees":[{"sessions":[{"sessionId":"pty-live","pid":%s}]}]}}\n' "${FM_SWEEP_LIVE_PID:?}" ;;
  "terminal close") printf '{"ok":true,"result":{}}\n' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fb2/orca"
  out=$( PATH="$fb2:$PATH" FM_SWEEP_LOG="$CASE_DIR/sweep.log" FM_SWEEP_WT="$wt" FM_SWEEP_LIVE_PID="$live_pid" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_close_worktree_terminals "$1"' "$ROOT" "$wt" 2>&1 )
  status=$?
  [ "$status" -eq 1 ] || fail "a local terminal whose session is not proved dead should refuse, got $status: $out"
  [ "$out" = "closed=0 environments=1 remote_matched=0" ] || fail "a live local session should close nothing, got '$out'"
  ! grep -q 'terminal close' "$CASE_DIR/sweep.log" || fail "a terminal whose session was not proved dead was closed"
  rm -f "$CASE_DIR/sweep.log"
  out=$( PATH="$fb2:$PATH" FM_SWEEP_LOG="$CASE_DIR/sweep.log" FM_SWEEP_WT="$wt" FM_SWEEP_LIVE_PID="$live_pid" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_close_worktree_terminals "$1" term-live' "$ROOT" "$wt" 2>&1 )
  status=$?
  kill "$live_pid" 2>/dev/null || true
  [ "$status" -eq 1 ] || fail "a recorded terminal hosted on this machine whose session is not proved dead should refuse, got $status: $out"
  [ "$out" = "closed=0 environments=1 remote_matched=0" ] || fail "a live recorded local session should close nothing, got '$out'"
  ! grep -q 'terminal close' "$CASE_DIR/sweep.log" || fail "a recorded terminal hosted on this machine was closed without a dead session"
  pass "fm_backend_orca_close_worktree_terminals: a local session not proved dead is left open and refuses"
}

test_close_worktree_terminals_refuses_an_unreadable_relist() {
  orca_case sweep-relist
  local wt="$CASE_DIR/wt" fb2="$CASE_DIR/sweepbin" out status
  mkdir -p "$wt" "$fb2"
  cat > "$fb2/orca" <<'SH'
#!/usr/bin/env bash
count_file="${FM_SWEEP_LOG:?}.count"
case "$1 $2" in
  "environment list") printf '{"ok":true,"result":{"environments":[]}}\n' ;;
  "terminal list")
    n=$(( $(cat "$count_file" 2>/dev/null || echo 0) + 1 ))
    printf '%s\n' "$n" > "$count_file"
    [ "$n" -ge 2 ] && exit 1
    printf '{"ok":true,"result":{"terminals":[{"handle":"term-local","worktreePath":"%s"}],"truncated":false}}\n' "${FM_SWEEP_WT:?}" ;;
  "terminal show")
    printf '{"ok":true,"result":{"terminal":{"handle":"%s","connected":false,"writable":false,"executionHostId":"local","ptyId":"","worktreePath":"%s","exitCause":{"kind":"exited"}}}}\n' "$4" "${FM_SWEEP_WT:?}" ;;
  "terminal close") printf '{"ok":true,"result":{}}\n' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fb2/orca"
  out=$( PATH="$fb2:$PATH" FM_SWEEP_LOG="$CASE_DIR/sweep.log" FM_SWEEP_WT="$wt" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_close_worktree_terminals "$1"' "$ROOT" "$wt" 2>&1 )
  status=$?
  [ "$status" -eq 3 ] || fail "a post-close listing that cannot be read should exit 3, got $status: $out"
  pass "fm_backend_orca_close_worktree_terminals: an unreadable post-close re-list refuses distinctly"
}

test_remove_worktree_refuses_empty_id() {
  local out status
  orca_case remove-empty
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_remove_worktree ""' "$ROOT" 2>&1 )
  status=$?
  [ "$status" -ne 0 ] || fail "remove_worktree should fail when the Orca worktree id is empty"
  assert_contains "$out" "missing Orca worktree id" "remove_worktree did not explain the missing id"
  [ ! -s "$LOG" ] || fail "remove_worktree should not call Orca with an empty id"
  pass "fm_backend_orca_remove_worktree: refuses empty worktree ids"
}

test_remove_worktree_accepts_missing_selector_when_recorded_path_is_absent() {
  local out status missing_path
  orca_case remove-missing-selector-absent-path
  missing_path="$CASE_DIR/already-gone"
  printf '{"ok":false,"error":{"code":"selector_not_found","message":"selector not found"}}\n' > "$RESP/1.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_remove_worktree wt-gone "$1"' "$ROOT" "$missing_path" 2>&1 )
  status=$?
  expect_code 0 "$status" "remove_worktree should accept selector_not_found when the recorded path is absent"
  assert_contains "$out" "treating it as already removed" \
    "remove_worktree should explain why selector_not_found is safe for an absent recorded path"
  pass "fm_backend_orca_remove_worktree: accepts selector_not_found only when the recorded path is absent"
}

test_remove_worktree_refuses_missing_selector_when_recorded_path_exists() {
  local out status present_path
  orca_case remove-missing-selector-present-path
  present_path="$CASE_DIR/still-present"
  mkdir -p "$present_path"
  printf '{"ok":false,"error":{"code":"selector_not_found","message":"selector not found"}}\n' > "$RESP/1.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_remove_worktree wt-lost "$1"' "$ROOT" "$present_path" 2>&1 )
  status=$?
  [ "$status" -ne 0 ] || fail "remove_worktree should refuse selector_not_found when the recorded path exists"
  assert_contains "$out" "recorded path still exists at $present_path" \
    "remove_worktree should name the existing recorded path in its refusal"
  pass "fm_backend_orca_remove_worktree: refuses selector_not_found while the recorded path exists"
}

test_remove_worktree_refuses_missing_selector_when_recorded_path_is_inaccessible() {
  local out status restricted_parent worktree_path
  if [ "$(id -u)" -eq 0 ]; then
    printf '# skip - inaccessible recorded paths require a non-root user\n'
    return 0
  fi
  orca_case remove-missing-selector-inaccessible-path
  restricted_parent="$CASE_DIR/restricted-parent"
  worktree_path="$restricted_parent/still-present"
  mkdir -p "$worktree_path"
  chmod 000 "$restricted_parent"
  printf '{"ok":false,"error":{"code":"selector_not_found","message":"selector not found"}}\n' > "$RESP/1.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_remove_worktree wt-inaccessible "$1"' "$ROOT" "$worktree_path" 2>&1 )
  status=$?
  chmod 700 "$restricted_parent"
  [ "$status" -ne 0 ] || fail "remove_worktree should refuse selector_not_found when the recorded path is inaccessible"
  assert_contains "$out" "$worktree_path" \
    "remove_worktree should name the inaccessible recorded path"
  assert_contains "$out" "EACCES" \
    "remove_worktree should surface the path lookup error"
  pass "fm_backend_orca_remove_worktree: refuses selector_not_found when the recorded path is inaccessible"
}

test_remove_worktree_rejects_other_orca_error_json() {
  local out status
  orca_case remove-error-json
  printf '{"ok":false,"error":{"code":"worktree_not_found","message":"worktree not found"}}\n' > "$RESP/1.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_remove_worktree wt-gone::/orca/wt-gone' "$ROOT" 2>&1 )
  status=$?
  [ "$status" -ne 0 ] || fail "remove_worktree should fail on Orca ok:false JSON"
  assert_contains "$out" "worktree not found" "remove_worktree should surface the Orca removal error"
  pass "fm_backend_orca_remove_worktree: surfaces other Orca errors and fails closed"
}

test_worktree_path_resolves_id() {
  local out
  orca_case path-resolve
  printf '{"ok":true,"result":{"worktree":{"id":"wt-123::/orca/wt-123","path":"/tmp/orca-wt"}}}\n' > "$RESP/1.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_worktree_path wt-123::/orca/wt-123' "$ROOT" )
  [ "$out" = /tmp/orca-wt ] || fail "worktree path helper should print the resolved path, got '$out'"
  assert_contains "$(cat "$LOG")" $'orca\x1f''worktree'$'\x1f''show'$'\x1f''--worktree'$'\x1f''id:wt-123::/orca/wt-123'$'\x1f''--json' \
    "worktree path helper did not call orca worktree show"
  pass "fm_backend_orca_worktree_path: resolves an Orca worktree id to its path"
}

test_json_get_ignores_undocumented_terminal_id_shapes() {
  local out status wt_id wt_path term
  orca_case parser-pruned-terminal-shapes

  set +e
  out=$( printf '{"ok":true,"result":{"id":"term-root-id"}}\n' | \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_json_get terminal-handle' "$ROOT" )
  status=$?
  set +e
  [ "$status" -ne 0 ] || fail "terminal-handle should not treat undocumented result.id as a terminal handle, got '$out'"

  printf '1\n' > "$RESP/1.exit"
  printf '{"ok":true,"result":{"repo":{"id":"repo-123"}}}\n' > "$RESP/2.out"
  printf '{"ok":true,"result":{"worktree":{"id":"wt-123::/orca/wt-123","path":"/tmp/orca-wt","terminal":{"handle":"term-nested"}}}}\n' > "$RESP/3.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_worktree_create /repo/path fm-task' "$ROOT" )
  wt_id=${out%%$'\t'*}
  wt_path=${out#*$'\t'}
  term=${wt_path#*$'\t'}
  wt_path=${wt_path%%$'\t'*}
  [ "$wt_id" = wt-123::/orca/wt-123 ] || fail "worktree helper should still print worktree id, got '$wt_id'"
  [ "$wt_path" = /tmp/orca-wt ] || fail "worktree helper should still print worktree path, got '$wt_path'"
  [ "$term" = "$wt_path" ] || fail "worktree helper should ignore undocumented result.worktree.terminal and omit an implicit terminal, got '$out'"
  pass "fm_backend_orca_json_get: ignores undocumented terminal id shapes"
}

test_worktree_and_terminal_helpers_parse_json() {
  local out wt_id wt_path term
  orca_case lifecycle-helpers
  printf '1\n' > "$RESP/1.exit"
  printf '{"ok":true,"result":{"repo":{"id":"repo-123"}}}\n' > "$RESP/2.out"
  printf '{"ok":true,"result":{"worktree":{"id":"wt-123::/orca/wt-123","path":"/tmp/orca-wt"}}}\n' > "$RESP/3.out"
  printf '{"ok":true,"result":{"terminal":{"handle":"term-123"}}}\n' > "$RESP/4.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_worktree_create /repo/path fm-task' "$ROOT" )
  wt_id=${out%%$'\t'*}
  wt_path=${out#*$'\t'}
  [ "$wt_id" = wt-123::/orca/wt-123 ] || fail "worktree helper should print worktree id, got '$wt_id'"
  [ "$wt_path" = /tmp/orca-wt ] || fail "worktree helper should print worktree path, got '$wt_path'"
  term=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_terminal_create wt-123::/orca/wt-123 fm-task' "$ROOT" )
  [ "$term" = term-123 ] || fail "terminal helper should print terminal handle, got '$term'"
  assert_contains "$(cat "$LOG")" $'orca\x1f''repo'$'\x1f''show'$'\x1f''--repo'$'\x1f''path:/repo/path'$'\x1f''--json' \
    "worktree helper should first check repo registration"
  assert_contains "$(cat "$LOG")" $'orca\x1f''repo'$'\x1f''add'$'\x1f''--path'$'\x1f''/repo/path'$'\x1f''--json' \
    "worktree helper should register an absent repo"
  assert_contains "$(cat "$LOG")" $'orca\x1f''worktree'$'\x1f''create'$'\x1f''--repo'$'\x1f''id:repo-123'$'\x1f''--name'$'\x1f''fm-task'$'\x1f''--no-parent'$'\x1f''--setup'$'\x1f''skip'$'\x1f''--json' \
    "worktree helper did not create an independent no-hook worktree"
  assert_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''create'$'\x1f''--worktree'$'\x1f''id:wt-123::/orca/wt-123'$'\x1f''--title'$'\x1f''fm-task'$'\x1f''--json' \
    "terminal helper did not create a titled terminal for the worktree"
  pass "Orca lifecycle helpers: register repo, create worktree, create terminal, parse stable ids"
}

test_worktree_create_removes_worktree_when_path_missing() {
  local out status
  orca_case lifecycle-missing-path
  printf '1\n' > "$RESP/1.exit"
  printf '{"ok":true,"result":{"repo":{"id":"repo-no-path"}}}\n' > "$RESP/2.out"
  printf '{"ok":true,"result":{"worktree":{"id":"wt-no-path::/orca/wt-no-path"},"terminal":{"handle":"term-no-path"}}}\n' > "$RESP/3.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_worktree_create /repo/path fm-task' "$ROOT" 2>&1 )
  status=$?
  [ "$status" -ne 0 ] || fail "worktree helper should fail when Orca omits the worktree path"
  assert_contains "$out" "orca worktree create did not return a path for fm-task" \
    "worktree helper did not explain the missing path"
  assert_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''close'$'\x1f''--terminal'$'\x1f''term-no-path'$'\x1f''--json' \
    "worktree helper did not close the implicit terminal when path parsing failed"
  assert_contains "$(cat "$LOG")" $'orca\x1f''worktree'$'\x1f''rm'$'\x1f''--worktree'$'\x1f''id:wt-no-path::/orca/wt-no-path'$'\x1f''--force'$'\x1f''--json' \
    "worktree helper did not remove the pathless Orca worktree"
  pass "fm_backend_orca_worktree_create: removes created worktree when path is missing"
}

test_spawn_preserves_orca_metadata_when_pathless_worktree_cleanup_fails() {
  local proj data state config id out status
  id="orcapathlessz6"
  proj="$TMP_ROOT/pathless-cleanup-project"
  data="$TMP_ROOT/pathless-cleanup-data"
  state="$TMP_ROOT/pathless-cleanup-state"
  config="$TMP_ROOT/pathless-cleanup-config"
  fm_git_init_commit "$proj"
  mkdir -p "$data/$id" "$state" "$config"
  write_spawn_brief "$data" "$id"
  touch "$state/.last-watcher-beat"
  orca_case pathless-cleanup-fail
  printf '1\n' > "$RESP/1.exit"
  printf '{"ok":true,"result":{"repo":{"id":"repo-pathless-cleanup"}}}\n' > "$RESP/2.out"
  printf '{"ok":true,"result":{"worktree":{"id":"wt-pathless-cleanup::/orca/wt-pathless-cleanup"}}}\n' > "$RESP/3.out"
  printf '{"ok":false,"error":{"code":"worktree_not_removed","message":"worktree not removed"}}\n' > "$RESP/4.out"
  printf '{"ok":false,"error":{"code":"worktree_not_removed","message":"worktree not removed"}}\n' > "$RESP/5.out"
  out=$( HOME="$SPAWN_HOME" CLAUDE_CONFIG_DIR='' PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    FM_PROJECTS_OVERRIDE="$TMP_ROOT/unused-projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$proj" claude --mode no-mistakes --yolo off --backend orca 2>&1 )
  status=$?
  [ "$status" -ne 0 ] || fail "Orca spawn should fail when path parsing and cleanup fail"
  assert_contains "$out" "orca worktree create did not return a path" \
    "pathless worktree failure should explain the missing path"
  assert_contains "$(cat "$LOG")" $'orca\x1f''worktree'$'\x1f''rm'$'\x1f''--worktree'$'\x1f''id:wt-pathless-cleanup::/orca/wt-pathless-cleanup'$'\x1f''--force'$'\x1f''--json' \
    "pathless cleanup should attempt helper-backed worktree removal"
  assert_present "$state/$id.meta" "failed pathless cleanup should preserve metadata"
  assert_grep "window=fm-$id" "$state/$id.meta" "preserved pathless metadata missing stable window alias"
  assert_grep "backend=orca" "$state/$id.meta" "preserved pathless metadata missing backend=orca"
  assert_grep "orca_worktree_id=wt-pathless-cleanup::/orca/wt-pathless-cleanup" "$state/$id.meta" "preserved pathless metadata missing Orca worktree id"
  assert_no_grep "terminal=" "$state/$id.meta" "preserved pathless metadata should not invent a terminal handle"
  pass "fm-spawn.sh --backend orca: preserves metadata when pathless cleanup fails"
}

test_spawn_writes_orca_metadata_and_launches_harness() {
  local proj wt data state config id out log staged launch
  id="orcaspawnz1"
  proj="$TMP_ROOT/spawn-project"
  wt="$TMP_ROOT/spawn-wt"
  data="$TMP_ROOT/spawn-data"
  state="$TMP_ROOT/spawn-state"
  config="$TMP_ROOT/spawn-config"
  fm_git_worktree "$proj" "$wt" "Pibomeister/fm-$id"
  mkdir -p "$data/$id" "$state" "$config"
  write_spawn_brief "$data" "$id"
  touch "$state/.last-watcher-beat"
  orca_case spawn
  log="$LOG"
  printf '1\n' > "$RESP/1.exit"
  printf '{"ok":true,"result":{"repo":{"id":"repo-spawn"}}}\n' > "$RESP/2.out"
  printf '{"ok":true,"result":{"worktree":{"id":"wt-spawn::/orca/wt-spawn","path":"%s"},"terminal":{"handle":"term-spawn"}}}\n' "$wt" > "$RESP/3.out"
  out=$( HOME="$SPAWN_HOME" CLAUDE_CONFIG_DIR='' PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    FM_PROJECTS_OVERRIDE="$TMP_ROOT/unused-projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$proj" claude --mode no-mistakes --yolo off --backend orca 2>&1 )
  expect_code 0 $? "fm-spawn.sh --backend orca should succeed with fake Orca"$'\n'"$out"
  assert_contains "$out" "spawned $id harness=claude kind=ship mode=no-mistakes yolo=off window=fm-$id worktree=$wt" \
    "spawn output missing Orca window/worktree summary"
  assert_grep "backend=orca" "$state/$id.meta" "meta missing backend=orca"
  assert_grep "window=fm-$id" "$state/$id.meta" "meta missing stable Orca window alias"
  assert_grep "terminal=term-spawn" "$state/$id.meta" "meta missing terminal handle"
  assert_grep "orca_worktree_id=wt-spawn::/orca/wt-spawn" "$state/$id.meta" "meta missing Orca worktree id"
  assert_grep "orca_created_branch=Pibomeister/fm-$id" "$state/$id.meta" "meta missing actual Orca-created branch"
  assert_grep "worktree=$wt" "$state/$id.meta" "meta missing Orca worktree path"
  assert_not_contains "$(cat "$log")" $'orca\x1f''terminal'$'\x1f''create' \
    "spawn should reuse the implicit terminal returned by Orca worktree creation"
  assert_contains "$(cat "$log")" $'orca\x1f''terminal'$'\x1f''send'$'\x1f''--terminal'$'\x1f''term-spawn'$'\x1f''--text'$'\x1f''export GOTMPDIR=/tmp/fm-orcaspawnz1/gotmp'$'\x1f''--enter'$'\x1f''--json' \
    "spawn did not export GOTMPDIR through the Orca terminal"
  staged=$(tr '\037' '\n' < "$log" | sed -n "s/^\. '\([^']*\)'$/\1/p" | tail -1)
  [ -n "$staged" ] && [ -f "$staged" ] \
    || fail "spawn did not send Orca a readable staged launch command"
  launch=$(cat "$staged")
  add_dirs="--add-dir '$(cd "$state" && pwd -P)/operational-inbox' --add-dir '$(cd "$state" && pwd -P)/$id.inbox' --add-dir '$(cd "$data" && pwd -P)/$id' --add-dir '$(cd "$ROOT" && pwd -P)/.agents/skills'"
  assert_contains "$launch" "CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false CLAUDE_CODE_SEND_FEEDBACK=0 claude --dangerously-skip-permissions $add_dirs --settings '{\"feedbackDrafts\":\"off\",\"attribution\":{\"commit\":\"\",\"pr\":\"\",\"sessionUrl\":false},\"env\":{\"AK_LIFECYCLE_POLICY\":\"unattended\",\"AK_LIFECYCLE_SUPERVISOR_DECLARATION\":\"" \
    "the staged launch sent through Orca did not select the Claude harness with its per-launch settings"
  # Execute the staged launch with a probe in place of claude, under contrary
  # terminal values, to read what the agent would have started with.
  mkdir -p "$TMP_ROOT/spawn-probe"
  cat > "$TMP_ROOT/spawn-probe/claude" <<'SH'
#!/bin/sh
printf '%s|%s\n' "${AK_LIFECYCLE_POLICY-unset}" "${AK_LIFECYCLE_SUPERVISOR-unset}"
SH
  chmod +x "$TMP_ROOT/spawn-probe/claude"
  assert_equals "unattended|firstmate" \
    "$(env -i HOME="$SPAWN_HOME" PATH="$TMP_ROOT/spawn-probe:$FB:$PATH" TERM=xterm \
      AK_LIFECYCLE_POLICY=terminal-value AK_LIFECYCLE_SUPERVISOR=terminal-supervisor /bin/sh -c "$launch" 2>/dev/null | tail -1)" \
    "an Orca worker must start under the agent-kit unattended policy with Firstmate as supervisor"
  rm -rf "/tmp/fm-$id" "$(dirname "$staged")"
  pass "fm-spawn.sh --backend orca: reuses implicit terminal, records metadata, launches harness"
}

test_spawn_refuses_orca_secondmate_before_home_mutation() {
  local home subhome data state config id out status
  id="orcasmz1"
  home="$TMP_ROOT/secondmate-refusal-home"
  subhome="$TMP_ROOT/secondmate-refusal-subhome"
  data="$home/data"
  state="$home/state"
  config="$home/config"
  mkdir -p "$data" "$state" "$config" "$subhome/bin" "$subhome/data" "$subhome/state" "$subhome/projects"
  printf '%s\n' "$id" > "$subhome/.fm-secondmate-home"
  printf 'firstmate\n' > "$subhome/AGENTS.md"
  printf 'claude\n' > "$config/crew-harness"
  touch "$state/.last-watcher-beat"
  set +e
  out=$( FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$subhome" claude --backend orca --secondmate 2>&1 )
  status=$?
  set +e
  [ "$status" -ne 0 ] || fail "backend=orca --secondmate should be refused"
  assert_contains "$out" "backend=orca does not support --secondmate spawns yet" \
    "orca secondmate refusal should happen at backend selection"
  assert_absent "$subhome/config/crew-harness" \
    "orca secondmate refusal should not propagate inherited local material into the secondmate home"
  status=0
  out=$( FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_SPAWN_NO_GUARD=1 FM_DROID_SECONDMATE_ORCA=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$subhome" --harness droid --model kimi-k3 --backend orca --secondmate 2>&1 ) || status=$?
  [ "$status" -eq 1 ] || fail "an unadmitted Droid secondmate should refuse even with opt-in: $out"
  assert_not_contains "$out" "does not support --secondmate spawns yet" \
    "Droid secondmates take the narrow Orca route rather than the generic backend refusal"
  assert_contains "$out" "error:" "Droid refusal should name what is missing"
  assert_absent "$state/$id.meta" "refused Droid launch must not publish an endpoint"
  assert_absent "$subhome/config/crew-harness" "refused Droid launch must not change the seeded home"
  # A recovery respawn keeps the recorded Orca backend, but the harness it
  # launches is resolved from configuration; a recorded Droid mate whose
  # configured secondmate harness is now claude must not start on Orca.
  printf 'claude\n' > "$config/secondmate-harness"
  fm_write_meta "$state/$id.meta" 'kind=secondmate' 'harness=droid' 'backend=orca' \
    "home=$subhome" "worktree=$subhome" "project=$subhome" "window=fm-$id" 'terminal=term-1'
  cp "$state/$id.meta" "$TMP_ROOT/secondmate-refusal-meta"
  status=0
  out=$( FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$subhome" --secondmate 2>&1 ) || status=$?
  [ "$status" -ne 0 ] || fail "a recorded Droid mate resolving to claude must not respawn on Orca: $out"
  assert_contains "$out" "backend=orca supports --secondmate spawns only for the droid harness; the resolved secondmate harness is claude" \
    "the resolved harness, not the recorded one, should decide Orca secondmate admission"
  cmp -s "$TMP_ROOT/secondmate-refusal-meta" "$state/$id.meta" || fail "refused respawn changed the recorded mate"
  assert_absent "$subhome/config/crew-harness" "refused respawn must not change the seeded home"
  pass "fm-spawn.sh --backend orca --secondmate: refuses before secondmate-home mutation"
}

test_spawn_refuses_orca_when_runtime_not_ready() {
  local proj data state config id out status
  id="orcaruntimez6"
  proj="$TMP_ROOT/runtime-down-project"
  data="$TMP_ROOT/runtime-down-data"
  state="$TMP_ROOT/runtime-down-state"
  config="$TMP_ROOT/runtime-down-config"
  fm_git_init_commit "$proj"
  mkdir -p "$data/$id" "$state" "$config"
  write_spawn_brief "$data" "$id"
  touch "$state/.last-watcher-beat"
  orca_case runtime-down-spawn
  printf '{"ok":true,"result":{"runtime":{"reachable":false,"state":"starting"}}}\n' > "$RESP/1.out"
  out=$( HOME="$SPAWN_HOME" CLAUDE_CONFIG_DIR='' PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" FM_ORCA_STATUS_RESPONSE=sequence \
    FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    FM_PROJECTS_OVERRIDE="$TMP_ROOT/unused-projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$proj" claude --mode no-mistakes --yolo off --backend orca 2>&1 )
  status=$?
  [ "$status" -ne 0 ] || fail "fm-spawn.sh --backend orca should refuse when Orca runtime is not ready"
  assert_contains "$out" "requires a ready Orca runtime" \
    "runtime readiness refusal should explain the Orca requirement"
  assert_absent "$state/$id.meta" "runtime refusal must not record metadata"
  assert_contains "$(cat "$LOG")" $'orca\x1f''status'$'\x1f''--json' \
    "spawn did not probe Orca runtime readiness"
  assert_not_contains "$(cat "$LOG")" $'orca\x1f''repo' \
    "spawn should fail before repo/worktree creation when runtime is not ready"
  pass "fm-spawn.sh --backend orca: refuses before mutation when Orca runtime is not ready"
}

test_spawn_refuses_orca_nonisolated_worktree() {
  local proj data state config id out status
  id="orcabadwtz4"
  proj="$TMP_ROOT/bad-spawn-project"
  data="$TMP_ROOT/bad-spawn-data"
  state="$TMP_ROOT/bad-spawn-state"
  config="$TMP_ROOT/bad-spawn-config"
  fm_git_init_commit "$proj"
  mkdir -p "$data/$id" "$state" "$config"
  write_spawn_brief "$data" "$id"
  touch "$state/.last-watcher-beat"
  orca_case bad-spawn
  printf '1\n' > "$RESP/1.exit"
  printf '{"ok":true,"result":{"repo":{"id":"repo-bad"}}}\n' > "$RESP/2.out"
  printf '{"ok":true,"result":{"worktree":{"id":"wt-bad::/orca/wt-bad","path":"%s"},"terminal":{"handle":"term-bad"}}}\n' "$proj" > "$RESP/3.out"
  out=$( HOME="$SPAWN_HOME" CLAUDE_CONFIG_DIR='' PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    FM_PROJECTS_OVERRIDE="$TMP_ROOT/unused-projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$proj" claude --mode no-mistakes --yolo off --backend orca 2>&1 )
  status=$?
  expect_code 1 "$status" "fm-spawn.sh --backend orca should refuse a primary checkout worktree"
  assert_contains "$out" "orca worktree create did not yield an isolated worktree" \
    "Orca spawn should reuse the isolated-worktree guard"
  assert_absent "$state/$id.meta" "aborted Orca spawn must not record meta"
  assert_not_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''create' \
    "Orca spawn should validate the worktree before creating a terminal"
  assert_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''close'$'\x1f''--terminal'$'\x1f''term-bad'$'\x1f''--json' \
    "Orca spawn should close the implicit terminal after validation aborts"
  assert_contains "$(cat "$LOG")" $'orca\x1f''worktree'$'\x1f''rm'$'\x1f''--worktree'$'\x1f''id:wt-bad::/orca/wt-bad'$'\x1f''--force'$'\x1f''--json' \
    "Orca spawn should remove the worktree after validation aborts"
  pass "fm-spawn.sh --backend orca: refuses non-isolated worktrees and closes implicit terminals"
}

test_spawn_removes_orca_worktree_when_terminal_create_fails() {
  local proj wt data state config id out status
  id="orcatermfailz8"
  proj="$TMP_ROOT/terminal-fail-project"
  wt="$TMP_ROOT/terminal-fail-wt"
  data="$TMP_ROOT/terminal-fail-data"
  state="$TMP_ROOT/terminal-fail-state"
  config="$TMP_ROOT/terminal-fail-config"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  mkdir -p "$data/$id" "$state" "$config"
  write_spawn_brief "$data" "$id"
  touch "$state/.last-watcher-beat"
  orca_case terminal-fail
  printf '1\n' > "$RESP/1.exit"
  printf '{"ok":true,"result":{"repo":{"id":"repo-terminal-fail"}}}\n' > "$RESP/2.out"
  printf '{"ok":true,"result":{"worktree":{"id":"wt-terminal-fail::/orca/wt-terminal-fail","path":"%s"}}}\n' "$wt" > "$RESP/3.out"
  printf '1\n' > "$RESP/4.exit"
  out=$( HOME="$SPAWN_HOME" CLAUDE_CONFIG_DIR='' PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    FM_PROJECTS_OVERRIDE="$TMP_ROOT/unused-projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$proj" claude --mode no-mistakes --yolo off --backend orca 2>&1 )
  status=$?
  [ "$status" -ne 0 ] || fail "Orca spawn should fail when terminal creation fails"
  assert_absent "$state/$id.meta" "terminal-create abort should not record metadata after successful cleanup"
  assert_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''create'$'\x1f''--worktree'$'\x1f''id:wt-terminal-fail::/orca/wt-terminal-fail'$'\x1f''--title'$'\x1f'"fm-$id"$'\x1f''--json' \
    "Orca spawn should attempt terminal creation before abort cleanup"
  assert_contains "$(cat "$LOG")" $'orca\x1f''worktree'$'\x1f''rm'$'\x1f''--worktree'$'\x1f''id:wt-terminal-fail::/orca/wt-terminal-fail'$'\x1f''--force'$'\x1f''--json' \
    "Orca spawn should remove the worktree when terminal creation fails"
  assert_not_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''close' \
    "Orca spawn should not close a terminal when no handle was recorded"
  pass "fm-spawn.sh --backend orca: removes worktree when terminal creation fails"
}

test_spawn_preserves_orca_metadata_when_abort_cleanup_fails() {
  local proj wt data state config id out status
  id="orcacleanupleakz0"
  proj="$TMP_ROOT/cleanup-fail-project"
  wt="$TMP_ROOT/cleanup-fail-wt"
  data="$TMP_ROOT/cleanup-fail-data"
  state="$TMP_ROOT/cleanup-fail-state"
  config="$TMP_ROOT/cleanup-fail-config"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  mkdir -p "$data/$id" "$state" "$config"
  write_spawn_brief "$data" "$id"
  touch "$state/.last-watcher-beat"
  orca_case cleanup-fail
  printf '1\n' > "$RESP/1.exit"
  printf '{"ok":true,"result":{"repo":{"id":"repo-cleanup-fail"}}}\n' > "$RESP/2.out"
  printf '{"ok":true,"result":{"worktree":{"id":"wt-cleanup-fail::/orca/wt-cleanup-fail","path":"%s"}}}\n' "$wt" > "$RESP/3.out"
  printf '1\n' > "$RESP/4.exit"
  printf '1\n' > "$RESP/5.exit"
  out=$( HOME="$SPAWN_HOME" CLAUDE_CONFIG_DIR='' PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    FM_PROJECTS_OVERRIDE="$TMP_ROOT/unused-projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$proj" claude --mode no-mistakes --yolo off --backend orca 2>&1 )
  status=$?
  [ "$status" -ne 0 ] || fail "Orca spawn should fail when terminal creation and abort cleanup fail"
  assert_contains "$(cat "$LOG")" $'orca\x1f''worktree'$'\x1f''rm'$'\x1f''--worktree'$'\x1f''id:wt-cleanup-fail::/orca/wt-cleanup-fail'$'\x1f''--force'$'\x1f''--json' \
    "Orca spawn should attempt helper cleanup before preserving metadata"
  assert_present "$state/$id.meta" "failed Orca abort cleanup should preserve metadata"
  assert_grep "window=fm-$id" "$state/$id.meta" "preserved metadata missing stable window alias"
  assert_grep "backend=orca" "$state/$id.meta" "preserved metadata missing backend=orca"
  assert_grep "orca_worktree_id=wt-cleanup-fail::/orca/wt-cleanup-fail" "$state/$id.meta" "preserved metadata missing Orca worktree id"
  assert_no_grep "terminal=" "$state/$id.meta" "preserved metadata should not invent a terminal handle"
  pass "fm-spawn.sh --backend orca: preserves metadata when abort cleanup fails"
}

test_spawn_releases_orca_resources_when_metadata_write_fails() {
  local proj wt data state config id out status
  id="orcametafailz9"
  proj="$TMP_ROOT/meta-fail-project"
  wt="$TMP_ROOT/meta-fail-wt"
  data="$TMP_ROOT/meta-fail-data"
  state="$TMP_ROOT/meta-fail-state"
  config="$TMP_ROOT/meta-fail-config"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  mkdir -p "$data/$id" "$state/$id.meta" "$config"
  write_spawn_brief "$data" "$id"
  orca_case meta-fail
  printf '1\n' > "$RESP/1.exit"
  printf '{"ok":true,"result":{"repo":{"id":"repo-meta-fail"}}}\n' > "$RESP/2.out"
  printf '{"ok":true,"result":{"worktree":{"id":"wt-meta-fail::/orca/wt-meta-fail","path":"%s"}}}\n' "$wt" > "$RESP/3.out"
  printf '{"ok":true,"result":{"terminal":{"handle":"term-meta-fail"}}}\n' > "$RESP/4.out"
  out=$( HOME="$SPAWN_HOME" CLAUDE_CONFIG_DIR='' PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    FM_PROJECTS_OVERRIDE="$TMP_ROOT/unused-projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$proj" claude --mode no-mistakes --yolo off --backend orca 2>&1 )
  status=$?
  [ "$status" -ne 0 ] || fail "Orca spawn should fail when metadata cannot be written"
  assert_contains "$out" "task record for $id could not be published" \
    "spawn should report metadata publication failure without relying on platform-specific mv output"
  assert_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''close'$'\x1f''--terminal'$'\x1f''term-meta-fail'$'\x1f''--json' \
    "Orca spawn should close the recorded terminal when a later abort occurs"
  assert_contains "$(cat "$LOG")" $'orca\x1f''worktree'$'\x1f''rm'$'\x1f''--worktree'$'\x1f''id:wt-meta-fail::/orca/wt-meta-fail'$'\x1f''--force'$'\x1f''--json' \
    "Orca spawn should remove the recorded worktree when a later abort occurs"
  [ ! -f "$state/$id.meta" ] || fail "metadata-write abort should not publish a regular metadata file"
  pass "fm-spawn.sh --backend orca: releases terminal and worktree on later aborts"
}

test_peek_send_and_crew_state_route_through_orca_meta() {
  local wt state id out neutral record body key rc
  id="orcaiopathz2"
  wt="$TMP_ROOT/io-wt"
  fm_git_init_commit "$wt"
  state="$TMP_ROOT/io-state"; mkdir -p "$state"
  fm_write_meta "$state/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" "terminal=term-io" "worktree=$wt" "project=$wt" "harness=claude" "kind=scout" "backend=orca"
  touch "$state/.last-watcher-beat"
  orca_case io-path
  neutral=$(neutral_fm_root "$CASE_DIR/neutral")
  printf '{"ok":true,"result":{"terminal":{"tail":["ready"]}}}\n' > "$RESP/1.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_ROOT_OVERRIDE="$neutral" FM_STATE_OVERRIDE="$state" FM_SEND_SETTLE=0 \
    "$ROOT/bin/fm-peek.sh" "fm-$id" 10 )
  [ "$out" = ready ] || fail "fm-peek should read through Orca metadata, got '$out'"
  printf '{"ok":true,"result":{"send":{"handle":"term-io","accepted":true}}}\n' > "$RESP/2.out"
  printf '{"ok":true,"result":{"send":{"handle":"term-io","accepted":true}}}\n' > "$RESP/3.out"
  printf '{"ok":true,"result":{"terminal":{"tail":["│ > │"]}}}\n' > "$RESP/4.out"
  PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_ROOT_OVERRIDE="$neutral" FM_HOME="$neutral" FM_STATE_OVERRIDE="$state" FM_SEND_SETTLE=0 \
    "$ROOT/bin/fm-send.sh" "fm-$id" "hello orca"
  for key in Escape C-u; do
    rc=0
    out=$(PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
      FM_ROOT_OVERRIDE="$neutral" FM_HOME="$neutral" FM_STATE_OVERRIDE="$state" \
      "$ROOT/bin/fm-send.sh" "fm-$id" --key "$key" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "fm-send --key $key must refuse a non-Droid Orca task"
    assert_contains "$out" "requires this terminal's recorded Droid task" \
      "fm-send --key $key lost Orca's non-Droid refusal"
  done
  assert_not_contains "$(cat "$LOG")" $'--text\x1f\033' "refused fm-send Escape reached Orca"
  assert_not_contains "$(cat "$LOG")" $'--text\x1f\025' "refused fm-send C-u reached Orca"
  printf '{"ok":true,"result":{"terminal":{"tail":["idle prompt"]}}}\n' > "$RESP/5.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-crew-state.sh" "$id" )
  assert_contains "$out" "state: unknown" "crew-state should fall back cleanly for an idle Orca scout"
  assert_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''read'$'\x1f''--terminal'$'\x1f''term-io' \
    "peek/crew-state did not read the recorded Orca terminal"
  assert_not_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''read'$'\x1f''--terminal'$'\x1f'"fm-$id" \
    "crew-state should not read the stable Orca alias as a terminal handle"
  record="$state/$id.inbox/001.msg"
  [ -f "$record" ] || fail "send did not enqueue through the task inbox"
  body=$(bash -c '. "$1"; fm_task_inbox_body "$2"' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$record")
  [ "$body" = "hello orca" ] || fail "Orca task inbox did not preserve the send body, got '$body'"
  assert_not_contains "$(cat "$LOG")" $'--text\x1fhello orca\x1f' \
    "send typed the payload instead of recording it"
  assert_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''send'$'\x1f''--terminal'$'\x1f''term-io'$'\x1f''--text'$'\x1f'': Firstmate instruction waiting:' \
    "send did not ring the inbox doorbell through the recorded Orca terminal"
  assert_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''send'$'\x1f''--terminal'$'\x1f''term-io'$'\x1f''--enter'$'\x1f''--json' \
    "send did not submit the doorbell through the recorded Orca terminal"
  pass "fm-peek/fm-send/fm-crew-state route through backend=orca metadata and its durable inbox"
}

test_peek_and_crew_state_fail_closed_on_orca_error_json() {
  local wt state id out status neutral
  id="orcareaderrz7"
  wt="$TMP_ROOT/read-error-wt"
  fm_git_init_commit "$wt"
  state="$TMP_ROOT/read-error-state"; mkdir -p "$state"
  fm_write_meta "$state/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" "terminal=term-stale" "worktree=$wt" "project=$wt" "harness=claude" "kind=scout" "backend=orca"
  touch "$state/.last-watcher-beat"
  orca_case read-error-json
  neutral=$(neutral_fm_root "$CASE_DIR/neutral")
  printf '{"ok":false,"error":{"code":"terminal_handle_stale","message":"terminal handle stale"}}\n' > "$RESP/1.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_ROOT_OVERRIDE="$neutral" FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-peek.sh" "fm-$id" 10 2>&1 )
  status=$?
  [ "$status" -ne 0 ] || fail "fm-peek should fail when Orca reports a stale terminal"
  assert_contains "$out" "terminal handle stale" "fm-peek should surface the Orca read error message"
  printf '{"ok":false,"error":{"code":"terminal_handle_stale","message":"terminal handle stale"}}\n' > "$RESP/2.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-crew-state.sh" "$id" )
  assert_contains "$out" "state: unknown" "crew-state should not treat an Orca read error as a live endpoint"
  assert_contains "$out" "backend target gone: term-stale" "crew-state should report the stale Orca terminal as gone"
  assert_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''read'$'\x1f''--terminal'$'\x1f''term-stale' \
    "fm-peek/fm-crew-state did not read the recorded Orca terminal"
  pass "fm-peek/fm-crew-state: Orca read error JSON fails closed"
}

test_target_exists_rejects_orca_error_json() {
  local status
  orca_case target-exists-error-json
  printf '{"ok":false,"error":{"code":"terminal_handle_stale","message":"terminal handle stale"}}\n' > "$RESP/1.out"
  set +e
  PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/fm-backend.sh"; fm_backend_target_exists orca term-stale fm-task' "$ROOT"
  status=$?
  set -e
  [ "$status" -ne 0 ] || fail "fm_backend_target_exists should reject Orca ok:false read JSON"
  pass "fm_backend_target_exists: Orca ok:false read JSON is not live"
}

test_scout_teardown_removes_orca_worktree_via_helper() {
  local proj wt data state config id out rc neutral
  id="orcateardownz3"
  proj="$TMP_ROOT/teardown-project"
  wt="$TMP_ROOT/teardown-wt"
  data="$TMP_ROOT/teardown-data"
  state="$TMP_ROOT/teardown-state"
  config="$TMP_ROOT/teardown-config"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  mkdir -p "$data/$id" "$state" "$config"
  printf 'report\n' > "$data/$id/report.md"
  touch "$state/.last-watcher-beat"
  fm_write_meta "$state/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" "terminal=term-teardown" "worktree=$wt" "project=$proj" \
    "harness=claude" "kind=scout" "mode=no-mistakes" "yolo=off" \
    "backend=orca" "orca_worktree_id=wt-teardown::/orca/wt-teardown" \
    "decisions_reviewed=1" "decision_keys="
  orca_case teardown
  printf '{"ok":true,"result":{"worktree":{"id":"wt-teardown::/orca/wt-teardown","path":"%s"}}}\n' "$wt" > "$RESP/1.out"
  neutral=$(neutral_fm_root "$CASE_DIR/neutral")
  set +e
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_ROOT_OVERRIDE="$neutral" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    "$ROOT/bin/fm-teardown.sh" "$id" 2>&1 )
  rc=$?
  set -e
  expect_code 0 "$rc" "Orca scout teardown should succeed once report exists"$'\n'"$out"
  assert_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''close'$'\x1f''--terminal'$'\x1f''term-teardown'$'\x1f''--json' \
    "teardown did not close the recorded Orca terminal"
  assert_contains "$(cat "$LOG")" $'orca\x1f''worktree'$'\x1f''rm'$'\x1f''--worktree'$'\x1f''id:wt-teardown::/orca/wt-teardown'$'\x1f''--force'$'\x1f''--json' \
    "teardown did not remove the Orca worktree through orca worktree rm"
  assert_absent "$state/$id.meta" "teardown should remove task metadata"
  pass "fm-teardown.sh backend=orca: scout report gate then helper-backed worktree removal"
}

test_scout_teardown_refuses_orca_id_path_mismatch() {
  local proj wt other_wt data state config id out rc neutral
  id="orcascoutmismatchz5"
  proj="$TMP_ROOT/scout-mismatch-project"
  wt="$TMP_ROOT/scout-mismatch-wt"
  other_wt="$TMP_ROOT/scout-mismatch-other-wt"
  data="$TMP_ROOT/scout-mismatch-data"
  state="$TMP_ROOT/scout-mismatch-state"
  config="$TMP_ROOT/scout-mismatch-config"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  git -C "$proj" worktree add --quiet -b "fm/$id-other" "$other_wt"
  mkdir -p "$data/$id" "$state" "$config"
  printf 'report\n' > "$data/$id/report.md"
  touch "$state/.last-watcher-beat"
  fm_write_meta "$state/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" "terminal=term-scout-mismatch" "worktree=$wt" "project=$proj" \
    "harness=claude" "kind=scout" "mode=no-mistakes" "yolo=off" \
    "backend=orca" "orca_worktree_id=wt-scout-mismatch::/orca/wt-scout-mismatch" \
    "decisions_reviewed=1" "decision_keys="
  orca_case scout-mismatch
  printf '{"ok":true,"result":{"worktree":{"id":"wt-scout-mismatch::/orca/wt-scout-mismatch","path":"%s"}}}\n' "$other_wt" > "$RESP/1.out"
  neutral=$(neutral_fm_root "$CASE_DIR/neutral")
  set +e
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_ROOT_OVERRIDE="$neutral" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    "$ROOT/bin/fm-teardown.sh" "$id" 2>&1 )
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "Orca scout teardown should refuse when id path differs from worktree="
  assert_contains "$out" "not inspected worktree" \
    "mismatched Orca scout worktree path refusal should name the mismatch"
  assert_not_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''close' \
    "refused mismatched Orca scout teardown should not close terminals"
  assert_not_contains "$(cat "$LOG")" $'orca\x1f''worktree'$'\x1f''rm' \
    "refused mismatched Orca scout teardown should not remove worktrees"
  assert_present "$state/$id.meta" "refused mismatched scout teardown should preserve metadata"
  pass "fm-teardown.sh backend=orca: scout teardown refuses id/path mismatches"
}

test_teardown_removes_orca_worktree_when_path_missing() {
  local proj wt data state config id out rc neutral
  id="orcamissingpathz7"
  proj="$TMP_ROOT/missing-path-project"
  wt="$TMP_ROOT/missing-path-wt"
  data="$TMP_ROOT/missing-path-data"
  state="$TMP_ROOT/missing-path-state"
  config="$TMP_ROOT/missing-path-config"
  mkdir -p "$data/$id" "$state" "$config"
  printf 'report\n' > "$data/$id/report.md"
  touch "$state/.last-watcher-beat"
  fm_write_meta "$state/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" "terminal=term-missing-path" "worktree=$wt" "project=$proj" \
    "harness=claude" "kind=scout" "mode=no-mistakes" "yolo=off" \
    "backend=orca" "orca_worktree_id=wt-missing-path::/orca/wt-missing-path" \
    "decisions_reviewed=1" "decision_keys="
  orca_case missing-path
  neutral=$(neutral_fm_root "$CASE_DIR/neutral")
  set +e
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_ROOT_OVERRIDE="$neutral" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    "$ROOT/bin/fm-teardown.sh" "$id" 2>&1 )
  rc=$?
  set -e
  expect_code 0 "$rc" "Orca teardown should release helpers even when the path is absent"$'\n'"$out"
  assert_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''close'$'\x1f''--terminal'$'\x1f''term-missing-path'$'\x1f''--json' \
    "teardown did not close the recorded Orca terminal when the path was absent"
  assert_contains "$(cat "$LOG")" $'orca\x1f''worktree'$'\x1f''rm'$'\x1f''--worktree'$'\x1f''id:wt-missing-path::/orca/wt-missing-path'$'\x1f''--force'$'\x1f''--json' \
    "teardown did not remove the recorded Orca worktree when the path was absent"
  assert_absent "$state/$id.meta" "successful helper cleanup should remove task metadata"
  pass "fm-teardown.sh backend=orca: releases terminal/worktree when path is absent"
}

test_teardown_preserves_metadata_when_orca_remove_error_json() {
  local proj wt data state config id out rc neutral
  id="orcaremoveerrz2"
  proj="$TMP_ROOT/remove-error-project"
  wt="$TMP_ROOT/remove-error-wt"
  data="$TMP_ROOT/remove-error-data"
  state="$TMP_ROOT/remove-error-state"
  config="$TMP_ROOT/remove-error-config"
  mkdir -p "$data/$id" "$state" "$config"
  printf 'report\n' > "$data/$id/report.md"
  touch "$state/.last-watcher-beat"
  fm_write_meta "$state/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" "terminal=term-remove-error" "worktree=$wt" "project=$proj" \
    "harness=claude" "kind=scout" "mode=no-mistakes" "yolo=off" \
    "backend=orca" "orca_worktree_id=wt-remove-error::/orca/wt-remove-error" \
    "decisions_reviewed=1" "decision_keys="
  orca_case remove-error-teardown
  printf '{"ok":true,"result":{}}\n' > "$RESP/1.out"
  printf '{"ok":false,"error":{"code":"worktree_not_removed","message":"worktree not removed"}}\n' > "$RESP/2.out"
  neutral=$(neutral_fm_root "$CASE_DIR/neutral")
  set +e
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_ROOT_OVERRIDE="$neutral" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    "$ROOT/bin/fm-teardown.sh" "$id" 2>&1 )
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "Orca teardown should fail when worktree removal returns ok:false JSON"
  assert_contains "$out" "worktree not removed" "teardown should surface the Orca removal error"
  assert_present "$state/$id.meta" "failed Orca removal should preserve task metadata"
  pass "fm-teardown.sh backend=orca: preserves metadata on remove ok:false JSON"
}

test_scout_teardown_refuses_orca_missing_report_when_path_missing() {
  local proj wt data state config id out rc neutral
  id="orcanoreportz4"
  proj="$TMP_ROOT/missing-report-project"
  wt="$TMP_ROOT/missing-report-wt"
  data="$TMP_ROOT/missing-report-data"
  state="$TMP_ROOT/missing-report-state"
  config="$TMP_ROOT/missing-report-config"
  mkdir -p "$data/$id" "$state" "$config"
  touch "$state/.last-watcher-beat"
  fm_write_meta "$state/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" "terminal=term-missing-report" "worktree=$wt" "project=$proj" \
    "harness=claude" "kind=scout" "mode=no-mistakes" "yolo=off" \
    "backend=orca" "orca_worktree_id=wt-missing-report::/orca/wt-missing-report"
  orca_case missing-report
  neutral=$(neutral_fm_root "$CASE_DIR/neutral")
  set +e
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_ROOT_OVERRIDE="$neutral" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    "$ROOT/bin/fm-teardown.sh" "$id" 2>&1 )
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "Orca scout teardown should refuse without a report even when the path is absent"
  assert_contains "$out" "has no report" "Orca scout teardown should explain the missing report"
  [ ! -s "$LOG" ] || fail "refused Orca scout teardown should not close terminals or remove worktrees"
  assert_present "$state/$id.meta" "refused Orca scout teardown should preserve metadata"
  pass "fm-teardown.sh backend=orca: scout report gate precedes pathless helper cleanup"
}

test_ship_teardown_refuses_orca_missing_worktree_path() {
  local proj wt data state config id out rc neutral
  id="orcashipmissingz8"
  proj="$TMP_ROOT/missing-ship-project"
  wt="$TMP_ROOT/missing-ship-wt"
  data="$TMP_ROOT/missing-ship-data"
  state="$TMP_ROOT/missing-ship-state"
  config="$TMP_ROOT/missing-ship-config"
  fm_git_init_commit "$proj"
  mkdir -p "$data/$id" "$state" "$config"
  touch "$state/.last-watcher-beat"
  fm_write_meta "$state/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" "terminal=term-missing-ship" "worktree=$wt" "project=$proj" \
    "harness=claude" "kind=ship" "mode=no-mistakes" "yolo=off" \
    "backend=orca" "orca_worktree_id=wt-missing-ship::/orca/wt-missing-ship"
  orca_case missing-ship-path
  neutral=$(neutral_fm_root "$CASE_DIR/neutral")
  set +e
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_ROOT_OVERRIDE="$neutral" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    "$ROOT/bin/fm-teardown.sh" "$id" 2>&1 )
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "Orca ship teardown should refuse a missing worktree path"
  assert_contains "$out" "no inspectable git worktree" \
    "Orca ship teardown should explain the fail-closed worktree requirement"
  [ ! -s "$LOG" ] || fail "refused Orca ship teardown should not close terminals or remove worktrees"
  assert_present "$state/$id.meta" "refused Orca ship teardown should preserve metadata"
  pass "fm-teardown.sh backend=orca: ship teardown fails closed when worktree path is missing"
}

test_ship_teardown_removes_orca_worktree_when_id_path_matches() {
  local proj wt data state config id out rc neutral
  id="orcashipmatchz2"
  proj="$TMP_ROOT/ship-match-project"
  wt="$TMP_ROOT/ship-match-wt"
  data="$TMP_ROOT/ship-match-data"
  state="$TMP_ROOT/ship-match-state"
  config="$TMP_ROOT/ship-match-config"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  mkdir -p "$data/$id" "$state" "$config"
  touch "$state/.last-watcher-beat"
  fm_write_meta "$state/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" "terminal=term-ship-match" "worktree=$wt" "project=$proj" \
    "harness=claude" "kind=ship" "mode=local-only" "yolo=off" \
    "backend=orca" "orca_worktree_id=wt-ship-match::/orca/wt-ship-match"
  orca_case ship-match
  printf '{"ok":true,"result":{"worktree":{"id":"wt-ship-match::/orca/wt-ship-match","path":"%s"}}}\n' "$wt" > "$RESP/1.out"
  neutral=$(neutral_fm_root "$CASE_DIR/neutral")
  set +e
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_ROOT_OVERRIDE="$neutral" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    "$ROOT/bin/fm-teardown.sh" "$id" 2>&1 )
  rc=$?
  set -e
  expect_code 0 "$rc" "Orca ship teardown should succeed when the id path matches the inspected worktree"$'\n'"$out"
  assert_contains "$(cat "$LOG")" $'orca\x1f''worktree'$'\x1f''show'$'\x1f''--worktree'$'\x1f''id:wt-ship-match::/orca/wt-ship-match'$'\x1f''--json' \
    "teardown did not resolve the Orca worktree id before removal"
  assert_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''close'$'\x1f''--terminal'$'\x1f''term-ship-match'$'\x1f''--json' \
    "teardown did not close the matched Orca terminal"
  assert_contains "$(cat "$LOG")" $'orca\x1f''worktree'$'\x1f''rm'$'\x1f''--worktree'$'\x1f''id:wt-ship-match::/orca/wt-ship-match'$'\x1f''--force'$'\x1f''--json' \
    "teardown did not remove the matched Orca worktree"
  assert_absent "$state/$id.meta" "successful matched teardown should remove task metadata"
  pass "fm-teardown.sh backend=orca: ship teardown requires a matching Orca id path"
}

test_ship_teardown_refuses_orca_unresolvable_worktree_id() {
  local proj wt data state config id out rc neutral
  id="orcashipunresolvedz1"
  proj="$TMP_ROOT/ship-unresolved-project"
  wt="$TMP_ROOT/ship-unresolved-wt"
  data="$TMP_ROOT/ship-unresolved-data"
  state="$TMP_ROOT/ship-unresolved-state"
  config="$TMP_ROOT/ship-unresolved-config"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  mkdir -p "$data/$id" "$state" "$config"
  touch "$state/.last-watcher-beat"
  fm_write_meta "$state/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" "terminal=term-ship-unresolved" "worktree=$wt" "project=$proj" \
    "harness=claude" "kind=ship" "mode=local-only" "yolo=off" \
    "backend=orca" "orca_worktree_id=wt-ship-unresolved::/orca/wt-ship-unresolved"
  orca_case ship-unresolved
  printf '1\n' > "$RESP/1.exit"
  neutral=$(neutral_fm_root "$CASE_DIR/neutral")
  set +e
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_ROOT_OVERRIDE="$neutral" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    "$ROOT/bin/fm-teardown.sh" "$id" 2>&1 )
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "Orca ship teardown should refuse when the worktree id cannot be resolved"
  assert_contains "$out" "cannot resolve Orca worktree id wt-ship-unresolved::/orca/wt-ship-unresolved" \
    "unresolvable Orca worktree id refusal should explain the fail-closed check"
  assert_contains "$(cat "$LOG")" $'orca\x1f''worktree'$'\x1f''show'$'\x1f''--worktree'$'\x1f''id:wt-ship-unresolved::/orca/wt-ship-unresolved'$'\x1f''--json' \
    "teardown did not attempt to resolve the Orca worktree id"
  assert_not_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''close' \
    "refused unresolved Orca ship teardown should not close terminals"
  assert_not_contains "$(cat "$LOG")" $'orca\x1f''worktree'$'\x1f''rm' \
    "refused unresolved Orca ship teardown should not remove worktrees"
  assert_present "$state/$id.meta" "refused unresolved Orca ship teardown should preserve metadata"
  pass "fm-teardown.sh backend=orca: ship teardown fails closed when id resolution fails"
}

test_ship_teardown_refuses_orca_id_path_mismatch() {
  local proj wt other_wt data state config id out rc neutral
  id="orcashipmismatchz9"
  proj="$TMP_ROOT/ship-mismatch-project"
  wt="$TMP_ROOT/ship-mismatch-wt"
  other_wt="$TMP_ROOT/ship-mismatch-other-wt"
  data="$TMP_ROOT/ship-mismatch-data"
  state="$TMP_ROOT/ship-mismatch-state"
  config="$TMP_ROOT/ship-mismatch-config"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  git -C "$proj" worktree add --quiet -b "fm/$id-other" "$other_wt"
  mkdir -p "$data/$id" "$state" "$config"
  touch "$state/.last-watcher-beat"
  fm_write_meta "$state/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" "terminal=term-ship-mismatch" "worktree=$wt" "project=$proj" \
    "harness=claude" "kind=ship" "mode=local-only" "yolo=off" \
    "backend=orca" "orca_worktree_id=wt-ship-mismatch::/orca/wt-ship-mismatch"
  orca_case ship-mismatch
  printf '{"ok":true,"result":{"worktree":{"id":"wt-ship-mismatch::/orca/wt-ship-mismatch","path":"%s"}}}\n' "$other_wt" > "$RESP/1.out"
  neutral=$(neutral_fm_root "$CASE_DIR/neutral")
  set +e
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_ROOT_OVERRIDE="$neutral" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    "$ROOT/bin/fm-teardown.sh" "$id" 2>&1 )
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "Orca ship teardown should refuse when the id path differs from worktree="
  assert_contains "$out" "not inspected worktree" \
    "mismatched Orca worktree path refusal should name the mismatch"
  assert_contains "$(cat "$LOG")" $'orca\x1f''worktree'$'\x1f''show'$'\x1f''--worktree'$'\x1f''id:wt-ship-mismatch::/orca/wt-ship-mismatch'$'\x1f''--json' \
    "teardown did not resolve the mismatched Orca worktree id"
  assert_not_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''close' \
    "refused mismatched Orca ship teardown should not close terminals"
  assert_not_contains "$(cat "$LOG")" $'orca\x1f''worktree'$'\x1f''rm' \
    "refused mismatched Orca ship teardown should not remove worktrees"
  assert_present "$state/$id.meta" "refused mismatched Orca ship teardown should preserve metadata"
  pass "fm-teardown.sh backend=orca: ship teardown refuses id/path mismatches"
}

test_teardown_refuses_orca_missing_worktree_id() {
  local proj wt data state config id out rc neutral
  id="orcamissingidz5"
  proj="$TMP_ROOT/missing-id-project"
  wt="$TMP_ROOT/missing-id-wt"
  data="$TMP_ROOT/missing-id-data"
  state="$TMP_ROOT/missing-id-state"
  config="$TMP_ROOT/missing-id-config"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  mkdir -p "$data/$id" "$state" "$config"
  printf 'report\n' > "$data/$id/report.md"
  touch "$state/.last-watcher-beat"
  fm_write_meta "$state/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" "terminal=term-missing-id" "worktree=$wt" "project=$proj" \
    "harness=claude" "kind=scout" "mode=no-mistakes" "yolo=off" "backend=orca" \
    "decisions_reviewed=1" "decision_keys="
  orca_case missing-id
  neutral=$(neutral_fm_root "$CASE_DIR/neutral")
  set +e
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_ROOT_OVERRIDE="$neutral" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    "$ROOT/bin/fm-teardown.sh" "$id" 2>&1 )
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "Orca teardown should refuse missing orca_worktree_id"
  assert_contains "$out" "missing orca_worktree_id" "teardown did not explain the missing Orca worktree id"
  assert_present "$state/$id.meta" "failed teardown must preserve task metadata"
  [ ! -s "$LOG" ] || fail "teardown should fail before closing terminals or removing worktrees without an Orca worktree id"
  pass "fm-teardown.sh backend=orca: refuses missing worktree ids before cleanup"
}

test_teardown_refuses_orca_worktree_without_terminal_handle() {
  local proj wt data state config id out rc neutral
  id="orcanotermz0"
  proj="$TMP_ROOT/no-terminal-project"
  wt="$TMP_ROOT/no-terminal-wt"
  data="$TMP_ROOT/no-terminal-data"
  state="$TMP_ROOT/no-terminal-state"
  config="$TMP_ROOT/no-terminal-config"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  mkdir -p "$data/$id" "$state" "$config"
  printf 'report\n' > "$data/$id/report.md"
  touch "$state/.last-watcher-beat"
  fm_write_meta "$state/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" "worktree=$wt" "project=$proj" \
    "harness=claude" "kind=scout" "mode=no-mistakes" "yolo=off" \
    "backend=orca" "orca_worktree_id=wt-no-terminal::/orca/wt-no-terminal" \
    "decisions_reviewed=1" "decision_keys="
  orca_case no-terminal
  neutral=$(neutral_fm_root "$CASE_DIR/neutral")
  set +e
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_ROOT_OVERRIDE="$neutral" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    "$ROOT/bin/fm-teardown.sh" "$id" 2>&1 )
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "Orca teardown accepted metadata without a terminal handle"
  assert_contains "$out" "missing terminal" "teardown did not explain the incomplete Orca endpoint"
  [ ! -s "$LOG" ] || fail "teardown dispatched to Orca before rejecting the incomplete endpoint"
  assert_present "$state/$id.meta" "missing-terminal refusal removed task metadata"
  pass "fm-teardown.sh backend=orca: refuses incomplete worktree-only endpoint metadata before runtime dispatch"
}

test_secondmate_force_teardown_removes_orca_child_via_orca() {
  local home subhome childproj childwt child_id neutral out rc
  home="$TMP_ROOT/orca-child-parent"
  subhome="$TMP_ROOT/orca-child-secondmate"
  childproj="$subhome/projects/alpha"
  childwt="$TMP_ROOT/orca-child-worktree"
  child_id="orcachildz6"
  mkdir -p "$home/state" "$home/data" "$subhome/state" "$subhome/projects"
  printf 'domain\n' > "$subhome/.fm-secondmate-home"
  fm_git_worktree "$childproj" "$childwt" "fm/$child_id"
  fm_write_meta "$home/state/domain.meta" \
    "window=firstmate:fm-domain" "worktree=$subhome" "project=$subhome" \
    "harness=echo" "kind=secondmate" "mode=secondmate" "yolo=off" \
    "home=$subhome" "projects=alpha"
  printf '%s\n' "- domain - Orca child cleanup (home: $subhome; scope: orca cleanup; projects: alpha; added 2026-07-03)" \
    > "$home/data/secondmates.md"
  fm_write_meta "$subhome/state/$child_id.meta" \
    "window=fm-$child_id" "endpoint_task_id=$child_id" \
    "terminal=term-child-cleanup" "worktree=$childwt" "project=$childproj" \
    "harness=claude" "kind=ship" "mode=no-mistakes" "yolo=off" \
    "backend=orca" "orca_worktree_id=wt-child-cleanup::/orca/wt-child-cleanup"
  orca_case secondmate-child-cleanup
  printf '{"ok":true,"result":{"worktree":{"id":"wt-child-cleanup::/orca/wt-child-cleanup","path":"%s"}}}\n' "$childwt" > "$RESP/1.out"
  printf '{"ok":true,"result":{"worktree":{"id":"wt-child-cleanup::/orca/wt-child-cleanup","path":"%s"}}}\n' "$childwt" > "$RESP/2.out"
  printf '{"ok":true,"result":{}}\n' > "$RESP/3.out"
  printf '{"ok":true,"result":{}}\n' > "$RESP/4.out"
  add_tmux_fake "$FB"
  neutral=$(neutral_fm_root "$CASE_DIR/neutral")
  set +e
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_ROOT_OVERRIDE="$neutral" FM_HOME="$home" "$ROOT/bin/fm-teardown.sh" domain --force 2>&1 )
  rc=$?
  set -e
  expect_code 0 "$rc" "forced secondmate teardown should remove Orca child work through Orca"$'\n'"$out"
  assert_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''close'$'\x1f''--terminal'$'\x1f''term-child-cleanup'$'\x1f''--json' \
    "child cleanup did not close the recorded Orca terminal"
  assert_contains "$(cat "$LOG")" $'orca\x1f''worktree'$'\x1f''rm'$'\x1f''--worktree'$'\x1f''id:wt-child-cleanup::/orca/wt-child-cleanup'$'\x1f''--force'$'\x1f''--json' \
    "child cleanup did not remove the Orca worktree through orca worktree rm"
  assert_not_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''close'$'\x1f''--terminal'$'\x1f'"fm-$child_id" \
    "child cleanup closed the stable alias instead of the Orca terminal"
  assert_absent "$home/state/domain.meta" "parent metadata should be removed after forced teardown"
  pass "fm-teardown.sh --force: removes Orca secondmate children through Orca"
}

test_secondmate_force_teardown_surfaces_orca_child_remove_failure() {
  local home subhome childproj childwt child_id neutral out rc refusal
  home="$TMP_ROOT/orca-child-remove-error-parent"
  subhome="$TMP_ROOT/orca-child-remove-error-secondmate"
  childproj="$subhome/projects/alpha"
  childwt="$TMP_ROOT/orca-child-remove-error-worktree"
  child_id="orcachilderrorz4"
  mkdir -p "$home/state" "$home/data" "$subhome/state" "$subhome/projects"
  printf 'domain\n' > "$subhome/.fm-secondmate-home"
  fm_git_worktree "$childproj" "$childwt" "fm/$child_id"
  fm_write_meta "$home/state/domain.meta" \
    "window=firstmate:fm-domain" "worktree=$subhome" "project=$subhome" \
    "harness=echo" "kind=secondmate" "mode=secondmate" "yolo=off" \
    "home=$subhome" "projects=alpha"
  printf '%s\n' "- domain - Orca child cleanup failure (home: $subhome; scope: orca cleanup; projects: alpha; added 2026-09-30)" \
    > "$home/data/secondmates.md"
  fm_write_meta "$subhome/state/$child_id.meta" \
    "window=fm-$child_id" "endpoint_task_id=$child_id" \
    "terminal=term-child-remove-error" "worktree=$childwt" "project=$childproj" \
    "harness=claude" "kind=ship" "mode=no-mistakes" "yolo=off" \
    "backend=orca" "orca_worktree_id=wt-child-remove-error::/orca/wt-child-remove-error"
  orca_case secondmate-child-remove-error
  printf '{"ok":true,"result":{"worktree":{"id":"wt-child-remove-error::/orca/wt-child-remove-error","path":"%s"}}}\n' "$childwt" > "$RESP/1.out"
  printf '{"ok":true,"result":{"worktree":{"id":"wt-child-remove-error::/orca/wt-child-remove-error","path":"%s"}}}\n' "$childwt" > "$RESP/2.out"
  printf '{"ok":true,"result":{}}\n' > "$RESP/3.out"
  printf '{"ok":false,"error":{"code":"runtime_unavailable","message":"Orca child removal unavailable"}}\n' > "$RESP/4.out"
  add_tmux_fake "$FB"
  neutral=$(neutral_fm_root "$CASE_DIR/neutral")
  set +e
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_ROOT_OVERRIDE="$neutral" FM_HOME="$home" "$ROOT/bin/fm-teardown.sh" domain --force 2>&1 )
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "forced secondmate teardown accepted a failed Orca child removal"
  refusal=$(printf '%s\n' "$out" | grep -F "REFUSED: Orca worktree removal failed for child $child_id" || true)
  assert_contains "$refusal" "Orca child removal unavailable" \
    "child cleanup refusal did not include Orca's own error text: $out"
  assert_present "$home/state/domain.meta" "child removal failure erased parent metadata"
  assert_present "$subhome/state/$child_id.meta" "child removal failure erased child metadata"
  pass "fm-teardown.sh --force: surfaces Orca child removal errors and retains identity records"
}

test_secondmate_force_teardown_refuses_orca_child_id_path_mismatch() {
  local home subhome childproj childwt other_wt child_id neutral out rc
  home="$TMP_ROOT/orca-child-mismatch-parent"
  subhome="$TMP_ROOT/orca-child-mismatch-secondmate"
  childproj="$subhome/projects/alpha"
  childwt="$TMP_ROOT/orca-child-mismatch-worktree"
  other_wt="$TMP_ROOT/orca-child-mismatch-other-worktree"
  child_id="orcachildmismatchz1"
  mkdir -p "$home/state" "$home/data" "$subhome/state" "$subhome/projects"
  printf 'domain\n' > "$subhome/.fm-secondmate-home"
  fm_git_worktree "$childproj" "$childwt" "fm/$child_id"
  git -C "$childproj" worktree add --quiet -b "fm/$child_id-other" "$other_wt"
  fm_write_meta "$home/state/domain.meta" \
    "window=firstmate:fm-domain" "worktree=$subhome" "project=$subhome" \
    "harness=echo" "kind=secondmate" "mode=secondmate" "yolo=off" \
    "home=$subhome" "projects=alpha"
  printf '%s\n' "- domain - Orca child cleanup (home: $subhome; scope: orca cleanup; projects: alpha; added 2026-07-03)" \
    > "$home/data/secondmates.md"
  fm_write_meta "$subhome/state/$child_id.meta" \
    "window=fm-$child_id" "endpoint_task_id=$child_id" \
    "terminal=term-child-mismatch" "worktree=$childwt" "project=$childproj" \
    "harness=claude" "kind=ship" "mode=no-mistakes" "yolo=off" \
    "backend=orca" "orca_worktree_id=wt-child-mismatch::/orca/wt-child-mismatch"
  orca_case secondmate-child-mismatch
  printf '{"ok":true,"result":{"worktree":{"id":"wt-child-mismatch::/orca/wt-child-mismatch","path":"%s"}}}\n' "$other_wt" > "$RESP/1.out"
  add_tmux_fake "$FB"
  neutral=$(neutral_fm_root "$CASE_DIR/neutral")
  set +e
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_ROOT_OVERRIDE="$neutral" FM_HOME="$home" "$ROOT/bin/fm-teardown.sh" domain --force 2>&1 )
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "forced secondmate teardown should refuse mismatched Orca child id/path"
  assert_contains "$out" "not inspected worktree" \
    "mismatched Orca child worktree path refusal should name the mismatch"
  assert_not_contains "$(cat "$LOG")" $'orca\x1f''terminal'$'\x1f''close' \
    "refused mismatched Orca child cleanup should not close terminals"
  assert_not_contains "$(cat "$LOG")" $'orca\x1f''worktree'$'\x1f''rm' \
    "refused mismatched Orca child cleanup should not remove worktrees"
  assert_present "$home/state/domain.meta" "refused forced secondmate teardown should preserve parent metadata"
  pass "fm-teardown.sh --force: refuses Orca child id/path mismatches"
}

test_secondmate_force_teardown_refuses_partial_orca_child() {
  local home subhome childproj childwt child_id neutral out rc
  home="$TMP_ROOT/orca-partial-child-parent"
  subhome="$TMP_ROOT/orca-partial-child-secondmate"
  childproj="$subhome/projects/alpha"
  childwt="$TMP_ROOT/orca-partial-child-worktree"
  child_id="orcapartialz9"
  mkdir -p "$home/state" "$home/data" "$subhome/state" "$subhome/projects"
  printf 'domain\n' > "$subhome/.fm-secondmate-home"
  fm_git_worktree "$childproj" "$childwt" "fm/$child_id"
  fm_write_meta "$home/state/domain.meta" \
    "window=firstmate:fm-domain" "worktree=$subhome" "project=$subhome" \
    "harness=echo" "kind=secondmate" "mode=secondmate" "yolo=off" \
    "home=$subhome" "projects=alpha"
  printf '%s\n' "- domain - Orca partial child cleanup (home: $subhome; scope: orca cleanup; projects: alpha; added 2026-07-03)" \
    > "$home/data/secondmates.md"
  fm_write_meta "$subhome/state/$child_id.meta" \
    "window=fm-$child_id" "endpoint_task_id=$child_id" \
    "worktree=$childwt" "project=$childproj" \
    "harness=claude" "kind=ship" "mode=no-mistakes" "yolo=off" \
    "backend=orca" "orca_worktree_id=wt-partial-child::/orca/wt-partial-child"
  orca_case secondmate-partial-child-cleanup
  add_tmux_fake "$FB"
  neutral=$(neutral_fm_root "$CASE_DIR/neutral")
  set +e
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    FM_ROOT_OVERRIDE="$neutral" FM_HOME="$home" "$ROOT/bin/fm-teardown.sh" domain --force 2>&1 )
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "forced secondmate teardown accepted a child with no terminal identity"
  assert_contains "$out" "missing terminal" "partial child refusal did not explain the incomplete endpoint"
  [ ! -s "$LOG" ] || fail "partial child refusal dispatched to Orca or tmux"
  assert_present "$home/state/domain.meta" "partial child refusal removed parent metadata"
  assert_present "$subhome/state/$child_id.meta" "partial child refusal removed child metadata"
  pass "fm-teardown.sh --force: refuses partial Orca secondmate children before runtime dispatch"
}

test_dispatcher_sources_orca_and_routes_primitives() {
  local out
  orca_case dispatch
  printf '{"result":{"terminal":{"tail":["via dispatch"]}}}\n' > "$RESP/1.out"
  out=$( PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/fm-backend.sh"; fm_backend_validate orca; fm_backend_capture orca term-123 9' "$ROOT" )
  [ "$out" = "via dispatch" ] || fail "dispatcher should route capture to the Orca adapter, got '$out'"
  pass "fm-backend dispatcher: accepts orca and routes capture through bin/backends/orca.sh"
}

card_case() {  # <name>: isolated caller state, Git worktree, fake Orca
  orca_case "$1"
  CARD_HOME="$CASE_DIR/home"
  CARD_STATE="$CASE_DIR/caller-state"
  CARD_PROJ="$CASE_DIR/project"
  CARD_WT="$CASE_DIR/worktree"
  CARD_ID=card
  CARD_URL=https://github.com/acme/sample/pull/9
  mkdir -p "$CARD_HOME/config" "$CARD_HOME/data/$CARD_ID" "$CARD_STATE"
  fm_git_worktree "$CARD_PROJ" "$CARD_WT" "fm/$CARD_ID"
  fm_write_meta "$CARD_STATE/$CARD_ID.meta" "project=$CARD_PROJ" "worktree=$CARD_WT" \
    "branch=fm/$CARD_ID" "kind=ship" "mode=local-only" "backend=orca" "orca_worktree_id=card-id" \
    "${FM_TEST_AUTHOR_META[@]}"
  CARD_ROOT=$(neutral_fm_root "$CASE_DIR/neutral")
  fm_fake_exit0 "$FB" no-mistakes
  printf '#!/usr/bin/env bash\nexit 1\n' > "$FB/gh"
  chmod +x "$FB/gh"
}

card_env() {
  env FM_HOME="$CARD_HOME" FM_ROOT_OVERRIDE="$CARD_ROOT" FM_STATE_OVERRIDE="$CARD_STATE" \
    FM_DATA_OVERRIDE="$CARD_HOME/data" FM_CONFIG_OVERRIDE="$CARD_HOME/config" \
    PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" "$@"
}

card_site() {  # <pr|merge|local> [extra environment assignments]
  local site=$1
  shift
  # shellcheck disable=SC2016 # Positional parameters belong to the child Bash.
  case "$site" in
    pr) card_env env "$@" "$ROOT/bin/fm-pr-check.sh" "$CARD_ID" "$CARD_URL" ;;
    merge) card_env env "$@" bash -c '
      . "$1/bin/fm-merge-outcome-lib.sh"
      fm_merge_outcome_report "$2" "$3" "$4" "$5" self
    ' _ "$ROOT" "$CARD_HOME" "$CARD_STATE" "$CARD_ID" "$CARD_URL" ;;
    local)
      git -C "$CARD_WT" -c user.name=Tests -c user.email=tests@example.invalid commit --allow-empty -qm local-landing
      printf 'local_done_head=%s\n' "$(git -C "$CARD_WT" rev-parse HEAD)" >> "$CARD_STATE/$CARD_ID.meta"
      fm_test_review_file "$CARD_HOME" "local:$CARD_ID" "$(git -C "$CARD_WT" rev-parse HEAD)" >/dev/null \
        || fail 'the local review file was not written'
      card_env env "$@" "$ROOT/bin/fm-merge-local.sh" "$CARD_ID" ;;
  esac
}

card_argv() {  # <status>
  printf 'orca\037worktree\037set\037--worktree\037id:card-id\037--workspace-status\037%s\037--json' "$1"
}

test_card_lifecycle_sites_and_guards() {
  local site status out rc
  for site in pr merge local; do
    card_case "card-$site"
    status=completed
    [ "$site" != pr ] || status=in-review
    out=$(card_site "$site" 2>&1) || fail "$site positive caller failed: $out"
    assert_equals "$(card_argv "$status")" "$(cat "$LOG")" "$site card update argv"
    if [ "$site" = pr ]; then
      assert_grep "pr=$CARD_URL" "$CARD_STATE/$CARD_ID.meta" "PR should remain recorded"
      : > "$LOG"
      out=$(card_site pr FM_PR_CHECK_MERGE=1 2>&1) || fail "merge-time re-record failed: $out"
      assert_equals '' "$(cat "$LOG")" 'merge-time re-record must not reset card to in-review'
    elif [ "$site" = merge ]; then
      : > "$LOG"
      out=$(card_site merge 2>&1) || fail "repeated merge recording failed: $out"
      assert_equals '' "$(cat "$LOG")" 'already-recorded PR merge should not update again'
    fi
    card_case "card-$site-non-orca"
    printf 'backend=tmux\n' >> "$CARD_STATE/$CARD_ID.meta"
    out=$(card_site "$site" 2>&1) || fail "$site non-Orca caller failed: $out"
    assert_equals '' "$(cat "$LOG")" "$site should not update non-Orca card"
    card_case "card-$site-no-id"
    printf 'orca_worktree_id=\n' >> "$CARD_STATE/$CARD_ID.meta"
    out=$(card_site "$site" 2>&1) || fail "$site missing-id caller failed: $out"
    assert_equals '' "$(cat "$LOG")" "$site should not update without a worktree id"
  done
  card_case card-rejected-pr
  printf '#!/usr/bin/env bash\nprintf '\''{"isDraft":true}\\n'\''\n' > "$FB/gh"
  out=$(card_site pr 2>&1) && fail 'draft PR registration should refuse'
  assert_equals '' "$(cat "$LOG")" 'refused PR registration must not move card'
  card_case card-failed-merge
  mkdir "$CARD_STATE/.wake-queue"
  out=$(card_site merge 2>&1)
  rc=$?
  expect_code 1 "$rc" 'failed wake append should fail merge outcome recording'
  assert_present "$CARD_STATE/$CARD_ID.meta" 'failed wake append must leave metadata present at the card guard'
  assert_equals '' "$(cat "$LOG")" 'failed merge recording must not move card'
  card_case card-refused-local
  printf 'mode=direct-PR\n' >> "$CARD_STATE/$CARD_ID.meta"
  out=$(card_site local 2>&1) && fail 'non-local task landing should refuse'
  assert_equals '' "$(cat "$LOG")" 'refused local landing must not move card'
  pass 'Orca card hooks: exact argv, caller state override, and each event/backend/id guard'
}

test_card_requests_five_second_timeout() {
  local out bound_log
  card_case card-timeout-bound
  bound_log="$CASE_DIR/timeout-bound"
  cat > "$FB/timeout" <<'SH'
#!/usr/bin/env bash
# Record the external timeout's requested deadline, then run its command.
set -eu
[ "$#" -ge 4 ] && [ "$1" = -k ] || exit 2
printf '%s\n' "$3" > "${FM_TIMEOUT_BOUND_LOG:?}"
shift 3
exec "$@"
SH
  chmod +x "$FB/timeout"
  printf '{"ok":true,"result":{}}\n' > "$RESP/1.out"
  out=$(card_env env FM_TIMEOUT_MECHANISM_OVERRIDE='' FM_TIMEOUT_BOUND_LOG="$bound_log" \
    "$ROOT/bin/fm-orca-card.sh" "$CARD_ID" in-review 2>&1) \
    || fail "card helper should run through the timeout probe: $out"
  assert_equals '' "$out" 'successful card helper should remain silent'
  assert_present "$bound_log" 'Orca status call must pass through the bounded runner'
  assert_equals 5 "$(cat "$bound_log")" 'Orca status command must request a five-second bound'
  assert_equals "$(card_argv in-review)" "$(cat "$LOG")" 'bounded command must execute the Orca status call'
  pass 'Orca card helper: requests exactly five seconds independently of caller wall-clock latency'
}

test_card_failures_preserve_caller_results() {
  local site behavior out rc start end elapsed
  for site in pr merge local; do
    for behavior in fail hang error-json; do
      card_case "card-$site-$behavior"
      # Python 3.9 on macOS gives separate processes different monotonic epochs.
      # Read the system clock directly so these two samples are comparable.
      start=$(perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e 'print clock_gettime(CLOCK_MONOTONIC)')
      out=$(card_site "$site" "FM_ORCA_CARD_BEHAVIOR=$behavior" 2>&1)
      rc=$?
      end=$(perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e 'print clock_gettime(CLOCK_MONOTONIC)')
      expect_code 0 "$rc" "$site caller must survive $behavior: $out"
      assert_contains "$out" "warning: orca card status not updated for $CARD_ID" "$site $behavior warning missing"
      assert_equals 1 "$(printf '%s\n' "$out" | grep -c 'warning: orca card status')" "$site $behavior warning count"
      assert_not_contains "$out" 'fake Orca failure' 'raw Orca stderr must be discarded'
      if [ "$behavior" = hang ]; then
        elapsed=$(python3 -c 'import sys; print(float(sys.argv[2])-float(sys.argv[1]))' "$start" "$end")
        # The fake hang sleeps 30s; the ceiling includes the caller's own
        # runtime, which exceeds 2s on a loaded host, so leave headroom.
        python3 -c 'import sys; t=float(sys.argv[1]); sys.exit(0 if 5 <= t < 15 else 1)' "$elapsed" \
          || fail "$site hang must be timed out between 5 and 15 seconds, measured $elapsed"
        printf 'ok - Orca card %s hang elapsed=%ss (required <15s)\n' "$site" "$elapsed"
      fi
      case "$site" in
        pr) assert_grep "pr=$CARD_URL" "$CARD_STATE/$CARD_ID.meta" 'failed card update lost PR registration' ;;
        merge) assert_present "$CARD_STATE/$CARD_ID.pr-poll-merge-notified" 'failed card update lost merge receipt' ;;
        local) assert_equals "$(git -C "$CARD_WT" rev-parse HEAD)" "$(git -C "$CARD_PROJ" rev-parse main)" 'failed card update changed landing' ;;
      esac
    done
  done
  card_case card-absent-meta
  rm "$CARD_STATE/$CARD_ID.meta"
  out=$(card_env "$ROOT/bin/fm-orca-card.sh" "$CARD_ID" in-review 2>&1) || fail "missing meta should be a no-op: $out"
  assert_equals '' "$out" 'missing meta should be silent'
  assert_equals '' "$(cat "$LOG")" 'missing meta should not call Orca'
  pass 'Orca card failures: caller results persist, JSON error and command failure warn once, hangs return under 7s'
}

test_teardown_deletes_only_safe_recorded_orca_branch() {
  local variant out branch initial rc
  for variant in merged unmerged contained-upstream current current-unpushed current-upstream base missing-path invalid absent; do
    card_case "card-branch-$variant"
    branch="Pibomeister/fm-$CARD_ID"
    [ "$variant" = current-unpushed ] || git -C "$CARD_PROJ" update-ref refs/remotes/origin/main main
    if [ "$variant" = contained-upstream ]; then
      git -C "$CARD_PROJ" -c user.name=Tests -c user.email=tests@example.invalid commit --allow-empty -qm 'fork ahead of worker'
      git -C "$CARD_PROJ" update-ref refs/remotes/origin/main main
      git -C "$CARD_WT" branch "$branch" main
    else
      git -C "$CARD_WT" branch "$branch"
    fi
    fm_write_meta "$CARD_STATE/$CARD_ID.meta" "project=$CARD_PROJ" "worktree=$CARD_WT" \
      "branch=fm/$CARD_ID" "kind=scout" "mode=no-mistakes" "harness=claude" "yolo=off" \
      "window=fm-$CARD_ID" "endpoint_task_id=$CARD_ID" "terminal=card-term" \
      "backend=orca" "orca_worktree_id=card-repo::$CARD_WT" "decisions_reviewed=1" "decision_keys="
    printf 'report\n' > "$CARD_HOME/data/$CARD_ID/report.md"
    case "$variant" in
      unmerged)
        git -C "$CARD_WT" checkout -q "$branch"
        git -C "$CARD_WT" -c user.name=Tests -c user.email=tests@example.invalid commit --allow-empty -qm unmerged
        initial=$(git -C "$CARD_WT" rev-parse HEAD)
        git -C "$CARD_WT" checkout -q "fm/$CARD_ID"
        git -C "$CARD_WT" merge-base --is-ancestor "$initial" HEAD && fail 'refusal fixture branch must be unreachable from deletion-time HEAD'
        ;;
      current) git -C "$CARD_WT" checkout -q "$branch" ;;
      current-unpushed)
        git -C "$CARD_WT" checkout -q "$branch"
        git -C "$CARD_WT" -c user.name=Tests -c user.email=tests@example.invalid commit --allow-empty -qm unpushed
        initial=$(git -C "$CARD_WT" rev-parse HEAD)
        ;;
      current-upstream)
        git -C "$CARD_WT" checkout -q "$branch"
        git -C "$CARD_WT" branch -q --set-upstream-to=origin/main "$branch"
        git -C "$CARD_WT" -c user.name=Tests -c user.email=tests@example.invalid commit --allow-empty -qm squash-merged
        ;;
      base) printf 'base_branch=%s\n' "$branch" >> "$CARD_STATE/$CARD_ID.meta" ;;
      missing-path) git -C "$CARD_PROJ" worktree remove "$CARD_WT" ;;
      invalid) branch='--delete' ;;
      absent) branch='' ;;
    esac
    [ -z "$branch" ] || printf 'orca_created_branch=%s\n' "$branch" >> "$CARD_STATE/$CARD_ID.meta"
    if [ -d "$CARD_WT" ]; then
      printf '{"ok":true,"result":{"worktree":{"path":"%s"}}}\n' "$CARD_WT" > "$RESP/1.out"
    fi
    out=$(card_env "$ROOT/bin/fm-teardown.sh" "$CARD_ID" 2>&1)
    rc=$?
    expect_code 0 "$rc" "scout branch $variant teardown failed: $out"
    case "$variant" in
      unmerged|current-unpushed|current-upstream)
        git -C "$CARD_PROJ" show-ref --verify --quiet "refs/heads/$branch" || fail "$variant initial branch must survive"
        if [ "$variant" != current-upstream ]; then
          assert_equals "$initial" "$(git -C "$CARD_PROJ" rev-parse "$branch")" 'unmerged branch tip changed'
        fi
        assert_contains "$out" "warning: kept Orca-created branch $branch" 'safe-delete refusal must report preserved branch'
        ;;
      base)
        git -C "$CARD_PROJ" show-ref --verify --quiet "refs/heads/$branch" || fail 'teardown deleted the recorded base branch'
        assert_contains "$out" "warning: kept Orca-created branch $branch (protected" 'teardown must protect the recorded base branch'
        ;;
      merged|contained-upstream|current|missing-path)
        git -C "$CARD_PROJ" show-ref --verify --quiet "refs/heads/$branch" && fail "$variant initial branch leaked"
        ;;
      invalid|absent)
        git -C "$CARD_PROJ" show-ref --verify --quiet "refs/heads/Pibomeister/fm-$CARD_ID" || fail "$variant meta should not guess or delete initial branch"
        [ "$variant" != invalid ] || assert_contains "$out" 'warning: kept invalid Orca-created branch --delete' 'invalid recorded name must warn'
        ;;
    esac
    if [ "$variant" != current ] && [ "$variant" != current-unpushed ] && [ "$variant" != current-upstream ] && [ "$variant" != missing-path ]; then
      git -C "$CARD_PROJ" show-ref --verify --quiet "refs/heads/fm/$CARD_ID" && fail 'scout current branch cleanup regressed'
    fi
    assert_absent "$CARD_STATE/$CARD_ID.meta" 'branch retention should not block task metadata retirement'
  done
  pass 'Orca branch teardown: remote-contained tips deleted, unpushed or uncontained tips retained even when detached at their tip, recorded base retained, invalid names warned, missing-path fallback and legacy guards'
}

test_orca_branch_cleanup_protects_refs_and_races() {
  local proj wt out rc original moved real_git fb variant gitdir
  real_git=$(command -v git)
  for variant in contained default base unknown-default checked-out listing-failure common-dir-failure local-proof \
    rebase-linked rebase-main rebase-state-unreadable rebase-state-invalid invalid remote-race local-race; do
    proj="$TMP_ROOT/branch-guard-$variant"
    fm_git_init_commit "$proj"
    # Every protected fixture below is remote-contained, so only the guard
    # under test stands between the helper and a deletion it would commit.
    case "$variant" in
      contained)
        git -C "$proj" branch candidate
        git -C "$proj" update-ref refs/remotes/origin/main candidate
        out=$(bash -c '. "$1"; fm_backend_orca_safe_delete_created_branch "$2" candidate ""' \
          _ "$ROOT/bin/fm-backend.sh" "$proj" 2>&1); rc=$?
        expect_code 0 "$rc" "contained fixture should delete: $out"
        git -C "$proj" show-ref --verify --quiet refs/heads/candidate && fail 'contained unchecked-out branch was kept'
        continue
        ;;
      default)
        git -C "$proj" update-ref refs/remotes/origin/main main
        git -C "$proj" checkout -q --detach
        out=$(bash -c '. "$1"; fm_backend_orca_safe_delete_created_branch "$2" main ""' \
          _ "$ROOT/bin/fm-backend.sh" "$proj" 2>&1); rc=$?
        git -C "$proj" show-ref --verify --quiet refs/heads/main || fail 'default branch was deleted'
        ;;
      base)
        git -C "$proj" branch candidate
        git -C "$proj" update-ref refs/remotes/origin/main candidate
        out=$(bash -c '. "$1"; fm_backend_orca_safe_delete_created_branch "$2" candidate candidate' \
          _ "$ROOT/bin/fm-backend.sh" "$proj" 2>&1); rc=$?
        git -C "$proj" show-ref --verify --quiet refs/heads/candidate || fail 'recorded base branch was deleted'
        ;;
      unknown-default)
        git -C "$proj" branch -m trunk
        git -C "$proj" branch candidate
        git -C "$proj" update-ref refs/remotes/origin/trunk candidate
        out=$(bash -c '. "$1"; fm_backend_orca_safe_delete_created_branch "$2" candidate ""' \
          _ "$ROOT/bin/fm-backend.sh" "$proj" 2>&1); rc=$?
        git -C "$proj" show-ref --verify --quiet refs/heads/candidate || fail 'unresolved default allowed deletion'
        ;;
      checked-out)
        wt="$TMP_ROOT/branch-guard-active-wt"
        git -C "$proj" worktree add --quiet -b candidate "$wt" || fail 'active checkout fixture failed'
        git -C "$proj" update-ref refs/remotes/origin/main candidate
        out=$(bash -c '. "$1"; fm_backend_orca_safe_delete_created_branch "$2" candidate ""' \
          _ "$ROOT/bin/fm-backend.sh" "$proj" 2>&1); rc=$?
        git -C "$proj" show-ref --verify --quiet refs/heads/candidate || fail 'active checkout was deleted'
        ;;
      listing-failure|common-dir-failure)
        git -C "$proj" branch candidate
        git -C "$proj" update-ref refs/remotes/origin/main candidate
        fb="$TMP_ROOT/branch-guard-$variant-fakebin"
        mkdir -p "$fb"
        cat > "$fb/git" <<'SH'
#!/usr/bin/env bash
case "$FM_TEST_GIT_FAIL: $* " in
  'listing-failure:'*' worktree list '*) exit 1 ;;
  'common-dir-failure:'*' --git-common-dir '*) exit 1 ;;
esac
exec "$FM_TEST_REAL_GIT" "$@"
SH
        chmod +x "$fb/git"
        out=$(PATH="$fb:$PATH" FM_TEST_REAL_GIT="$real_git" FM_TEST_GIT_FAIL="$variant" \
          bash -c '. "$1"; fm_backend_orca_safe_delete_created_branch "$2" candidate ""' \
          _ "$ROOT/bin/fm-backend.sh" "$proj" 2>&1); rc=$?
        git -C "$proj" show-ref --verify --quiet refs/heads/candidate || fail "$variant: unprovable worktree state allowed deletion"
        ;;
      local-proof)
        git -C "$proj" update-ref refs/remotes/origin/main main
        git -C "$proj" checkout -q -b candidate
        git -C "$proj" -c user.name=Tests -c user.email=tests@example.invalid commit --allow-empty -qm 'unpushed work'
        git -C "$proj" branch keeper
        git -C "$proj" checkout -q main
        original=$(git -C "$proj" rev-parse candidate)
        out=$(bash -c '. "$1"; fm_backend_orca_safe_delete_created_branch "$2" candidate ""' \
          _ "$ROOT/bin/fm-backend.sh" "$proj" 2>&1); rc=$?
        assert_equals "$original" "$(git -C "$proj" rev-parse --verify --quiet candidate)" 'a local branch counted as containment proof'
        ;;
      rebase-linked|rebase-main)
        # A conflicting rebase stops with HEAD detached and the branch named
        # only in rebase state: merge backend in a linked worktree, apply
        # backend in the main worktree.
        git -C "$proj" checkout -q -b candidate
        printf 'candidate\n' > "$proj/README.md"
        git -C "$proj" -c user.name=Tests -c user.email=tests@example.invalid commit -qam candidate
        git -C "$proj" checkout -q main
        printf 'main\n' > "$proj/README.md"
        git -C "$proj" -c user.name=Tests -c user.email=tests@example.invalid commit -qam main
        git -C "$proj" update-ref refs/remotes/origin/candidate candidate
        wt=$proj
        if [ "$variant" = rebase-linked ]; then
          wt="$TMP_ROOT/branch-guard-rebase-wt"
          git -C "$proj" worktree add --quiet "$wt" candidate || fail 'rebase worktree fixture failed'
          git -C "$wt" -c user.name=Tests -c user.email=tests@example.invalid rebase -q --merge main >/dev/null 2>&1 \
            && fail 'rebase fixture should stop on its conflict'
          gitdir=$(git -C "$wt" rev-parse --absolute-git-dir)
          assert_present "$gitdir/rebase-merge/head-name" 'merge rebase state missing'
        else
          git -C "$proj" checkout -q candidate
          git -C "$proj" -c user.name=Tests -c user.email=tests@example.invalid rebase -q --apply main >/dev/null 2>&1 \
            && fail 'rebase fixture should stop on its conflict'
          assert_present "$proj/.git/rebase-apply/head-name" 'apply rebase state missing'
        fi
        out=$(bash -c '. "$1"; fm_backend_orca_safe_delete_created_branch "$2" candidate ""' \
          _ "$ROOT/bin/fm-backend.sh" "$proj" 2>&1); rc=$?
        git -C "$proj" show-ref --verify --quiet refs/heads/candidate || fail "$variant: branch being rebased was deleted"
        git -C "$wt" rebase --abort
        git -C "$wt" checkout -q --detach
        bash -c '. "$1"; fm_backend_orca_safe_delete_created_branch "$2" candidate ""' \
          _ "$ROOT/bin/fm-backend.sh" "$proj" >/dev/null 2>&1 \
          || fail "$variant: the same branch must delete once its rebase ended"
        ;;
      rebase-state-unreadable|rebase-state-invalid)
        git -C "$proj" branch candidate
        git -C "$proj" update-ref refs/remotes/origin/main candidate
        wt="$TMP_ROOT/branch-guard-$variant-wt"
        git -C "$proj" worktree add --quiet --detach "$wt" || fail 'rebase state worktree fixture failed'
        gitdir=$(git -C "$wt" rev-parse --absolute-git-dir)
        if [ "$variant" = rebase-state-unreadable ]; then
          mkdir -p "$gitdir/rebase-merge/head-name"
        else
          mkdir -p "$gitdir/rebase-apply"
          printf 'candidate\n' > "$gitdir/rebase-apply/head-name"
        fi
        out=$(bash -c '. "$1"; fm_backend_orca_safe_delete_created_branch "$2" candidate ""' \
          _ "$ROOT/bin/fm-backend.sh" "$proj" 2>&1); rc=$?
        git -C "$proj" show-ref --verify --quiet refs/heads/candidate || fail "$variant: unprovable rebase state allowed deletion"
        ;;
      invalid)
        out=$(bash -c '. "$1"; fm_backend_orca_safe_delete_created_branch "$2" --delete ""' \
          _ "$ROOT/bin/fm-backend.sh" "$proj" 2>&1); rc=$?
        assert_contains "$out" 'warning: kept invalid Orca-created branch --delete' 'invalid branch warning missing'
        ;;
      remote-race|local-race)
        original=$(git -C "$proj" rev-parse HEAD)
        git -C "$proj" branch candidate
        git -C "$proj" checkout -q candidate
        git -C "$proj" -c user.name=Tests -c user.email=tests@example.invalid commit --allow-empty -qm 'remote-contained branch'
        git -C "$proj" checkout -q main
        git -C "$proj" update-ref refs/remotes/origin/main candidate
        if [ "$variant" = local-race ]; then
          moved=$(printf 'new local tip\n' | git -C "$proj" -c user.name=Tests -c user.email=tests@example.invalid \
            commit-tree 'candidate^{tree}' -p candidate) || fail 'moved tip fixture failed'
        else
          moved=$original
        fi
        fb="$TMP_ROOT/branch-guard-$variant-fakebin"
        mkdir -p "$fb"
        cat > "$fb/git" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *' update-ref --stdin '*)
    if [ "$FM_TEST_GIT_RACE_KIND" = local-race ]; then
      "$FM_TEST_REAL_GIT" -C "$FM_TEST_GIT_REPO" update-ref refs/heads/candidate "$FM_TEST_GIT_REWRITE"
    else
      "$FM_TEST_REAL_GIT" -C "$FM_TEST_GIT_REPO" update-ref refs/remotes/origin/main "$FM_TEST_GIT_REWRITE"
    fi
    ;;
esac
exec "$FM_TEST_REAL_GIT" "$@"
SH
        chmod +x "$fb/git"
        out=$(PATH="$fb:$PATH" FM_TEST_GIT_RACE_KIND="$variant" FM_TEST_GIT_REPO="$proj" \
          FM_TEST_GIT_REWRITE="$moved" FM_TEST_REAL_GIT="$real_git" \
          bash -c '. "$1"; fm_backend_orca_safe_delete_created_branch "$2" candidate ""' \
          _ "$ROOT/bin/fm-backend.sh" "$proj" 2>&1); rc=$?
        if [ "$variant" = local-race ]; then
          assert_equals "$moved" "$(git -C "$proj" rev-parse candidate)" 'moved local branch was deleted or changed'
        else
          assert_equals "$original" "$(git -C "$proj" rev-parse refs/remotes/origin/main)" 'remote race fixture did not move'
          git -C "$proj" show-ref --verify --quiet refs/heads/candidate || fail 'remote race deleted local branch'
        fi
        ;;
    esac
    expect_code 1 "$rc" "$variant should retain the Orca-created branch"
    assert_contains "$out" 'warning: kept' "$variant should warn about retained branch"
  done
  pass 'Orca branch cleanup deletes a contained branch but retains default, base, unresolved-default, checked-out, unlisted, unresolved-common-dir, locally-contained-only, rebasing, invalid and concurrently changed refs'
}

test_card_lifecycle_sites_and_guards
test_card_requests_five_second_timeout
test_card_failures_preserve_caller_results
test_teardown_deletes_only_safe_recorded_orca_branch
test_orca_branch_cleanup_protects_refs_and_races
# --- Recovery-grade agent state and endpoint absence --------------------------
#
# These cases pin the classifier's logic with real processes standing in for an
# Orca session tree: Orca's own reads are faked, but every process the verdict
# walks is a live process the kernel names. docs/orca-backend.md "Agent stop
# proof" owns the empirical basis these fixtures mirror.

ORCA_STANDIN=$(fm_agent_standin "$TMP_ROOT/standin-bin") || ORCA_STANDIN=
ORCA_TREE_PIDS=()

orca_show_json() {  # <handle> <connected> <writable> <exit-kind|''> <host> <pty> <worktree>
  local cause=null
  [ -z "$4" ] || cause="{\"kind\":\"$4\"}"
  printf '{"ok":true,"result":{"terminal":{"handle":"%s","ptyId":"%s","connected":%s,"writable":%s,"exitCause":%s,"executionHostId":"%s","worktreePath":"%s"}}}\n' \
    "$1" "$6" "$2" "$3" "$cause" "$5" "$7"
}

orca_memory_json() {  # [<pty> <pid>]...
  local sessions='' sep=''
  while [ "$#" -ge 2 ]; do
    sessions="$sessions$sep{\"sessionId\":\"$1\",\"pid\":$2}"
    sep=,
    shift 2
  done
  printf '{"ok":true,"result":{"worktrees":[{"sessions":[%s]}]}}\n' "$sessions"
}

# add_lsof_fake: an lsof that prints $FM_FAKE_LSOF (cwd records in -Fpn form)
# or exits with $FM_FAKE_LSOF_EXIT, so a case chooses what the scan sees.
add_lsof_fake() {  # <fakebin>
  cat > "$1/lsof" <<'SH'
#!/usr/bin/env bash
[ -z "${FM_FAKE_LSOF_EXIT:-}" ] || exit "$FM_FAKE_LSOF_EXIT"
cat "${FM_FAKE_LSOF:-/dev/null}"
SH
  chmod +x "$1/lsof"
}

# orca_tree <kind>: start a session tree whose root is a bash shell and set
# ORCA_TREE_ROOT to the root pid (a global, so the pid also reaches cleanup). `shell` is the shell alone, `agent` adds a child named like a
# verified harness, `stranger` adds a child named like nothing it knows.
orca_tree() {  # <shell|agent|stranger>
  local kind=$1 dir="$TMP_ROOT/tree-bin" pid _ fifo
  mkdir -p "$dir"
  case "$kind" in
    shell)
      fifo="$dir/hold-${#ORCA_TREE_PIDS[@]}-$RANDOM"
      mkfifo "$fifo"
      bash -c 'exec 3<>"$0"; read -r _ <&3' "$fifo" >/dev/null 2>&1 &
      ;;
    agent|stranger)
      local name=claude
      [ "$kind" = agent ] || name=notaharness
      ln -sf "$ORCA_STANDIN" "$dir/$name"
      bash -c '"$0" 600 & wait' "$dir/$name" >/dev/null 2>&1 &
      ;;
  esac
  pid=$!
  ORCA_TREE_PIDS+=("$pid")
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    case "$kind" in
      shell) [ -n "$(ps -p "$pid" -o comm= 2>/dev/null)" ] && break ;;
      *) [ -n "$(pgrep -P "$pid" 2>/dev/null)" ] && break ;;
    esac
    sleep 0.1
  done
  ORCA_TREE_ROOT=$pid
}

orca_tree_cleanup() {
  local pid
  for pid in ${ORCA_TREE_PIDS[@]+"${ORCA_TREE_PIDS[@]}"}; do
    pkill -P "$pid" 2>/dev/null || true
    kill "$pid" 2>/dev/null || true
  done
  ORCA_TREE_PIDS=()
}
trap 'orca_tree_cleanup; fm_test_cleanup' EXIT

orca_run() {  # <snippet> -> output of the snippet, run with orca.sh sourced
  PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; eval "$1"' "$ROOT" "$1"
}

test_orca_agent_state_reads_the_session_tree() {
  local kind want root out
  [ -n "$ORCA_STANDIN" ] || { pass "SKIP: Orca agent state tree cases (no agent stand-in survives here)"; return 0; }
  for kind in shell agent stranger; do
    case "$kind" in shell) want=dead ;; agent) want=alive ;; stranger) want=ambiguous ;; esac
    orca_case "state-$kind"
    orca_tree "$kind"
    root=$ORCA_TREE_ROOT
    orca_show_json term-1 true true '' local pty-1 /orca/wt-1 > "$RESP/1.out"
    orca_memory_json pty-0 1234 pty-1 "$root" > "$RESP/2.out"
    out=$(orca_run 'fm_backend_orca_agent_state term-1')
    orca_tree_cleanup
    [ "$out" = "$want" ] || fail "a connected terminal whose session tree is '$kind' must read $want, got '$out'"
  done
  assert_contains "$(cat "$LOG")" $'orca\x1fdiagnostics\x1fmemory\x1f--json' \
    "a connected terminal must be classified from Orca's own process sweep"
  pass "fm_backend_orca_agent_state: a connected terminal reads alive, dead, or ambiguous from its session tree"
}

test_orca_agent_probe_names_the_session_root() {
  local root out
  [ -n "$ORCA_STANDIN" ] || { pass "SKIP: Orca agent probe tree case (no agent stand-in survives here)"; return 0; }
  orca_case probe-agent
  orca_tree agent
  root=$ORCA_TREE_ROOT
  orca_show_json term-1 true true '' local pty-1 /orca/wt-1 > "$RESP/1.out"
  orca_memory_json pty-0 1234 pty-1 "$root" > "$RESP/2.out"
  out=$(orca_run 'fm_backend_orca_agent_probe term-1')
  orca_tree_cleanup
  [ "$out" = "alive $root" ] || fail "a live session must probe as 'alive $root', got '$out'"
  orca_case probe-closed
  orca_show_json term-1 false false operator_close local pty-1 /orca/wt-1 > "$RESP/1.out"
  out=$(orca_run 'fm_backend_orca_agent_probe term-1')
  [ "$out" = 'missing -' ] || fail "a closed terminal must probe as 'missing -', got '$out'"
  pass "fm_backend_orca_agent_probe: the verdict carries the session root it was read from"
}

test_orca_agent_state_reads_a_closed_terminal_as_missing() {
  local out
  orca_case state-closed
  orca_show_json term-1 false false operator_close local pty-1 /orca/wt-1 > "$RESP/1.out"
  out=$(orca_run 'fm_backend_orca_agent_state term-1')
  [ "$out" = missing ] || fail "a closed terminal with a recorded exit cause must read missing, got '$out'"
  pass "fm_backend_orca_agent_state: a closed terminal with a recorded exit cause reads missing"
}

test_orca_agent_state_unprovable_reads_are_unreadable() {
  local name out
  for name in no-exit-cause stale remote error-json mismatch mixed-pair cli-fails failed-success failed-json failed-malformed not-swept; do
    orca_case "state-$name"
    case "$name" in
      no-exit-cause) orca_show_json term-1 false false '' local pty-1 /orca/wt-1 > "$RESP/1.out" ;;
      stale) printf '{"ok":false,"error":{"code":"terminal_handle_stale"}}\n' > "$RESP/1.out"; echo 1 > "$RESP/1.exit" ;;
      remote) orca_show_json term-1 false false operator_close ssh-box pty-1 /orca/wt-1 > "$RESP/1.out" ;;
      error-json) printf '{"ok":false,"error":{"code":"runtime_unavailable"}}\n' > "$RESP/1.out" ;;
      mismatch) orca_show_json term-2 false false operator_close local pty-1 /orca/wt-1 > "$RESP/1.out" ;;
      mixed-pair) orca_show_json term-1 false true operator_close local pty-1 /orca/wt-1 > "$RESP/1.out" ;;
      cli-fails) echo 1 > "$RESP/1.exit" ;;
      failed-success)
        orca_show_json term-1 false false operator_close local pty-1 /orca/wt-1 > "$RESP/1.out"
        echo 1 > "$RESP/1.exit"
        ;;
      failed-json)
        printf '{"ok":false,"error":{"code":"runtime_unavailable"}}\n' > "$RESP/1.out"
        echo 1 > "$RESP/1.exit"
        ;;
      failed-malformed)
        printf 'not json\n' > "$RESP/1.out"
        echo 1 > "$RESP/1.exit"
        ;;
      not-swept)
        orca_show_json term-1 true true '' local pty-1 /orca/wt-1 > "$RESP/1.out"
        orca_memory_json pty-0 1234 > "$RESP/2.out"
        ;;
    esac
    out=$(orca_run 'fm_backend_orca_agent_state term-1')
    [ "$out" = unreadable ] || fail "the '$name' read cannot prove a state and must read unreadable, got '$out'"
  done
  pass "fm_backend_orca_agent_state: every read that cannot prove a state reads unreadable"
}

# orca_proof_case: a closed terminal of worktree $CASE_DIR/wt whose session
# Orca no longer sweeps, with a working-directory scan holding only a shell.
orca_proof_case() {  # <name>
  orca_case "$1"
  mkdir -p "$CASE_DIR/wt"
  add_lsof_fake "$FB"
  orca_show_json term-1 false false operator_close local pty-1 "$CASE_DIR/wt" > "$RESP/1.out"
  orca_memory_json pty-0 1234 > "$RESP/2.out"
  printf 'p%s\nn%s\n' "$$" "$CASE_DIR/wt" > "$CASE_DIR/lsof.out"
}

orca_proof() {  # [env...] -> the absence proof for term-1 and $CASE_DIR/wt
  # shellcheck disable=SC2016 # positional params expand in the child shell.
  env "$@" FM_FAKE_LSOF="$CASE_DIR/lsof.out" PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_endpoint_absence_proof term-1 "$1"' "$ROOT" "$CASE_DIR/wt"
}

test_orca_absence_proof_is_gone_for_a_closed_clean_terminal() {
  local out
  orca_proof_case proof-gone
  out=$(orca_proof)
  [ "$out" = $'gone\t' ] || fail "a closed, unswept terminal with no agent in its worktree must prove gone, got '$out'"
  pass "fm_backend_orca_endpoint_absence_proof: a closed terminal with no agent left proves gone"
}

test_orca_absence_proof_refuses_without_every_fact() {
  local name out reason agent=''
  if [ -n "$ORCA_STANDIN" ]; then
    mkdir -p "$TMP_ROOT/tree-bin"
    ln -sf "$ORCA_STANDIN" "$TMP_ROOT/tree-bin/claude"
    "$TMP_ROOT/tree-bin/claude" 600 >/dev/null 2>&1 &
    agent=$!
    ORCA_TREE_PIDS+=("$agent")
  fi
  for name in agent-in-worktree scan-fails session-listed sweep-unreadable other-worktree stale remote no-exit-cause no-worktree; do
    orca_proof_case "proof-$name"
    case "$name" in
      agent-in-worktree)
        [ -n "$agent" ] || continue
        printf 'p%s\nn%s/sub\n' "$agent" "$CASE_DIR/wt" >> "$CASE_DIR/lsof.out"
        reason="an agent process still runs in"
        ;;
      scan-fails) reason="working directories of local processes could not be read" ;;
      session-listed) orca_memory_json pty-1 4242 > "$RESP/2.out"; reason="still lists a live process" ;;
      sweep-unreadable) echo 1 > "$RESP/2.exit"; reason="process sweep could not be read" ;;
      other-worktree)
        mkdir -p "$CASE_DIR/elsewhere"
        orca_show_json term-1 false false operator_close local pty-1 "$CASE_DIR/elsewhere" > "$RESP/1.out"
        reason="not the recorded"
        ;;
      stale) printf '{"ok":false,"error":{"code":"terminal_handle_stale"}}\n' > "$RESP/1.out"; reason="no longer recognizes"; echo 1 > "$RESP/1.exit" ;;
      remote) orca_show_json term-1 false false operator_close ssh-box pty-1 "$CASE_DIR/wt" > "$RESP/1.out"; reason="execution host ssh-box" ;;
      no-exit-cause) orca_show_json term-1 false false '' local pty-1 "$CASE_DIR/wt" > "$RESP/1.out"; reason="no exit cause" ;;
      no-worktree) reason="names no worktree" ;;
    esac
    case "$name" in
      scan-fails) out=$(orca_proof FM_FAKE_LSOF_EXIT=1) ;;
      no-worktree)
        out=$(PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
          bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_endpoint_absence_proof term-1 ""' "$ROOT")
        ;;
      *) out=$(orca_proof) ;;
    esac
    case "$out" in
      unproven$'\t'*) ;;
      *) orca_tree_cleanup; fail "the '$name' case lacks a fact the proof needs and must be unproven, got '$out'" ;;
    esac
    assert_contains "$out" "$reason" "the '$name' refusal must name the fact it could not establish"
  done
  orca_tree_cleanup
  [ -n "$agent" ] || pass "SKIP: Orca absence proof agent-in-worktree case (no agent stand-in survives here)"
  pass "fm_backend_orca_endpoint_absence_proof: any missing fact is unproven, naming that fact"
}

test_orca_absence_proof_reclassifies_a_connected_terminal() {
  local kind want root out
  [ -n "$ORCA_STANDIN" ] || { pass "SKIP: Orca connected re-classification (no agent stand-in survives here)"; return 0; }
  for kind in shell agent; do
    case "$kind" in shell) want=dead ;; agent) want=alive ;; esac
    orca_proof_case "proof-connected-$kind"
    orca_tree "$kind"
    root=$ORCA_TREE_ROOT
    orca_show_json term-1 true true '' local pty-1 "$CASE_DIR/wt" > "$RESP/1.out"
    cp "$RESP/1.out" "$RESP/2.out"
    orca_memory_json pty-1 "$root" > "$RESP/3.out"
    out=$(orca_proof)
    orca_tree_cleanup
    [ "$out" = "$want"$'\t' ] || fail "a connected terminal whose session tree is '$kind' must re-classify as $want, got '$out'"
  done
  pass "fm_backend_orca_endpoint_absence_proof: a still-connected terminal re-classifies as dead or alive"
}

# orca_exited_pid: the pid of a real process that has exited and been reaped,
# so the process table no longer lists it. Orca 1.4.244 was observed sweeping
# such pids as the session root of terminals it still calls connected.
orca_exited_pid() {
  local pid
  sleep 0 &
  pid=$!
  wait "$pid" 2>/dev/null || true
  printf '%s' "$pid"
}

# orca_connected_case: a connected, writable terminal of $CASE_DIR/wt whose
# session root, as Orca's sweep names it, is <pid>. The proof reads show, then
# the classifier reads show and the sweep.
orca_connected_case() {  # <name> <pid>
  orca_proof_case "$1"
  orca_show_json term-1 true true '' local pty-1 "$CASE_DIR/wt" > "$RESP/1.out"
  cp "$RESP/1.out" "$RESP/2.out"
  orca_memory_json pty-1 "$2" > "$RESP/3.out"
}

# orca_connected_state_case: the same terminal read by the classifier alone,
# which reads show and then the sweep.
orca_connected_state_case() {  # <name> <pid>
  orca_connected_case "$1" "$2"
  orca_memory_json pty-1 "$2" > "$RESP/2.out"
}

test_orca_connected_terminal_with_an_exited_session_root() {
  local pid out agent=''
  pid=$(orca_exited_pid)
  # The divergence this case rests on: Orca calls the terminal connected, yet
  # the kernel no longer lists the root its own sweep names.
  [ -z "$(ps -p "$pid" -o pid= 2>/dev/null)" ] || fail "fixture pid $pid must be absent from the process table"

  orca_connected_state_case state-connected-dead "$pid"
  out=$(orca_run 'fm_backend_orca_agent_state term-1')
  [ "$out" = missing ] || fail "a connected terminal whose session root has exited must read missing, got '$out'"

  orca_connected_case proof-connected-dead "$pid"
  out=$(orca_proof)
  [ "$out" = $'gone\t' ] || fail "a connected terminal with an exited root and no agent in its worktree must prove gone, got '$out'"

  orca_connected_case proof-connected-dead-other "$pid"
  mkdir -p "$CASE_DIR/elsewhere"
  orca_show_json term-1 true true '' local pty-1 "$CASE_DIR/elsewhere" > "$RESP/1.out"
  cp "$RESP/1.out" "$RESP/2.out"
  out=$(orca_proof)
  case "$out" in unproven$'\t'*'not the recorded'*) ;; *) fail "an exited root in another worktree must stay unproven, got '$out'" ;; esac

  orca_connected_case proof-connected-dead-scan-fails "$pid"
  out=$(orca_proof FM_FAKE_LSOF_EXIT=1)
  case "$out" in unproven$'\t'*) ;; *) fail "an exited root whose worktree scan fails must stay unproven, got '$out'" ;; esac

  if [ -n "$ORCA_STANDIN" ]; then
    mkdir -p "$TMP_ROOT/tree-bin"
    ln -sf "$ORCA_STANDIN" "$TMP_ROOT/tree-bin/claude"
    "$TMP_ROOT/tree-bin/claude" 600 >/dev/null 2>&1 &
    agent=$!
    ORCA_TREE_PIDS+=("$agent")
    orca_connected_case proof-connected-dead-agent "$pid"
    printf 'p%s\nn%s/sub\n' "$agent" "$CASE_DIR/wt" >> "$CASE_DIR/lsof.out"
    out=$(orca_proof)
    orca_tree_cleanup
    case "$out" in unproven$'\t'*'agent process still runs in'*) ;; *) fail "an exited root with an agent still in the worktree must stay unproven, got '$out'" ;; esac
  else
    pass "SKIP: connected exited-root agent-in-worktree case (no agent stand-in survives here)"
  fi
  pass "fm_backend_orca: a connected terminal whose session root has exited reads missing and proves gone only under the worktree standards"
}

test_orca_connected_terminal_with_a_live_agent_stays_alive() {
  local root out
  [ -n "$ORCA_STANDIN" ] || { pass "SKIP: connected live-agent case (no agent stand-in survives here)"; return 0; }
  orca_tree agent
  root=$ORCA_TREE_ROOT
  [ -n "$(ps -p "$root" -o pid= 2>/dev/null)" ] || { orca_tree_cleanup; fail "fixture root $root must be listed in the process table"; }
  orca_connected_state_case state-connected-live "$root"
  out=$(orca_run 'fm_backend_orca_agent_state term-1')
  [ "$out" = alive ] || { orca_tree_cleanup; fail "a connected terminal with a live agent must read alive, got '$out'"; }
  orca_connected_case proof-connected-live "$root"
  out=$(orca_proof)
  orca_tree_cleanup
  [ "$out" = $'alive\t' ] || fail "a connected terminal with a live agent must never prove gone, got '$out'"
  pass "fm_backend_orca: a connected terminal with a live agent reads alive and never proves gone"
}

# orca_fake_ps: replace ps in this case's fake bin with one that fails or
# prints a table without the reading shell.
orca_fake_ps() {  # <fails|partial>
  case "$1" in
    fails) printf '#!/usr/bin/env bash\nexit 1\n' > "$FB/ps" ;;
    partial) printf '#!/usr/bin/env bash\nprintf "    1\\n"\n' > "$FB/ps" ;;
  esac
  chmod +x "$FB/ps"
}

test_orca_connected_terminal_with_an_unreadable_process_table() {
  local mode out pid
  pid=$(orca_exited_pid)
  # A table that omits the reading shell is not trusted as complete.
  for mode in fails partial; do
    orca_connected_state_case "state-connected-ps-$mode" "$pid"
    orca_fake_ps "$mode"
    out=$(orca_run 'fm_backend_orca_agent_state term-1')
    [ "$out" = unreadable ] || fail "a connected terminal read through a '$mode' process table must read unreadable, got '$out'"
    orca_connected_case "proof-connected-ps-$mode" "$pid"
    orca_fake_ps "$mode"
    out=$(orca_proof)
    case "$out" in
      unproven$'\t'*'reads unreadable'*) ;;
      *) fail "a connected terminal read through a '$mode' process table must stay unproven, got '$out'" ;;
    esac
  done
  pass "fm_backend_orca: a connected terminal whose process table cannot be read completely stays unreadable and unproven"
}

# orca_reboot_case: a stale (unrecognized) handle whose record carries a
# pre-boot spawn generation, with a readable sweep and only a shell in the
# recorded worktree.
orca_reboot_case() {  # <name>
  orca_proof_case "$1"
  cat > "$FB/awk" <<'SH'
#!/usr/bin/env bash
if [ "$#" -eq 2 ] && [ "$2" = /proc/stat ]; then
  printf '%s\n' "${FM_TEST_ORCA_BOOT_EPOCH:-2000}"
  exit 0
fi
SH
  printf 'exec %q "$@"\n' "$(command -v awk)" >> "$FB/awk"
  cat > "$FB/sysctl" <<'SH'
#!/usr/bin/env bash
[ "$*" = '-n kern.boottime' ] || exit 1
printf '{ sec = %s, usec = 0 }\n' "${FM_TEST_ORCA_BOOT_EPOCH:-2000}"
SH
  chmod +x "$FB/awk" "$FB/sysctl"
  printf '{"ok":false,"error":{"code":"terminal_handle_stale"}}\n' > "$RESP/1.out"
  echo 1 > "$RESP/1.exit"
  printf 'spawn_gen=s1000.4242.99\nterminal=term-1\n' > "$CASE_DIR/meta"
}

orca_reboot_proof() {  # [env...] -> the absence proof with the record passed
  # shellcheck disable=SC2016 # positional params expand in the child shell.
  env "$@" FM_FAKE_LSOF="$CASE_DIR/lsof.out" PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/backends/orca.sh"; fm_backend_orca_endpoint_absence_proof term-1 "$1" "$2"' "$ROOT" "$CASE_DIR/wt" "$CASE_DIR/meta"
}

test_orca_absence_proof_reboot_stale_handle_is_gone() {
  local out
  orca_reboot_case proof-reboot-gone
  out=$(orca_reboot_proof FM_TEST_ORCA_BOOT_EPOCH=2000)
  [ "$out" = $'gone\t' ] || fail "a stale handle recorded before the host boot, with a readable sweep and no agent in its worktree, must prove gone, got '$out'"
  pass "fm_backend_orca_endpoint_absence_proof: a pre-boot stale handle with no surviving agent proves gone after a reboot"
}

test_orca_absence_proof_ignores_a_forged_boot_override() {
  local out
  orca_reboot_case proof-forged-boot
  printf 'spawn_gen=s2000.4242.99\nterminal=term-1\n' > "$CASE_DIR/meta"
  out=$(orca_reboot_proof FM_TEST_ORCA_BOOT_EPOCH=1000 FM_ORCA_BOOT_EPOCH=3000)
  case "$out" in
    unproven$'\t'*) ;;
    *) fail "a caller-supplied boot value must not make a post-boot stale handle prove gone, got '$out'" ;;
  esac
  assert_contains "$out" "does not postdate" "the proof must compare the kernel boot time"
  pass "fm_backend_orca_endpoint_absence_proof: forged boot overrides cannot authorize recovery"
}

test_orca_absence_proof_reboot_stale_handle_refuses_a_surviving_agent() {
  local out agent=''
  [ -n "$ORCA_STANDIN" ] || { pass "SKIP: Orca reboot surviving-agent case (no agent stand-in survives here)"; return 0; }
  orca_reboot_case proof-reboot-survivor
  mkdir -p "$TMP_ROOT/tree-bin"
  ln -sf "$ORCA_STANDIN" "$TMP_ROOT/tree-bin/claude"
  "$TMP_ROOT/tree-bin/claude" 600 >/dev/null 2>&1 &
  agent=$!
  ORCA_TREE_PIDS+=("$agent")
  printf 'p%s\nn%s/sub\n' "$agent" "$CASE_DIR/wt" >> "$CASE_DIR/lsof.out"
  mkdir -p "$CASE_DIR/wt/sub"
  out=$(orca_reboot_proof FM_TEST_ORCA_BOOT_EPOCH=2000)
  orca_tree_cleanup
  case "$out" in
    unproven$'\t'*) ;;
    *) fail "a surviving agent in the recorded worktree must keep a reboot-stale handle unproven, got '$out'" ;;
  esac
  assert_contains "$out" "an agent process still runs in" "the surviving-agent refusal must name the agent in the worktree"
  pass "fm_backend_orca_endpoint_absence_proof: a reboot-stale handle still refuses when an agent survives in the worktree"
}

test_orca_absence_proof_reboot_stale_handle_refuses_without_the_boot_proof() {
  local name out reason
  for name in boot-not-after sweep-unreadable no-boot-read; do
    orca_reboot_case "proof-reboot-$name"
    case "$name" in
      boot-not-after) reason="does not postdate" ;;
      sweep-unreadable) echo 1 > "$RESP/2.exit"; reason="process sweep could not be read" ;;
      no-boot-read) reason="host boot time could not be read" ;;
    esac
    case "$name" in
      boot-not-after) out=$(orca_reboot_proof FM_TEST_ORCA_BOOT_EPOCH=500) ;;
      sweep-unreadable) out=$(orca_reboot_proof FM_TEST_ORCA_BOOT_EPOCH=2000) ;;
      no-boot-read) out=$(orca_reboot_proof FM_TEST_ORCA_BOOT_EPOCH=notanepoch) ;;
    esac
    case "$out" in
      unproven$'\t'*) ;;
      *) fail "the '$name' reboot case lacks a fact the proof needs and must be unproven, got '$out'" ;;
    esac
    assert_contains "$out" "$reason" "the '$name' refusal must name the fact it could not establish"
  done
  pass "fm_backend_orca_endpoint_absence_proof: a stale handle without the reboot proof stays unproven, naming the missing fact"
}

test_orca_state_is_read_only_by_the_control_plane() {
  local fleet control
  orca_case state-scope
  orca_show_json term-1 false false operator_close local pty-1 /orca/wt-1 > "$RESP/1.out"
  fleet=$(PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state orca term-1' "$ROOT")
  [ "$fleet" = unverified ] || fail "the fleet-wide agent state must stay unverified for orca, got '$fleet'"
  control=$(PATH="$FB:$PATH" FM_ORCA_LOG="$LOG" FM_ORCA_RESPONSES="$RESP" \
    bash -c '. "$0/bin/fm-backend.sh"; . "$0/bin/fm-control-lib.sh"; fm_control_agent_state orca term-1' "$ROOT")
  [ "$control" = missing ] || fail "the control plane must read orca through its classifier, got '$control'"
  pass "orca agent state: the control plane reads the classifier while fleet callers still see unverified"
}

test_remove_worktree_no_force_leaves_orca_refusals_in_force() {
  local out rc
  orca_case remove-no-force
  printf '{"ok":true,"result":{"removed":true}}\n' > "$RESP/1.out"
  out=$(orca_run 'fm_backend_orca_remove_worktree wt-1 "" --no-force' 2>&1) \
    || fail "a --no-force removal Orca accepts must succeed: $out"
  assert_contains "$(cat "$LOG")" $'orca\x1fworktree\x1frm\x1f--worktree\x1fid:wt-1\x1f--json' \
    "a --no-force removal must ask Orca to remove the worktree"
  assert_not_contains "$(cat "$LOG")" '--force' "a --no-force removal must not pass --force"
  orca_case remove-bad-option
  set +e
  out=$(orca_run 'fm_backend_orca_remove_worktree wt-1 "" --sideways' 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "an unknown removal option must refuse"
  assert_contains "$out" "unknown Orca worktree removal option" "the refusal must name the unknown option"
  [ ! -s "$LOG" ] || fail "an unknown removal option must not reach Orca"
  pass "fm_backend_orca_remove_worktree: --no-force omits --force, and an unknown option refuses before Orca"
}

test_worktree_protection_reads_orca_flags() {
  local name want out
  for name in clear main pinned bare other-id missing-field error-json unreadable; do
    orca_case "protection-$name"
    case "$name" in
      clear) want=clear; printf '{"ok":true,"result":{"worktree":{"id":"wt-1","isMainWorktree":false,"isPinned":false,"isBare":false}}}\n' > "$RESP/1.out" ;;
      main) want=protected; printf '{"ok":true,"result":{"worktree":{"id":"wt-1","isMainWorktree":true,"isPinned":false,"isBare":false}}}\n' > "$RESP/1.out" ;;
      pinned) want=protected; printf '{"ok":true,"result":{"worktree":{"id":"wt-1","isMainWorktree":false,"isPinned":true,"isBare":false}}}\n' > "$RESP/1.out" ;;
      bare) want=protected; printf '{"ok":true,"result":{"worktree":{"id":"wt-1","isMainWorktree":false,"isPinned":false,"isBare":true}}}\n' > "$RESP/1.out" ;;
      other-id) want=unknown; printf '{"ok":true,"result":{"worktree":{"id":"wt-2","isMainWorktree":false,"isPinned":false,"isBare":false}}}\n' > "$RESP/1.out" ;;
      missing-field) want=unknown; printf '{"ok":true,"result":{"worktree":{"id":"wt-1","isMainWorktree":false,"isPinned":false}}}\n' > "$RESP/1.out" ;;
      error-json) want=unknown; printf '{"ok":false,"error":{"code":"worktree_not_found"}}\n' > "$RESP/1.out" ;;
      unreadable) want=unknown; printf 'not json\n' > "$RESP/1.out"; echo 1 > "$RESP/1.exit" ;;
    esac
    out=$(orca_run 'fm_backend_orca_worktree_protection wt-1')
    case "$out" in
      "$want"$'\t'*) ;;
      *) fail "the '$name' Orca record must classify as $want, got '$out'" ;;
    esac
    [ "$want" = clear ] || [ -n "${out#*$'\t'}" ] || fail "the '$name' verdict must carry a reason"
  done
  assert_contains "$(cat "$LOG")" $'orca\x1fworktree\x1fshow\x1f--worktree\x1fid:wt-1\x1f--json' \
    "the protection read must come from Orca's own worktree record"
  pass "fm_backend_orca_worktree_protection: main, pinned, or bare is protected, and any unreadable fact is unknown"
}

# release_case: a landed Orca task whose worker already exited, for
# fm-teardown.sh --release. A keyed fake orca answers from $REL_ORCA (the
# worktree record, a closed terminal of the worktree, a sweep that no longer
# lists its session) and deletes the copy's directory on `worktree rm`,
# recording its argv in $REL_ORCA/log. A fake lsof sees no process in the copy,
# and a fake no-mistakes reports $FM_FAKE_AXI_STATUS. Sets REL_ID, REL_WT,
# REL_PROJ, REL_STATE, REL_DATA, REL_CONFIG, REL_ORCA, REL_FB, REL_ROOT,
# REL_SHA, and REL_TAG.
release_case() {  # <name> [ship|scout]
  local kind=${2:-ship} dir
  dir="$TMP_ROOT/release-$1"
  REL_ID="orcarel$1"
  REL_PROJ="$dir/project"
  REL_WT="$dir/wt"
  REL_STATE="$dir/state"
  REL_DATA="$dir/data"
  REL_CONFIG="$dir/config"
  REL_ORCA="$dir/orca"
  REL_FB="$dir/fakebin"
  mkdir -p "$REL_STATE" "$REL_DATA/$REL_ID" "$REL_CONFIG" "$REL_ORCA" "$REL_FB"
  fm_git_worktree "$REL_PROJ" "$REL_WT" "fm/$REL_ID"
  REL_SHA=$(git -C "$REL_WT" rev-parse HEAD)
  REL_TAG="fm-release/$REL_ID/$(printf '%s' "$REL_SHA" | cut -c1-12)"
  [ "$kind" != scout ] || printf 'report\n' > "$REL_DATA/$REL_ID/report.md"
  touch "$REL_STATE/.last-watcher-beat"
  fm_write_meta "$REL_STATE/$REL_ID.meta" \
    "window=fm-$REL_ID" "endpoint_task_id=$REL_ID" "terminal=term-$REL_ID" "worktree=$REL_WT" "project=$REL_PROJ" \
    "harness=claude" "kind=$kind" "mode=local-only" "yolo=off" "spawn_gen=release-test-$REL_ID" \
    "backend=orca" "orca_worktree_id=wt-$REL_ID::/orca/wt-$REL_ID" \
    "decisions_reviewed=1" "decision_keys="
  release_worktree_record "$REL_WT" false false false
  orca_show_json "term-$REL_ID" false false operator_close local pty-1 "$REL_WT" > "$REL_ORCA/terminal-show.json"
  orca_memory_json pty-0 1234 > "$REL_ORCA/memory.json"
  printf '%s\n' "$REL_WT" > "$REL_ORCA/wt-path"
  printf 'p1\nn/\n' > "$dir/lsof.out"
  add_lsof_fake "$REL_FB"
  cat > "$REL_FB/orca" <<'SH'
#!/usr/bin/env bash
set -u
D="${FM_REL_ORCA:?}"
{ printf 'orca'; for a in "$@"; do printf '\x1f%s' "$a"; done; printf '\n'; } >> "$D/log"
case "${1:-} ${2:-}" in
  'status '*) printf '{"ok":true,"result":{"runtime":{"reachable":true,"state":"ready"}}}\n' ;;
  'worktree show') cat "$D/worktree-show.json" ;;
  'terminal show') cat "$D/terminal-show.json" ;;
  'diagnostics memory') cat "$D/memory.json" ;;
  'worktree rm')
    if [ -e "$D/rm-refuses" ]; then
      printf '{"ok":false,"error":{"code":"worktree_dirty","message":"worktree has changes"}}\n'
      exit 1
    fi
    wt=$(cat "$D/wt-path")
    rm -rf -- "${wt:?}"
    if [ -e "$D/rm-drops-branch" ]; then
      git --git-dir="$(cat "$D/rm-drops-branch")" update-ref -d "refs/heads/$(cat "$D/rm-branch")"
    fi
    printf '{"ok":true,"result":{"removed":true}}\n'
    ;;
  *) printf '{"ok":true,"result":{}}\n' ;;
esac
SH
  cat > "$REL_FB/no-mistakes" <<'SH'
#!/usr/bin/env bash
[ "${1:-} ${2:-}" != 'axi status' ] || printf '%s\n' "${FM_FAKE_AXI_STATUS:-}"
exit 0
SH
  chmod +x "$REL_FB/orca" "$REL_FB/no-mistakes"
  : > "$REL_ORCA/log"
  REL_ROOT=$(neutral_fm_root "$dir/neutral")
}

release_worktree_record() {  # <path> <isMainWorktree> <isPinned> <isBare>
  printf '{"ok":true,"result":{"worktree":{"id":"wt-%s::/orca/wt-%s","path":"%s","isMainWorktree":%s,"isPinned":%s,"isBare":%s}}}\n' \
    "$REL_ID" "$REL_ID" "$1" "$2" "$3" "$4" > "$REL_ORCA/worktree-show.json"
}

release_meta_edit() {  # <perl-substitution>
  perl -i -pe "$1" "$REL_STATE/$REL_ID.meta"
}

release_run() {  # [args...] -> REL_OUT, REL_RC
  set +e
  REL_OUT=$( PATH="$REL_FB:$PATH" FM_REL_ORCA="$REL_ORCA" FM_FAKE_LSOF="$(dirname "$REL_WT")/lsof.out" \
    FM_ROOT_OVERRIDE="$REL_ROOT" FM_STATE_OVERRIDE="$REL_STATE" FM_DATA_OVERRIDE="$REL_DATA" FM_CONFIG_OVERRIDE="$REL_CONFIG" \
    "$ROOT/bin/fm-teardown.sh" "$REL_ID" "$@" 2>&1 )
  REL_RC=$?
  set -e
}

release_tags() {
  git -C "$REL_PROJ" tag --list 'fm-release/*'
}

test_release_keeps_branch_and_tag_without_force() {
  local kind log
  for kind in ship scout; do
    release_case "ok$kind" "$kind"
    release_run --release
    expect_code 0 "$REL_RC" "a $kind release of an exited worker must succeed"$'\n'"$REL_OUT"
    log=$(cat "$REL_ORCA/log")
    assert_contains "$log" $'orca\x1fworktree\x1frm\x1f--worktree\x1fid:wt-'"$REL_ID::/orca/wt-$REL_ID"$'\x1f--json' \
      "a $kind release must ask Orca to remove the worktree"
    assert_not_contains "$log" '--force' "a $kind release must never pass --force"
    assert_not_contains "$log" $'orca\x1fterminal\x1fclose' "a $kind release must close no terminal"
    [ "$(git -C "$REL_PROJ" rev-parse --verify -q "refs/heads/fm/$REL_ID")" = "$REL_SHA" ] \
      || fail "a $kind release must keep the task branch at its commit"
    [ "$(git -C "$REL_PROJ" rev-parse --verify -q "refs/tags/$REL_TAG")" = "$REL_SHA" ] \
      || fail "a $kind release must leave the backup tag at HEAD"
    assert_absent "$REL_WT" "a $kind release must remove the worktree through Orca"
    assert_absent "$REL_STATE/$REL_ID.meta" "a $kind release must retire the task record"
    assert_contains "$REL_OUT" "kept branch fm/$REL_ID and backup tag $REL_TAG" "a $kind release must name what it kept"
  done
  pass "fm-teardown.sh --release: removes an exited worker's worktree without force and keeps its branch and backup tag"
}

test_release_restores_a_branch_the_host_dropped() {
  release_case dropped
  ( cd "$REL_PROJ" && cd "$(git rev-parse --git-common-dir)" && pwd -P ) > "$REL_ORCA/rm-drops-branch"
  printf 'fm/%s\n' "$REL_ID" > "$REL_ORCA/rm-branch"
  release_run --release
  expect_code 0 "$REL_RC" "a release must recover when the host drops the branch"$'\n'"$REL_OUT"
  assert_contains "$REL_OUT" "did not keep branch fm/$REL_ID" "a release must say the host dropped the branch"
  [ "$(git -C "$REL_PROJ" rev-parse --verify -q "refs/heads/fm/$REL_ID")" = "$REL_SHA" ] \
    || fail "a release must recreate a dropped branch at the released commit"
  pass "fm-teardown.sh --release: a branch the Orca host dropped is recreated at the released commit"
}

test_release_keeps_everything_when_orca_refuses_removal() {
  release_case orcarefuses
  touch "$REL_ORCA/rm-refuses"
  release_run --release
  [ "$REL_RC" -ne 0 ] || fail "a release must fail when Orca refuses the removal"$'\n'"$REL_OUT"
  assert_contains "$REL_OUT" "worktree has changes" "the failure must carry Orca's own refusal"
  assert_not_contains "$(cat "$REL_ORCA/log")" '--force' "a refused release must not retry with --force"
  assert_present "$REL_WT" "a refused release must keep the worktree"
  assert_present "$REL_STATE/$REL_ID.meta" "a refused release must keep the task record"
  [ "$(git -C "$REL_PROJ" rev-parse --verify -q "refs/heads/fm/$REL_ID")" = "$REL_SHA" ] \
    || fail "a refused release must keep the branch"
  pass "fm-teardown.sh --release: Orca's own removal refusal stays in force and keeps the worktree, branch, and record"
}

test_release_refuses_with_the_concrete_reason() {
  local name reason log wt
  for name in tmux secondmate nospawngen legacy unproven sessionlisted openterminal process dirty untracked detached \
              mainwt pinned protectunknown primary pathmismatch otherrecord tagconflict parked insidewt unlanded; do
    release_case "$name"
    reason=
    case "$name" in
      tmux) release_meta_edit 's/^backend=orca$/backend=tmux/'; reason="supports only the Orca runtime" ;;
      secondmate) release_meta_edit 's/^kind=ship$/kind=secondmate/'; reason="protected lane" ;;
      nospawngen) release_meta_edit 's/^spawn_gen=.*\n//'; reason="owner is unknown" ;;
      legacy) release_meta_edit 's/^spawn_gen=.*/spawn_gen=legacy-1700000000-abc/'; reason="owner is unknown" ;;
      unproven)
        orca_show_json "term-$REL_ID" false false '' local pty-1 "$REL_WT" > "$REL_ORCA/terminal-show.json"
        reason="exit is not proved" ;;
      sessionlisted) orca_memory_json pty-1 4242 > "$REL_ORCA/memory.json"; reason="exit is not proved" ;;
      openterminal)
        orca_tree shell
        orca_show_json "term-$REL_ID" true true '' local pty-1 "$REL_WT" > "$REL_ORCA/terminal-show.json"
        orca_memory_json pty-1 "$ORCA_TREE_ROOT" > "$REL_ORCA/memory.json"
        printf 'p%s\nn%s\n' "$ORCA_TREE_ROOT" "$REL_WT" > "$(dirname "$REL_WT")/lsof.out"
        reason="agent has stopped, but its Orca terminal term-$REL_ID is still open; close that terminal in Orca" ;;
      process)
        printf 'p%s\nn%s\n' "$$" "$REL_WT" > "$(dirname "$REL_WT")/lsof.out"
        reason="process(es) $$ still work in the worktree" ;;
      dirty) printf 'changed\n' >> "$REL_WT/README.md"; reason="the worktree is dirty" ;;
      untracked) printf 'new\n' > "$REL_WT/scratch.txt"; reason="the worktree is dirty" ;;
      detached) git -C "$REL_WT" checkout --detach -q; reason="HEAD is detached" ;;
      mainwt) release_worktree_record "$REL_WT" true false false; reason="protected lane" ;;
      pinned) release_worktree_record "$REL_WT" false true false; reason="protected lane" ;;
      protectunknown)
        printf '{"ok":true,"result":{"worktree":{"id":"wt-%s::/orca/wt-%s","path":"%s"}}}\n' \
          "$REL_ID" "$REL_ID" "$REL_WT" > "$REL_ORCA/worktree-show.json"
        reason="could not prove the worktree is not a protected lane" ;;
      primary)
        release_meta_edit "s|^worktree=.*|worktree=$REL_PROJ|"
        release_worktree_record "$REL_PROJ" false false false
        reason="primary checkout" ;;
      pathmismatch)
        mkdir -p "$(dirname "$REL_WT")/elsewhere"
        release_worktree_record "$(dirname "$REL_WT")/elsewhere" false false false
        reason="is not the Orca worktree the record names" ;;
      otherrecord)
        fm_write_meta "$REL_STATE/orcareltwin.meta" "window=fm-orcareltwin" "worktree=$REL_WT" "kind=ship" "backend=orca"
        reason="task orcareltwin's record also names it" ;;
      tagconflict)
        git -C "$REL_PROJ" tag "$REL_TAG" \
          "$(git -C "$REL_PROJ" -c user.name=t -c user.email=t@example.invalid commit-tree "HEAD^{tree}" -m other)"
        reason="already exists at" ;;
      parked)
        FM_FAKE_AXI_STATUS=$(printf 'run:\n  id: "01RUN"\n  branch: fm/%s\n  status: awaiting_approval\n  awaiting_agent: parked 2m10s\n  head: "%s"\n  pr: ""\n  findings: none\ngate: review\n' "$REL_ID" "$REL_SHA")
        export FM_FAKE_AXI_STATUS
        reason="still parked at a gate" ;;
      insidewt) reason="runs inside the worktree" ;;
      unlanded) git -C "$REL_WT" -c user.name=t -c user.email=t@example.invalid commit --allow-empty -q -m unlanded ;;
    esac
    if [ "$name" = insidewt ]; then
      set +e
      REL_OUT=$( cd "$REL_WT" && PATH="$REL_FB:$PATH" FM_REL_ORCA="$REL_ORCA" FM_FAKE_LSOF="$(dirname "$REL_WT")/lsof.out" \
        FM_ROOT_OVERRIDE="$REL_ROOT" FM_STATE_OVERRIDE="$REL_STATE" FM_DATA_OVERRIDE="$REL_DATA" FM_CONFIG_OVERRIDE="$REL_CONFIG" \
        "$ROOT/bin/fm-teardown.sh" "$REL_ID" --release 2>&1 )
      REL_RC=$?
      set -e
    else
      release_run --release
    fi
    unset FM_FAKE_AXI_STATUS
    [ "$name" != openterminal ] || orca_tree_cleanup
    [ "$REL_RC" -ne 0 ] || fail "the '$name' release must refuse"$'\n'"$REL_OUT"
    assert_contains "$REL_OUT" "REFUSED" "the '$name' release must refuse rather than proceed"
    [ -z "$reason" ] || assert_contains "$REL_OUT" "$reason" "the '$name' refusal must name its concrete reason"
    log=$(cat "$REL_ORCA/log")
    assert_not_contains "$log" $'orca\x1fworktree\x1frm' "the '$name' refusal must remove nothing"
    assert_not_contains "$log" $'orca\x1fterminal\x1fclose' "the '$name' refusal must close nothing"
    assert_present "$REL_STATE/$REL_ID.meta" "the '$name' refusal must keep the task record"
    wt=$(sed -n 's/^worktree=//p' "$REL_STATE/$REL_ID.meta")
    [ -d "$wt" ] || fail "the '$name' refusal must keep the worktree"
    [ "$name" = tagconflict ] || [ -z "$(release_tags)" ] || fail "the '$name' refusal must create no backup tag"
    [ "$(git -C "$REL_PROJ" rev-parse --verify -q "refs/heads/fm/$REL_ID")" = "$(git -C "$REL_WT" rev-parse HEAD)" ] \
      || fail "the '$name' refusal must keep the task branch"
  done
  pass "fm-teardown.sh --release: refuses with the concrete reason and changes nothing for every unproved fact"
}

test_release_refuses_combination_with_force() {
  local flag
  for flag in --force --legacy-record; do
    release_case "combo$(printf '%s' "${flag#--}" | tr -d -)"
    release_run --release "$flag"
    expect_code 2 "$REL_RC" "--release with $flag must be an invalid request"$'\n'"$REL_OUT"
    [ ! -s "$REL_ORCA/log" ] || fail "--release with $flag must not reach Orca"
    assert_present "$REL_STATE/$REL_ID.meta" "--release with $flag must keep the task record"
  done
  pass "fm-teardown.sh --release: cannot be combined with --force or --legacy-record"
}

test_capture_reads_terminal_tail_json
test_capture_falls_back_to_text_fields
test_capture_fails_on_orca_error_json
test_visible_capture_requires_a_real_screen
test_visible_capture_is_scoped_to_the_recorded_droid_terminal
test_orca_droid_keys_are_raw_controls
test_orca_non_droid_keys_still_refuse
test_orca_droid_composer_requires_exact_task_binding
test_orca_droid_typed_send_ignores_a_concurrent_doorbell
test_orca_droid_typed_send_confirms_its_own_prompt_receipt
test_orca_droid_typed_send_ignores_a_late_stop
test_runtime_check_accepts_ready_orca_status
test_runtime_check_refuses_unready_orca_status
test_send_text_submit_verifies_empty_composer_after_enter
test_send_text_submit_borderless_claude_confirms
test_composer_state_stale_banner_never_wins
test_send_text_submit_retries_when_composer_stays_pending
test_composer_state_popup_placeholder_fill_is_pending
test_composer_state_grok_middle_dot_title
test_composer_state_idle_codex_placeholder_is_empty
test_composer_state_idle_claude_is_empty
test_composer_state_grok_flush_hint_row
test_composer_state_bare_shell_prompt_is_unknown
test_send_text_submit_popup_autocomplete_requires_second_enter
test_send_literal_constructs_non_enter_send
test_send_text_submit_reports_send_failed
test_send_helpers_reject_orca_error_json
test_send_key_enter_and_interrupt
test_send_key_refuses_unknown_key
test_kill_is_best_effort_close
test_close_worktree_terminals_counts_across_environments
test_close_worktree_terminals_closes_a_recorded_handle_hosted_elsewhere
test_close_worktree_terminals_refuses_a_failed_close
test_close_worktree_terminals_keeps_a_live_local_session
test_close_worktree_terminals_refuses_an_unreadable_relist
test_kill_refuses_when_the_orca_cli_is_absent
test_remove_worktree_refuses_empty_id
test_remove_worktree_accepts_missing_selector_when_recorded_path_is_absent
test_remove_worktree_refuses_missing_selector_when_recorded_path_exists
test_remove_worktree_refuses_missing_selector_when_recorded_path_is_inaccessible
test_remove_worktree_rejects_other_orca_error_json
test_worktree_path_resolves_id
test_dispatcher_sources_orca_and_routes_primitives
test_json_get_ignores_undocumented_terminal_id_shapes
test_worktree_and_terminal_helpers_parse_json
test_worktree_create_removes_worktree_when_path_missing
test_spawn_preserves_orca_metadata_when_pathless_worktree_cleanup_fails
test_spawn_writes_orca_metadata_and_launches_harness
test_spawn_refuses_orca_secondmate_before_home_mutation
test_spawn_refuses_orca_when_runtime_not_ready
test_spawn_refuses_orca_nonisolated_worktree
test_spawn_removes_orca_worktree_when_terminal_create_fails
test_spawn_preserves_orca_metadata_when_abort_cleanup_fails
test_spawn_releases_orca_resources_when_metadata_write_fails
test_peek_send_and_crew_state_route_through_orca_meta
test_peek_and_crew_state_fail_closed_on_orca_error_json
test_target_exists_rejects_orca_error_json
test_scout_teardown_removes_orca_worktree_via_helper
test_scout_teardown_refuses_orca_id_path_mismatch
test_teardown_removes_orca_worktree_when_path_missing
test_teardown_preserves_metadata_when_orca_remove_error_json
test_scout_teardown_refuses_orca_missing_report_when_path_missing
test_ship_teardown_refuses_orca_missing_worktree_path
test_ship_teardown_removes_orca_worktree_when_id_path_matches
test_ship_teardown_refuses_orca_unresolvable_worktree_id
test_ship_teardown_refuses_orca_id_path_mismatch
test_teardown_refuses_orca_missing_worktree_id
test_teardown_refuses_orca_worktree_without_terminal_handle
test_secondmate_force_teardown_removes_orca_child_via_orca
test_secondmate_force_teardown_surfaces_orca_child_remove_failure
test_secondmate_force_teardown_refuses_orca_child_id_path_mismatch
test_secondmate_force_teardown_refuses_partial_orca_child
test_orca_agent_state_reads_the_session_tree
test_orca_agent_probe_names_the_session_root
test_orca_agent_state_reads_a_closed_terminal_as_missing
test_orca_agent_state_unprovable_reads_are_unreadable
test_orca_absence_proof_is_gone_for_a_closed_clean_terminal
test_orca_absence_proof_refuses_without_every_fact
test_orca_absence_proof_reclassifies_a_connected_terminal
test_orca_connected_terminal_with_an_exited_session_root
test_orca_connected_terminal_with_a_live_agent_stays_alive
test_orca_connected_terminal_with_an_unreadable_process_table
test_orca_absence_proof_reboot_stale_handle_is_gone
test_orca_absence_proof_ignores_a_forged_boot_override
test_orca_absence_proof_reboot_stale_handle_refuses_a_surviving_agent
test_orca_absence_proof_reboot_stale_handle_refuses_without_the_boot_proof
test_orca_state_is_read_only_by_the_control_plane
test_remove_worktree_no_force_leaves_orca_refusals_in_force
test_worktree_protection_reads_orca_flags
test_release_keeps_branch_and_tag_without_force
test_release_restores_a_branch_the_host_dropped
test_release_keeps_everything_when_orca_refuses_removal
test_release_refuses_with_the_concrete_reason
test_release_refuses_combination_with_force
