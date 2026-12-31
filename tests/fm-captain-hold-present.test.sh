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

# A forge that reports the linked pull request merged, or fails every read. Like
# gh, it asks GH_HOST unless the command names a host, and a mirror on that other
# host reports the same pull request open. Each read is logged as "<host> <path>".
fake_forge() {  # <home> merged|down
  local home=$1
  if [ "$2" = down ]; then
    printf '#!/usr/bin/env bash\nexit 1\n' > "$home/fakebin/gh"
  else
    cat > "$home/fakebin/gh" <<'SH'
#!/usr/bin/env bash
host=${GH_HOST:-github.com} path=
shift
while [ "$#" -gt 0 ]; do
  case "$1" in --hostname) host=$2; shift ;; *) path=$1 ;; esac
  shift
done
printf '%s %s\n' "$host" "$path" >> "$FM_HOME/gh-calls"
[ "$path" = repos/sample-owner/sample-repo/issues/7 ] || exit 1
if [ "$host" != github.com ]; then
  printf '%s\n' '{"state":"open","updated_at":"2026-01-09T00:00:00Z"}'
  exit 0
fi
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
  assert_contains "$out" '    > Answer: merge now' "present did not quote the recorded answer"
  assert_not_contains "$out" 'wait for review' "present showed an answered question as if open"

  rc=0
  out=$(run_captain "$home" present no-such-call 2>&1) || rc=$?
  assert_equals "$rc" 1 "present did not exit 1 for an absent task: $out"
  assert_contains "$out" 'status: not open' "present did not report the absent task as not open"
  pass "present never shows an answered or absent call as open"
}

test_present_distinguishes_unreadable_notes_from_none() {
  local home out rc=0
  home=$(make_home present-notes)
  held_call "$home"
  fake_forge "$home" down
  write_note "$home" "" 100-good 2026-01-02T08:00:00Z "a readable note"
  write_note "$home" "" 200-badstamp someday "a note with no usable time"
  printf 'id=300-cut\nat=2026-01-02T08:00:00Z\n' > "$home/state/inbox/300-cut.note"
  # A dangling link reads like a note moved away between listing and reading.
  ln -s "$home/absent" "$home/state/inbox/400-gone.note"

  out=$(run_captain "$home" present sample-call 2>&1) || rc=$?
  assert_equals "$rc" 0 "present did not finish with unreadable notes: $out"
  assert_contains "$out" '    > a readable note' "present lost the readable note"
  assert_contains "$out" 'unavailable: 3 note(s) could not be read' "present did not count every unreadable note"

  if [ "$(id -u)" -ne 0 ]; then
    write_note "$home" /handled 500-drained 2026-01-02T09:00:00Z "a drained note"
    chmod 000 "$home/state/inbox/handled"
    rc=0
    out=$(run_captain "$home" present sample-call 2>&1) || rc=$?
    chmod 700 "$home/state/inbox/handled"
    assert_equals "$rc" 0 "present did not finish with an unreadable handled directory: $out"
    assert_contains "$out" 'captain notes: unavailable:' "present did not report handled notes as unavailable"
    assert_contains "$out" '    > a readable note' "present dropped pending notes when handled notes were unreadable"
  fi
  pass "present reports notes it could not read instead of counting them as none"
}

test_present_reads_subjects_named_in_the_reason() {
  local home out rc=0 reason urls i
  home=$(make_home present-reason)
  held_call "$home"
  fake_forge "$home" merged
  # shellcheck disable=SC2016
  reason=$(printf 'Merge [it](%s), or %s/files?\n(a) $(touch pwned)\n(b) see https://evil.example/?u=%s\n(c) https://github.com/o/../pull/3' \
    "$PR_URL" "$PR_URL" "$PR_URL")
  run_captain "$home" hold reason-call --title "Merge it" --repo sample --reason "$reason" >/dev/null \
    || fail "could not hold the reason call"

  out=$(run_captain "$home" present reason-call 2>&1) || rc=$?
  assert_equals "$rc" 0 "present did not exit 0: $out"
  assert_contains "$out" "$(printf '%s\n' "$reason" | sed 's/^/    > /')" "present changed the recorded question"
  assert_contains "$out" 'forge: merged 2026-01-03T00:00:00Z' "present did not read the pull request named in the reason"
  assert_contains "$out" "$(printf '  reason https://evil.example/?u=%s\n    forge: not read' "$PR_URL")" \
    "present did not disclose the URL it does not read"
  assert_equals "$(cat "$home/gh-calls")" 'github.com repos/sample-owner/sample-repo/issues/7' \
    "present did not read the one valid subject exactly once"

  # The structured link and the same URL in the reason are one subject.
  : > "$home/gh-calls"
  tasks_in "$home" update reason-call --pr "$PR_URL" >/dev/null || fail "could not link the PR"
  run_captain "$home" present reason-call >/dev/null 2>&1 || fail "present failed on a doubly named subject"
  assert_equals "$(grep -c . "$home/gh-calls")" 1 "present read a doubly named subject twice"

  urls=
  for i in 1 2 3 4 5 6 7 8 9 10 11; do urls="$urls https://github.com/o/r/pull/$i"; done
  : > "$home/gh-calls"
  run_captain "$home" hold many-call --title "Merge them" --repo sample --reason "Merge$urls" >/dev/null \
    || fail "could not hold the many-subject call"
  out=$(run_captain "$home" present many-call 2>&1) || fail "present failed on many subjects: $out"
  assert_equals "$(grep -c . "$home/gh-calls")" 10 "present did not bound its forge reads"
  assert_contains "$out" 'omitted: links beyond the first 10' "present did not disclose the omitted subject"
  pass "present reads subjects named in the recorded reason, once each and within the bound"
}

test_present_recognizes_an_archived_answer() {
  local home out rc=0
  home=$(make_home present-archived)
  : > "$home/config/hold-answer-words"
  held_call "$home"
  printf 'Answer: merge now\n' > "$home/decision.txt"
  run_captain "$home" answer sample-call --decision-file "$home/decision.txt" >/dev/null \
    || fail "could not answer the sample call"
  perl -0pi -e 's/done_keep = 10/done_keep = 0/' "$home/.tasks.toml"
  tasks_in "$home" add later --title later --repo sample >/dev/null || fail "could not add the later task"
  tasks_in "$home" "done" later >/dev/null || fail "could not close the later task"
  assert_not_contains "$(cat "$home/data/backlog.md")" sample-call "the answered call was not archived"

  out=$(run_captain "$home" present sample-call 2>&1) || rc=$?
  assert_equals "$rc" 1 "present did not exit 1 for an archived call: $out"
  assert_not_contains "$out" 'no such task' "present called an archived answer absent"
  assert_contains "$out" 'newest resolution: answered' "present did not name the archived resolution"
  assert_contains "$out" '    > Answer: merge now' "present did not quote the archived answer"
  assert_not_contains "$out" 'wait for review' "present showed an archived question as if open"

  if [ "$(id -u)" -ne 0 ]; then
    chmod 000 "$home/data/done-archive.md"
    rc=0
    out=$(run_captain "$home" present sample-call 2>&1) || rc=$?
    chmod 600 "$home/data/done-archive.md"
    assert_equals "$rc" 1 "present did not exit 1 with an unreadable archive: $out"
    assert_contains "$out" 'Done archive: unavailable' "present did not report the unreadable archive"
    assert_not_contains "$out" 'no such task' "present read an unreadable archive as absence"
  fi
  pass "present reports an archived answer from its recorded resolution"
}

test_present_reports_a_timed_out_read_as_undetermined() {
  local home out rc=0
  home=$(make_home present-timeout)
  held_call "$home"
  cat > "$home/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
case " $* " in *' show sample-call --full '*) exec sleep 30 ;; esac
exec "${REAL_TASKS_AXI:?}" "$@"
SH
  chmod +x "$home/fakebin/tasks-axi"
  out=$(FM_BACKLOG_ROW_TIMEOUT_SECS=1 run_captain "$home" present sample-call 2>&1) || rc=$?
  assert_equals "$rc" 2 "present did not exit 2 when the call could not be read: $out"
  assert_contains "$out" 'read bound' "present did not name the timed-out read"
  pass "present exits 2 when its backlog read times out"
}

test_present_quotes_the_newest_recorded_words() {
  local home out rc=0 long
  home=$(make_home present-words)
  held_call "$home"
  tasks_in "$home" update sample-call --body "$(printf 'Captain hold set: 2026-01-02T00:00:00Z\n\nOriginal task notes')" >/dev/null \
    || fail "could not seed the task body"
  printf 'Yes, merge it\n\nbut only after 5pm\n' > "$home/decision.txt"
  run_captain "$home" answer sample-call --decision-file "$home/decision.txt" --release >/dev/null \
    || fail "could not release the sample call"
  FM_CAPTAIN_HOLD_NOW=2026-01-05T00:00:00Z run_captain "$home" hold sample-call --reason "Merge it now?" >/dev/null \
    || fail "could not hold the sample call again"

  out=$(run_captain "$home" present sample-call 2>&1) || rc=$?
  assert_equals "$rc" 0 "present did not exit 0 for a call held again: $out"
  assert_contains "$out" "$(printf 'Captain decision:\n    > Yes, merge it\n    > \n    > but only after 5pm\ntitle')" \
    "present did not quote the whole earlier answer and nothing past it"

  long=$(printf 'x%.0s' $(seq 1 1000))
  printf '%sTAIL\n' "$long" > "$home/decision.txt"
  run_captain "$home" answer sample-call --decision-file "$home/decision.txt" >/dev/null \
    || fail "could not answer the call held again"
  rc=0
  out=$(run_captain "$home" present sample-call 2>&1) || rc=$?
  assert_equals "$rc" 1 "present did not exit 1 for an answered call: $out"
  assert_contains "$out" "$(printf '    > %s\n    [truncated at 1000 bytes]' "$long")" "present did not bound the recorded words"
  assert_not_contains "$out" 'after 5pm' "present quoted an older record"
  pass "present quotes only the newest recorded words, bounded, without opt-in configuration"
}

test_present_quotes_a_one_line_answer_once() {
  local home out words rc
  for words in off on; do
    home=$(make_home "present-once-$words")
    [ "$words" = off ] || : > "$home/config/hold-answer-words"
    held_call "$home"
    printf 'merge now\n' > "$home/decision.txt"
    run_captain "$home" answer sample-call --decision-file "$home/decision.txt" >/dev/null \
      || fail "could not answer the sample call with answer words $words"
    rc=0
    out=$(run_captain "$home" present sample-call 2>&1) || rc=$?
    assert_equals "$rc" 1 "present did not exit 1 for an answered call: $out"
    assert_equals "$(printf '%s\n' "$out" | grep -c 'merge now')" 1 \
      "present did not quote the answer exactly once with answer words $words: $out"
  done
  pass "present quotes a one-line answer once, with or without hold-answer-words"
}

test_present_labels_evidence_and_unverifiable_words() {
  local home out digest
  home=$(make_home present-evidence)
  held_call "$home"
  digest=$(printf 'The PR merged' | perl -MDigest::SHA=sha256_hex -0777 -ne 'print sha256_hex($_)')
  tasks_in "$home" update sample-call --body "$(printf 'Captain hold set: 2026-01-02T00:00:00Z\n\nResolution recorded by fm-captain-hold.\nDecision digest: %s\nResolution mode: reconciled\n\nReconciliation evidence:\nThe PR merged\n\nOriginal notes' "$digest")" >/dev/null \
    || fail "could not seed the evidence record"
  out=$(run_captain "$home" present sample-call 2>&1) || fail "present failed on evidence: $out"
  assert_contains "$out" "$(printf 'Reconciliation evidence:\n    > The PR merged\ntitle')" \
    "present did not label evidence apart from the captain's words"

  tasks_in "$home" update sample-call --body "$(printf 'Captain hold set: 2026-01-02T00:00:00Z\n\nResolution recorded by fm-captain-hold.\nDecision digest: %s\nResolution mode: answered\n\nCaptain decision:\nEdited words' "$digest")" >/dev/null \
    || fail "could not seed the edited record"
  out=$(run_captain "$home" present sample-call 2>&1) || fail "present failed on edited words: $out"
  assert_contains "$out" 'newest recorded words: unavailable' "present did not disclose words it could not verify"
  assert_not_contains "$out" 'Edited words' "present quoted words that do not match their digest"
  pass "present labels evidence and discloses recorded words it cannot verify"
}

test_present_reads_a_subject_linked_by_subpage() {
  local home out
  home=$(make_home present-subpage)
  fake_forge "$home" merged
  run_captain "$home" hold page-call --title "Merge $PR_URL/files today" --repo sample \
    --reason "See $PR_URL#issuecomment-5" >/dev/null || fail "could not hold the sub-page call"
  out=$(run_captain "$home" present page-call 2>&1) || fail "present failed on a sub-page link: $out"
  assert_contains "$out" "    > Merge $PR_URL/files today" "present changed the recorded title"
  assert_contains "$out" "    > See $PR_URL#issuecomment-5" "present changed the recorded question"
  assert_contains "$out" 'forge: merged 2026-01-03T00:00:00Z' "present did not read the pull request behind the sub-page link"
  assert_not_contains "$out" 'forge: not read' "present listed the same pull request a second time as unread"
  assert_equals "$(grep -c . "$home/gh-calls")" 1 "present did not read the pull request exactly once"
  pass "present reads a pull request linked by a sub-page once"
}

test_present_reads_github_com_whatever_gh_host_says() {
  local home out
  home=$(make_home present-host)
  held_call "$home"
  fake_forge "$home" merged
  out=$(GH_HOST=ghe.invalid run_captain "$home" present sample-call 2>&1) || fail "present failed under GH_HOST: $out"
  assert_contains "$out" 'forge: merged 2026-01-03T00:00:00Z' "present reported another host's state for a github.com link"
  pass "present reads github.com links from github.com under GH_HOST"
}

# The answer lands after the first backlog read of the call and before the next.
test_present_never_asks_a_call_answered_between_its_reads() {
  local home out rc mode
  for mode in close release; do
    home=$(make_home "present-race-$mode")
    held_call "$home"
    printf 'merge now\n' > "$home/decision.txt"
    cat > "$home/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
"${REAL_TASKS_AXI:?}" "$@"
rc=$?
if [ "${1:-} ${2:-}" = 'show sample-call' ] && mkdir "$FM_HOME/answer-started" 2>/dev/null; then
  args=(answer sample-call --decision-file "$FM_HOME/decision.txt")
  [ "$RACE_MODE" = close ] || args+=(--release)
  "$HOLD_SCRIPT" "${args[@]}" >/dev/null 2>&1 && : > "$FM_HOME/answer-landed"
fi
exit "$rc"
SH
    chmod +x "$home/fakebin/tasks-axi"
    rc=0
    out=$(RACE_MODE=$mode HOLD_SCRIPT="$ROOT/bin/fm-captain-hold.sh" run_captain "$home" present sample-call 2>&1) || rc=$?
    assert_present "$home/answer-landed" "the $mode answer did not land between the reads"
    assert_equals "$rc" 1 "present did not exit 1 for a call answered between its reads ($mode): $out"
    assert_contains "$out" 'status: not open' "present did not report the answered call as not open ($mode)"
    assert_contains "$out" '    > merge now' "present did not quote the answer that landed ($mode)"
    assert_not_contains "$out" 'wait for review' "present asked an answered question again ($mode)"
  done
  pass "present never shows a call closed or released between its reads as open"
}

test_present_names_an_archive_in_an_unsearchable_directory() {
  local home out rc=0
  [ "$(id -u)" -ne 0 ] || { pass "skipped as root: an unsearchable archive directory"; return 0; }
  home=$(make_home present-archive-parent)
  mkdir "$home/private"
  printf 'archive = "private/done-archive.md"\n' >> "$home/.tasks.toml"
  out=$(run_captain "$home" present sample-call 2>&1) || rc=$?
  assert_equals "$rc" 1 "present did not exit 1 for an absent task: $out"
  assert_contains "$out" 'no such task' "present did not report absence when no archive exists yet"

  chmod 000 "$home/private"
  rc=0
  out=$(run_captain "$home" present sample-call 2>&1) || rc=$?
  chmod 700 "$home/private"
  assert_equals "$rc" 1 "present did not exit 1 with an unsearchable archive directory: $out"
  assert_contains "$out" 'Done archive: unavailable' "present did not report the unsearchable archive as unavailable"
  assert_not_contains "$out" 'no such task' "present read an unsearchable archive directory as absence"
  pass "present names an archive it cannot reach instead of calling the task absent"
}

test_present_shows_question_forge_state_and_notes_since_hold
test_present_names_unavailable_sources
test_present_refuses_an_answered_call
test_present_distinguishes_unreadable_notes_from_none
test_present_reads_subjects_named_in_the_reason
test_present_recognizes_an_archived_answer
test_present_reports_a_timed_out_read_as_undetermined
test_present_quotes_the_newest_recorded_words
test_present_quotes_a_one_line_answer_once
test_present_labels_evidence_and_unverifiable_words
test_present_reads_a_subject_linked_by_subpage
test_present_reads_github_com_whatever_gh_host_says
test_present_never_asks_a_call_answered_between_its_reads
test_present_names_an_archive_in_an_unsearchable_directory
