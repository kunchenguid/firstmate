#!/usr/bin/env bash
# fm-infinitary-note.sh: one outside program's event reaches the running app's
# Inbox with its flags and its exact words, a closed app keeps the ask in the
# home's own inbox instead of losing it, and --check reports readiness without
# asking anything.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

NOTE_SH="$ROOT/bin/fm-infinitary-note.sh"
TMP_ROOT=$(fm_test_tmproot fm-infinitary-note)
mkdir -p "$TMP_ROOT"

# A stand-in for the captain's own command: it records each argument in its own
# file, so a multi-line body is compared whole, and answers per FAKE_AXI_MODE.
# The real command refuses a crewmate's shell, so no test here may call it.
FAKEBIN=$(fm_fakebin "$TMP_ROOT")
cat >"$FAKEBIN/infinitary-axi" <<'SH'
#!/usr/bin/env bash
id=test-event
prev=''
i=0
for arg in "$@"; do
  i=$((i + 1))
  printf '%s' "$arg" >"$FAKE_AXI_CAPTURE/$i"
  [ "$prev" = --request-id ] && id=$arg
  prev=$arg
done
printf '%s\n' "$i" >"$FAKE_AXI_CAPTURE/count"
case ${FAKE_AXI_MODE:-answer} in
  answer)
    printf '{"event": "ev-1", "recorded": true, "listening": 1}\n'
    exit 0
    ;;
  duplicate)
    printf '{"event": "ev-1", "recorded": false, "duplicate": true, "listening": 1}\n'
    exit 0
    ;;
  no-rules)
    printf '{"event": "ev-1", "recorded": true, "listening": 0}\n'
    exit 0
    ;;
  garbled)
    printf 'note recorded\n'
    exit 0
    ;;
  closed)
    printf 'error: NO_CHANNEL - the app is closed\ncode: NO_CHANNEL\n'
    exit 1
    ;;
  refused)
    printf 'error: infinitary-axi is for you, never for the crew\ncode: REFUSED\n'
    exit 1
    ;;
esac
exit 1
SH
chmod +x "$FAKEBIN/infinitary-axi"

# A fixture home root whose bin/fm-inbox.sh stands in for the local lane. It
# records the words it was handed and exits per FAKE_INBOX_RC.
FIXTURE_ROOT="$TMP_ROOT/root"
mkdir -p "$FIXTURE_ROOT/bin"
cat >"$FIXTURE_ROOT/bin/fm-inbox.sh" <<'SH'
#!/usr/bin/env bash
cat >"$FAKE_INBOX_CAPTURE/body"
printf '%s\n' "$@" >"$FAKE_INBOX_CAPTURE/args"
case ${FAKE_INBOX_RC:-0} in
  0) printf '{"outcome": "created", "note_id": "n-1", "announced": 1}\n'; exit 0 ;;
  3) printf '{"outcome": "created", "note_id": "n-1", "announced": 0}\n'; exit 3 ;;
esac
printf 'error: the home inbox is not writable\n'
exit 1
SH
chmod +x "$FIXTURE_ROOT/bin/fm-inbox.sh"

HOME_DIR="$TMP_ROOT/home"
DATA_DIR="$TMP_ROOT/data"
CAPTURE="$TMP_ROOT/capture"
INBOX_CAPTURE="$TMP_ROOT/inbox-capture"
STATE_DIR="$TMP_ROOT/state"

reset_run() {
  rm -rf "$CAPTURE" "$INBOX_CAPTURE" "$STATE_DIR"
  mkdir -p "$CAPTURE" "$INBOX_CAPTURE" "$HOME_DIR" "$DATA_DIR/local-door"
  : >"$DATA_DIR/local-door/address"
  : >"$DATA_DIR/local-door/pin"
  : >"$DATA_DIR/local-door/key"
}

# The bridge under test, with the captain's command and both lanes pointed at
# fixtures, and no crewmate marker unless a case sets one.
run_note() {  # <args...>
  env -u INFINITARY_AXI_KEY \
    INFINITARY_DATA="$DATA_DIR" \
    FM_INFINITARY_AXI="$FAKEBIN/infinitary-axi" \
    FM_ROOT_OVERRIDE="$FIXTURE_ROOT" \
    FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$STATE_DIR" \
    FAKE_AXI_CAPTURE="$CAPTURE" \
    FAKE_INBOX_CAPTURE="$INBOX_CAPTURE" \
    FAKE_AXI_MODE="${FAKE_AXI_MODE:-answer}" \
    FAKE_INBOX_RC="${FAKE_INBOX_RC:-0}" \
    "$NOTE_SH" "$@" 2>&1
}

log_text() {
  cat "$STATE_DIR/infinitary-note.log" 2>/dev/null
}

test_a_note_sends_the_flags_before_the_body_with_its_exact_words() {
  local out rc=0 body
  reset_run
  body=$'Estimator request from Jared\nExact words:\n"make the total bigger"'
  out=$(run_note --source hermes-estimator --request-id est-fb-1.2 - <<<"$body") || rc=$?
  expect_code 0 "$rc" "a delivered note must exit 0"$'\n'"$out"
  assert_equals 7 "$(cat "$CAPTURE/count")" "the app must receive seven arguments: note, --json, the two flag pairs and the body"
  assert_equals note "$(cat "$CAPTURE/1")" "the first argument must be the app's note verb"
  assert_equals --json "$(cat "$CAPTURE/2")" "the app must answer with its receipt, not prose"
  assert_equals --request-id "$(cat "$CAPTURE/3")" "the request id flag must come before the body"
  assert_equals est-fb-1.2 "$(cat "$CAPTURE/4")" "the request id must reach the app, so a retry records once"
  assert_equals --source "$(cat "$CAPTURE/5")" "the source flag must come before the body"
  assert_equals hermes-estimator "$(cat "$CAPTURE/6")" "the source must name where the event came from"
  assert_equals "$body" "$(cat "$CAPTURE/7")" "the body must reach the app exactly, line breaks included"
  pass "a note sends the flags before the body with its exact words"
}

test_the_app_answer_is_reported_and_logged_as_the_infinitary_lane() {
  local out rc=0
  reset_run
  out=$(run_note --request-id est-fb-3 -- words) || rc=$?
  expect_code 0 "$rc" "a delivered note must exit 0"
  assert_equals "id ev-1 recorded yes listening 1" "$out" "the answer must name the event and how many rules received it"
  assert_contains "$(log_text)" "source=- request_id=est-fb-3 outcome=infinitary" "the log must name the lane and the request id"
  pass "the app answer is reported and logged as the infinitary lane"
}

test_json_reports_the_lane_and_the_answer() {
  local out rc=0 fields
  reset_run
  out=$(run_note --json --source hermes - <<<'words') || rc=$?
  expect_code 0 "$rc" "a delivered note must exit 0"
  fields=$(printf '%s\n' "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["outcome"], d["wake"], d["answer"].splitlines()[0])')
  assert_equals "infinitary  id ev-1 recorded yes listening 1" "$fields" "the JSON answer must name the lane, no fallback wake, and the app's receipt"
  pass "json reports the lane and the answer"
}

test_a_repeated_request_id_is_still_delivered() {
  local out rc=0
  reset_run
  out=$(FAKE_AXI_MODE=duplicate run_note -- words) || rc=$?
  expect_code 0 "$rc" "a repeat that the app answered once must not fail the caller"
  assert_contains "$out" "recorded no" "the answer must say the app already had this event"
  assert_contains "$(log_text)" "outcome=infinitary" "a repeat still counts in the app's lane"
  pass "a repeated request id is still delivered"
}

test_a_receipt_with_no_listening_rule_falls_through_to_the_home_inbox() {
  local out rc=0
  reset_run
  out=$(FAKE_AXI_MODE=no-rules run_note --json --request-id est-fb-4 - <<<'words') || rc=$?
  expect_code 0 "$rc" "a recorded event nobody hears must not be reported as delivered"
  assert_contains "$out" '"outcome": "local"' "the answer must name the fallback lane"
  assert_contains "$out" "no turned-on rule listens" "the answer must say why the app did not deliver it"
  assert_contains "$(log_text)" "outcome=local" "the log must record the fallback"
  pass "a receipt with no listening rule falls through to the home inbox"
}

test_an_answer_that_is_not_a_receipt_is_not_a_delivery() {
  local out rc=0
  reset_run
  out=$(FAKE_AXI_MODE=garbled FAKE_INBOX_RC=1 run_note -- words) || rc=$?
  expect_code 1 "$rc" "an unreadable answer must not be reported as delivered"
  assert_contains "$out" "answered without its receipt" "the failure must name what was missing"
  assert_contains "$out" "note recorded" "the failure must keep the app's own words"
  pass "an answer that is not a receipt is not a delivery"
}

test_a_closed_app_keeps_the_same_words_in_the_home_inbox() {
  local out rc=0 body
  reset_run
  body=$'Estimator request from Jared\n"bigger total"'
  out=$(FAKE_AXI_MODE=closed run_note --json --request-id est-fb-9 --source hermes - <<<"$body") || rc=$?
  expect_code 0 "$rc" "an ask saved in the home inbox must not fail"$'\n'"$out"
  assert_contains "$out" '"outcome": "local"' "the answer must name the local lane"
  assert_contains "$out" '"wake": "announced"' "the fallback must report that its wake was announced"
  assert_equals "$body" "$(cat "$INBOX_CAPTURE/body")" "the same words must reach the home inbox"
  assert_contains "$(cat "$INBOX_CAPTURE/args")" "--request-id" "the home inbox must get the same idempotency key"
  assert_contains "$(log_text)" "outcome=local" "the log must name the fallback lane"
  assert_contains "$(log_text)" "NO_CHANNEL" "the log must keep why the app took it not"
  pass "a closed app keeps the same words in the home inbox"
}

test_a_saved_fallback_with_no_wake_still_counts_as_delivered() {
  local out rc=0
  reset_run
  out=$(FAKE_AXI_MODE=refused FAKE_INBOX_RC=3 run_note --json -- words) || rc=$?
  expect_code 0 "$rc" "a note saved without its wake is still not lost"
  assert_contains "$out" '"outcome": "local"' "the answer must name the local lane"
  assert_contains "$out" '"wake": "unannounced"' "the answer must say the wake was not announced"
  pass "a saved fallback with no wake still counts as delivered"
}

test_a_note_that_lands_nowhere_exits_one_and_names_both_lanes() {
  local out rc=0
  reset_run
  out=$(FAKE_AXI_MODE=closed FAKE_INBOX_RC=1 run_note -- words) || rc=$?
  expect_code 1 "$rc" "a note that lands nowhere must fail"
  assert_contains "$out" "app: error: NO_CHANNEL" "the failure must name the app's answer"
  assert_contains "$out" "local: error: the home inbox is not writable" "the failure must name the home inbox's answer"
  assert_contains "$(log_text)" "outcome=failed" "the log must record the failed run"
  pass "a note that lands nowhere exits one and names both lanes"
}

test_check_is_ready_without_asking_the_app() {
  local out rc=0
  reset_run
  out=$(run_note --check) || rc=$?
  expect_code 0 "$rc" "a readable command and door must be ready"$'\n'"$out"
  assert_equals ready "$out" "the check must say ready"
  assert_absent "$CAPTURE/count" "the check must never ask the app"
  pass "check is ready without asking the app"
}

test_check_is_closed_when_the_door_is_unreadable_or_the_command_is_missing() {
  local out rc=0
  reset_run
  rm -f "$DATA_DIR/local-door/pin"
  out=$(run_note --check) || rc=$?
  expect_code 3 "$rc" "an unreadable door must be closed"
  assert_contains "$out" "closed: no readable pin in" "the check must name the missing door file"

  reset_run
  rc=0
  out=$(env -u INFINITARY_AXI_KEY INFINITARY_DATA="$DATA_DIR" FM_INFINITARY_AXI="$TMP_ROOT/absent" \
    FM_ROOT_OVERRIDE="$FIXTURE_ROOT" FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$STATE_DIR" \
    PATH=/usr/bin:/bin "$NOTE_SH" --check 2>&1) || rc=$?
  expect_code 3 "$rc" "a missing command must be closed"
  assert_contains "$out" "closed: no infinitary-axi command on PATH" "the check must name the missing command"
  pass "check is closed when the door is unreadable or the command is missing"
}

test_check_refuses_a_crewmate_shell_without_asking_the_app() {
  local out rc=0
  reset_run
  out=$(env INFINITARY_AXI_KEY=/tmp/task.key INFINITARY_DATA="$DATA_DIR" \
    FM_INFINITARY_AXI="$FAKEBIN/infinitary-axi" FM_ROOT_OVERRIDE="$FIXTURE_ROOT" \
    FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$STATE_DIR" FAKE_AXI_CAPTURE="$CAPTURE" \
    "$NOTE_SH" --check 2>&1) || rc=$?
  expect_code 3 "$rc" "a crewmate shell must be closed"
  assert_contains "$out" "closed: this is a crewmate shell" "the check must name the crew boundary"
  assert_absent "$CAPTURE/count" "the check must never ask the app from a crewmate shell"
  pass "check refuses a crewmate shell without asking the app"
}

test_a_malformed_request_id_or_source_exits_two_before_asking() {
  local out rc=0
  reset_run
  out=$(run_note --request-id 'two words' -- words) || rc=$?
  expect_code 2 "$rc" "a request id outside the app's rule must be a malformed ask"
  assert_contains "$out" "--request-id must be letters, digits" "the refusal must name the rule"

  rc=0
  out=$(run_note --source "has space" -- words) || rc=$?
  expect_code 2 "$rc" "a source outside the app's rule must be a malformed ask"
  assert_absent "$CAPTURE/count" "a malformed ask must reach neither lane"
  assert_absent "$STATE_DIR/infinitary-note.log" "a malformed ask must not be logged as a run"
  pass "a malformed request id or source exits two before asking"
}

test_no_words_is_a_malformed_ask() {
  local out rc=0
  reset_run
  out=$(run_note) || rc=$?
  expect_code 2 "$rc" "a note with no words must be a malformed ask"
  assert_contains "$out" "a note needs words" "the refusal must say what is missing"

  rc=0
  out=$(run_note - </dev/null) || rc=$?
  expect_code 2 "$rc" "blank stdin must be a malformed ask"
  assert_absent "$CAPTURE/count" "a malformed ask must reach neither lane"
  pass "no words is a malformed ask"
}

fm_test_run \
  test_a_note_sends_the_flags_before_the_body_with_its_exact_words \
  test_the_app_answer_is_reported_and_logged_as_the_infinitary_lane \
  test_json_reports_the_lane_and_the_answer \
  test_a_repeated_request_id_is_still_delivered \
  test_a_receipt_with_no_listening_rule_falls_through_to_the_home_inbox \
  test_an_answer_that_is_not_a_receipt_is_not_a_delivery \
  test_a_closed_app_keeps_the_same_words_in_the_home_inbox \
  test_a_saved_fallback_with_no_wake_still_counts_as_delivered \
  test_a_note_that_lands_nowhere_exits_one_and_names_both_lanes \
  test_check_is_ready_without_asking_the_app \
  test_check_is_closed_when_the_door_is_unreadable_or_the_command_is_missing \
  test_check_refuses_a_crewmate_shell_without_asking_the_app \
  test_a_malformed_request_id_or_source_exits_two_before_asking \
  test_no_words_is_a_malformed_ask
