#!/usr/bin/env bash
# fm-infinitary-note.sh: one outside program's event reaches the running app's
# Inbox with its flags and its exact words, and a closed, deaf or duplicate-only
# app keeps the ask in the home's own inbox instead of losing it.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

NOTE_SH="$ROOT/bin/fm-infinitary-note.sh"
TMP_ROOT=$(fm_test_tmproot fm-infinitary-note)
mkdir -p "$TMP_ROOT"

# A stand-in for the captain's own command: it records each argument in its own
# file, so a multi-line body is compared whole, refuses an unknown '-' argument
# before `--` as the app's parser does, and answers per FAKE_AXI_MODE.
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
for arg in "$@"; do
  case $arg in
    --) break ;;
    --json | --request-id | --source) ;;
    -*)
      printf 'error: Unknown flag: %s\n' "$arg"
      exit 2
      ;;
  esac
done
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
  unrecorded)
    printf '{"event": "ev-1", "recorded": false, "listening": 1}\n'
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
  warn)
    printf 'warning: clock stepped\n' >&2
    printf '{"event": "ev-1", "recorded": true, "listening": 1}\n'
    exit 0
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
CAPTURE="$TMP_ROOT/capture"
INBOX_CAPTURE="$TMP_ROOT/inbox-capture"
STATE_DIR="$TMP_ROOT/state"

reset_run() {
  rm -rf "$CAPTURE" "$INBOX_CAPTURE" "$STATE_DIR"
  mkdir -p "$CAPTURE" "$INBOX_CAPTURE" "$HOME_DIR"
}

# The bridge under test, with the captain's command and both lanes pointed at
# fixtures.
run_note() {  # <args...>
  env FM_INFINITARY_AXI="$FAKEBIN/infinitary-axi" \
    FM_ROOT_OVERRIDE="${NOTE_ROOT:-$FIXTURE_ROOT}" \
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

# Command substitution drops trailing newlines, so a body comparison has to put
# them back or it cannot see the bug it is there to catch.
exact_file() {  # <path>
  local raw
  raw=$(cat "$1"; printf .)
  printf '%s' "${raw%.}"
}

test_a_note_sends_the_flags_before_the_body_with_its_exact_words() {
  local out rc=0 body
  reset_run
  body=$'Estimator request from Jared\nExact words:\n"make the total bigger"'
  out=$(run_note --source hermes-estimator --request-id est-fb-1.2 - <<<"$body") || rc=$?
  expect_code 0 "$rc" "a delivered note must exit 0"$'\n'"$out"
  assert_equals 8 "$(cat "$CAPTURE/count")" "the app must receive eight arguments: note, --json, the two flag pairs, -- and the body"
  assert_equals note "$(cat "$CAPTURE/1")" "the first argument must be the app's note verb"
  assert_equals --json "$(cat "$CAPTURE/2")" "the app must answer with its receipt, not prose"
  assert_equals --request-id "$(cat "$CAPTURE/3")" "the request id flag must come before the body"
  assert_equals est-fb-1.2 "$(cat "$CAPTURE/4")" "the request id must reach the app, so a retry records once"
  assert_equals --source "$(cat "$CAPTURE/5")" "the source flag must come before the body"
  assert_equals hermes-estimator "$(cat "$CAPTURE/6")" "the source must name where the event came from"
  assert_equals -- "$(cat "$CAPTURE/7")" "the options must end before the body"
  assert_equals "$body" "$(exact_file "$CAPTURE/8")" "the body must reach the app exactly, line breaks included"
  pass "a note sends the flags before the body with its exact words"
}

test_a_body_that_starts_with_a_dash_reaches_the_app() {
  local out rc=0 body
  reset_run
  body=$'- make the total bigger\n- add tax'
  out=$(run_note - <<<"$body") || rc=$?
  expect_code 0 "$rc" "a bulleted post from stdin must be delivered"
  assert_equals "id ev-1 recorded yes listening 1" "$out" "the app must take a body that starts with a dash"
  out=$(run_note "$body") || rc=$?
  assert_equals "id ev-1 recorded yes listening 1" "$out" "the same body as an argument must be delivered"
  assert_equals "$body" "$(exact_file "$CAPTURE/4")" "the dash body must reach the app exactly"
  pass "a body that starts with a dash reaches the app"
}

test_the_app_answer_is_reported_and_logged_as_the_infinitary_lane() {
  local out rc=0
  reset_run
  out=$(run_note --request-id est-fb-3 -- words) || rc=$?
  expect_code 0 "$rc" "a delivered note must exit 0"
  assert_equals "id ev-1 recorded yes listening 1" "$out" "the answer must name the event and how many rules listen"
  assert_contains "$(log_text)" "source=- request_id=est-fb-3 outcome=infinitary" "the log must name the lane and the request id"
  pass "the app answer is reported and logged as the infinitary lane"
}

test_json_reports_the_lane_and_the_answer() {
  local out rc=0 fields
  reset_run
  out=$(run_note --json --source hermes - <<<'words') || rc=$?
  expect_code 0 "$rc" "a delivered note must exit 0"
  fields=$(printf '%s\n' "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["outcome"], d["lane"], d["wake"], d["answer"].splitlines()[0])')
  assert_equals "infinitary infinitary  id ev-1 recorded yes listening 1" "$fields" "the JSON answer must name the lane, no fallback wake, and the app's receipt"
  pass "json reports the lane and the answer"
}

json_outcome() {  # <json>: outcome, lane and wake
  printf '%s\n' "$1" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["outcome"], d["lane"], d["wake"])'
}

test_a_duplicate_of_a_heard_delivery_stays_on_the_app_lane() {
  local out rc=0
  reset_run
  run_note --request-id est-fb-2 -- words >/dev/null || fail "the first delivery must succeed"
  out=$(FAKE_AXI_MODE=duplicate run_note --request-id est-fb-2 -- words) || rc=$?
  expect_code 0 "$rc" "a retry of a heard delivery must not fail the caller"
  assert_equals "duplicate: lane infinitary: id ev-1 recorded no listening 1" "$out" "the retry must stay on the app's lane"
  out=$(FAKE_AXI_MODE=duplicate run_note --json --request-id est-fb-2 -- words) || rc=$?
  assert_equals "duplicate infinitary " "$(json_outcome "$out")" "the caller must be told to stop"
  assert_absent "$INBOX_CAPTURE/body" "a heard event must not be copied to the home inbox"
  pass "a duplicate of a heard delivery stays on the app lane"
}

test_a_duplicate_of_an_unheard_delivery_falls_back_to_the_home_inbox() {
  local out rc=0
  reset_run
  run_note --request-id other-id -- words >/dev/null || fail "an unrelated delivery must succeed"
  FAKE_AXI_MODE=no-rules run_note --request-id est-fb-5 -- words >/dev/null || fail "the fallback must succeed"
  rm -f "$INBOX_CAPTURE/body"
  out=$(FAKE_AXI_MODE=duplicate run_note --json --request-id est-fb-5 -- words) || rc=$?
  expect_code 0 "$rc" "a retry saved in the home inbox must not fail"
  assert_equals "duplicate local announced" "$(json_outcome "$out")" \
    "a duplicate nobody heard must be terminal on the local lane"
  assert_present "$INBOX_CAPTURE/body" "the retry must reach the home inbox"
  out=$(FAKE_AXI_MODE=duplicate run_note --request-id est-fb-5 -- words) || rc=$?
  assert_contains "$out" "duplicate: lane local: saved to the home inbox" \
    "a local duplicate must never count as an earlier app delivery"
  rc=0
  out=$(FAKE_AXI_MODE=duplicate FAKE_INBOX_RC=1 run_note --json --request-id est-fb-5 -- words) || rc=$?
  expect_code 1 "$rc" "a duplicate that cannot be saved must not look finished"
  assert_equals "failed  " "$(json_outcome "$out")" "an unsaved duplicate must stay retryable"
  pass "a duplicate of an unheard delivery falls back to the home inbox"
}

test_a_duplicate_saved_with_no_wake_stays_retryable() {
  local out rc=0
  reset_run
  out=$(FAKE_AXI_MODE=duplicate FAKE_INBOX_RC=3 run_note --json --request-id est-fb-6 -- words) || rc=$?
  expect_code 0 "$rc" "a duplicate saved without its wake is still not lost"
  assert_equals "local local unannounced" "$(json_outcome "$out")" \
    "a duplicate that woke nobody must not tell the caller to stop"
  assert_contains "$out" "duplicate" "the reason must still say the app had the event"
  out=$(FAKE_AXI_MODE=duplicate FAKE_INBOX_RC=3 run_note --request-id est-fb-6 -- words) || rc=$?
  assert_equals "local: saved" "${out%% to the home inbox*}" "the plain answer must not report a terminal duplicate"
  pass "a duplicate saved with no wake stays retryable"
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
  rc=0
  out=$(FAKE_AXI_MODE=unrecorded run_note --json -- words) || rc=$?
  assert_equals "local local announced" "$(json_outcome "$out")" \
    "an unrecorded answer that is no duplicate must stay retryable"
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
  assert_equals $'[from hermes, not the captain]\n\n'"$body" "$(cat "$INBOX_CAPTURE/body")" \
    "the home inbox must get the origin line, then the same words"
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
  assert_equals $'[from unknown source, not the captain]\n\nwords' "$(cat "$INBOX_CAPTURE/body")" \
    "words with no source must still be marked as not the captain's"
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

test_request_ids_follow_the_home_inbox_rule() {
  local out rc id long
  long=$(printf '%0129d' 0)
  reset_run
  for id in slack/C01/123 +x a@b .x "$long" ''; do
    rc=0
    env FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$STATE_DIR" \
      "$ROOT/bin/fm-inbox.sh" note --request-id "$id" -- words >/dev/null 2>&1 || rc=$?
    expect_code 1 "$rc" "the real home inbox must refuse request id '$id'"
    rc=0
    out=$(run_note --request-id "$id" -- words) || rc=$?
    expect_code 2 "$rc" "request id '$id' has no fallback, so it must be a malformed ask"
  done
  assert_absent "$CAPTURE/count" "a refused id must not reach the app"

  rc=0
  id=est-fb_1.2:3
  out=$(FAKE_AXI_MODE=closed NOTE_ROOT="$ROOT" run_note --json --request-id "$id" -- words) || rc=$?
  expect_code 0 "$rc" "an accepted id must be saved by the real home inbox"$'\n'"$out"
  assert_contains "$out" '"outcome": "local"' "the real home inbox must take the accepted id"
  pass "request ids follow the home inbox rule"
}

test_trailing_newlines_reach_the_app() {
  local out rc=0 body got
  reset_run
  body=$'keep the blank lines\n\n'
  out=$(printf '%s' "$body" | run_note --request-id est-fb-nl --source hermes -) || rc=$?
  expect_code 0 "$rc" "a body that ends with blank lines must be delivered"$'\n'"$out"
  got=$(cat "$CAPTURE/8"; printf .)
  got=${got%.}
  assert_equals "$body" "$got" "trailing newlines must reach the app unchanged"
  pass "trailing newlines reach the app"
}

test_a_heard_delivery_stays_heard_after_the_log_is_removed() {
  local out rc=0
  reset_run
  run_note --request-id est-fb-2 -- words >/dev/null || fail "the first delivery must succeed"
  assert_present "$STATE_DIR/infinitary-note-delivered/est-fb-2" "a heard delivery must keep its own record"
  rm -f "$STATE_DIR/infinitary-note.log"
  out=$(FAKE_AXI_MODE=duplicate run_note --json --request-id est-fb-2 -- words) || rc=$?
  expect_code 0 "$rc" "a retry must not fail after the log is gone"
  assert_equals "duplicate infinitary " "$(json_outcome "$out")" "the durable record, not the log, must keep the retry on the app lane"
  assert_absent "$INBOX_CAPTURE/body" "an already heard event must not be copied to the home inbox"
  pass "a heard delivery stays heard after the log is removed"
}

test_a_warning_on_stderr_does_not_copy_the_event() {
  local out rc=0
  reset_run
  out=$(FAKE_AXI_MODE=warn run_note --json --request-id est-fb-7 -- words) || rc=$?
  expect_code 0 "$rc" "a warning beside a receipt must not fail the caller"$'\n'"$out"
  assert_equals "infinitary infinitary " "$(json_outcome "$out")" "stderr must not turn a receipt into a fallback"
  assert_absent "$INBOX_CAPTURE/body" "a recorded event must not be copied because of a warning"
  pass "a warning on stderr does not copy the event"
}

test_a_known_duplicate_stays_terminal_when_its_record_cannot_be_rewritten() {
  local out rc=0
  reset_run
  run_note --request-id est-fb-8 -- words >/dev/null || fail "the first delivery must succeed"
  chmod a-w "$STATE_DIR/infinitary-note-delivered"
  out=$(FAKE_AXI_MODE=duplicate run_note --json --request-id est-fb-8 -- words) || rc=$?
  chmod u+w "$STATE_DIR/infinitary-note-delivered"
  expect_code 0 "$rc" "a known duplicate must stay terminal when its record cannot be rewritten"$'\n'"$out"
  assert_equals "duplicate infinitary " "$(json_outcome "$out")" "an existing record must not be rewritten to prove a duplicate"
  pass "a known duplicate stays terminal when its record cannot be rewritten"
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
  test_a_body_that_starts_with_a_dash_reaches_the_app \
  test_the_app_answer_is_reported_and_logged_as_the_infinitary_lane \
  test_json_reports_the_lane_and_the_answer \
  test_a_duplicate_of_a_heard_delivery_stays_on_the_app_lane \
  test_a_duplicate_of_an_unheard_delivery_falls_back_to_the_home_inbox \
  test_a_duplicate_saved_with_no_wake_stays_retryable \
  test_a_receipt_with_no_listening_rule_falls_through_to_the_home_inbox \
  test_an_answer_that_is_not_a_receipt_is_not_a_delivery \
  test_a_closed_app_keeps_the_same_words_in_the_home_inbox \
  test_a_saved_fallback_with_no_wake_still_counts_as_delivered \
  test_a_note_that_lands_nowhere_exits_one_and_names_both_lanes \
  test_a_malformed_request_id_or_source_exits_two_before_asking \
  test_request_ids_follow_the_home_inbox_rule \
  test_trailing_newlines_reach_the_app \
  test_a_heard_delivery_stays_heard_after_the_log_is_removed \
  test_a_warning_on_stderr_does_not_copy_the_event \
  test_a_known_duplicate_stays_terminal_when_its_record_cannot_be_rewritten \
  test_no_words_is_a_malformed_ask
