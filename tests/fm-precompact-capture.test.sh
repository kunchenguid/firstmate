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

# run_hook <mode> <data> <id> <kind> <payload>: records kind= in the task's
# meta under <data>/state, the way fm-spawn and fm-promote do, then runs the hook.
run_hook() {
  local mode=$1 data=$2 id=$3 kind=$4 payload=$5
  mkdir -p "$data/state" 2>/dev/null && printf 'kind=%s\n' "$kind" >"$data/state/$id.meta" 2>/dev/null
  printf '%s' "$payload" | "$HOOK" "$mode" "$data/state" "$data" "$id"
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
  local case_dir="$TMP_ROOT/bound" side filler
  mkdir -p "$case_dir"
  filler=$(head -c 70000 /dev/zero | tr '\0' 'x')
  {
    printf '{"type":"assistant","message":{"content":[{"type":"text","text":"OLDEST finding"}]}}\n'
    printf '{"type":"assistant","message":{"content":[{"type":"text","text":"%s"}]}}\n' "$filler"
    printf '{"type":"assistant","message":{"content":[{"type":"text","text":"NEWEST: cache is stale"}]}}\n'
  } >"$case_dir/t.jsonl"
  run_hook snapshot "$case_dir/data" ship-1 ship \
    "{\"transcript_path\":\"$case_dir/t.jsonl\",\"trigger\":\"manual\"}" >/dev/null \
    || fail "bounded snapshot must exit 0"
  run_hook snapshot "$case_dir/data" ship-1 ship \
    "{\"transcript_path\":\"$case_dir/t.jsonl\",\"trigger\":\"auto\"}" >/dev/null \
    || fail "second snapshot must exit 0"
  side="$case_dir/data/ship-1/precompact-capture.md"
  case "$(cat "$side")" in *"OLDEST"*) fail "the prose cap did not drop the oldest text" ;; esac
  assert_contains "$(cat "$side")" "cache is stale" "the cap must keep the newest text"
  [ "$(wc -c <"$side")" -lt 140000 ] || fail "each snapshot must stay within the prose cap"
  [ "$(grep -c '^## precompact snapshot' "$side")" -eq 2 ] || fail "a second snapshot must append, not replace"
  pass "snapshot keeps only the newest prose within the cap and appends per compaction"
}

test_large_transcript_reads_only_whole_records_in_the_last_4mib() {
  local case_dir="$TMP_ROOT/large" side t window=4194304 older_len cut_len size cut
  mkdir -p "$case_dir"
  t="$case_dir/t.jsonl"
  printf '{"type":"assistant","message":{"content":[{"type":"text","text":"OLDER finding outside the window"}]}}\n' >"$t"
  older_len=$(wc -c <"$t")
  {
    printf '{"type":"assistant","message":{"content":[{"type":"text","text":"CUT record head '
    head -c "$((window + 1000))" /dev/zero | tr '\0' 'x'
    printf ' CUT_RECORD_TAIL"}]}}\n'
  } >>"$t"
  cut_len=$(($(wc -c <"$t") - older_len))
  printf '{"type":"assistant","message":{"content":[{"type":"text","text":"NEWER finding: retry budget is 3"}]}}\n' >>"$t"
  size=$(wc -c <"$t")
  cut=$((size - window))
  [ "$cut" -gt "$older_len" ] && [ "$cut" -lt "$((older_len + cut_len))" ] \
    || fail "fixture: the 4 MiB boundary must fall inside the middle record"
  run_hook snapshot "$case_dir/data" ship-3 ship \
    "{\"transcript_path\":\"$t\",\"trigger\":\"auto\"}" >/dev/null \
    || fail "large-transcript snapshot must exit 0"
  side="$case_dir/data/ship-3/precompact-capture.md"
  assert_contains "$(cat "$side")" "NEWER finding: retry budget is 3" "a large transcript lost the newer finding"
  case "$(cat "$side")" in *"OLDER finding"*) fail "text before the 4 MiB window must be excluded" ;; esac
  case "$(cat "$side")" in *"CUT_RECORD_TAIL"*) fail "the record cut by the 4 MiB boundary must be skipped" ;; esac
  pass "a transcript over 4 MiB skips the record cut at the window edge and keeps the newer findings"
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

test_promoted_scout_is_pointed_at_the_ship_file() {
  local data="$TMP_ROOT/promo" out
  run_hook remind "$data" promo-1 scout '{}' >/dev/null || fail "scout remind must exit 0"
  printf 'kind=scout\nmode=no-mistakes\nkind=ship\n' >"$data/state/promo-1.meta"
  out=$(printf '{}' | "$HOOK" remind "$data/state" "$data" promo-1) || fail "promoted remind must exit 0"
  assert_contains "$out" "$data/promo-1/precompact-notes.md" "a promoted scout must be pointed at precompact-notes.md"
  case "$out" in *report.md*) fail "a promoted scout must not be pointed at report.md" ;; esac
  out=$(printf '{}' | "$HOOK" snapshot "$data/state" "$data" promo-1) || fail "promoted snapshot must exit 0"
  assert_contains "$out" "$data/promo-1/precompact-notes.md" "a promoted scout's summary steer must name precompact-notes.md"
  pass "the hook reads the role from the task meta at run time, so a promoted scout writes ship notes"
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
  printf '{}' | "$HOOK" snapshot /proc/forbidden /proc/forbidden bad-2 >/dev/null || fail "an unwritable data dir must not fail the hook"
  "$HOOK" bogus a b c >/dev/null 2>&1 && fail "an unknown mode must be a usage error"
  pass "unreadable payloads, transcripts, and data dirs never fail the hook"
}

fm_test_run \
  test_snapshot_keeps_assistant_prose_and_steers_the_summary \
  test_snapshot_is_bounded_and_appends \
  test_large_transcript_reads_only_whole_records_in_the_last_4mib \
  test_remind_names_the_deliverable_per_kind \
  test_promoted_scout_is_pointed_at_the_ship_file \
  test_bad_input_never_blocks
