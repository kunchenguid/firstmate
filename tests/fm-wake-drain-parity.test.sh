#!/usr/bin/env bash
# tests/fm-wake-drain-parity.test.sh - the drain's batched, cursor-backed reads
# must print what the file-by-file and whole-log reads print, on a synthetic
# home with many status logs, and must fall back to them when a cursor or the
# presentation manifest cannot be trusted.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"
# shellcheck source=tests/wake-drain-fixture.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-drain-fixture.sh"

DRAIN="$ROOT/bin/fm-wake-drain.sh"
TMP_ROOT=$(fm_test_tmproot fm-wake-drain-parity-tests)
unset FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_SUPERVISION_ACTOR
export FM_SUPERVISION_MODEL=autoarm

# File-by-file readers that answer exactly what the built-in ones answer.
cat > "$TMP_ROOT/identity" <<'SH'
#!/usr/bin/env bash
unset FM_STATUS_IDENTITY_READER FM_STATUS_SIZE_READER FM_STATUS_SPAN_READER
. "$FM_TEST_CLASSIFY_LIB"
_fm_open_decisions_file_ident "$1"
SH
cat > "$TMP_ROOT/size" <<'SH'
#!/usr/bin/env bash
wc -c < "$1"
SH
cat > "$TMP_ROOT/span" <<'SH'
#!/usr/bin/env bash
tail -c "+$(($2 + 1))" "$1" | head -c "$3"
SH
chmod +x "$TMP_ROOT/identity" "$TMP_ROOT/size" "$TMP_ROOT/span"
export FM_TEST_CLASSIFY_LIB="$ROOT/bin/fm-classify-lib.sh"

new_home() {  # <name>
  HOME_DIR="$TMP_ROOT/$1"
  make_large_wake_home "$HOME_DIR" 16 40 || fail "could not build the $1 fixture home"
  printf 'note: sample answer for the reader\n' >> "$HOME_DIR/state/sample-task-003.status"
  FM_STATE_OVERRIDE="$HOME_DIR/state" bash -c '. "$1"; fm_wake_append signal sample-task-005.status "signal: x"' \
    _ "$ROOT/bin/fm-wake-lib.sh" || fail "could not queue a wake"
  touch "$HOME_DIR/state/.last-watcher-beat"
}

run_drain() {  # [<env-assignment>...]
  env "$@" FM_HOME="$HOME_DIR" "$DRAIN" 2>/dev/null | sed -E "s|$HOME_DIR|HOME|g; s/^[0-9]{10}	/EPOCH	/"
}

committed_offsets() { cut -f 1,3,4 "$HOME_DIR/state/.status-presentation-cursor"; }

# Each task's decisions from the cursor-free whole-log fold.
whole_log_fold() {
  bash -c '
    . "$1"
    for f in "$2"/*.status; do
      task=${f##*/}; task=${task%.status}
      status_open_decisions "$f" | while IFS= read -r line || [ -n "$line" ]; do printf "%s\t%s\n" "$task" "$line"; done
    done
  ' _ "$FM_TEST_CLASSIFY_LIB" "$HOME_DIR/state"
}

snapshot_fold() {
  bash -c '. "$1"; scan_open_decisions_snapshot "$2" "$(status_presentation_snapshot "$2")"' \
    _ "$FM_TEST_CLASSIFY_LIB" "$HOME_DIR/state"
}

test_every_read_path_prints_the_same_drain() {
  local expected expected_offsets section
  new_home batched
  expected=$(run_drain)
  expected_offsets=$(committed_offsets)
  for section in 'UNREAD STATUS' 'STATUS OUTCOME BACKSTOP' 'OPEN DECISIONS (' 'BRANCH OUTCOMES (' 'wake annotation:'; do
    assert_contains "$expected" "$section" "the fixture drain has no $section to compare"
  done

  new_home per-file
  [ "$(run_drain FM_STATUS_IDENTITY_READER="$TMP_ROOT/identity" FM_STATUS_SIZE_READER="$TMP_ROOT/size" \
    FM_STATUS_SPAN_READER="$TMP_ROOT/span")" = "$expected" ] || fail "file-by-file reads printed a different drain"
  [ "$(committed_offsets)" = "$expected_offsets" ] || fail "file-by-file reads committed different offsets"

  new_home cold
  rm -f "$HOME_DIR"/state/.*.open-decisions-cursor
  [ "$(run_drain)" = "$expected" ] || fail "a drain without decision cursors printed a different drain"
  [ "$(committed_offsets)" = "$expected_offsets" ] || fail "a drain without decision cursors committed different offsets"
  pass "batched, file-by-file, and cursor-free reads print and commit the same drain"
}

test_decision_cursor_is_dropped_when_it_no_longer_describes_the_log() {
  local state before cursor
  new_home invalid
  state="$HOME_DIR/state"
  cursor="$state/.sample-task-001.open-decisions-cursor"
  before=$(whole_log_fold)
  [ -n "$before" ] || fail "the fixture has no open decision to fold"
  [ "$(snapshot_fold)" = "$before" ] || fail "the warm fold differs from the whole-log fold"

  sed 's/^version=/version=0/; /order-/d' "$cursor" > "$cursor.new" && mv "$cursor.new" "$cursor"
  [ "$(snapshot_fold)" = "$before" ] || fail "a cursor from another fold version was trusted"

  sed 's/^ident=/ident=other-/; /order-/d' "$cursor" > "$cursor.new" && mv "$cursor.new" "$cursor"
  [ "$(snapshot_fold)" = "$before" ] || fail "a cursor for another file identity was trusted"

  printf 'garbage\0garbage' > "$cursor"
  [ "$(snapshot_fold 2>/dev/null)" = "$before" ] || fail "a corrupt cursor was trusted"

  printf 'resolved [key=order-sample-task-001]: first\n' >> "$state/sample-task-001.status"
  [ "$(snapshot_fold)" = "$(whole_log_fold)" ] || fail "an appended resolution was missed"
  assert_not_contains "$(snapshot_fold)" order-sample-task-001 "an appended resolution left its decision open"

  printf 'needs-decision [key=fresh]: pick a sample\n' > "$state/replacement"
  mv "$state/replacement" "$state/sample-task-002.status"
  printf 'blocked [key=short]: truncated log\n' > "$state/sample-task-003.status"
  sed 's/^kind=.*/kind=secondmate/' "$state/sample-task-005.meta" > "$state/meta" && mv "$state/meta" "$state/sample-task-005.meta"
  printf 'done: finished\n' >> "$state/sample-task-005.status"
  rm -f "$state/sample-task-006.status"
  [ "$(snapshot_fold)" = "$(whole_log_fold)" ] \
    || fail "a replaced, truncated, re-kinded, or removed log kept stale decisions"
  assert_contains "$(snapshot_fold)" $'sample-task-002\tfresh' "the replaced log's own decision is missing"
  pass "a decision cursor is used only for the exact log, endpoint, kind, and fold version it was folded from"
}

test_acknowledgement_after_a_batched_drain_keeps_later_wakes() {
  local err ack=()
  new_home acknowledge
  err=$(FM_HOME="$HOME_DIR" "$DRAIN" 2>&1 >/dev/null)
  FM_STATE_OVERRIDE="$HOME_DIR/state" bash -c '. "$1"; fm_wake_append signal sample-task-006.status "signal: later"' \
    _ "$ROOT/bin/fm-wake-lib.sh" || fail "could not queue the later wake"
  read -r -a ack <<< "$(printf '%s\n' "$err" | sed -n 's/^WAKE_ACK_REQUIRED:.*fm-wake-drain.sh //p')"
  [ "${#ack[@]}" -gt 0 ] || fail "the drain printed no acknowledgement command: $err"
  FM_HOME="$HOME_DIR" "$DRAIN" "${ack[@]}" >/dev/null 2>&1 || fail "the acknowledgement failed"
  [ "$(cut -f 2,4 "$HOME_DIR/state/.wake-queue")" = $'2\tsample-task-006.status' ] \
    || fail "the acknowledgement left the wrong queue: $(cat "$HOME_DIR/state/.wake-queue")"
  [ ! -L "$HOME_DIR/state/.wake-queue.lock" ] || fail "the acknowledgement kept the queue lock"
  pass "acknowledging a drain consumes exactly its rows and leaves a later wake queued"
}

test_task_id_with_a_leading_dash_is_presented() {
  local out
  new_home dash
  printf 'note: dashed answer\n' > "$HOME_DIR/state/-x.status"
  out=$(run_drain)
  assert_contains "$out" '-x note: dashed answer' "a task id with a leading dash lost its unread line"
  assert_contains "$out" 'OPEN DECISIONS (' "a task id with a leading dash suppressed the presentation"
  pass "a task id with a leading dash is presented like any other"
}

test_untrusted_manifest_presents_nothing_and_is_left_alone() {
  local manifest original bad out
  new_home manifest
  manifest="$HOME_DIR/state/.status-presentation-cursor"
  original=$(cat "$manifest")
  for bad in $'sample-task-001\tident-only' "$(head -n 1 "$manifest")" $'sample-task-099\tident\t12x\t0' $'sample-task-099\tident\t1\t0\tresults\textra'; do
    printf '%s\n%s\n' "$original" "$bad" > "$manifest"
    out=$(run_drain) || true
    assert_not_contains "$out" 'OPEN DECISIONS (' "a drain presented from an untrusted manifest ($bad)"
    [ "$(cat "$manifest")" = "$original"$'\n'"$bad" ] || fail "an untrusted manifest was rewritten ($bad)"
  done
  printf '%s\n' "$original" > "$manifest"
  assert_contains "$(run_drain)" 'OPEN DECISIONS (' "the repaired manifest did not present"
  pass "a malformed or duplicated manifest row presents nothing and commits nothing"
}

test_every_read_path_prints_the_same_drain
test_decision_cursor_is_dropped_when_it_no_longer_describes_the_log
test_acknowledgement_after_a_batched_drain_keeps_later_wakes
test_task_id_with_a_leading_dash_is_presented
test_untrusted_manifest_presents_nothing_and_is_left_alone
