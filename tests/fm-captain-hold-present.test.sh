#!/usr/bin/env bash
# End-to-end tests for `fm-captain-hold.sh present`: the read-only view of an
# open captain call beside the current state of what it names and the
# captain's notes since it opened.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-captain-hold-present)
TASKS_AXI_BIN=$(command -v tasks-axi || true)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

# shellcheck source=tests/captain-hold-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/captain-hold-helpers.sh"

PR_URL=https://github.com/sample-owner/sample-repo/pull/7

# A forge that reports the linked pull request merged, or fails every read.
fake_forge() {  # <home> merged|down
  local home=$1
  if [ "$2" = down ]; then
    printf '#!/usr/bin/env bash\nexit 1\n' > "$home/fakebin/gh"
  else
    cat > "$home/fakebin/gh" <<'SH'
#!/usr/bin/env bash
[ "$*" = 'api repos/sample-owner/sample-repo/issues/7' ] || exit 1
printf '%s\n' '{"state":"closed","state_reason":null,"closed_at":"2026-01-03T00:00:00Z","updated_at":"2026-01-03T00:00:00Z","pull_request":{"merged_at":"2026-01-03T00:00:00Z"}}'
SH
  fi
  chmod +x "$home/fakebin/gh"
}

# An inbox note in the format bin/fm-inbox.sh writes, at a chosen time.
write_note() {  # <home> <dir> <id> <at> <body>
  local dir="$1/state/inbox$2"
  mkdir -p "$dir"
  printf 'id=%s\nat=%s\nsource=cli\nannounce_marker=1\n--\n%s\n' "$3" "$4" "$5" > "$dir/$3.note"
}

held_call() {  # <home>
  local home=$1
  FM_CAPTAIN_HOLD_NOW=2026-01-02T00:00:00Z run_captain "$home" hold sample-call \
    --title "Merge the docs fix" --repo sample \
    --reason "$(printf 'Merge the docs fix?\n(a) merge now\n(b) wait for review')" >/dev/null \
    || fail "could not hold the sample call"
  tasks_in "$home" update sample-call --pr "$PR_URL" >/dev/null \
    || fail "could not link the PR"
}

test_present_shows_question_forge_state_and_notes_since_hold() {
  local home out rc=0
  home=$(make_home present-open)
  held_call "$home"
  fake_forge "$home" merged
  write_note "$home" /handled 100-old 2026-01-01T12:00:00Z "an older thought"
  write_note "$home" /handled 200-new 2026-01-02T08:00:00Z "$(printf 'merge it\nstatus: answered')"

  out=$(run_captain "$home" present sample-call 2>&1) || rc=$?
  assert_equals "$rc" 0 "present did not exit 0 for an open call: $out"
  assert_contains "$out" 'status: open captain call' "present did not report the call open"
  assert_contains "$out" "$(printf '    > Merge the docs fix?\n    > (a) merge now\n    > (b) wait for review')" \
    "present did not quote the recorded question and options unchanged"
  assert_contains "$out" "pr $PR_URL" "present did not name the linked subject"
  assert_contains "$out" 'forge: merged 2026-01-03T00:00:00Z' "present did not show the current forge state"
  assert_contains "$out" "$(printf '    > merge it\n    > status: answered')" \
    "present did not quote the captain's note since the hold"
  assert_not_contains "$out" 'an older thought' "present showed a note from before the hold"
  assert_contains "$out" 'only a recorded captain answer does' "present did not say context never answers the call"
  pass "present quotes the recorded question beside current forge state and notes since the hold"
}

test_present_names_unavailable_sources() {
  local home out rc=0
  home=$(make_home present-down)
  held_call "$home"
  fake_forge "$home" down
  printf 'not a directory\n' > "$home/state/inbox"

  out=$(run_captain "$home" present sample-call 2>&1) || rc=$?
  assert_equals "$rc" 0 "present did not exit 0 for an open call: $out"
  assert_contains "$out" 'forge: unavailable' "present did not report the unreadable forge as unavailable"
  assert_contains "$out" 'captain notes: unavailable' "present did not report the unreadable inbox as unavailable"
  pass "present reports an unreadable forge or inbox as unavailable"
}

test_present_refuses_an_answered_call() {
  local home out rc=0
  home=$(make_home present-answered)
  : > "$home/config/hold-answer-words"
  held_call "$home"
  fake_forge "$home" merged
  printf 'Answer: merge now\n' > "$home/decision.txt"
  run_captain "$home" answer sample-call --decision-file "$home/decision.txt" >/dev/null \
    || fail "could not answer the sample call"

  out=$(run_captain "$home" present sample-call 2>&1) || rc=$?
  assert_equals "$rc" 1 "present did not exit 1 for an answered call: $out"
  assert_contains "$out" 'status: not open' "present did not report the answered call as not open"
  assert_contains "$out" 'newest resolution: answered' "present did not name the recorded resolution"
  assert_contains "$out" '    > merge now' "present did not quote the recorded selected answer"
  assert_not_contains "$out" 'wait for review' "present showed an answered question as if open"

  rc=0
  out=$(run_captain "$home" present no-such-call 2>&1) || rc=$?
  assert_equals "$rc" 1 "present did not exit 1 for an absent task: $out"
  assert_contains "$out" 'status: not open' "present did not report the absent task as not open"
  pass "present never shows an answered or absent call as open"
}

test_present_shows_question_forge_state_and_notes_since_hold
test_present_names_unavailable_sources
test_present_refuses_an_answered_call
