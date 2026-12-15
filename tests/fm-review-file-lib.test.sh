#!/usr/bin/env bash
# Tests for bin/fm-review-file-lib.sh: no merge without an exact-head
# non-author review, proven only by a review file saved for that head.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-review-file-lib)
URL=https://github.com/Example/Repo/pull/12
HEAD_A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
HEAD_B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

make_home() {  # <name> [extra meta line ...]
  local home="$TMP_ROOT/$1"
  shift
  mkdir -p "$home/state" "$home/data"
  fm_write_meta "$home/state/task-r.meta" kind=ship mode=no-mistakes "${FM_TEST_AUTHOR_META[@]}" "$@"
  printf '%s\n' "$home"
}

# Run the check in a fresh shell, as a merge script would, and print the
# refusal or the proof on one line after the exit status.
check() {  # <home> <target> <head>
  FM_HOME="$1" bash -c '
    . "$1/bin/fm-pr-lib.sh" && . "$1/bin/fm-review-file-lib.sh" || exit 9
    if fm_review_file_check "$2" "$3" "$4"; then
      printf "ok %s\n" "$FM_REVIEW_FILE_PROOF"
    else
      printf "refused %s\n" "$FM_REVIEW_FILE_REFUSAL"
      exit 1
    fi' _ "$ROOT" "$2" "$3" "$1/state/task-r.meta"
}

expect_refused() {  # <label> <pattern> <home> <target> <head>
  local label=$1 pattern=$2 out rc=0
  shift 2
  out=$(check "$@") || rc=$?
  expect_code 1 "$rc" "$label: the check should refuse ($out)"
  assert_contains "$out" "$pattern" "$label: the refusal should name the missing requirement"
}

expect_ok() {  # <label> <home> <target> <head>
  local label=$1 out rc=0
  shift
  out=$(check "$@") || rc=$?
  expect_code 0 "$rc" "$label: the check should pass ($out)"
}

test_approving_non_author_file_passes() {
  local home
  home=$(make_home approve)
  fm_test_review_file "$home" "$URL" "$HEAD_A" >/dev/null || fail 'approve: could not write the review file'
  expect_ok approve "$home" "$URL" "$HEAD_A"
  fm_test_review_file "$home" "$URL" "$HEAD_B" verdict=APPROVE-WITH-NONBLOCKING >/dev/null
  expect_ok approve-nonblocking "$home" "$URL" "$HEAD_B"
  pass 'an approving review file from another model and seat at the exact head passes'
}

test_missing_file_refuses() {
  local home
  home=$(make_home missing)
  expect_refused missing 'no exact-head non-author review file exists' "$home" "$URL" "$HEAD_A"
  pass 'a merge with no review file is refused and the refusal names the missing file'
}

test_other_head_refuses() {
  local home path
  home=$(make_home other-head)
  fm_test_review_file "$home" "$URL" "$HEAD_A" >/dev/null
  # A review of another head never stands for this head.
  expect_refused other-head-path 'no exact-head non-author review file exists' "$home" "$URL" "$HEAD_B"
  # A file saved under this head that names another head is refused too.
  path=$(fm_test_review_file "$home" "$URL" "$HEAD_B" "head=$HEAD_A")
  [ -f "$path" ] || fail 'other-head: the review file was not written'
  expect_refused other-head-field "not the merge's expected head $HEAD_B" "$home" "$URL" "$HEAD_B"
  pass 'a review of another head does not authorize the merge head'
}

test_same_model_or_seat_refuses() {
  local home
  home=$(make_home same-model)
  fm_test_review_file "$home" "$URL" "$HEAD_A" model=CLAUDE-test-author tool=claude seat=claude:other >/dev/null
  expect_refused same-model "is the author's model" "$home" "$URL" "$HEAD_A"
  home=$(make_home same-seat)
  fm_test_review_file "$home" "$URL" "$HEAD_A" model=claude-other tool=claude seat=claude:default >/dev/null
  expect_refused same-seat "is the author's seat" "$home" "$URL" "$HEAD_A"
  # The author's seat includes the account the task record names.
  home=$(make_home same-account account=/accounts/charlie)
  fm_test_review_file "$home" "$URL" "$HEAD_A" author_seat=claude:/accounts/charlie \
    model=claude-other tool=claude seat=claude:/accounts/charlie >/dev/null
  expect_refused same-account "is the author's seat" "$home" "$URL" "$HEAD_A"
  home=$(make_home other-account account=/accounts/charlie)
  fm_test_review_file "$home" "$URL" "$HEAD_A" author_seat=claude:/accounts/charlie \
    model=claude-other tool=claude seat=claude:/accounts/personal >/dev/null
  expect_ok other-account "$home" "$URL" "$HEAD_A"
  pass 'a reviewer with the author model or the author seat is refused'
}

test_author_fields_must_match_the_task_record() {
  local home
  home=$(make_home author-model)
  fm_test_review_file "$home" "$URL" "$HEAD_A" author_model=gpt-test-reviewer >/dev/null
  expect_refused author-model 'but the task record names claude-test-author' "$home" "$URL" "$HEAD_A"
  home=$(make_home author-seat)
  fm_test_review_file "$home" "$URL" "$HEAD_A" author_seat=claude:elsewhere >/dev/null
  expect_refused author-seat 'but the task record names claude:default' "$home" "$URL" "$HEAD_A"
  home=$(make_home author-tool)
  fm_test_review_file "$home" "$URL" "$HEAD_A" author_tool=codex >/dev/null
  expect_refused author-tool 'but the task record names claude' "$home" "$URL" "$HEAD_A"
  # A record that names no harness cannot name the author at all.
  home="$TMP_ROOT/no-harness"
  mkdir -p "$home/state"
  fm_write_meta "$home/state/task-r.meta" kind=ship model=claude-test-author
  fm_test_review_file "$home" "$URL" "$HEAD_A" >/dev/null
  expect_refused no-harness 'names no author harness' "$home" "$URL" "$HEAD_A"
  pass 'the review file must name the author the task record names'
}

test_block_and_malformed_files_refuse() {
  local home path
  home=$(make_home block)
  fm_test_review_file "$home" "$URL" "$HEAD_A" verdict=BLOCK >/dev/null
  expect_refused block 'says BLOCK' "$home" "$URL" "$HEAD_A"
  home=$(make_home malformed)
  fm_test_review_file "$home" "$URL" "$HEAD_A" -verdict >/dev/null
  expect_refused no-verdict 'names no verdict' "$home" "$URL" "$HEAD_A"
  fm_test_review_file "$home" "$URL" "$HEAD_A" verdict=LGTM >/dev/null
  expect_refused bad-verdict 'has verdict "LGTM"' "$home" "$URL" "$HEAD_A"
  fm_test_review_file "$home" "$URL" "$HEAD_A" format=v0 >/dev/null
  expect_refused bad-format 'is format "v0"' "$home" "$URL" "$HEAD_A"
  path=$(fm_test_review_file "$home" "$URL" "$HEAD_A")
  printf 'model=claude-test-author\n' >> "$path"
  expect_refused twice 'names model twice' "$home" "$URL" "$HEAD_A"
  path=$(fm_test_review_file "$home" "$URL" "$HEAD_A")
  printf 'looks fine to me\n' >> "$path"
  expect_refused not-kv 'not key=value' "$home" "$URL" "$HEAD_A"
  fm_test_review_file "$home" "$URL" "$HEAD_A" model=default >/dev/null
  expect_refused default-reviewer 'no concrete reviewer model' "$home" "$URL" "$HEAD_A"
  fm_test_review_file "$home" "$URL" "$HEAD_A" target=https://github.com/example/other/pull/12 >/dev/null
  expect_refused other-target 'reviewed target' "$home" "$URL" "$HEAD_A"
  path=$(fm_test_review_file "$home" "$URL" "$HEAD_A")
  mv "$path" "$path.real"
  ln -s "$path.real" "$path"
  expect_refused symlink 'not a readable regular file' "$home" "$URL" "$HEAD_A"
  pass 'a BLOCK, malformed, other-target, or linked review file refuses the merge'
}

test_local_target_uses_its_own_path() {
  local home
  home=$(make_home local)
  expect_refused local-missing "data/review-file/local/task-r/$HEAD_A.review" "$home" local:task-r "$HEAD_A"
  fm_test_review_file "$home" local:task-r "$HEAD_A" >/dev/null
  expect_ok local "$home" local:task-r "$HEAD_A"
  # A pull request's review does not stand for a local landing, or the reverse.
  expect_refused local-not-pr 'no exact-head non-author review file exists' "$home" "$URL" "$HEAD_A"
  pass 'a local landing reads its review file from the task path'
}

test_unnamed_author_model_needs_another_tool() {
  local home
  # The spawn records model=default when no model was chosen, so the record
  # does not say which model wrote the head.
  for model in model=default ''; do
    home="$TMP_ROOT/unnamed-model${model:+-$model}"
    mkdir -p "$home/state"
    fm_write_meta "$home/state/task-r.meta" kind=ship harness=claude ${model:+"$model"}
    # The file's own claim about the author's model is not trusted, so a
    # reviewer on the author's tool is refused even on another seat.
    fm_test_review_file "$home" "$URL" "$HEAD_A" tool=claude model=claude-opus seat=claude:other \
      author_model=claude-sonnet >/dev/null
    expect_refused "unnamed-model-same-tool${model:+-$model}" 'a reviewer on another tool than the author' \
      "$home" "$URL" "$HEAD_A"
    fm_test_review_file "$home" "$URL" "$HEAD_A" tool=CLAUDE model=claude-opus seat=claude:other \
      author_model=default >/dev/null
    expect_refused "unnamed-model-same-tool-case${model:+-$model}" 'a reviewer on another tool than the author' \
      "$home" "$URL" "$HEAD_A"
    # A reviewer on another tool proves the head.
    fm_test_review_file "$home" "$URL" "$HEAD_A" tool=codex model=gpt-test-reviewer seat=codex:default \
      author_model=claude-sonnet >/dev/null
    expect_ok "unnamed-model-other-tool${model:+-$model}" "$home" "$URL" "$HEAD_A"
  done
  pass 'with no author model in the task record, only a reviewer on another tool proves the head'
}

test_malformed_reviewer_seat_refuses() {
  local home seat
  home=$(make_home malformed-seat)
  for seat in codex 'codex:' ':personal' 'codex: ' 'co dex:personal'; do
    fm_test_review_file "$home" "$URL" "$HEAD_A" "seat=$seat" >/dev/null
    expect_refused "malformed-seat-$seat" 'which is not <harness>:<account>' "$home" "$URL" "$HEAD_A"
  done
  pass 'a reviewer seat outside the <harness>:<account> form refuses the merge'
}

test_blank_identity_value_refuses() {
  local home key
  home=$(make_home blank-value)
  for key in format target head tool model seat author_tool author_model author_seat verdict; do
    fm_test_review_file "$home" "$URL" "$HEAD_A" "$key=   " >/dev/null
    expect_refused "blank-$key" "names an empty $key" "$home" "$URL" "$HEAD_A"
  done
  pass 'a review file with a blank or space-only required value refuses the merge'
}

fm_test_run test_approving_non_author_file_passes test_missing_file_refuses \
  test_other_head_refuses test_same_model_or_seat_refuses \
  test_author_fields_must_match_the_task_record test_block_and_malformed_files_refuse \
  test_local_target_uses_its_own_path test_unnamed_author_model_needs_another_tool \
  test_malformed_reviewer_seat_refuses test_blank_identity_value_refuses
