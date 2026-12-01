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
  [ ! -e "$case_dir/state/task-w1.merge-word" ] || fail "lapse-red: the record survived a red result"
  write_view "$case_dir" "$HEAD_A" OPEN SUCCESS
  set +e
  word "$case_dir" ready task-w1 2> /dev/null
  rc=$?
  set -e
  expect_code 2 "$rc" "lapse-red: a lapsed word must not come back green"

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
  [ ! -e "$case_dir/state/task-w1.merge-word" ] || fail "lapse-closed: the record survived a close"
  pass "fm-merge-word lapses for good on a red result, new content, or a closed pull request"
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

test_record_requires_a_green_or_pending_open_pull_request
test_ready_waits_then_fires_across_a_rebase
test_word_lapses_on_red_content_or_close
test_transient_read_failure_keeps_the_word
