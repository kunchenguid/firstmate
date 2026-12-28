#!/usr/bin/env bash
# Behavior tests for the Codex rollout busy source: bin/fm-busy-lib.sh binds a
# task to the one session file its pane owns and folds that file's turn
# records, and bin/fm-crew-state.sh reports a failed turn and an exited agent.
# Hermetic over constructed session files; tests/fm-codex-turn-state-live-e2e.test.sh
# drives the installed codex.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-busy-lib.sh"

TMP_ROOT=$(cd "$(fm_test_tmproot fm-codex-turn-state)" && pwd -P)

AGENT_STATE=alive
fm_backend_agent_state() { printf '%s' "$AGENT_STATE"; }

meta_record() {  # <cwd> <source-json> <created> [originator]
  printf '{"timestamp":"%s","type":"session_meta","payload":{"id":"s","timestamp":"%s","cwd":"%s","originator":"%s","source":%s}}\n' \
    "$3" "$3" "$1" "${4:-codex-tui}" "$2"
}
event() {  # <type> <turn-id> [extra-json-fields]
  printf '{"timestamp":"2026-12-22T10:00:01.000Z","type":"event_msg","payload":{"type":"%s","turn_id":"%s"%s}}\n' \
    "$1" "$2" "${3:-}"
}
context() { printf '{"timestamp":"2026-12-22T10:00:01.000Z","type":"turn_context","payload":{"turn_id":"%s"}}\n' "$1"; }

# A bound case: the sidecar is older than any session file written afterwards.
new_case() {  # <name>
  CASE="$TMP_ROOT/$1"
  STATE="$CASE/state"
  WS="$CASE/ws"
  DAY="$CASE/codex/sessions/2026/12/22"
  mkdir -p "$STATE" "$WS" "$DAY"
  printf 'sessions_root=%s\nworkspace_root=%s\nstarted_after=2026-12-22T10:00:00\n' \
    "$CASE/codex/sessions" "$WS" > "$STATE/t1.codex-session"
  touch -t 202612220900 "$STATE/t1.codex-session"
}
session() {  # <name> [cwd] [source-json] [created] [originator]; records on stdin
  { meta_record "${2:-$WS}" "${3:-\"cli\"}" "${4:-2026-12-22T10:00:00.500Z}" "${5:-codex-tui}"; cat; } > "$DAY/rollout-$1.jsonl"
}
expect_verdict() {  # <want> <message>
  local got
  got=$(fm_busy_classify tmux w1 codex t1 "$STATE" '• Working (6s • esc to interrupt)')
  [ "$got" = "$1" ] || fail "$2: expected '$1', got '$got'"
}

test_turn_records_decide_busy_and_idle() {
  new_case turns
  { event task_started a; context a; } | session one
  expect_verdict 'busy codex-rollout' 'an open turn'
  { event task_started a; context a; event task_complete a; } | session one
  expect_verdict 'idle codex-rollout' 'a completed turn'
  { event task_started a; event turn_aborted a ',"reason":"interrupted"'; } | session one
  expect_verdict 'idle codex-rollout' 'an interrupted turn'
  { event task_started a; event task_complete a; event task_started b; } | session one
  expect_verdict 'busy codex-rollout' 'a second turn'
  { event turn_started a; event turn_complete a; } | session one
  expect_verdict 'idle codex-rollout' 'the turn_* record names'
  pass "codex turn records classify busy, completed, interrupted, and reopened turns"
}

test_message_text_cannot_close_a_turn() {
  new_case quoted
  { event task_started a
    printf '%s\n' '{"type":"response_item","payload":{"type":"message","text":"{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_complete\",\"turn_id\":\"a\"}}"}}'
    printf '%s\n' '{"type":"response_item","payload":{"type":"task_complete","turn_id":"a"}}'
  } | session one
  expect_verdict 'busy codex-rollout' 'lifecycle-shaped content'
  pass "message content shaped like a turn close leaves the turn open"
}

test_unreadable_lifecycle_is_unknown_never_idle() {
  new_case unknown
  expect_verdict 'unknown codex-rollout' 'no session file yet'
  : | session one
  expect_verdict 'unknown codex-rollout' 'a session with no turn'
  { event task_started a; event task_complete a; context b; } | session one
  expect_verdict 'unknown codex-rollout' 'a turn whose start record was renamed'
  { event task_started a; event task_complete b; } | session one
  expect_verdict 'unknown codex-rollout' 'a close naming another turn'
  { event task_started a; event task_complete a; printf '{"type":"event_msg","payload":{"type":"task_started"'; } | session one
  expect_verdict 'unknown codex-rollout' 'a half-written record after a close'
  { event task_started a; event task_complete a; printf '{"type":"event_msg","payload":{"type":"task_sta'; } | session one
  expect_verdict 'unknown codex-rollout' 'a start record cut before its type name ends'
  { event task_started a; printf '{"type":"event_msg","payload":{"type":"task_complete"'; } | session one
  expect_verdict 'busy codex-rollout' 'a half-written close'
  { event task_started a; printf '{"type":"event_msg","payload":{"type":"agent_mes'; } | session one
  expect_verdict 'busy codex-rollout' 'an incomplete tail while a turn is open'
  rm -f "$STATE/t1.codex-session"
  expect_verdict 'unknown codex-rollout' 'a task with no binding'
  pass "a missing, changed, or half-written lifecycle is unknown, never idle"
}

test_binding_selects_only_this_launch() {
  new_case binding
  event task_started a | session prior "$WS" '"cli"' 2026-12-22T09:59:59.900Z
  expect_verdict 'unknown codex-rollout' 'an earlier launch in the same directory'
  event task_started a | session exec "$WS" '"exec"' 2026-12-22T10:00:00.500Z codex_exec
  event task_started a | session child "$WS" '{"subagent":"review"}'
  event task_started a | session nested "$WS/sub"
  expect_verdict 'unknown codex-rollout' 'exec, subagent, and nested-directory sessions'
  { event task_started a; event task_complete a; } | session own "$WS" '"vscode"'
  expect_verdict 'idle codex-rollout' "this launch's own session among the others"
  event task_started a | session second
  expect_verdict 'unknown codex-rollout' 'two sessions that cannot be told apart'
  pass "the binding accepts only the one interactive session this launch started"
}

test_write_binding_excludes_the_previous_session() {
  local now
  new_case relaunch
  event task_started a | session old "$WS" '"cli"' 2020-01-01T00:00:00.000Z
  ln -s "$WS" "$CASE/link"
  fm_busy_codex_write_binding "$STATE" t1 "$CASE/codex/sessions" "$CASE/link" \
    || fail "the binding must be written"
  touch -t 202001010000 "$STATE/t1.codex-session"
  expect_verdict 'unknown codex-rollout' 'a relaunch before its own session exists'
  now=$(date -u +%Y-%m-%dT%H:%M:%S.999Z)
  { event task_started b; event task_complete b; } | session new "$WS" '"cli"' "$now"
  expect_verdict 'idle codex-rollout' 'a relaunch through a symlinked directory'
  pass "a written binding resolves the new session and never the previous one"
}

test_exited_agent_is_dead_not_busy() {
  new_case exited
  event task_started a | session one
  AGENT_STATE=dead
  expect_verdict 'dead agent-exited' 'a process killed mid-turn'
  AGENT_STATE=unreadable
  expect_verdict 'busy codex-rollout' 'an unprovable process state'
  AGENT_STATE=alive
  pass "an exited agent reads dead even with a turn left open"
}

test_turn_error_is_named() {
  local got
  new_case error
  { event task_started a
    event task_complete a ',"error":{"message":"You hit your usage limit.\nTry later.","codex_error_info":"usage_limit_exceeded"}'
  } | session one
  expect_verdict 'idle codex-rollout' 'a failed turn'
  got=$(fm_busy_codex_turn_error "$STATE" t1) || fail "a failed turn must report its error"
  [ "$got" = 'usage_limit_exceeded: You hit your usage limit.' ] || fail "unexpected turn error '$got'"
  { event task_started a
    event task_complete a ',"error":{"message":"refused","codex_error_info":{"response_stream_disconnected":{"http_status_code":502}}}'
  } | session one
  got=$(fm_busy_codex_turn_error "$STATE" t1)
  [ "$got" = 'response_stream_disconnected: refused' ] || fail "unexpected structured error '$got'"
  { event task_started a; event task_complete a ',"error":{"message":"old"}'; event task_started b; event task_complete b ',"error":null'; } | session one
  ! fm_busy_codex_turn_error "$STATE" t1 >/dev/null || fail "a later clean turn must clear the error"
  pass "a failed turn names its error code and first message line"
}

# --- the state command -------------------------------------------------------

crew_state() {  # <foreground-command> <status-line>
  local fb="$CASE/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *list-windows*) printf 'fm-t1\n' ;;
  *pane_current_command*) printf '%s\n' "$FAKE_COMM" ;;
  *pane_tty*|*pane_pid*) exit 1 ;;
  *display-message*) printf '%%1\n' ;;
esac
SH
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fb/no-mistakes"
  chmod +x "$fb/tmux" "$fb/no-mistakes"
  fm_write_meta "$STATE/t1.meta" "window=fm:fm-t1" "worktree=$WS" "project=$WS" \
    "kind=scout" "harness=codex"
  printf '%s\n' "$2" > "$STATE/t1.status"
  FAKE_COMM=$1 PATH="$fb:$PATH" FM_HOME="$CASE" FM_STATE_OVERRIDE="$STATE" \
    "$ROOT/bin/fm-crew-state.sh" t1
}

test_state_command_names_error_and_exit() {
  local out
  new_case crew
  git init -q "$WS"
  event task_started a | session one
  out=$(crew_state codex 'working: on it')
  assert_contains "$out" 'state: working · source: pane · harness busy (codex-rollout)' 'an open turn'
  { event task_started a; event task_complete a ',"error":{"message":"at capacity","codex_error_info":"server_overloaded"}'; } | session one
  out=$(crew_state codex 'working: on it')
  assert_contains "$out" 'state: blocked · source: pane · last turn ended in an error (server_overloaded: at capacity)' 'a failed turn'
  out=$(crew_state codex 'needs-decision: A or B')
  assert_contains "$out" 'state: parked · source: status-log' 'a declaration outranks the pane note'
  assert_contains "$out" 'server_overloaded' 'a declaration still carries the error'
  out=$(crew_state bash 'working: on it')
  assert_contains "$out" 'state: unknown · source: pane · agent exited, pane shell remains' 'an exited agent'
  out=$(crew_state bash 'done: report ready')
  assert_contains "$out" 'state: done · source: status-log' 'a finished worker that exited'
  assert_contains "$out" 'agent exited, pane shell remains' 'a finished worker still says it exited'
  pass "the state command names a failed turn and an exited agent"
}

test_turn_records_decide_busy_and_idle
test_message_text_cannot_close_a_turn
test_unreadable_lifecycle_is_unknown_never_idle
test_binding_selects_only_this_launch
test_write_binding_excludes_the_previous_session
test_exited_agent_is_dead_not_busy
test_turn_error_is_named
test_state_command_names_error_and_exit
