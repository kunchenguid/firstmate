#!/usr/bin/env bash
# Behavior tests for the opt-in Claude permission-prompt alert.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/rex-fake-fixture.sh
. "$(dirname "${BASH_SOURCE[0]}")/rex-fake-fixture.sh"

HOOK="$ROOT/bin/fm-prompt-alert.sh"
TMP_ROOT=$(fm_test_tmproot fm-prompt-alert)
PRIMARY="$TMP_ROOT/primary"
OUT="$TMP_ROOT/out"
ERR="$TMP_ROOT/err"
RECORD="$TMP_ROOT/record"
RECORDER="$TMP_ROOT/recorder"

mkdir -p "$PRIMARY/bin" "$PRIMARY/state" "$PRIMARY/config"
printf '# fixture\n' > "$PRIMARY/AGENTS.md"
git -C "$PRIMARY" init -q
git -C "$PRIMARY" config user.name fixture
git -C "$PRIMARY" config user.email fixture@example.test
git -C "$PRIMARY" config commit.gpgsign false

cat > "$RECORDER" <<EOF
#!/bin/sh
printf '%s %s\\n' "\$1" "\$2" >> $(printf '%q' "$RECORD")
EOF
chmod +x "$RECORDER" "$HOOK"

# invoke_hook <root> <state> <config> [env assignments...]
# The hook payload is on stdin.
invoke_hook() {
  local root=$1 state=$2 config=$3
  shift 3
  : > "$OUT"
  : > "$ERR"
  env -u GROK_AGENT -u GROK_HOOK_EVENT -u GROK_HOOK_NAME -u GROK_SESSION_ID \
    -u GROK_WORKSPACE_ROOT -u FM_TASK_ID \
    FM_ROOT_OVERRIDE="$root" FM_HOME="$root" \
    FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$config" \
    FM_WEDGE_ALARM_EXEC="$RECORDER" \
    FM_WEDGE_ALARM_CHANNEL='command:true' \
    "$@" \
    "$HOOK" >"$OUT" 2>"$ERR"
}

prepare_case() {
  CASE_STATE="$TMP_ROOT/cases/$1/state"
  CASE_CONFIG="$TMP_ROOT/cases/$1/config"
  mkdir -p "$CASE_STATE" "$CASE_CONFIG"
  : > "$RECORD"
}

payload() {
  local note=${1:-permission_prompt} extra=${2:-}
  printf '{"session_id":"s1","transcript_path":"/t.jsonl","cwd":"/w","hook_event_name":"Notification","message":"SECRET-COMMAND","notification_type":"%s"%s}\n' \
    "$note" "$extra"
}

assert_silent() {
  local label=$1
  [ ! -s "$OUT" ] || fail "$label wrote stdout: $(cat "$OUT")"
  [ ! -s "$ERR" ] || fail "$label wrote stderr: $(cat "$ERR")"
  if grep -q . "$RECORD" 2>/dev/null; then
    fail "$label alerted: $(cat "$RECORD")"
  fi
}

alert_count() {
  grep -c . "$RECORD" 2>/dev/null || true
}

test_absent_config_sends_nothing() {
  local rc=0
  prepare_case absent
  payload | invoke_hook "$PRIMARY" "$CASE_STATE" "$CASE_CONFIG" || rc=$?
  [ "$rc" -eq 0 ] || fail "absent config must exit 0, got $rc: $(cat "$ERR")"
  assert_silent "absent config"
  [ ! -e "$CASE_STATE/.primary-prompt-alert" ] || fail "absent config wrote a prompt record"
  pass "absent config/primary-prompt-alert sends no alert"
}

test_enabled_sends_one_alert_per_prompt() {
  local rc=0 count
  prepare_case enabled
  printf 'off\n' > "$CASE_CONFIG/primary-prompt-alert"
  payload | invoke_hook "$PRIMARY" "$CASE_STATE" "$CASE_CONFIG" || rc=$?
  [ "$rc" -eq 0 ] || fail "first prompt must exit 0, got $rc: $(cat "$ERR")"
  assert_silent_output "first prompt"
  count=$(alert_count)
  [ "$count" -eq 1 ] || fail "first prompt sent $count alerts: $(cat "$RECORD")"
  grep -F 'command Claude primary is waiting on a permission prompt' "$RECORD" >/dev/null \
    || fail "first prompt used the wrong channel or text: $(cat "$RECORD")"
  grep -F 'SECRET-COMMAND' "$RECORD" >/dev/null \
    && fail "alert included the hook payload: $(cat "$RECORD")"

  rc=0
  payload | invoke_hook "$PRIMARY" "$CASE_STATE" "$CASE_CONFIG" || rc=$?
  [ "$rc" -eq 0 ] || fail "repeat prompt must exit 0, got $rc"
  count=$(alert_count)
  [ "$count" -eq 1 ] || fail "repeat prompt sent a second alert: $(cat "$RECORD")"

  touch -t 200001010000 "$CASE_STATE/.primary-prompt-alert"/*/*
  rc=0
  payload | invoke_hook "$PRIMARY" "$CASE_STATE" "$CASE_CONFIG" || rc=$?
  [ "$rc" -eq 0 ] || fail "later identical prompt must exit 0, got $rc"
  count=$(alert_count)
  [ "$count" -eq 2 ] || fail "later identical prompt left $count alerts, want 2: $(cat "$RECORD")"

  rc=0
  payload | invoke_hook "$PRIMARY" "$CASE_STATE" "$CASE_CONFIG" || rc=$?
  [ "$rc" -eq 0 ] || fail "repeat of the later prompt must exit 0, got $rc"
  count=$(alert_count)
  [ "$count" -eq 2 ] || fail "repeat of the later prompt alerted again: $(cat "$RECORD")"
  grep -q permissionDecision "$OUT" && fail "hook printed a permission decision: $(cat "$OUT")"
  pass "an enabled file sends one wedge-alarm alert per prompt and ignores file contents"
}

test_concurrent_deliveries_of_a_later_prompt_alert_once() {
  local round i count
  prepare_case concurrent
  : > "$CASE_CONFIG/primary-prompt-alert"
  payload | invoke_hook "$PRIMARY" "$CASE_STATE" "$CASE_CONFIG" || fail "first prompt failed"
  for round in 1 2 3 4 5; do
    touch -t 200001010000 "$CASE_STATE/.primary-prompt-alert"/*/*
    : > "$RECORD"
    for i in 1 2 3 4 5 6 7 8; do
      payload | invoke_hook "$PRIMARY" "$CASE_STATE" "$CASE_CONFIG" &
    done
    wait
    count=$(alert_count)
    [ "$count" -eq 1 ] || fail "round $round: concurrent deliveries sent $count alerts, want 1"
  done
  pass "concurrent deliveries of a later identical prompt send one alert"
}

assert_silent_output() {
  local label=$1
  [ ! -s "$OUT" ] || fail "$label wrote stdout: $(cat "$OUT")"
  [ ! -s "$ERR" ] || fail "$label wrote stderr: $(cat "$ERR")"
}

test_other_callers_stay_silent() {
  local rc=0
  prepare_case others
  printf 'on\n' > "$CASE_CONFIG/primary-prompt-alert"

  payload idle_prompt | invoke_hook "$PRIMARY" "$CASE_STATE" "$CASE_CONFIG" || rc=$?
  [ "$rc" -eq 0 ] || fail "idle notification must exit 0, got $rc"
  assert_silent "idle notification"

  rc=0
  payload | invoke_hook "$PRIMARY" "$CASE_STATE" "$CASE_CONFIG" FM_TASK_ID=task-probe || rc=$?
  [ "$rc" -eq 0 ] || fail "task worker must exit 0, got $rc"
  assert_silent "task worker"

  rc=0
  payload | invoke_hook "$PRIMARY" "$CASE_STATE" "$CASE_CONFIG" GROK_HOOK_EVENT=Notification || rc=$?
  [ "$rc" -eq 0 ] || fail "grok must exit 0, got $rc"
  assert_silent "grok"

  rc=0
  payload permission_prompt ',"cursor_version":"cursor-test"' \
    | invoke_hook "$PRIMARY" "$CASE_STATE" "$CASE_CONFIG" || rc=$?
  [ "$rc" -eq 0 ] || fail "cursor payload must exit 0, got $rc"
  assert_silent "cursor payload"

  rc=0
  payload | invoke_hook "$TMP_ROOT/not-a-checkout" "$CASE_STATE" "$CASE_CONFIG" || rc=$?
  [ "$rc" -eq 0 ] || fail "non-primary root must exit 0, got $rc"
  assert_silent "non-primary root"

  printf 'mate1\n' > "$PRIMARY/.fm-secondmate-home"
  rc=0
  payload | invoke_hook "$PRIMARY" "$CASE_STATE" "$CASE_CONFIG" || rc=$?
  rm -f "$PRIMARY/.fm-secondmate-home"
  [ "$rc" -eq 0 ] || fail "secondmate home must exit 0, got $rc"
  assert_silent "secondmate home"
  pass "idle, task-worker, grok, cursor, non-primary, and secondmate calls send no alert"
}

test_alert_title_names_the_permission_prompt() {
  local fakebin="$TMP_ROOT/fakebin" args="$TMP_ROOT/herdr-args" rc=0
  prepare_case title
  : > "$CASE_CONFIG/primary-prompt-alert"
  mkdir -p "$fakebin"
  printf '#!/bin/sh\nprintf "%%s\\n" "$@" > %q\n' "$args" > "$fakebin/herdr"
  chmod +x "$fakebin/herdr"
  payload | invoke_hook "$PRIMARY" "$CASE_STATE" "$CASE_CONFIG" \
    FM_WEDGE_ALARM_EXEC= FM_WEDGE_ALARM_CHANNEL=herdr PATH="$fakebin:$PATH" || rc=$?
  [ "$rc" -eq 0 ] || fail "titled alert must exit 0, got $rc: $(cat "$ERR")"
  [ "$(sed -n 3p "$args")" = 'firstmate: primary permission prompt' ] \
    || fail "alert title does not name the permission prompt: $(cat "$args")"
  pass "the alert title names the permission prompt, not an away-mode wedge"
}

test_rex_markers_alert_the_primary_pane() {
  local rex="$TMP_ROOT/rex" bid=block:00000003-0000-7000-8000-000000000003 rc=0
  prepare_case rex
  : > "$CASE_CONFIG/primary-prompt-alert"
  make_rex_fake "$rex"
  FM_REX_FAKE_DIR="$rex/fake" "$rex/bin/rex" new primary --window main >/dev/null
  printf '{"foreground":{"pid":4242,"name":"claude"}}\n' > "$rex/fake/process/${bid#block:}.json"
  mkdir -p "$rex/dev"
  printf '#!/bin/sh\necho ttys999\n' > "$rex/bin/ps"
  chmod +x "$rex/bin/ps"
  : > "$rex/dev/ttys999"
  payload | (unset TMUX_PANE HERDR_ENV REX_SESSION FM_SUPERVISOR_BACKEND FM_SUPERVISOR_TARGET
    invoke_hook "$PRIMARY" "$CASE_STATE" "$CASE_CONFIG" \
    TERM_PROGRAM=rex REX_BLOCK="$bid" REX_BIN_DIR="$rex/bin" FM_REX_FAKE_DIR="$rex/fake" \
    FM_BACKEND_REX_DEV_DIR="$rex/dev" PATH="$rex/bin:$PATH" \
    FM_WEDGE_ALARM_EXEC= FM_WEDGE_ALARM_CHANNEL=rex) || rc=$?
  [ "$rc" -eq 0 ] || fail "rex alert must exit 0, got $rc: $(cat "$ERR")"
  grep -qF $'\033]777;notify;firstmate: primary permission prompt;Claude primary is waiting on a permission prompt\a' \
    "$rex/dev/ttys999" || fail "Rex markers sent no alert to the primary pane: $(cat "$CASE_STATE/.supervise-daemon.log" 2>/dev/null)"
  pass "Rex markers alone send the alert to the primary's Rex pane"
}

test_tracked_notification_hook_is_primary_only() {
  local project="$TMP_ROOT/tracked" ran="$TMP_ROOT/tracked/ran" command guard rc
  mkdir -p "$project/bin"
  printf '#!/bin/sh\n: > %q\n' "$ran" > "$project/bin/fm-prompt-alert.sh"
  chmod +x "$project/bin/fm-prompt-alert.sh"
  command=$(jq -er '.hooks.Notification[0].hooks[0].command' "$ROOT/.claude/settings.json") \
    || fail "tracked Notification hook could not be read"

  env -u FM_TASK_ID -u GROK_AGENT -u GROK_HOOK_EVENT CLAUDE_PROJECT_DIR="$project" \
    sh -c "$command" || fail "tracked hook failed for a primary session"
  [ -e "$ran" ] || fail "tracked hook did not run the alert for a primary session"

  for guard in FM_TASK_ID=x GROK_AGENT=x GROK_HOOK_EVENT=x; do
    rm -f "$ran"
    rc=0
    env -u FM_TASK_ID -u GROK_AGENT -u GROK_HOOK_EVENT CLAUDE_PROJECT_DIR="$project" "$guard" \
      sh -c "$command" || rc=$?
    [ "$rc" -eq 0 ] || fail "tracked hook exited $rc under $guard"
    [ ! -e "$ran" ] || fail "tracked hook ran the alert under $guard"
  done
  jq -e '.hooks.Notification[0].matcher == "permission_prompt"' "$ROOT/.claude/settings.json" >/dev/null \
    || fail "Notification matcher is not permission_prompt"
  pass "tracked Claude settings alert only on permission_prompt, and only for a primary session"
}

fm_test_run \
  test_absent_config_sends_nothing \
  test_enabled_sends_one_alert_per_prompt \
  test_concurrent_deliveries_of_a_later_prompt_alert_once \
  test_other_callers_stay_silent \
  test_alert_title_names_the_permission_prompt \
  test_rex_markers_alert_the_primary_pane \
  test_tracked_notification_hook_is_primary_only
