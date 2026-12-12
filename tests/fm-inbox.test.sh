#!/usr/bin/env bash
# tests/fm-inbox.test.sh - captain inbox capture, receipts, replies, readiness.
#
# Covers the durable order contract: request-id idempotency, the crash window
# between save and announce, saved-but-unannounced repair, the unknown
# announced state of notes that predate the marker, bounded receipts JSON with
# omission disclosure, the reply cursor's strict order, and the readiness
# projection's model-aware verdict and unknown path. Human note/list/drain
# behaviour stays unchanged when the new flags are omitted.
set -euo pipefail

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-inbox)
INBOX_BIN="$ROOT/bin/fm-inbox.sh"
LOCK_BIN="$ROOT/bin/fm-lock.sh"

make_home() {
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/data" "$home/config"
  printf '%s\n' "$home"
}

run_inbox() {
  local home=$1
  shift
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$INBOX_BIN" "$@"
}

run_lock() {
  local home=$1
  shift
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$LOCK_BIN" "$@"
}

json_get() {
  python3 -c 'import json,sys
v=json.load(sys.stdin)
for k in sys.argv[1:]:
    if isinstance(v, list) and k.lstrip("-").isdigit():
        v=v[int(k)]
    else:
        v=v[k]
print(v)' "$@"
}

count_notes() {
  find "$1/state/inbox" -maxdepth 1 -name '*.note' 2>/dev/null | wc -l | tr -d ' '
}

count_wakes() {
  if [ -f "$1/state/.wake-queue" ]; then
    grep -c 'inbox:' "$1/state/.wake-queue" || true
  else
    printf '0\n'
  fi
}

# --- human note path is unchanged without the new flags ---------------------

home=$(make_home human)
out=$(run_inbox "$home" note "hello from the terminal") \
  || fail "plain note should succeed"
assert_contains "$out" "queued " "plain note should print queued <id>"
assert_contains "$out" "firstmate will pick this up at its next check." \
  "plain note should keep its human announcement line"
assert_equals "1" "$(count_notes "$home")" "plain note should write one record"
assert_equals "1" "$(count_wakes "$home")" "plain note should append one wake"
list_out=$(run_inbox "$home" list) || fail "list should succeed"
assert_contains "$list_out" "hello from the terminal" "list should show the body"
pass "plain note, list, and wake stay on the historical human path"

# A saved note whose wake fails still exits 1 for callers that omit the new flags.
isolated="$TMP_ROOT/isolated"
mkdir -p "$isolated/bin"
cp "$INBOX_BIN" "$isolated/bin/fm-inbox.sh"
chmod +x "$isolated/bin/fm-inbox.sh"
home=$(make_home human-wake-fail)
set +e
fail_out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
  "$isolated/bin/fm-inbox.sh" note "saved but not announced" 2>&1)
fail_code=$?
set -e
expect_code 1 "$fail_code" "plain note still exits 1 when announcement fails"
assert_equals "1" "$(count_notes "$home")" \
  "plain note is saved even when announcement fails"
assert_contains "$fail_out" "queued " "plain note still prints queued before the failure"
assert_contains "$fail_out" "NOT woken" "plain note still reports the wake failure"
pass "plain note keeps exit 1 for a saved-but-unannounced failure"

# --- duplicate request id returns the original identity ---------------------

home=$(make_home idempotent)
body=$'line one\nline two\n'
first=$(printf '%s' "$body" | run_inbox "$home" note --request-id req-1 --json -) \
  || fail "first request-id note should succeed"
first_id=$(printf '%s' "$first" | json_get id)
assert_equals "created" "$(printf '%s' "$first" | json_get outcome)" \
  "first submission is created"
assert_equals "True" "$(printf '%s' "$first" | json_get saved)" \
  "first submission is saved"
assert_equals "True" "$(printf '%s' "$first" | json_get announced)" \
  "first submission is announced"
assert_equals "req-1" "$(printf '%s' "$first" | json_get request_id)" \
  "receipt carries the request id"

second=$(printf '%s' "$body" | run_inbox "$home" note --request-id req-1 --json -) \
  || fail "replay of the same request id should succeed"
assert_equals "replay" "$(printf '%s' "$second" | json_get outcome)" \
  "repeat request id is a replay, not a second create"
assert_equals "$first_id" "$(printf '%s' "$second" | json_get id)" \
  "replay returns the original note id"
assert_equals "1" "$(count_notes "$home")" \
  "the same request id must not create a second note"
assert_equals "1" "$(count_wakes "$home")" \
  "replay of an already-announced note must not append a second wake"
replay_human=$(run_inbox "$home" note --request-id req-1 "line one") \
  || fail "human replay should succeed"
assert_contains "$replay_human" "replay $first_id" \
  "human replay is distinguishable from queued"
assert_equals "1" "$(count_notes "$home")" "human replay still does not duplicate"
pass "the same request id returns the original note as a distinguishable replay"

# --- crash window: reservation exists, note not yet published ---------------

home=$(make_home crash-reserve)
mkdir -p "$home/state/inbox/.requests"
crash_id="1700000000-crashwin"
printf '%s\n' "$crash_id" > "$home/state/inbox/.requests/crash-rid"
assert_absent "$home/state/inbox/$crash_id.note" \
  "fixture starts with a reservation and no published note"
crash_out=$(run_inbox "$home" note --request-id crash-rid --json "recover me") \
  || fail "retry after a reservation-only crash should complete the original note"
assert_equals "replay" "$(printf '%s' "$crash_out" | json_get outcome)" \
  "completing a reserved request id is a replay of that request"
assert_equals "$crash_id" "$(printf '%s' "$crash_out" | json_get id)" \
  "the reserved note id is reused"
assert_present "$home/state/inbox/$crash_id.note" \
  "the retry publishes the reserved note rather than minting a new id"
assert_equals "1" "$(count_notes "$home")" \
  "crash-window retry leaves exactly one note"
assert_grep "recover me" "$home/state/inbox/$crash_id.note" \
  "the completed note carries the caller's body"
pass "a crash between recording the request id and publishing the note reuses the original id"

# --- saved-but-unannounced, then repair without a second note ---------------

home=$(make_home announce-fail)
set +e
saved_out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
  "$isolated/bin/fm-inbox.sh" note --request-id repair-1 --json "please announce" 2>/dev/null)
saved_code=$?
set -e
expect_code 3 "$saved_code" "request-id note exits 3 when saved but not announced"
assert_equals "created" "$(printf '%s' "$saved_out" | json_get outcome)" \
  "first isolated submit is created"
assert_equals "True" "$(printf '%s' "$saved_out" | json_get saved)" \
  "isolated submit saved the note"
assert_equals "False" "$(printf '%s' "$saved_out" | json_get announced)" \
  "isolated submit could not announce"
saved_id=$(printf '%s' "$saved_out" | json_get id)
assert_equals "1" "$(count_notes "$home")" "isolated submit wrote one note"
assert_equals "0" "$(count_wakes "$home")" "isolated submit wrote no wake"

set +e
replay_fail=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
  "$isolated/bin/fm-inbox.sh" note --request-id repair-1 --json "please announce" 2>/dev/null)
replay_fail_code=$?
set -e
expect_code 3 "$replay_fail_code" "replay while still unannounced also exits 3"
assert_equals "replay" "$(printf '%s' "$replay_fail" | json_get outcome)" \
  "retry with the same request id is a replay"
assert_equals "$saved_id" "$(printf '%s' "$replay_fail" | json_get id)" \
  "unannounced retry keeps the original id"
assert_equals "1" "$(count_notes "$home")" \
  "unannounced retry must not create a second note"

repair=$(run_inbox "$home" note --request-id repair-1 --json "please announce") \
  || fail "replay with a working announcer should repair the wake"
assert_equals "replay" "$(printf '%s' "$repair" | json_get outcome)" \
  "repair is still a replay"
assert_equals "True" "$(printf '%s' "$repair" | json_get announced)" \
  "repair announces the existing note"
assert_equals "$saved_id" "$(printf '%s' "$repair" | json_get id)" \
  "repair keeps the original id"
assert_equals "1" "$(count_notes "$home")" "repair does not create a second note"
assert_equals "1" "$(count_wakes "$home")" "repair appends exactly one wake"

already=$(run_inbox "$home" announce --json "$saved_id") \
  || fail "announce of an already-announced note should succeed"
assert_equals "replay" "$(printf '%s' "$already" | json_get outcome)" \
  "second announce is already-announced"
assert_equals "1" "$(count_wakes "$home")" \
  "already-announced must not append another wake"
home=$(make_home announce-repair)
set +e
unannounced=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
  "$isolated/bin/fm-inbox.sh" note --request-id repair-2 --json "announce me" 2>/dev/null)
set -e
unannounced_id=$(printf '%s' "$unannounced" | json_get id)
assert_equals "0" "$(count_wakes "$home")" "the isolated submit wrote no wake"
repaired=$(run_inbox "$home" announce "$unannounced_id") \
  || fail "announce should repair a note this version saved but could not announce"
assert_contains "$repaired" "announced $unannounced_id" "the repair reports the announcement"
assert_equals "1" "$(count_wakes "$home")" "repairing appends exactly one wake"
pass "saved-but-unannounced notes are repairable without creating a second note"

# A note firstmate already acknowledged needs no wake, so neither the repair
# path nor a request-id replay appends one.
home=$(make_home announce-acked)
set +e
acked=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
  "$isolated/bin/fm-inbox.sh" note --request-id acked-1 --json "drained before repair" 2>/dev/null)
set -e
acked_id=$(printf '%s' "$acked" | json_get id)
run_inbox "$home" drain --ack "$acked_id" >/dev/null || fail "drain --ack failed"
acked_repair=$(run_inbox "$home" announce --json "$acked_id") \
  || fail "announce of an acknowledged note should succeed without waking"
assert_equals "True" "$(printf '%s' "$acked_repair" | json_get acknowledged)" \
  "announce reports the note as already acknowledged"
assert_equals "False" "$(printf '%s' "$acked_repair" | json_get announced)" \
  "announce does not claim a wake it never appended"
acked_human=$(run_inbox "$home" announce "$acked_id") \
  || fail "human announce of an acknowledged note should succeed"
assert_contains "$acked_human" "already-acknowledged $acked_id" \
  "human announce names the acknowledgement"
acked_replay=$(run_inbox "$home" note --request-id acked-1 --json "drained before repair") \
  || fail "replay of an acknowledged note should exit 0"
assert_equals "replay" "$(printf '%s' "$acked_replay" | json_get outcome)" \
  "retry of an acknowledged note is a replay"
assert_equals "True" "$(printf '%s' "$acked_replay" | json_get acknowledged)" \
  "replay reports the note as already acknowledged"
assert_equals "0" "$(count_wakes "$home")" \
  "an acknowledged note never gets a repair wake"
pass "repair and replay do not wake firstmate for an already-acknowledged note"

# --- bounded receipts JSON, omission disclosure, reply cursor ---------------

json_len() {  # <key>
  python3 -c 'import json,sys; print(len(json.load(sys.stdin)[sys.argv[1]]))' "$1"
}

home=$(make_home receipts)
ids=""
i=0
while [ "$i" -lt 21 ]; do
  ids="$ids $(run_inbox "$home" note --request-id "bulk-$i" "bulk body $i" \
    | sed -n 's/^queued //p')"
  i=$((i + 1))
done

receipts=$(run_inbox "$home" receipts) || fail "receipts should succeed"
assert_equals "fm-inbox-receipts.v1" "$(printf '%s' "$receipts" | json_get schema)" \
  "receipts use the receipts schema"
assert_equals "20" "$(printf '%s' "$receipts" | json_len pending)" \
  "pending list is bounded without a reveal flag"
assert_contains "$receipts" "pending notes omitted by bound: 1" \
  "receipts disclose how many pending notes they omitted"
assert_contains "$receipts" "pass --all-pending" \
  "omission names the flag that reveals pending notes"
assert_contains "$receipts" '"acknowledged":false' "pending notes are not acknowledged"

all_receipts=$(run_inbox "$home" receipts --all-pending) \
  || fail "unbounded receipts should succeed"
assert_equals "21" "$(printf '%s' "$all_receipts" | json_len pending)" \
  "--all-pending reveals every pending note"
assert_equals "[]" "$(printf '%s' "$all_receipts" | python3 -c 'import json,sys; print(json.load(sys.stdin)["omitted"])')" \
  "revealing every row leaves omitted empty"

# shellcheck disable=SC2086 # deliberate word splitting: one id per --ack arg.
run_inbox "$home" drain --ack $ids >/dev/null || fail "drain --ack of the bulk notes failed"
handled_receipts=$(run_inbox "$home" receipts) || fail "receipts after drain should succeed"
assert_equals "20" "$(printf '%s' "$handled_receipts" | json_len handled)" \
  "handled list is bounded without a reveal flag"
assert_contains "$handled_receipts" "handled notes omitted by bound: 1" \
  "receipts disclose how many handled notes they omitted"
assert_contains "$handled_receipts" "pass --all-handled" \
  "omission names the flag that reveals handled notes"
assert_equals "21" "$(run_inbox "$home" receipts --all-handled | json_len handled)" \
  "--all-handled reveals every handled note"
assert_contains "$handled_receipts" '"acknowledged":true' "handled notes are acknowledged"
pass "receipts JSON is bounded by fixed bounds and discloses what it omitted"

# A note written before this home tracked announcement markers already appended
# its own wake, and nothing proves that, so receipts say unknown rather than
# false and the repair path refuses it instead of appending a second wake.
home=$(make_home preexisting)
run_inbox "$home" note "establish the inbox" >/dev/null || fail "seed note failed"
legacy="1700000000-legacy"
printf 'id=%s\nat=2026-01-01T00:00:00Z\nsource=text\n--\nfrom before the marker\n' \
  "$legacy" > "$home/state/inbox/$legacy.note"
legacy_announced=$(run_inbox "$home" receipts --all-pending | python3 -c 'import json,sys
rows={r["id"]: r["announced"] for r in json.load(sys.stdin)["pending"]}
print(json.dumps(rows[sys.argv[1]]))' "$legacy")
assert_equals "null" "$legacy_announced" \
  "a note that predates the marker reports announced as unknown, not false"
fresh_announced=$(run_inbox "$home" receipts --all-pending | python3 -c 'import json,sys
print(json.dumps([r["announced"] for r in json.load(sys.stdin)["pending"] if r["id"] != sys.argv[1]]))' "$legacy")
assert_equals "[true]" "$fresh_announced" \
  "a note this version wrote still reports a definite announced state"
before_wakes=$(count_wakes "$home")
set +e
legacy_out=$(run_inbox "$home" announce "$legacy" 2>&1)
legacy_code=$?
set -e
expect_code 1 "$legacy_code" "announcing a note with an unknown announced state is refused"
assert_contains "$legacy_out" "UNKNOWN" "the refusal says the announced state is unknown"
assert_equals "$before_wakes" "$(count_wakes "$home")" \
  "the refused repair must not append a second wake"
pass "notes that predate the announcement marker are unknown, not re-announced"

# Reply cursor: replies recorded within the same second are both readable, in
# recording order, even when the later note id sorts below the earlier one.
home=$(make_home cursor)
mkdir -p "$home/state/inbox"
later="1700000000-aaaaaa"
earlier="1700000000-zzzzzz"
for nid in "$earlier" "$later"; do
  printf 'id=%s\nat=2026-01-01T00:00:00Z\nsource=text\nannounce_marker=1\n--\norder %s\n' \
    "$nid" "$nid" > "$home/state/inbox/$nid.note"
done
run_inbox "$home" reply "$earlier" "answer one" >/dev/null || fail "first reply failed"
run_inbox "$home" reply "$later" "answer two" >/dev/null || fail "second reply failed"
replies=$(run_inbox "$home" receipts --all-replies) || fail "receipts with replies should succeed"
assert_equals "2" "$(printf '%s' "$replies" | json_len replies)" \
  "both replies appear without a cursor"
order=$(printf '%s' "$replies" | python3 -c 'import json,sys
print(" ".join(r["id"] for r in json.load(sys.stdin)["replies"]))')
assert_equals "$earlier $later" "$order" "replies are ordered by when they were recorded"
first_cursor=$(printf '%s' "$replies" | python3 -c 'import json,sys
print(json.load(sys.stdin)["replies"][0]["cursor"])')
after=$(run_inbox "$home" receipts --all-replies --after "$first_cursor") \
  || fail "receipts --after should succeed"
assert_equals "1" "$(printf '%s' "$after" | json_len replies)" \
  "--after returns only replies recorded later"
after_id=$(printf '%s' "$after" | python3 -c 'import json,sys; print(json.load(sys.stdin)["replies"][0]["id"])')
assert_equals "$later" "$after_id" \
  "a same-second reply recorded after the cursor is still delivered"

set +e
conflict=$(run_inbox "$home" reply "$earlier" "answer one" 2>&1)
conflict_code=$?
set -e
expect_code 1 "$conflict_code" "a second reply for the same note is refused"
assert_contains "$conflict" "already recorded" "the refusal names the existing record"
pass "the reply channel is durable and its cursor is a strict order"

# A lost sequence counter must not move the cursor backwards: the next reply
# still sorts after every reply a client has already read.
lost_cursor=$(printf '%s' "$replies" | python3 -c 'import json,sys
print(json.load(sys.stdin)["reply_cursor"])')
rm -f "$home/state/inbox/.replies/.seq"
third="1700000000-mmmmmm"
printf 'id=%s\nat=2026-01-01T00:00:00Z\nsource=text\nannounce_marker=1\n--\norder three\n' \
  "$third" > "$home/state/inbox/$third.note"
run_inbox "$home" reply "$third" "answer three" >/dev/null || fail "third reply failed"
after_lost=$(run_inbox "$home" receipts --after "$lost_cursor") \
  || fail "receipts after a lost counter should succeed"
assert_equals "$third" "$(printf '%s' "$after_lost" | json_get replies 0 id)" \
  "a reply recorded after the counter was lost is still after the client cursor"
pass "the reply cursor never goes backwards when the sequence counter is lost"

# A reply without a valid sequence is malformed: it gets no invented position
# and receipts say so instead of silently ordering it.
home=$(make_home malformed-reply)
mkdir -p "$home/state/inbox/.replies"
bad="1700000000-badseq"
printf 'id=%s\nat=2026-01-01T00:00:00Z\nsource=text\nannounce_marker=1\n--\norder\n' \
  "$bad" > "$home/state/inbox/$bad.note"
printf 'id=%s\nat=2026-01-01T00:00:00Z\n--\nno sequence here\n' \
  "$bad" >"$home/state/inbox/.replies/$bad"
malformed=$(run_inbox "$home" receipts) || fail "receipts with a malformed reply should succeed"
assert_equals "0" "$(printf '%s' "$malformed" | json_len replies)" \
  "a reply without a sequence is not placed in the reply stream"
assert_contains "$malformed" "malformed replies without a valid sequence: 1 ($bad)" \
  "receipts name the malformed reply"
pass "a reply without a valid sequence is reported as malformed"

# One undecodable note must not fail the whole receipts view.
home=$(make_home non-utf8)
run_inbox "$home" note "readable note" >/dev/null || fail "seed note failed"
printf 'id=1700000000-binary\nat=2026-01-01T00:00:00Z\nsource=text\n--\n\377\376 bytes\n' \
  > "$home/state/inbox/1700000000-binary.note"
binary=$(run_inbox "$home" receipts) || fail "receipts must survive a non-UTF-8 note"
assert_equals "2" "$(printf '%s' "$binary" | json_len pending)" \
  "the undecodable note and the readable note are both listed"
pass "a non-UTF-8 note does not break the receipts view"

# --- readiness projection, including unknown -------------------------------

home=$(make_home ready-free)
ready=$(run_inbox "$home" ready) || fail "ready should succeed with no lock"
assert_equals "fm-primary-ready.v1" "$(printf '%s' "$ready" | json_get schema)" \
  "ready uses the readiness schema"
assert_equals "free" "$(printf '%s' "$ready" | python3 -c 'import json,sys; print(json.load(sys.stdin)["lock"]["state"])')" \
  "no lock file is free, not live"
assert_equals "False" "$(printf '%s' "$ready" | python3 -c 'import json,sys; print(json.load(sys.stdin)["can_receive"])')" \
  "a free lock cannot receive work"
assert_equals "present" "$(printf '%s' "$ready" | python3 -c 'import json,sys; print(json.load(sys.stdin)["posture"]["state"])')" \
  "no away flag is present posture"

# A live non-harness pid in the lock file must not be treated as a live primary.
home=$(make_home ready-unknown)
printf '%s\n' "$$" > "$home/state/.lock"
ready=$(run_inbox "$home" ready) || fail "ready should succeed for an unclassified pid"
lock_state=$(printf '%s' "$ready" | python3 -c 'import json,sys; print(json.load(sys.stdin)["lock"]["state"])')
assert_equals "unknown" "$lock_state" \
  "a live process that is not a verified harness is unknown, not held"
live=$(printf '%s' "$ready" | python3 -c 'import json,sys; print(json.load(sys.stdin)["lock"]["live_harness"])')
assert_equals "False" "$live" "a bash test pid is not a live harness"
can=$(printf '%s' "$ready" | python3 -c 'import json,sys; print(json.load(sys.stdin)["can_receive"])')
[ "$can" = "False" ] || [ "$can" = "unknown" ] \
  || fail "unknown lock must not claim can_receive true (got $can)"

human_lock=$(run_lock "$home" status) || fail "lock status should succeed"
assert_contains "$human_lock" "stale (pid $$ dead or not a harness)" \
  "human lock status keeps its historical stale wording"

# Dead pid is stale, not held.
home=$(make_home ready-stale)
printf '%s\n' "999999" > "$home/state/.lock"
ready=$(run_inbox "$home" ready) || fail "ready should succeed for a dead pid"
assert_equals "stale" "$(printf '%s' "$ready" | python3 -c 'import json,sys; print(json.load(sys.stdin)["lock"]["state"])')" \
  "a dead recorded pid is stale"
assert_equals "False" "$(printf '%s' "$ready" | python3 -c 'import json,sys; print(json.load(sys.stdin)["can_receive"])')" \
  "a stale lock cannot receive work"

# Existence of a pane-like leftover must not become liveness: unreadable lock.
home=$(make_home ready-unreadable)
mkdir -p "$home/state/.lock"
ready=$(run_inbox "$home" ready) || fail "ready should succeed for a directory lock"
assert_equals "unreadable" "$(printf '%s' "$ready" | python3 -c 'import json,sys; print(json.load(sys.stdin)["lock"]["state"])')" \
  "a non-file lock is unreadable rather than held"
# A Claude primary mid-turn runs no watcher process - its watcher is armed at
# turn end - so the model-aware supervision verdict, not the pid-strict watcher
# check, owns whether the wake will be drained.
home=$(make_home ready-midturn)
touch "$home/state/.last-watcher-beat"
midturn=$(FM_SUPERVISION_MODEL=autoarm run_inbox "$home" ready) \
  || fail "ready should succeed for a mid-turn autoarm primary"
assert_equals "healthy" "$(printf '%s' "$midturn" | json_get wake_consumer state)" \
  "a mid-turn autoarm primary with a fresh beacon has a healthy wake consumer"

# A home that never ran a watcher has no observation, so it reports no age
# rather than the missing-path sentinel. With no lock holder the model is
# unknown for this home, which is the honest caller path.
home=$(make_home ready-no-beacon)
nobeat=$(run_inbox "$home" ready) || fail "ready should succeed with no beacon"
assert_equals "supervision-model-unknown-for-home" \
  "$(printf '%s' "$nobeat" | json_get wake_consumer reason)" \
  "no lock holder means the home's supervision model is unknown"
assert_equals "None" "$(printf '%s' "$nobeat" | json_get wake_consumer beacon_age_seconds)" \
  "a beacon that does not exist has no age"

# The intended caller (HTTP backend, ssh host fm-inbox.sh ready) does not set
# FM_SUPERVISION_MODEL. A live non-harness lock pid must not invent a model
# from the caller's own process tree.
home=$(make_home ready-no-override)
printf '%s\n' "$$" > "$home/state/.lock"
touch "$home/state/.last-watcher-beat"
no_override=$(run_inbox "$home" ready) || fail "ready should succeed with no model override"
assert_equals "unknown" "$(printf '%s' "$no_override" | json_get wake_consumer state)" \
  "without a lock-holder harness, wake-consumer is unknown"
assert_equals "supervision-model-unknown-for-home" \
  "$(printf '%s' "$no_override" | json_get wake_consumer reason)" \
  "the unknown reason names that the model could not be determined for this home"
can=$(printf '%s' "$no_override" | json_get can_receive)
assert_equals "unknown" "$can" "unknown lock plus unknown consumer is not can_receive true"

# A live lock holder whose ancestry names a known harness, plus a fresh
# beacon, is the yes path: the inspected home can receive work.
home=$(make_home ready-holder)
# A process whose ps comm is the harness name, so lock inspect and
# fm-harness.sh ancestry both classify it without PATH tricks.
perl -e '$0="claude"; sleep 60' &
holder_pid=$!
# Give ps a moment to report the renamed comm.
sleep 0.2
kill_holder() {
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true
}
trap 'kill_holder; fm_test_cleanup' EXIT
printf '%s\n' "$holder_pid" > "$home/state/.lock"
touch "$home/state/.last-watcher-beat"
held=$(run_inbox "$home" ready) || fail "ready should succeed for a lock-holder harness"
assert_equals "held" "$(printf '%s' "$held" | python3 -c 'import json,sys; print(json.load(sys.stdin)["lock"]["state"])')" \
  "a live claude-named holder is a held lock"
assert_equals "healthy" "$(printf '%s' "$held" | json_get wake_consumer state)" \
  "lock-holder ancestry plus a fresh beacon is a healthy wake consumer"
assert_equals "True" "$(printf '%s' "$held" | json_get can_receive)" \
  "a held lock with a healthy wake consumer can receive work"
kill_holder
trap fm_test_cleanup EXIT
pass "readiness says unknown (or not-receivable) instead of inferring liveness from a lock"

# --- invalid input ----------------------------------------------------------

home=$(make_home invalid)
set +e
empty_out=$(run_inbox "$home" note --request-id x --json "   " 2>&1)
empty_code=$?
bad_out=$(run_inbox "$home" note --request-id '../etc/passwd' --json "nope" 2>&1)
bad_code=$?
# An empty request id must be refused, never treated as "no request id given":
# falling through to the non-idempotent path would make a retry a second note.
blank_out=$(run_inbox "$home" note --request-id '' --json "silently duplicated" 2>&1)
blank_code=$?
set -e
expect_code 1 "$empty_code" "empty body is still refused"
expect_code 1 "$bad_code" "path-like request ids are refused"
expect_code 1 "$blank_code" "an empty request id is refused, not ignored"
assert_contains "$empty_out" "empty" "empty-body refusal says the note was empty"
assert_contains "$bad_out" "invalid request id" "unsafe request ids are rejected by name"
assert_contains "$blank_out" "invalid request id" "an empty request id is rejected by name"
assert_equals "0" "$(count_notes "$home")" "refusals must not write a note"
pass "empty bodies and unsafe request ids are refused"

# The voice handover passes a raw transcript as the first argument, so a body
# that opens with a double dash is text, not an option.
home=$(make_home dash-body)
transcript="--- handover: ship the console backend --now"
dash_out=$(run_inbox "$home" note "$transcript") \
  || fail "a note body opening with dashes should be queued"
assert_contains "$dash_out" "queued " "a dash-leading body is queued like any other"
assert_equals "1" "$(count_notes "$home")" "a dash-leading body writes one note"
dash_body=$(run_inbox "$home" receipts --all-pending | python3 -c 'import json,sys
print(json.load(sys.stdin)["pending"][0]["body"])')
assert_equals "$transcript" "$dash_body" "the transcript is stored verbatim"
escaped=$(run_inbox "$home" note -- "--request-id is body text here") \
  || fail "-- should end option parsing"
assert_contains "$escaped" "queued " "-- escapes a body that looks like a flag"
pass "a note body that opens with a double dash is queued as text"

# --- drain still acks by moving the note ------------------------------------

home=$(make_home drain)
queued=$(run_inbox "$home" note "ack me") || fail "note for drain failed"
did=${queued#queued }
did=${did%%$'\n'*}
run_inbox "$home" drain --ack "$did" >/dev/null || fail "drain --ack failed"
assert_absent "$home/state/inbox/$did.note" "acked note leaves pending"
assert_present "$home/state/inbox/handled/$did.note" "acked note is in handled"
pass "drain --ack still moves the note to handled"

# --- registered continuous input shares the existing wake owner -------------
home=$(make_home subscribed)
mkdir -p "$TMP_ROOT/owner-bin"
ln -s /bin/bash "$TMP_ROOT/owner-bin/claude"
owned() {
  # The trailing exit keeps newer bash from exec-replacing the owner harness
  # with the last command, which would drop it from the command's ancestry.
  # shellcheck disable=SC2016 # The fixture harness expands its own environment.
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    "$TMP_ROOT/owner-bin/claude" -c 'printf "%s\n" "$$" > "$FM_HOME/state/.lock"; "$@"; exit' owner "$@"
}
needed() {
  bash -c '. "$1/bin/fm-supervision-lib.sh"; fm_supervision_needed "$2/state"' check "$ROOT" "$home"
}
if needed; then fail "an idle default-off home must not demand supervision"; fi
if run_inbox "$home" subscribe >/dev/null 2>&1; then fail "unowned registration must refuse"; fi
owned "$INBOX_BIN" subscribe || fail "owner registration failed"
needed || fail "subscription must demand supervision with no tasks or input"
# Existing non-session drain actors retain ordinary-event presentation and ack.
FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_wake_append check ordinary "check: ordinary"' check "$ROOT"
FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-wake-drain.sh" > "$home/ordinary.out" 2> "$home/ordinary.err"
ordinary_seq=$(awk -F '\t' 'NF == 5 {print $2}' "$home/ordinary.out" | tail -1)
ordinary_gen=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation //p' "$home/ordinary.err")
FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-wake-drain.sh" --ack-through "$ordinary_seq" --recovery-generation "$ordinary_gen" \
  || fail "subscription must preserve existing ordinary-event drain actors"
first=$(run_inbox "$home" note --request-id input-1 --json 'PRIVATE_BODY_NEVER_IN_BANNER')
id=$(printf '%s' "$first" | json_get id)
assert_not_contains "$(cat "$home/state/.wake-queue")" PRIVATE_BODY_NEVER_IN_BANNER "registered queue is body free"
assert_contains "$(cat "$home/state/.captain-input-notify")" "$id" "doorbell carries note identity"
# Receipt reads cannot take locks or make input handled.
before=$(find "$home/state" -type f | sort)
run_inbox "$home" input-receipts >/dev/null
assert_equals "$before" "$(find "$home/state" -type f | sort)" "read-only projection creates nothing"
if run_inbox "$home" drain --ack "$id" >/dev/null 2>&1; then fail "read-only session must not handle input"; fi
owned "$ROOT/bin/fm-wake-drain.sh" > "$home/drain.out" 2> "$home/drain.err"
seq=$(awk -F '\t' 'NF == 5 {print $2}' "$home/drain.out" | tail -1)
gen=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation //p' "$home/drain.err")
if owned "$ROOT/bin/fm-wake-drain.sh" --ack-through "$seq" --recovery-generation "$gen" >/dev/null 2>&1; then
  fail "wake acknowledgement must not consume an unhandled note"
fi
# shellcheck disable=SC2016 # Both children inherit the same fixture harness owner.
owned bash -c '"$1" drain --ack "$2" & a=$!; "$1" drain --ack "$2" & b=$!; wait "$a"; wait "$b"' \
  ack "$INBOX_BIN" "$id" > "$home/note-ack"
owned "$INBOX_BIN" drain --ack "$id" >> "$home/note-ack"
assert_equals 1 "$(grep -c '^acked ' "$home/note-ack")" "one note-handling receipt on repeated acknowledgement"
owned "$ROOT/bin/fm-wake-drain.sh" --ack-through "$seq" --recovery-generation "$gen"
assert_equals 1 "$(run_inbox "$home" input-receipts | json_get records | python3 -c 'import ast,sys; print(len(ast.literal_eval(sys.stdin.read())))')" "one shared receipt"
assert_equals 0 "$(count_wakes "$home")" "post-handling ack retires the original wake"
run_inbox "$home" note --request-id input-1 --json retry >/dev/null
assert_equals 0 "$(count_wakes "$home")" "retry after handling has no redundant wake"
owned "$INBOX_BIN" unsubscribe
if needed; then fail "unsubscription should remove idle demand"; fi
pass "idle demand, owner refusal, body-free notification, and one shared acknowledgement"

# A non-session actor (the away/quiet daemon) retires a batch holding an
# unhandled input row exactly as before, without writing an input receipt.
home=$(make_home subscribed-daemon)
owned "$INBOX_BIN" subscribe
id=$(run_inbox "$home" note --request-id away-1 --json 'while away' | json_get id)
# A waiting note is visible with its queue sequence before any handoff exists.
queued_seq=$(awk -F '\t' -v key="inbox:$id" '$4 == key {print $2}' "$home/state/.wake-queue")
receipts=$(run_inbox "$home" input-receipts)
assert_equals "$id $queued_seq no-handoff" "$(printf '%s' "$receipts" | python3 -c 'import json,sys; r=json.load(sys.stdin)["records"]; print(" ".join("%s %s %s" % (x["note_id"], x["queued"]["sequence"], "handoff" if "handoff" in x else "no-handoff") for x in r))')" \
  "input-receipts lists a waiting note with its queue sequence"
FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_wake_append check ordinary "check: ordinary"' check "$ROOT"
FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-wake-drain.sh" > "$home/daemon.out" 2> "$home/daemon.err" \
  || fail "daemon-style drain of subscribed input failed"
assert_contains "$(cat "$home/daemon.out")" "inbox:$id" "daemon drain presents the input row"
seq=$(awk -F '\t' 'NF == 5 {print $2}' "$home/daemon.out" | tail -1)
gen=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation //p' "$home/daemon.err")
FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-wake-drain.sh" --ack-through "$seq" --recovery-generation "$gen" \
  || fail "daemon-style ack of a batch with subscribed input must succeed"
assert_equals 0 "$(count_wakes "$home")" "daemon-style ack retires the whole batch"
assert_equals 0 "$(run_inbox "$home" input-receipts | json_get records | python3 -c 'import ast,sys; print(len(ast.literal_eval(sys.stdin.read())))')" "non-session ack writes no input receipt"
[ -f "$home/state/inbox/$id.note" ] || fail "daemon-style ack must leave the note for the session owner"
pass "non-session drain actors retire subscribed input rows without a receipt"

# Input handed off while subscribed keeps its receipt after unsubscription.
home=$(make_home subscribed-then-off)
owned "$INBOX_BIN" subscribe
id=$(run_inbox "$home" note --request-id late-1 --json 'handed off' | json_get id)
FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_input_handoff "$2/state" gen-1 1 rec-1' check "$ROOT" "$home" \
  || fail "input handoff failed"
owned "$INBOX_BIN" unsubscribe
# Unsubscription does not hand a handed-off note to another session.
if run_inbox "$home" drain --ack "$id" >/dev/null 2>&1; then fail "non-owner must not handle a handed-off note after unsubscribe"; fi
[ -f "$home/state/inbox/$id.note" ] || fail "refused handling must leave the handed-off note queued"
[ ! -f "$home/state/inbox/handled/$id.note" ] || fail "refused handling must not mark the note handled"
[ ! -e "$home/state/.wake-queue.lock" ] && [ ! -L "$home/state/.wake-queue.lock" ] || fail "refused handling must release the queue lock"
# A note queued after unsubscription was never handed off and stays open to any session.
post=$(run_inbox "$home" note --request-id post-1 --json 'after unsubscribe' | json_get id)
assert_equals "acked $post" "$(run_inbox "$home" drain --ack "$post")" "non-owner handles a note queued after unsubscribe"
owned "$ROOT/bin/fm-wake-drain.sh" > "$home/drain.out" 2> "$home/drain.err"
seq=$(awk -F '\t' 'NF == 5 {print $2}' "$home/drain.out" | tail -1)
gen=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation //p' "$home/drain.err")
owned "$INBOX_BIN" drain --ack "$id" >/dev/null || fail "owner handling after unsubscribe failed"
owned "$ROOT/bin/fm-wake-drain.sh" --ack-through "$seq" --recovery-generation "$gen" \
  || fail "owner ack after unsubscribe failed"
assert_equals 0 "$(count_wakes "$home")" "ack after unsubscribe retires the wake"
assert_equals 1 "$(run_inbox "$home" input-receipts | json_get records | python3 -c 'import ast,sys; print(sum(1 for r in ast.literal_eval(sys.stdin.read()) if "ack" in r))')" "handed-off input keeps one receipt"
pass "input handed off while subscribed keeps its receipt after unsubscription"

# A handoff still deferred at unsubscription (its receipt write is failing)
# keeps the note owner-only too.
home=$(make_home deferred-then-off)
owned "$INBOX_BIN" subscribe
id=$(run_inbox "$home" note --request-id deferred-1 --json 'deferred' | json_get id)
: > "$home/state/.input-handoff"
FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash -c '. "$1/bin/fm-wake-lib.sh"; _fm_input_handoff_defer "$2/state" gen-1 1 rec-1' check "$ROOT" "$home" \
  || fail "deferring the input handoff failed"
owned "$INBOX_BIN" unsubscribe
if run_inbox "$home" drain --ack "$id" >/dev/null 2>&1; then fail "non-owner must not handle a note whose handoff is deferred"; fi
[ -f "$home/state/inbox/$id.note" ] || fail "refused handling must leave the deferred note queued"
[ ! -e "$home/state/.wake-queue.lock" ] && [ ! -L "$home/state/.wake-queue.lock" ] || fail "refused deferred handling must release the queue lock"
assert_equals "acked $id" "$(owned "$INBOX_BIN" drain --ack "$id" 2>/dev/null)" "owner handles a deferred note after unsubscribe"
pass "a deferred handoff keeps owner-only handling after unsubscription"

# A raw non-UTF-8 queue row cannot stop the receipt projection.
home=$(make_home receipts-bytes)
owned "$INBOX_BIN" subscribe
id=$(run_inbox "$home" note --request-id bytes-1 --json 'bytes' | json_get id)
printf '1\t99\tcheck\tother\tcheck: raw \377\376 bytes\n' >> "$home/state/.wake-queue"
receipts=$(run_inbox "$home" input-receipts) || fail "input-receipts must survive a non-UTF-8 queue row"
assert_equals "$id" "$(printf '%s' "$receipts" | python3 -c 'import json,sys; print(" ".join(r["note_id"] for r in json.load(sys.stdin)["records"]))')" \
  "input-receipts prints valid JSON beside a non-UTF-8 row"
pass "input-receipts decodes a non-UTF-8 queue row with replacement"

# A failed ack receipt write never blocks the owner's acknowledgement.
home=$(make_home ack-receipt-fails)
owned "$INBOX_BIN" subscribe
id=$(run_inbox "$home" note --request-id ackfail-1 --json 'handled' | json_get id)
FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_wake_append check ordinary "check: ordinary"' check "$ROOT"
: > "$home/state/.input-ack"
owned "$ROOT/bin/fm-wake-drain.sh" > "$home/drain.out" 2> "$home/drain.err"
seq=$(awk -F '\t' 'NF == 5 {print $2}' "$home/drain.out" | tail -1)
gen=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation //p' "$home/drain.err")
owned "$INBOX_BIN" drain --ack "$id" >/dev/null || fail "owner handling failed"
owned "$ROOT/bin/fm-wake-drain.sh" --ack-through "$seq" --recovery-generation "$gen" \
  || fail "a failed ack receipt write must not fail the acknowledgement"
assert_equals 0 "$(count_wakes "$home")" "acknowledgement retires input and ordinary wakes despite the receipt failure"
pass "a failed ack receipt write never blocks handled wakes"

# Ownership lost while waiting for the queue lock refuses the subscription change.
home=$(make_home subscription-owner-moved)
owned "$INBOX_BIN" subscribe
perl -e '$0="claude"; sleep 60' &
new_owner=$!
# shellcheck disable=SC2016 # The holder expands its own positional arguments.
bash -c '
  . "$1/bin/fm-wake-lib.sh"
  fm_lock_acquire_wait "$2/state/.wake-queue.lock" || exit 1
  : > "$2/queue-held"
  for _ in $(seq 600); do [ ! -e "$2/queue-release" ] || break; sleep 0.1; done
  fm_lock_release "$2/state/.wake-queue.lock"
' holder "$ROOT" "$home" &
holder=$!
until [ -e "$home/queue-held" ]; do
  kill -0 "$holder" 2>/dev/null || fail "could not hold the wake-queue lock"
  sleep 0.1
done
owned "$INBOX_BIN" unsubscribe > "$home/unsub.out" 2>&1 &
unsub=$!
# Let the old owner pass its first check and block on the queue lock.
sleep 1
printf '%s\n' "$new_owner" > "$home/state/.lock"
: > "$home/queue-release"
wait "$holder" || fail "could not release the wake-queue lock"
unsub_status=0
wait "$unsub" || unsub_status=$?
kill "$new_owner" 2>/dev/null || true
wait "$new_owner" 2>/dev/null || true
[ "$unsub_status" -ne 0 ] || fail "an old owner must not unsubscribe after ownership moved"
assert_present "$home/state/.captain-input" "the new owner's subscription stays registered"
[ ! -e "$home/state/.wake-queue.lock" ] && [ ! -L "$home/state/.wake-queue.lock" ] || fail "refused subscription change must release the queue lock"
pass "a subscription change re-checks ownership under the queue lock"

# Real watcher, no fake fleet tasks: a thirty-second poll is interrupted by
# input; simultaneous ordinary events stay durable for the same drain.
home=$(make_home input-watch)
owned "$INBOX_BIN" subscribe
printf 'tmux\n' > "$home/config/backend"
touch "$home/state/.last-check"
FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
  FM_POLL=30 FM_HEARTBEAT=999999 FM_CHECK_INTERVAL=999999 \
  "$ROOT/bin/fm-watch.sh" > "$home/watch.out" 2> "$home/watch.err" &
watch_pid=$!
fm_test_track_watcher_state "$home/state"
for ((i=0; i<100; i++)); do
  [ ! -f "$home/state/.last-watcher-beat" ] || break
  sleep 0.1
done
[ -f "$home/state/.last-watcher-beat" ] || fail "watcher did not start"
# Give the empty first scan time to enter the long sleep.
sleep 1
FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_wake_append check ordinary "check: ordinary"' check "$ROOT"
run_inbox "$home" note --request-id wake-1 'synthetic input' >/dev/null
for ((i=0; i<100; i++)); do
  grep -q '^check:' "$home/watch.out" && break
  sleep 0.1
done
grep -q '^check:' "$home/watch.out" || { kill "$watch_pid"; fail "input did not interrupt thirty-second wait"; }
wait "$watch_pid"
assert_contains "$(cat "$home/state/.wake-queue")" ordinary "simultaneous ordinary event remains"
assert_equals 1 "$(count_wakes "$home")" "watcher must not append a second input row"
pass "subscribed idle watcher wakes before the unchanged fleet poll and retains simultaneous sources"

home=$(make_home input-busy)
owned "$INBOX_BIN" subscribe
printf 'tmux\n' > "$home/config/backend"
for check in a b c d; do
  cat > "$home/state/$check.check.sh" <<'CHECK'
#!/bin/sh
printf 'started\n' > "$FM_HOME/check-started"
sleep 2
CHECK
  chmod 700 "$home/state/$check.check.sh"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-check-register.sh" "$check" >/dev/null
done
FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
  FM_POLL=30 FM_HEARTBEAT=999999 FM_CHECK_INTERVAL=999999 \
  "$ROOT/bin/fm-watch.sh" > "$home/watch.out" 2> "$home/watch.err" &
watch_pid=$!
fm_test_track_watcher_state "$home/state"
for ((i=0; i<100; i++)); do
  [ ! -f "$home/check-started" ] || break
  sleep 0.1
done
[ -f "$home/check-started" ] || fail "bounded check never started"
run_inbox "$home" note --request-id busy-1 'input during a bounded check' >/dev/null
for ((i=0; i<60; i++)); do
  grep -q '^check: captain-input' "$home/watch.out" && break
  sleep 0.1
done
grep -q '^check: captain-input' "$home/watch.out" || { kill "$watch_pid"; fail "input waited for the whole check batch"; }
wait "$watch_pid"
assert_equals 1 "$(count_wakes "$home")" "busy scan retains exactly one note row"
pass "input is delivered between bounded checks without reducing the fleet poll"
