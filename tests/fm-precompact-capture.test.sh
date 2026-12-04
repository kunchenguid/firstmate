#!/usr/bin/env bash
# Behavior tests for the PreCompact / SessionStart(compact) capture hook that
# keeps ship and scout findings from being lost to context compaction.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

HOOK="$ROOT/bin/fm-precompact-capture.sh"
TMP_ROOT=$(fm_test_tmproot fm-precompact-capture)

# make_transcript <file>: a transcript with prose, a tool call, a user turn,
# a partial first line, and an unparseable line.
make_transcript() {
  {
    printf '{"type":"assistant","message":{"content":[{"type":"text","text":"OLDEST finding: p99 is 41ms"}]}}\n'
    printf '{"type":"user","message":{"content":"a user turn that is not captured"}}\n'
    printf '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Bash","input":{"command":"ls"}}]}}\n'
    printf 'not json\n'
    printf '{"type":"assistant","message":{"content":[{"type":"text","text":"NEWEST partial conclusion: cache is stale"}]}}\n'
  } >"$1"
}

# run_hook <mode> <data> <id> <kind> <payload> [env assignments...]
run_hook() {
  local mode=$1 data=$2 id=$3 kind=$4 payload=$5
  shift 5
  printf '%s' "$payload" | env "$@" "$HOOK" "$mode" "$data" "$id" "$kind"
}

test_snapshot_keeps_assistant_prose_and_steers_the_summary() {
  local case_dir="$TMP_ROOT/snap" out side
  mkdir -p "$case_dir"
  make_transcript "$case_dir/t.jsonl"
  out=$(run_hook snapshot "$case_dir/data" scout-1 scout \
    "{\"transcript_path\":\"$case_dir/t.jsonl\",\"trigger\":\"auto\"}") \
    || fail "snapshot must exit 0"
  side="$case_dir/data/scout-1/precompact-capture.md"
  assert_present "$side" "snapshot wrote no sidecar"
  assert_contains "$(cat "$side")" "OLDEST finding: p99 is 41ms" "snapshot lost older assistant prose"
  assert_contains "$(cat "$side")" "NEWEST partial conclusion: cache is stale" "snapshot lost the newest assistant prose"
  assert_contains "$(cat "$side")" "trigger=auto" "snapshot did not record the trigger"
  assert_contains "$(cat "$side")" "$case_dir/t.jsonl" "snapshot did not record the transcript path"
  case "$(cat "$side")" in *"a user turn"*|*"tool_use"*) fail "snapshot captured a user turn or tool call" ;; esac
  assert_contains "$out" "$case_dir/data/scout-1/report.md" "a scout summary steer must name report.md"
  assert_contains "$out" "$side" "summary steer must name the sidecar"
  pass "snapshot keeps verbatim assistant prose and steers the compaction summary at the scout report"
}

test_snapshot_is_bounded_and_appends() {
  local case_dir="$TMP_ROOT/bound" side
  mkdir -p "$case_dir"
  make_transcript "$case_dir/t.jsonl"
  run_hook snapshot "$case_dir/data" ship-1 ship \
    "{\"transcript_path\":\"$case_dir/t.jsonl\",\"trigger\":\"manual\"}" FM_PRECOMPACT_MAX_BYTES=40 >/dev/null \
    || fail "bounded snapshot must exit 0"
  run_hook snapshot "$case_dir/data" ship-1 ship \
    "{\"transcript_path\":\"$case_dir/t.jsonl\",\"trigger\":\"auto\"}" FM_PRECOMPACT_MAX_BYTES=40 >/dev/null \
    || fail "second snapshot must exit 0"
  side="$case_dir/data/ship-1/precompact-capture.md"
  case "$(cat "$side")" in *"OLDEST"*) fail "the prose cap did not drop the oldest text" ;; esac
  assert_contains "$(cat "$side")" "cache is stale" "the cap must keep the newest text"
  [ "$(grep -c '^## precompact snapshot' "$side")" -eq 2 ] || fail "a second snapshot must append, not replace"
  pass "snapshot keeps only the newest prose within the cap and appends per compaction"
}

test_remind_names_the_deliverable_per_kind() {
  local out
  out=$(run_hook remind "$TMP_ROOT/d" scout-2 scout '{"hook_event_name":"SessionStart","source":"compact"}') \
    || fail "remind must exit 0"
  assert_contains "$out" "$TMP_ROOT/d/scout-2/report.md" "scout remind must name report.md"
  assert_contains "$out" "$TMP_ROOT/d/scout-2/precompact-capture.md" "remind must name the sidecar"
  out=$(run_hook remind "$TMP_ROOT/d" ship-2 ship '{}') || fail "ship remind must exit 0"
  assert_contains "$out" "$TMP_ROOT/d/ship-2/precompact-notes.md" "ship remind must name precompact-notes.md"
  case "$out" in *report.md*) fail "a ship must not be pointed at report.md" ;; esac
  pass "remind tells the model which file to merge into, report.md for scouts and precompact-notes.md for ships"
}

test_bad_input_never_blocks() {
  local case_dir="$TMP_ROOT/bad" out
  mkdir -p "$case_dir"
  for payload in '' 'not json' '{"transcript_path":"/nonexistent/t.jsonl"}' '{}'; do
    out=$(run_hook snapshot "$case_dir/data" bad-1 scout "$payload") \
      || fail "snapshot must exit 0 for payload '$payload'"
    assert_contains "$out" "report.md" "snapshot must still steer the summary for payload '$payload'"
  done
  assert_present "$case_dir/data/bad-1/precompact-capture.md" "an unreadable transcript must still leave a sidecar entry"
  assert_contains "$(cat "$case_dir/data/bad-1/precompact-capture.md")" "none readable" "an unreadable transcript must be recorded as such"
  run_hook snapshot /proc/forbidden bad-2 scout '{}' >/dev/null || fail "an unwritable data dir must not fail the hook"
  "$HOOK" bogus a b c >/dev/null 2>&1 && fail "an unknown mode must be a usage error"
  pass "unreadable payloads, transcripts, and data dirs never fail the hook"
}

fm_test_run \
  test_snapshot_keeps_assistant_prose_and_steers_the_summary \
  test_snapshot_is_bounded_and_appends \
  test_remind_names_the_deliverable_per_kind \
  test_bad_input_never_blocks
