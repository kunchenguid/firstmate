#!/usr/bin/env bash
# Tests for bin/fm-merge-word.sh: the captain's recorded merge word for one
# pull request, which lands it once it re-tests green and lapses on a red
# result, a closed pull request, or content beyond a rebase.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORD="$ROOT/bin/fm-merge-word.sh"
TMP_ROOT=$(fm_test_tmproot fm-merge-word-tests)
URL=https://github.com/example/repo/pull/42
HEAD_A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
HEAD_B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

# A sandbox home with task metadata naming the pull request, no backlog (so no
# captain hold), and a fake gh that serves the case's view, head, and files.
make_case() {
  local case_dir="$TMP_ROOT/$1"
  mkdir -p "$case_dir/state" "$case_dir/home/data" "$case_dir/home/config" "$case_dir/fakebin"
  fm_write_meta "$case_dir/state/task-w1.meta" "window=fm-task-w1" "kind=ship" "pr=$URL"
  cat > "$case_dir/fakebin/gh" <<'GH'
#!/usr/bin/env bash
dir=$FM_TEST_CASE
printf '%s\n' "$*" >> "$dir/gh.log"
case "$1 $2" in
  "pr view") cat "$dir/view.json" ;;
  "pr merge") exit 0 ;;
  "api --paginate") cat "$dir/files.json" ;;
  api\ *)
    case "$*" in
      *".head.sha"*) cat "$dir/head" ;;
      *".changed_files"*) jq 'length' "$dir/files.json" ;;
      *) exit 1 ;;
    esac
    ;;
  *) exit 1 ;;
esac
GH
  chmod +x "$case_dir/fakebin/gh"
  printf '%s\n' "$case_dir"
}

# Args: case_dir head state conclusion [status] [merge_state]
write_view() {
  local case_dir=$1 head=$2 state=$3 conclusion=$4 status=${5:-COMPLETED} merge_state=${6:-CLEAN}
  printf '%s\n' "$head" > "$case_dir/head"
  cat > "$case_dir/view.json" <<JSON
{"state":"$state","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"$merge_state","headRefOid":"$head","statusCheckRollup":[{"__typename":"CheckRun","name":"ci","status":"$status","conclusion":"$conclusion","startedAt":"2026-01-01T00:00:01Z"}]}
JSON
}

# The pull request's files as GitHub reports them; the hunk header's line
# numbers are what a rebase onto an advanced base changes.
write_files() {
  local case_dir=$1 hunk=$2 line=$3
  cat > "$case_dir/files.json" <<JSON
[{"filename":"README.md","status":"modified","patch":"$hunk\n-old\n+$line"}]
JSON
}

word() {
  local case_dir=$1
  shift
  FM_TEST_CASE="$case_dir" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$case_dir/home" \
    FM_STATE_OVERRIDE="$case_dir/state" PATH="$case_dir/fakebin:$PATH" \
    "$WORD" "$@"
}

test_record_requires_a_green_or_pending_open_pull_request() {
  local case_dir rc
  case_dir=$(make_case record-red)
  write_view "$case_dir" "$HEAD_A" OPEN FAILURE
  write_files "$case_dir" "@@ -1,1 +1,1 @@" new
  set +e
  word "$case_dir" record task-w1 "$URL" > "$case_dir/out" 2> "$case_dir/err"
  rc=$?
  set -e
  expect_code 1 "$rc" "record-red: a red pull request must not take a standing word"
  assert_grep 'needs a new merge word' "$case_dir/err" "record-red: refusal not explained"
  [ ! -e "$case_dir/state/task-w1.merge-word" ] || fail "record-red: a record was written"

  case_dir=$(make_case record-other-pr)
  write_view "$case_dir" "$HEAD_A" OPEN SUCCESS
  write_files "$case_dir" "@@ -1,1 +1,1 @@" new
  set +e
  word "$case_dir" record task-w1 https://github.com/example/repo/pull/43 > "$case_dir/out" 2> "$case_dir/err"
  rc=$?
  set -e
  expect_code 1 "$rc" "record-other-pr: a word for another pull request must refuse"
  [ ! -e "$case_dir/state/task-w1.merge-word" ] || fail "record-other-pr: a record was written"
  pass "fm-merge-word records a word only for the task's own open, not-red pull request"
}

test_ready_waits_then_fires_across_a_rebase() {
  local case_dir rc
  case_dir=$(make_case ready-rebase)
  write_view "$case_dir" "$HEAD_A" OPEN '' IN_PROGRESS
  write_files "$case_dir" "@@ -1,1 +1,1 @@" new
  word "$case_dir" record task-w1 "$URL" > "$case_dir/out" 2> "$case_dir/err" \
    || fail "ready-rebase: record failed: $(cat "$case_dir/err")"
  [ "$(cat "$case_dir/out")" = "$HEAD_A" ] || fail "ready-rebase: record did not print the approved head"
  [ "$(stat -c %a "$case_dir/state/task-w1.merge-word" 2>/dev/null || stat -f %Lp "$case_dir/state/task-w1.merge-word")" = 600 ] \
    || fail "ready-rebase: the record must be private"
  [ -e "$case_dir/state/when/when-merge-word-task-w1.spec" ] || fail "ready-rebase: the merge watch was not armed"

  set +e
  word "$case_dir" ready task-w1 2> "$case_dir/err"
  rc=$?
  set -e
  expect_code 1 "$rc" "ready-rebase: a pending check must wait"

  # A rebase moves the head and the hunk header, not the content.
  write_view "$case_dir" "$HEAD_B" OPEN SUCCESS
  write_files "$case_dir" "@@ -5,1 +5,1 @@" new
  word "$case_dir" ready task-w1 2> "$case_dir/err" \
    || fail "ready-rebase: a green rebased head should be ready: $(cat "$case_dir/err")"
  word "$case_dir" verify task-w1 "$URL" "$HEAD_B" 2> "$case_dir/err" \
    || fail "ready-rebase: verify should accept the rebased head: $(cat "$case_dir/err")"
  pass "fm-merge-word waits while checks run and accepts a green rebase of the approved head"
}

test_word_lapses_on_red_content_or_close() {
  local case_dir rc
  case_dir=$(make_case lapse-red)
  write_view "$case_dir" "$HEAD_A" OPEN '' IN_PROGRESS
  write_files "$case_dir" "@@ -1,1 +1,1 @@" new
  word "$case_dir" record task-w1 "$URL" > /dev/null 2>&1 || fail "lapse-red: record failed"
  write_view "$case_dir" "$HEAD_A" OPEN FAILURE
  set +e
  word "$case_dir" ready task-w1 2> "$case_dir/err"
  rc=$?
  set -e
  expect_code 2 "$rc" "lapse-red: a red result must lapse the word"
  assert_grep 'check ci failed' "$case_dir/err" "lapse-red: reason not named"
  set +e
  word "$case_dir" verify task-w1 "$URL" "$HEAD_A" 2> /dev/null
  rc=$?
  set -e
  expect_code 1 "$rc" "lapse-red: verify must refuse a lapsed word"
  write_view "$case_dir" "$HEAD_A" OPEN SUCCESS
  for _ in 1 2; do
    set +e
    word "$case_dir" ready task-w1 2> "$case_dir/err"
    rc=$?
    set -e
    expect_code 2 "$rc" "lapse-red: a lapsed word must not come back green"
    assert_grep 'check ci failed' "$case_dir/err" "lapse-red: a later poll lost the lapse reason"
  done
  word "$case_dir" clear task-w1 > /dev/null 2>&1 || fail "lapse-red: clear failed"
  [ ! -e "$case_dir/state/task-w1.merge-word" ] || fail "lapse-red: clear left the lapsed record"

  case_dir=$(make_case lapse-content)
  write_view "$case_dir" "$HEAD_A" OPEN '' IN_PROGRESS
  write_files "$case_dir" "@@ -1,1 +1,1 @@" new
  word "$case_dir" record task-w1 "$URL" > /dev/null 2>&1 || fail "lapse-content: record failed"
  write_view "$case_dir" "$HEAD_B" OPEN SUCCESS
  write_files "$case_dir" "@@ -1,1 +1,1 @@" changed
  set +e
  word "$case_dir" verify task-w1 "$URL" "$HEAD_B" 2> "$case_dir/err"
  rc=$?
  set -e
  expect_code 1 "$rc" "lapse-content: verify must refuse new content"
  set +e
  word "$case_dir" ready task-w1 2> "$case_dir/err"
  rc=$?
  set -e
  expect_code 2 "$rc" "lapse-content: new content must lapse the word"
  assert_grep 'beyond a rebase' "$case_dir/err" "lapse-content: reason not named"

  case_dir=$(make_case lapse-closed)
  write_view "$case_dir" "$HEAD_A" OPEN '' IN_PROGRESS
  write_files "$case_dir" "@@ -1,1 +1,1 @@" new
  word "$case_dir" record task-w1 "$URL" > /dev/null 2>&1 || fail "lapse-closed: record failed"
  write_view "$case_dir" "$HEAD_A" CLOSED SUCCESS
  set +e
  word "$case_dir" ready task-w1 2> "$case_dir/err"
  rc=$?
  set -e
  expect_code 2 "$rc" "lapse-closed: a closed pull request must lapse the word"
  write_view "$case_dir" "$HEAD_A" OPEN SUCCESS
  set +e
  word "$case_dir" ready task-w1 2> "$case_dir/err"
  rc=$?
  set -e
  expect_code 2 "$rc" "lapse-closed: a lapsed word must stay lapsed"
  assert_grep 'pull request is closed' "$case_dir/err" "lapse-closed: a later poll lost the lapse reason"
  pass "fm-merge-word lapses for good on a red result, new content, or a closed pull request"
}

# A cancelled run beside a queued re-run of the same check is re-testing.
write_cancelled_rerun_view() {
  local case_dir=$1 head=$2
  printf '%s\n' "$head" > "$case_dir/head"
  cat > "$case_dir/view.json" <<JSON
{"state":"OPEN","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"BLOCKED","headRefOid":"$head","statusCheckRollup":[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"CANCELLED","startedAt":"2026-01-01T00:00:01Z"},{"__typename":"CheckRun","name":"ci","status":"QUEUED","conclusion":"","startedAt":null}]}
JSON
}

test_cancelled_rerun_waits_instead_of_lapsing() {
  local case_dir rc
  case_dir=$(make_case cancelled-rerun)
  write_cancelled_rerun_view "$case_dir" "$HEAD_A"
  write_files "$case_dir" "@@ -1,1 +1,1 @@" new
  word "$case_dir" record task-w1 "$URL" > /dev/null 2> "$case_dir/err" \
    || fail "cancelled-rerun: record should accept a re-testing check: $(cat "$case_dir/err")"
  write_view "$case_dir" "$HEAD_A" OPEN SUCCESS
  word "$case_dir" ready task-w1 2> /dev/null || fail "cancelled-rerun: the recorded word should be ready once green"
  write_cancelled_rerun_view "$case_dir" "$HEAD_A"
  set +e
  word "$case_dir" ready task-w1 2> "$case_dir/err"
  rc=$?
  set -e
  expect_code 1 "$rc" "cancelled-rerun: a cancelled run beside a queued re-run must wait"
  word "$case_dir" verify task-w1 "$URL" "$HEAD_A" 2> "$case_dir/err" \
    || fail "cancelled-rerun: the word must survive a re-run: $(cat "$case_dir/err")"
  pass "fm-merge-word waits through a cancelled run that has a queued re-run"
}

test_transient_read_failure_keeps_the_word() {
  local case_dir rc
  case_dir=$(make_case transient)
  write_view "$case_dir" "$HEAD_A" OPEN '' IN_PROGRESS
  write_files "$case_dir" "@@ -1,1 +1,1 @@" new
  word "$case_dir" record task-w1 "$URL" > /dev/null 2>&1 || fail "transient: record failed"
  rm -f "$case_dir/view.json"
  set +e
  word "$case_dir" ready task-w1 2> /dev/null
  rc=$?
  set -e
  expect_code 3 "$rc" "transient: an unreadable forge is an error, not a lapse"
  [ -e "$case_dir/state/task-w1.merge-word" ] || fail "transient: a read failure removed the word"
  word "$case_dir" clear task-w1 --retire > /dev/null 2>&1 || fail "transient: clear --retire failed"
  [ ! -e "$case_dir/state/task-w1.merge-word" ] || fail "transient: clear left the record"
  [ ! -e "$case_dir/state/when/when-merge-word-task-w1.spec" ] || fail "transient: clear --retire left the watch"
  pass "fm-merge-word keeps the word through a transient read failure and clears it on request"
}

test_behind_or_conflicting_wakes_and_rearm_keeps_the_word() {
  local case_dir rc state
  case_dir=$(make_case needs-update)
  write_view "$case_dir" "$HEAD_A" OPEN '' IN_PROGRESS
  write_files "$case_dir" "@@ -1,1 +1,1 @@" new
  word "$case_dir" record task-w1 "$URL" > /dev/null 2>&1 || fail "needs-update: record failed"
  for state in BEHIND DIRTY; do
    write_view "$case_dir" "$HEAD_A" OPEN SUCCESS COMPLETED "$state"
    set +e
    word "$case_dir" ready task-w1 2> "$case_dir/err"
    rc=$?
    set -e
    expect_code 4 "$rc" "needs-update: a $state pull request must wake firstmate, not wait"
    assert_grep 'needs update' "$case_dir/err" "needs-update: $state reason not named"
    word "$case_dir" verify task-w1 "$URL" "$HEAD_A" 2> "$case_dir/err" \
      || fail "needs-update: a $state pull request must keep the word: $(cat "$case_dir/err")"
  done
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    "$ROOT/bin/fm-procevent-when.sh" retire merge-word-task-w1 > /dev/null 2>&1 || fail "needs-update: retire failed"
  [ ! -e "$case_dir/state/when/when-merge-word-task-w1.spec" ] || fail "needs-update: the watch was not retired"
  word "$case_dir" rearm task-w1 > "$case_dir/out" 2> "$case_dir/err" \
    || fail "needs-update: rearm failed: $(cat "$case_dir/err")"
  [ "$(cat "$case_dir/out")" = "$HEAD_A" ] || fail "needs-update: rearm changed the approved head"
  [ -e "$case_dir/state/when/when-merge-word-task-w1.spec" ] || fail "needs-update: rearm did not arm the watch"
  write_view "$case_dir" "$HEAD_B" OPEN SUCCESS
  write_files "$case_dir" "@@ -5,1 +5,1 @@" new
  word "$case_dir" ready task-w1 2> "$case_dir/err" \
    || fail "needs-update: a rebase-only update should be ready: $(cat "$case_dir/err")"
  write_files "$case_dir" "@@ -5,1 +5,1 @@" resolved
  set +e
  word "$case_dir" ready task-w1 2> "$case_dir/err"
  rc=$?
  set -e
  expect_code 2 "$rc" "needs-update: an update that changes content must lapse the word"
  set +e
  word "$case_dir" rearm task-w1 > /dev/null 2>&1
  rc=$?
  set -e
  expect_code 1 "$rc" "needs-update: rearm must refuse a lapsed word"
  pass "fm-merge-word wakes on a behind or conflicting pull request and keeps the word across a rebase-only update"
}

test_record_requires_a_green_or_pending_open_pull_request
test_ready_waits_then_fires_across_a_rebase
test_word_lapses_on_red_content_or_close
test_cancelled_rerun_waits_instead_of_lapsing
test_transient_read_failure_keeps_the_word
test_behind_or_conflicting_wakes_and_rearm_keeps_the_word
