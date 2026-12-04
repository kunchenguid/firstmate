#!/usr/bin/env bash
# Tests for bin/fm-merge-word.sh: the captain's recorded merge word for one
# pull request, which lands it once it re-tests green and lapses on a red
# result, a closed pull request, a retargeted base branch, a new captain hold,
# or content beyond a rebase.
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
  "pr view")
    # One paused read: the first view after pause.json appears serves it once
    # release exists, so a test can act while that poll waits on the forge.
    if mv "$dir/pause.json" "$dir/paused.json" 2>/dev/null; then
      : > "$dir/paused"
      while [ ! -e "$dir/release" ]; do sleep 0.1; done
      cat "$dir/paused.json"
    else
      cat "$dir/view.json"
    fi
    ;;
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
{"state":"$state","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"$merge_state","headRefOid":"$head","baseRefName":"${BASE:-main}","statusCheckRollup":[{"__typename":"CheckRun","name":"ci","status":"$status","conclusion":"$conclusion","startedAt":"2026-01-01T00:00:01Z"}]}
JSON
}

# The pull request's files as GitHub reports them; the hunk header's line
# numbers place the edit in the base file.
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

  # A rebase onto a base that advanced elsewhere moves the head, not the patch.
  write_view "$case_dir" "$HEAD_B" OPEN SUCCESS
  write_files "$case_dir" "@@ -1,1 +1,1 @@" new
  word "$case_dir" ready task-w1 2> "$case_dir/err" \
    || fail "ready-rebase: a green rebased head should be ready: $(cat "$case_dir/err")"
  word "$case_dir" verify task-w1 "$URL" "$HEAD_B" main 2> "$case_dir/err" \
    || fail "ready-rebase: verify should accept the rebased head: $(cat "$case_dir/err")"
  pass "fm-merge-word waits while checks run and accepts a green rebase of the approved head"
}

test_moved_edit_lapses_the_word() {
  local case_dir rc
  case_dir=$(make_case moved-edit)
  write_view "$case_dir" "$HEAD_A" OPEN '' IN_PROGRESS
  write_files "$case_dir" "@@ -1,1 +1,1 @@" new
  word "$case_dir" record task-w1 "$URL" > /dev/null 2>&1 || fail "moved-edit: record failed"
  # The same edit lines placed at another position in the file.
  write_view "$case_dir" "$HEAD_B" OPEN SUCCESS
  write_files "$case_dir" "@@ -5,1 +5,1 @@" new
  set +e
  word "$case_dir" verify task-w1 "$URL" "$HEAD_B" main 2> "$case_dir/err"
  rc=$?
  set -e
  expect_code 1 "$rc" "moved-edit: verify must refuse an edit moved to another position"
  set +e
  word "$case_dir" ready task-w1 2> "$case_dir/err"
  rc=$?
  set -e
  expect_code 2 "$rc" "moved-edit: an edit moved to another position must lapse the word"
  assert_grep 'beyond a rebase' "$case_dir/err" "moved-edit: reason not named"
  pass "fm-merge-word lapses when the approved edit moves to another position"
}

test_record_refuses_without_a_working_sha256() {
  local case_dir rc tool
  case_dir=$(make_case no-sha)
  for tool in shasum sha256sum; do
    printf '#!/bin/sh\nexit 127\n' > "$case_dir/fakebin/$tool"
    chmod +x "$case_dir/fakebin/$tool"
  done
  write_view "$case_dir" "$HEAD_A" OPEN SUCCESS
  write_files "$case_dir" "@@ -1,1 +1,1 @@" new
  set +e
  word "$case_dir" record task-w1 "$URL" > /dev/null 2> "$case_dir/err"
  rc=$?
  set -e
  expect_code 3 "$rc" "no-sha: a record without a fingerprint tool must refuse"
  [ ! -e "$case_dir/state/task-w1.merge-word" ] || fail "no-sha: a record was written without a fingerprint"
  pass "fm-merge-word refuses to record a word when no SHA-256 tool works"
}

test_clear_waits_for_an_in_flight_merge() {
  local case_dir holder clearer
  case_dir=$(make_case clear-lock)
  write_view "$case_dir" "$HEAD_A" OPEN SUCCESS
  write_files "$case_dir" "@@ -1,1 +1,1 @@" new
  word "$case_dir" record task-w1 "$URL" > /dev/null 2>&1 || fail "clear-lock: record failed"
  FM_HOME="$case_dir/home" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$2" || exit 1
    : > "$3"
    while [ ! -e "$4" ]; do sleep 0.1; done
    fm_lock_release "$2"' _ "$ROOT" "$case_dir/state/.control-task-w1.lock" "$case_dir/held" "$case_dir/release" &
  holder=$!
  for _ in $(seq 50); do [ -e "$case_dir/held" ] && break; sleep 0.1; done
  [ -e "$case_dir/held" ] || fail "clear-lock: the holder never took the control lock"
  word "$case_dir" clear task-w1 > /dev/null 2>&1 &
  clearer=$!
  sleep 1
  kill -0 "$clearer" 2>/dev/null || fail "clear-lock: clear returned while a merge held the control lock"
  [ -e "$case_dir/state/task-w1.merge-word" ] || fail "clear-lock: clear removed the word during an in-flight merge"
  : > "$case_dir/release"
  wait "$holder"
  wait "$clearer" || fail "clear-lock: clear failed once the lock was free"
  [ ! -e "$case_dir/state/task-w1.merge-word" ] || fail "clear-lock: clear left the record"

  word "$case_dir" record task-w1 "$URL" > /dev/null 2>&1 || fail "clear-lock: re-record failed"
  rm -f "$case_dir/held" "$case_dir/release"
  FM_HOME="$case_dir/home" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$2" || exit 1
    : > "$3"
    while [ ! -e "$4" ]; do sleep 0.1; done
    fm_lock_release "$2"' _ "$ROOT" "$case_dir/state/.control-task-w1.lock" "$case_dir/held" "$case_dir/release" &
  holder=$!
  for _ in $(seq 50); do [ -e "$case_dir/held" ] && break; sleep 0.1; done
  word "$case_dir" clear task-w1 --retire --lock-held > /dev/null 2> "$case_dir/err" \
    || fail "clear-lock: --lock-held clear failed: $(cat "$case_dir/err")"
  [ ! -e "$case_dir/state/task-w1.merge-word" ] || fail "clear-lock: --lock-held clear left the record"
  : > "$case_dir/release"
  wait "$holder"
  pass "fm-merge-word clear waits for the task control lock unless its caller holds it"
}

test_long_task_id_arms_and_retires_its_watch() {
  local case_dir id specs
  id=task-$(printf 'x%.0s' $(seq 59))
  case_dir=$(make_case long-id)
  fm_write_meta "$case_dir/state/$id.meta" "window=fm-$id" "kind=ship" "pr=$URL"
  write_view "$case_dir" "$HEAD_A" OPEN SUCCESS
  write_files "$case_dir" "@@ -1,1 +1,1 @@" new
  word "$case_dir" record "$id" "$URL" > /dev/null 2> "$case_dir/err" \
    || fail "long-id: a 64-character task id must take a word: $(cat "$case_dir/err")"
  specs=$(find "$case_dir/state/when" -name 'when-merge-word-*.spec' | wc -l)
  [ "$specs" -eq 1 ] || fail "long-id: expected one armed merge watch, found $specs"
  word "$case_dir" clear "$id" --retire > /dev/null 2> "$case_dir/err" \
    || fail "long-id: clear --retire failed: $(cat "$case_dir/err")"
  specs=$(find "$case_dir/state/when" -name 'when-merge-word-*.spec' | wc -l)
  [ "$specs" -eq 0 ] || fail "long-id: clear --retire left the merge watch armed"
  pass "fm-merge-word arms and retires the watch for a 64-character task id"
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
  word "$case_dir" verify task-w1 "$URL" "$HEAD_A" main 2> /dev/null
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
  word "$case_dir" verify task-w1 "$URL" "$HEAD_B" main 2> "$case_dir/err"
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
{"state":"OPEN","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"BLOCKED","headRefOid":"$head","baseRefName":"main","statusCheckRollup":[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"CANCELLED","startedAt":"2026-01-01T00:00:01Z"},{"__typename":"CheckRun","name":"ci","status":"QUEUED","conclusion":"","startedAt":null}]}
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
  word "$case_dir" verify task-w1 "$URL" "$HEAD_A" main 2> "$case_dir/err" \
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
    word "$case_dir" verify task-w1 "$URL" "$HEAD_A" main 2> "$case_dir/err" \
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
  write_files "$case_dir" "@@ -1,1 +1,1 @@" new
  word "$case_dir" ready task-w1 2> "$case_dir/err" \
    || fail "needs-update: a rebase-only update should be ready: $(cat "$case_dir/err")"
  write_files "$case_dir" "@@ -1,1 +1,1 @@" resolved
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

# Oracle: the word covers the pull request into the base branch the captain
# approved (the record's header contract); a pull request retargeted to another
# branch is not what was approved, so verify refuses and ready lapses.
test_retargeted_base_lapses_the_word() {
  local case_dir rc
  case_dir=$(make_case retarget)
  write_view "$case_dir" "$HEAD_A" OPEN '' IN_PROGRESS
  write_files "$case_dir" "@@ -1,1 +1,1 @@" new
  word "$case_dir" record task-w1 "$URL" > /dev/null 2>&1 || fail "retarget: record failed"
  BASE=release write_view "$case_dir" "$HEAD_A" OPEN SUCCESS
  set +e
  word "$case_dir" verify task-w1 "$URL" "$HEAD_A" release 2> "$case_dir/err"
  rc=$?
  set -e
  expect_code 1 "$rc" "retarget: verify must refuse the approved head merging into another branch"
  assert_grep 'not the approved base branch main' "$case_dir/err" "retarget: verify refusal not explained"
  set +e
  word "$case_dir" ready task-w1 2> "$case_dir/err"
  rc=$?
  set -e
  expect_code 2 "$rc" "retarget: a retargeted pull request must lapse the word"
  assert_grep 'now targets release' "$case_dir/err" "retarget: lapse reason not named"
  pass "fm-merge-word lapses the word when the pull request is retargeted to another base branch"
}

# Oracle: a renewed captain hold ends the word (header lapse rule). A hold set
# and released between two watch polls is never seen held by ready, so the
# word must already be gone once the hold was placed.
test_hold_released_between_polls_ends_the_word() {
  local case_dir rc
  command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; return 0; }
  case_dir=$(make_case hold-between)
  fm_test_tasks_toml "$case_dir/home/.tasks.toml"
  printf '%s\n' '## In flight' '' '## Queued' '' '## Done' > "$case_dir/home/data/backlog.md"
  (cd "$case_dir/home" && tasks-axi add task-w1 "Ship the widget" --kind ship --repo sample) >/dev/null \
    || fail "hold-between: could not create the task"
  write_view "$case_dir" "$HEAD_A" OPEN '' IN_PROGRESS
  write_files "$case_dir" "@@ -1,1 +1,1 @@" new
  word "$case_dir" record task-w1 "$URL" > /dev/null 2> "$case_dir/err" \
    || fail "hold-between: record failed: $(cat "$case_dir/err")"
  captain() {
    PATH="$case_dir/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$case_dir/home" \
      FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/home/data" \
      FM_CONFIG_OVERRIDE="$case_dir/home/config" "$ROOT/bin/fm-captain-hold.sh" "$@"
  }
  captain hold task-w1 --reason "captain must look again" > /dev/null 2> "$case_dir/err" \
    || fail "hold-between: hold failed: $(cat "$case_dir/err")"
  printf 'Go ahead.\n' > "$case_dir/go.txt"
  captain answer task-w1 --decision-file "$case_dir/go.txt" --release > /dev/null 2> "$case_dir/err" \
    || fail "hold-between: release failed: $(cat "$case_dir/err")"
  write_view "$case_dir" "$HEAD_A" OPEN SUCCESS
  set +e
  word "$case_dir" verify task-w1 "$URL" "$HEAD_A" main 2> "$case_dir/err"
  rc=$?
  set -e
  expect_code 1 "$rc" "hold-between: verify must refuse a word given before a later hold"
  set +e
  word "$case_dir" ready task-w1 2> "$case_dir/err"
  rc=$?
  set -e
  expect_code 2 "$rc" "hold-between: ready must not fire a word given before a later hold"
  pass "fm-merge-word ends the word when the task is held again, even if released before the watch polls"
}

# Oracle: a lapse ends the word a poll judged, never a newer one (header: a
# word is replaced only by record or clear). A poll that read the old word and
# waits on the forge while the captain's fresh word is recorded must not lapse
# that fresh word when its stale read finally comes back red.
test_stale_poll_does_not_lapse_a_fresh_word() {
  local case_dir poller rc
  case_dir=$(make_case stale-poll)
  write_view "$case_dir" "$HEAD_A" OPEN '' IN_PROGRESS
  write_files "$case_dir" "@@ -1,1 +1,1 @@" new
  word "$case_dir" record task-w1 "$URL" > /dev/null 2>&1 || fail "stale-poll: first record failed"
  write_view "$case_dir" "$HEAD_A" OPEN FAILURE
  mv "$case_dir/view.json" "$case_dir/pause.json"
  word "$case_dir" ready task-w1 2> "$case_dir/poll-err" &
  poller=$!
  for _ in $(seq 50); do [ -e "$case_dir/paused" ] && break; sleep 0.1; done
  [ -e "$case_dir/paused" ] || fail "stale-poll: the poll never reached the forge read"
  write_view "$case_dir" "$HEAD_B" OPEN '' IN_PROGRESS
  word "$case_dir" record task-w1 "$URL" > /dev/null 2>&1 || fail "stale-poll: fresh record failed"
  : > "$case_dir/release"
  set +e
  wait "$poller"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "stale-poll: a red stale read must not report ready"
  set +e
  word "$case_dir" verify task-w1 "$URL" "$HEAD_B" main 2> "$case_dir/err"
  rc=$?
  set -e
  expect_code 0 "$rc" "stale-poll: the fresh word must survive the stale poll ($(cat "$case_dir/poll-err"))"
  pass "fm-merge-word never lapses a word recorded while a stale poll was reading"
}

test_record_requires_a_green_or_pending_open_pull_request
test_stale_poll_does_not_lapse_a_fresh_word
test_ready_waits_then_fires_across_a_rebase
test_moved_edit_lapses_the_word
test_record_refuses_without_a_working_sha256
test_clear_waits_for_an_in_flight_merge
test_long_task_id_arms_and_retires_its_watch
test_word_lapses_on_red_content_or_close
test_cancelled_rerun_waits_instead_of_lapsing
test_transient_read_failure_keeps_the_word
test_behind_or_conflicting_wakes_and_rearm_keeps_the_word
test_retargeted_base_lapses_the_word
test_hold_released_between_polls_ends_the_word
