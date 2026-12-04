#!/usr/bin/env bash
# Opt-in record-age reminders through the watcher's real queue interface.
# No endpoint, harness process, model call, or remote host is needed.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-open-decisions)
export FM_HOME="$TMP_ROOT" FM_STATE_OVERRIDE="$TMP_ROOT/state"
export FM_CONFIG_OVERRIDE="$TMP_ROOT/config"
mkdir -p "$FM_STATE_OVERRIDE" "$FM_CONFIG_OVERRIDE"
# shellcheck source=bin/fm-watch.sh
. "$ROOT/bin/fm-watch.sh"

FM_OPEN_DECISION_OVERDUE_SECS=100
FM_OPEN_DECISION_BACKOFF_MAX_SECS=400

reset_case() {
  rm -f -- "$STATE"/* "$STATE"/.[!.]* "$CONFIG"/*
  OPEN_DECISION_REMINDER=
}

count_wakes() {
  if [ -f "$FM_WAKE_QUEUE" ]; then wc -l < "$FM_WAKE_QUEUE" | tr -d ' '; else printf 0; fi
}

test_disabled() {
  reset_case
  printf 'needs-decision [at=1000] [key=api]: choose\n' > "$STATE/worker.status"
  open_decision_reminder_tick 1200
  [ "$(count_wakes)" = 0 ] || fail "disabled flag queued a reminder"
  [ ! -e "$STATE/.worker.open-decisions-cursor.timed" ] || fail "disabled flag folded status"
  pass "absent flag emits nothing and does not fold status"
}

test_oldest_and_backoff() {
  reset_case
  touch "$CONFIG/open-decision-reminders"
  printf 'needs-decision [at=1000] [key=older]: choose\nworking: continuing\n' > "$STATE/z-worker.status"
  printf 'blocked [at=1050] [key=newer]: help\n' > "$STATE/a-worker.status"
  open_decision_reminder_tick 1099
  [ "$(count_wakes)" = 0 ] || fail "not-yet-overdue key queued a reminder"
  open_decision_reminder_tick 1200
  [ "$(count_wakes)" = 1 ] || fail "oldest overdue key did not queue exactly one wake"
  [ "$OPEN_DECISION_REMINDER" = 'check: open decision overdue: z-worker key=older age=200s' ] \
    || fail "reminder did not select the oldest durable record: $OPEN_DECISION_REMINDER"
  open_decision_reminder_tick 1200
  [ "$(count_wakes)" = 2 ] || fail "another overdue key inherited the oldest key's backoff"
  open_decision_reminder_tick 1299
  [ "$(count_wakes)" = 2 ] || fail "same key repeated before its first backoff"
  open_decision_reminder_tick 1300
  [ "$(count_wakes)" = 3 ] || fail "first repeat did not become due"
  open_decision_reminder_tick 1300
  [ "$(count_wakes)" = 4 ] || fail "second key did not repeat independently"
  open_decision_reminder_tick 1499
  [ "$(count_wakes)" = 4 ] || fail "repeat interval did not double"
  open_decision_reminder_tick 1500
  open_decision_reminder_tick 1500
  [ "$(count_wakes)" = 6 ] || fail "doubled backoff did not expire"
  open_decision_reminder_tick 1899
  [ "$(count_wakes)" = 6 ] || fail "capped interval fired early"
  open_decision_reminder_tick 1900
  open_decision_reminder_tick 1900
  open_decision_reminder_tick 2300
  open_decision_reminder_tick 2300
  [ "$(count_wakes)" = 10 ] || fail "backoff did not stay bounded at the cap"
  pass "oldest key surfaces once, and independent per-key backoff doubles up to its cap"
}

assert_distinct_reminder_identities() {  # <older-task> <older-key> <newer-task> <newer-key>
  local older_task=$1 older_key=$2 newer_task=$3 newer_key=$4 now count=0
  reset_case
  touch "$CONFIG/open-decision-reminders"
  printf 'needs-decision [at=1000] [key=%s]: choose\n' "$older_key" > "$STATE/$older_task.status"
  printf 'blocked [at=1050] [key=%s]: help\n' "$newer_key" >> "$STATE/$newer_task.status"
  for now in 1200 1300 1500 1900 2300; do
    if [ "$count" -gt 0 ]; then
      open_decision_reminder_tick "$((now - 1))"
      [ "$(count_wakes)" = "$count" ] || fail "numeric-looking identity repeated before its backoff"
    fi
    open_decision_reminder_tick "$now"
    count=$((count + 1))
    [ "$(count_wakes)" = "$count" ] || fail "older numeric-looking identity did not become due"
    [ "$OPEN_DECISION_REMINDER" = "check: open decision overdue: $older_task key=$older_key age=$((now - 1000))s" ] \
      || fail "older numeric-looking identity was not selected: $OPEN_DECISION_REMINDER"
    open_decision_reminder_tick "$((now + 1))"
    count=$((count + 1))
    [ "$(count_wakes)" = "$count" ] || fail "distinct numeric-looking identity inherited another identity's backoff"
    [ "$OPEN_DECISION_REMINDER" = "check: open decision overdue: $newer_task key=$newer_key age=$((now + 1 - 1050))s" ] \
      || fail "newer numeric-looking identity was not selected: $OPEN_DECISION_REMINDER"
    open_decision_reminder_tick "$((now + 1))"
    [ "$(count_wakes)" = "$count" ] || fail "numeric-looking identity repeated without waiting"
  done
}

test_numeric_keys_are_distinct() {
  assert_distinct_reminder_identities worker 1 worker 01
  pass "keys 1 and 01 receive separate reminders and retain independent bounded backoff"
}

test_numeric_tasks_are_distinct() {
  assert_distinct_reminder_identities 1 api 01 api
  pass "tasks 1 and 01 receive separate reminders and retain independent bounded backoff"
}

test_resolution_and_reopen() {
  reset_case
  touch "$CONFIG/open-decision-reminders"
  printf 'needs-decision [at=1000] [key=api]: choose\n' > "$STATE/worker.status"
  open_decision_reminder_tick 1200
  printf 'resolved [at=1201] [key=api]: answered\n' >> "$STATE/worker.status"
  open_decision_reminder_tick 1600
  [ "$(count_wakes)" = 1 ] || fail "resolved key kept generating reminders"
  printf 'blocked [at=1600] [key=api]: new episode\n' >> "$STATE/worker.status"
  open_decision_reminder_tick 1700
  [ "$(count_wakes)" = 2 ] || fail "reopened key inherited the resolved episode's backoff"
  pass "resolution stops reminders immediately and a later episode starts fresh"
}

# A call held on another task with this one as its origin is a wait only while
# the task is parked on an open decision of its own: a scout still working beside
# it keeps its wedge ladder and its reminders.
test_origin_linked_captain_call() {
  local record
  command -v tasks-axi >/dev/null 2>&1 \
    || fail "tasks-axi is required (origin-linked captain call)"
  reset_case
  mkdir -p "$FM_HOME/data"
  fm_test_tasks_toml "$FM_HOME/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$FM_HOME/data/backlog.md"
  (cd "$FM_HOME" && tasks-axi add scout 'investigate the board' --file data/backlog.md) >/dev/null 2>&1 \
    || fail "could not add the scout row"
  "$ROOT/bin/fm-captain-hold.sh" hold scout-call --title 'the call scout raised' \
    --reason 'awaiting the captain on the board' --origin scout >/dev/null 2>&1 \
    || fail "could not hold the origin-linked call"

  touch "$CONFIG/open-decision-reminders"
  printf 'needs-decision [at=1000] [key=board]: choose\nworking [at=1100]: still investigating\n' \
    > "$STATE/scout.status"
  if record=$(wedge_wait_evidence scout); then
    fail "a working scout's wedge was deferred to its origin-linked call: $record"
  fi
  open_decision_reminder_tick 1200
  [ "$(count_wakes)" = 1 ] || fail "a working scout's overdue key was hidden by its origin-linked call"

  reset_case
  touch "$CONFIG/open-decision-reminders"
  printf 'needs-decision [at=1000] [key=board]: choose\n' > "$STATE/scout.status"
  record=$(wedge_wait_evidence scout) \
    || fail "a scout parked on its decision was not bounded by its origin-linked call"
  [ "${record%%$'\037'*}" = 'captain hold' ] \
    || fail "a parked scout's wait was not read from the backlog: $record"
  open_decision_reminder_tick 1200
  [ "$(count_wakes)" = 0 ] || fail "a parked scout's overdue key reminded despite its origin-linked call"

  rm -rf -- "$FM_HOME/data" "$FM_HOME/.tasks.toml"
  pass "an origin-linked captain call bounds a parked scout and leaves a working one its alarms"
}

test_wait_exemptions() {
  reset_case
  touch "$CONFIG/open-decision-reminders"
  printf 'needs-decision [at=1000] [key=api]: choose\npaused [at=1050]: validation in flight\n' > "$STATE/paused.status"
  printf 'needs-decision [at=1000] [key=api]: choose\ncaptain-held [at=1050] [key=api]: transferred\n' > "$STATE/transferred.status"
  printf 'needs-decision [at=1000] [key=api]: choose\n' > "$STATE/backlog-held.status"
  # The watcher already delegates backlog ownership to this predicate.
  task_captain_call_open() { [ "$1" = backlog-held ]; }
  open_decision_reminder_tick 1200
  [ "$(count_wakes)" = 0 ] || fail "a declared wait or captain hold queued a reminder"
  printf 'working [at=1201]: resumed\n' >> "$STATE/paused.status"
  open_decision_reminder_tick 1201
  [ "$(count_wakes)" = 1 ] || fail "ending a pause hid the still-open key"
  pass "paused waits, verified transfers, and backlog captain holds are exempt"
}

# A child home's captain hold relayed on its parent channel is already in the
# captain's hands: the structured key prefix exempts it, never the note text.
test_relayed_captain_hold_is_exempt_by_key() {
  reset_case
  touch "$CONFIG/open-decision-reminders"
  printf 'needs-decision [key=captain-hold-api-1] [at=1000]: captain hold api: choose\n' > "$STATE/mate.status"
  printf 'needs-decision [at=1000] [key=rollout]: captain-hold-api-1 is waiting on the captain\n' > "$STATE/prose.status"
  printf 'needs-decision [at=1000] [key=x-captain-hold-1]: choose\n' > "$STATE/infix.status"
  printf 'blocked [at=1000] [key=api]: help\n' > "$STATE/worker.status"
  open_decision_reminder_tick 1200
  open_decision_reminder_tick 1200
  open_decision_reminder_tick 1200
  open_decision_reminder_tick 1200
  [ "$(count_wakes)" = 3 ] || fail "expected exactly the three non-hold keys to remind: $(cat "$FM_WAKE_QUEUE")"
  grep -F 'mate key=captain-hold-api-1' "$FM_WAKE_QUEUE" >/dev/null \
    && fail "a relayed captain-hold key queued a reminder"
  grep -F 'prose key=rollout' "$FM_WAKE_QUEUE" >/dev/null \
    || fail "note prose naming a captain hold exempted an ordinary key"
  grep -F 'infix key=x-captain-hold-1' "$FM_WAKE_QUEUE" >/dev/null \
    || fail "a key merely containing captain-hold was exempted"
  grep -F 'worker key=api' "$FM_WAKE_QUEUE" >/dev/null \
    || fail "an unrelated open key stopped reminding"
  pass "captain-hold- keys are exempt by prefix while unrelated and prose-only keys still remind"
}

# The structured [until=YYYY-MM-DD] field hold --until publishes re-arms the
# relayed key from 00:00 UTC on that date; prose and malformed fields never
# silence a key.
test_relayed_captain_hold_until_rearms() {
  reset_case
  touch "$CONFIG/open-decision-reminders"
  # 1970-01-02T00:00:00Z is epoch 86400.
  printf 'needs-decision [key=captain-hold-api-1] [until=1970-01-02] [at=1000]: captain hold api: choose\n' > "$STATE/dated.status"
  printf 'needs-decision [key=captain-hold-api-2] [at=1000]: captain hold api: revisit [until=1970-01-01]\n' > "$STATE/prose.status"
  open_decision_reminder_tick 86399
  [ "$(count_wakes)" = 0 ] || fail "a dated relayed hold reminded before its date: $(cat "$FM_WAKE_QUEUE")"
  open_decision_reminder_tick 86400
  [ "$(count_wakes)" = 1 ] || fail "a dated relayed hold did not re-arm on its date"
  [ "$OPEN_DECISION_REMINDER" = 'check: open decision overdue: dated key=captain-hold-api-1 age=85400s' ] \
    || fail "the re-armed reminder named the wrong key: $OPEN_DECISION_REMINDER"
  open_decision_reminder_tick 86400
  [ "$(count_wakes)" = 1 ] || fail "an [until=] date written in note prose re-armed a relayed hold"
  printf 'needs-decision [key=captain-hold-api-3] [until=soon] [at=1000]: captain hold api: choose\n' > "$STATE/malformed.status"
  open_decision_reminder_tick 86400
  [ "$(count_wakes)" = 2 ] || fail "a malformed [until=] field silenced a relayed hold"
  pass "a structured [until=] date re-arms a relayed hold; prose never does and a malformed one re-arms at once"
}

# A still-open key republished with only a new [at=] keeps its backoff instead
# of restarting at the threshold; a changed note is a new episode.
test_unchanged_republish_keeps_backoff() {
  reset_case
  touch "$CONFIG/open-decision-reminders"
  printf 'needs-decision [at=1000] [key=api]: choose\n' > "$STATE/worker.status"
  open_decision_reminder_tick 1200
  open_decision_reminder_tick 1300
  [ "$(count_wakes)" = 2 ] || fail "the first two reminders did not fire"
  # The next delay is now 200s. A restarted ramp would fire 100s after 1310.
  printf 'needs-decision [at=1310] [key=api]: choose\n' >> "$STATE/worker.status"
  open_decision_reminder_tick 1450
  [ "$(count_wakes)" = 2 ] || fail "an unchanged republish restarted the backoff at the threshold"
  open_decision_reminder_tick 1500
  [ "$(count_wakes)" = 3 ] || fail "the preserved backoff did not expire"
  [ "$OPEN_DECISION_REMINDER" = 'check: open decision overdue: worker key=api age=500s' ] \
    || fail "an unchanged republish lost the decision's first opened time: $OPEN_DECISION_REMINDER"
  # The next delay is now 400s, so only a new episode fires at 1700.
  printf 'needs-decision [at=1600] [key=api]: choose differently\n' >> "$STATE/worker.status"
  open_decision_reminder_tick 1700
  [ "$(count_wakes)" = 4 ] || fail "a changed note inherited the previous episode's backoff"
  [ "$OPEN_DECISION_REMINDER" = 'check: open decision overdue: worker key=api age=100s' ] \
    || fail "a changed note did not start a new episode: $OPEN_DECISION_REMINDER"
  open_decision_reminder_tick 1800
  [ "$(count_wakes)" = 5 ] || fail "the new episode did not repeat"
  # The next delay is now 200s, so only a new episode fires at 1910.
  printf 'blocked [at=1810] [key=api]: choose differently\n' >> "$STATE/worker.status"
  open_decision_reminder_tick 1910
  [ "$(count_wakes)" = 6 ] || fail "a changed verb inherited the previous episode's backoff"
  [ "$OPEN_DECISION_REMINDER" = 'check: open decision overdue: worker key=api age=100s' ] \
    || fail "a changed verb did not start a new episode: $OPEN_DECISION_REMINDER"
  pass "an unchanged republish keeps its backoff while a changed verb or note restarts it"
}

# A resolution and a same-text reopen landing between two ticks, while the
# watcher is down, is a new episode: the persisted row must not carry over.
test_resolved_same_text_reopen_starts_fresh() {
  reset_case
  touch "$CONFIG/open-decision-reminders"
  printf 'needs-decision [at=1000] [key=api]: choose\n' > "$STATE/worker.status"
  open_decision_reminder_tick 1200
  open_decision_reminder_tick 1300
  [ "$(count_wakes)" = 2 ] || fail "the first two reminders did not fire"
  printf 'resolved [at=1400] [key=api]: answered\n' >> "$STATE/worker.status"
  printf 'needs-decision [at=5000] [key=api]: choose\n' >> "$STATE/worker.status"
  restarted_tick() {
    FM_OPEN_DECISION_OVERDUE_SECS=100 FM_OPEN_DECISION_BACKOFF_MAX_SECS=400 \
      bash -c '. "$1/bin/fm-watch.sh"; open_decision_reminder_tick "$2"' _ "$ROOT" "$1"
  }
  restarted_tick 5001
  [ "$(count_wakes)" = 2 ] || fail "a reopen after resolution inherited the old episode: $(tail -1 "$FM_WAKE_QUEUE")"
  restarted_tick 5099
  [ "$(count_wakes)" = 2 ] || fail "a reopened key reminded before the threshold"
  restarted_tick 5100
  [ "$(count_wakes)" = 3 ] || fail "a reopened key did not remind at the threshold"
  tail -1 "$FM_WAKE_QUEUE" | grep -F 'worker key=api age=100s' >/dev/null \
    || fail "the reopen's age was not measured from its own time: $(tail -1 "$FM_WAKE_QUEUE")"
  restarted_tick 5199
  [ "$(count_wakes)" = 3 ] || fail "the reopened episode repeated before its reset first delay"
  restarted_tick 5200
  [ "$(count_wakes)" = 4 ] || fail "the reopened episode did not repeat at its reset first delay"
  pass "a resolution and same-text reopen between ticks starts a fresh episode across a restart"
}

# An unchanged republish keeps its opened time, but its deferral date always
# follows the newest line.
test_republish_updates_until_date() {
  reset_case
  touch "$CONFIG/open-decision-reminders"
  # 1970-01-02T00:00:00Z is epoch 86400; 1970-01-03T00:00:00Z is 172800.
  printf 'needs-decision [key=captain-hold-api-1] [until=1970-01-03] [at=1000]: captain hold api: choose\n' > "$STATE/mate.status"
  open_decision_reminder_tick 86400
  [ "$(count_wakes)" = 0 ] || fail "a dated relayed hold reminded before its date"
  printf 'needs-decision [key=captain-hold-api-1] [until=1970-01-02] [at=50000]: captain hold api: choose\n' >> "$STATE/mate.status"
  open_decision_reminder_tick 86400
  [ "$(count_wakes)" = 1 ] || fail "a republished earlier [until=] date did not re-arm the hold"
  [ "$OPEN_DECISION_REMINDER" = 'check: open decision overdue: mate key=captain-hold-api-1 age=85400s' ] \
    || fail "the republish lost its first opened time: $OPEN_DECISION_REMINDER"
  pass "a republish keeps its opened time and takes the newest deferral date"
}

test_unknown_times_and_keyless() {
  reset_case
  touch "$CONFIG/open-decision-reminders"
  printf 'needs-decision [key=missing]: choose\nblocked [at=bad] [key=bad]: help\nblocked [at=1000]: legacy\n' > "$STATE/worker.status"
  open_decision_reminder_tick 1200
  [ "$(count_wakes)" = 0 ] || fail "unknown emission time or keyless record was inferred overdue"
  pass "only explicitly keyed records with valid source timestamps are aged"
}

test_timed_fold_is_incremental() {
  reset_case
  touch "$CONFIG/open-decision-reminders"
  printf 'needs-decision [at=1000] [key=api]: choose\n' > "$STATE/worker.status"
  export FM_OPEN_DECISIONS_READ_PROBE="$TMP_ROOT/fold.reads"
  : > "$FM_OPEN_DECISIONS_READ_PROBE"
  open_decision_reminder_tick 1200
  open_decision_reminder_tick 1201
  [ "$(wc -l < "$FM_OPEN_DECISIONS_READ_PROBE" | tr -d ' ')" = 1 ] \
    || fail "unchanged poll reread the task's history"
  printf 'resolved [key=api]: answered\n' >> "$STATE/worker.status"
  open_decision_reminder_tick 1202
  [ "$(tail -1 "$FM_OPEN_DECISIONS_READ_PROBE" | cut -f2)" = 29 ] \
    || fail "resolution poll folded more than newly appended bytes"
  [ "$(count_wakes)" = 1 ] || fail "incremental resolution left a reminder live"
  unset FM_OPEN_DECISIONS_READ_PROBE
  pass "quiet polls reuse the timed fold and only new status bytes are folded"
}

test_invalid_settings() {
  reset_case
  touch "$CONFIG/open-decision-reminders"
  printf 'blocked [at=1000] [key=api]: help\n' > "$STATE/worker.status"
  if FM_OPEN_DECISION_OVERDUE_SECS=0 open_decision_reminder_tick 1200; then
    fail "zero threshold enabled an unbounded reminder loop"
  fi
  if FM_OPEN_DECISION_BACKOFF_MAX_SECS=99 open_decision_reminder_tick 1200; then
    fail "cap below the threshold was accepted"
  fi
  [ "$(count_wakes)" = 0 ] || fail "invalid settings queued a reminder"
  pass "invalid settings refuse the tick without queueing reminders"
}

test_timed_cursor_retirement() {
  reset_case
  touch "$CONFIG/open-decision-reminders"
  printf 'blocked [at=1000] [key=api]: help\n' > "$STATE/worker.status"
  open_decision_reminder_tick 1200
  status_retire_presentation_task "$STATE" worker
  [ ! -e "$STATE/.worker.open-decisions-cursor.timed" ] || fail "task retirement left its timed cursor"
  open_decision_reminder_tick 1600
  [ "$(count_wakes)" = 1 ] || fail "retired task kept generating reminders"
  pass "task retirement removes the timed cursor and ends reminders"
}

test_watcher_loop() {
  local dir="$TMP_ROOT/watcher-loop" pid i=0
  mkdir -p "$dir/state" "$dir/config"
  fm_test_track_watcher_state "$dir/state"
  touch "$dir/config/open-decision-reminders" "$dir/state/home-summary.json"
  printf 'needs-decision [at=1000] [key=api]: choose\n' > "$dir/state/worker.status"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_OPEN_DECISION_OVERDUE_SECS=100 FM_OPEN_DECISION_BACKOFF_MAX_SECS=400 \
    bash "$ROOT/bin/fm-watch.sh" > "$dir/out" 2> "$dir/err" &
  pid=$!
  while [ "$i" -lt 100 ] && kill -0 "$pid" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
  if kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "real watcher failed to wake on an overdue record"
  fi
  wait "$pid" || fail "real watcher exited unsuccessfully: $(cat "$dir/err")"
  grep -F 'check: open decision overdue: worker key=api age=' "$dir/out" >/dev/null \
    || fail "real watcher did not print the reminder wake"
  [ "$(wc -l < "$dir/state/.wake-queue" | tr -d ' ')" = 1 ] \
    || fail "real watcher did not durably queue exactly one reminder"
  pass "the actual watcher wakes and exits on an overdue key without any recorded pane"
}

seed_hold_backlog() {  # <hold-line>...
  mkdir -p "$TMP_ROOT/data"
  printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\narchive = "data/done-archive.md"\ndone_keep = 10\n' > "$TMP_ROOT/.tasks.toml"
  { printf '# Backlog\n\n## Queued\n'; printf '%s\n' "$@"; printf '## In flight\n\n## Done\n'; } > "$TMP_ROOT/data/backlog.md"
}

test_captain_hold_due_wakes_once() {
  command -v tasks-axi >/dev/null 2>&1 || { pass "skipped: tasks-axi not found"; return; }
  reset_case
  seed_hold_backlog \
    '- [ ] due-a - Due, with comma (since 2026-11-01) (hold: pick) (hold-kind: captain) (hold-until: 2026-11-14)' \
    '- [ ] future-b - Future (since 2026-11-01) (hold: pick) (hold-kind: captain) (hold-until: 2026-11-15)' \
    '- [ ] undated-c - Undated (since 2026-11-01) (hold: pick) (hold-kind: captain)' \
    '- [ ] other-d - Other kind (since 2026-11-01) (hold: wait) (hold-kind: external) (hold-until: 2026-11-10)'
  captain_hold_due_tick 1700000000
  [ "$(count_wakes)" = 0 ] || fail "disabled flag queued a captain-hold wake"
  touch "$CONFIG/open-decision-reminders"
  captain_hold_due_tick 1794614400
  [ "$(count_wakes)" = 1 ] || fail "arrived date did not queue exactly one wake: $(count_wakes)"
  [ "$CAPTAIN_HOLD_DUE_REMINDER" = 'check: captain hold due-a recheck due 2026-11-14' ] \
    || fail "unexpected wake reason: $CAPTAIN_HOLD_DUE_REMINDER"
  captain_hold_due_tick 1794614400
  captain_hold_due_tick 1794615000
  [ "$(count_wakes)" = 1 ] || fail "throttled or repeated read refired a pair"
  rm -f -- "$STATE/.captain-hold-due-checked"
  captain_hold_due_tick 1794700800
  [ "$(count_wakes)" = 2 ] || fail "next day's date did not queue its wake"
  [ "$CAPTAIN_HOLD_DUE_REMINDER" = 'check: captain hold future-b recheck due 2026-11-15' ] \
    || fail "unexpected second reason: $CAPTAIN_HOLD_DUE_REMINDER"
  rm -f -- "$STATE/.captain-hold-due-checked"
  captain_hold_due_tick 1794700800
  [ "$(count_wakes)" = 2 ] || fail "a restart's fresh read refired a recorded pair"
  pass "an arrived captain-hold date wakes once per task and date, undated and other kinds stay quiet"
}

test_captain_hold_done_row_stays_quiet() {
  command -v tasks-axi >/dev/null 2>&1 || { pass "skipped: tasks-axi not found"; return; }
  reset_case
  seed_hold_backlog
  printf -- '- [x] done-e - Answered (since 2026-11-01) (hold: pick) (hold-kind: captain) (hold-until: 2026-11-10)\n' >> "$TMP_ROOT/data/backlog.md"
  touch "$CONFIG/open-decision-reminders"
  captain_hold_due_tick 1794614400
  [ "$(count_wakes)" = 0 ] || fail "an answered (Done) captain hold queued a wake"
  pass "a Done captain hold whose date has passed stays quiet"
}

test_captain_hold_redate_fires_again() {
  command -v tasks-axi >/dev/null 2>&1 || { pass "skipped: tasks-axi not found"; return; }
  reset_case
  touch "$CONFIG/open-decision-reminders"
  seed_hold_backlog '- [ ] due-a - Due (since 2026-11-01) (hold: pick) (hold-kind: captain) (hold-until: 2026-11-14)'
  captain_hold_due_tick 1794614400
  seed_hold_backlog '- [ ] due-a - Due (since 2026-11-01) (hold: pick) (hold-kind: captain) (hold-until: 2026-12-01)'
  rm -f -- "$STATE/.captain-hold-due-checked"
  captain_hold_due_tick 1794614400
  [ "$(count_wakes)" = 1 ] || fail "a future re-date fired early"
  rm -f -- "$STATE/.captain-hold-due-checked"
  captain_hold_due_tick 1796083200
  [ "$(count_wakes)" = 2 ] || fail "a re-dated hold did not fire on its new date"
  pass "a re-dated hold fires again on its new date"
}

test_captain_hold_failed_read_is_throttled() {
  reset_case
  touch "$CONFIG/open-decision-reminders"
  local fake="$TMP_ROOT/fake-scripts" saved=$SCRIPT_DIR
  mkdir -p "$fake"
  printf '#!/bin/sh\necho x >> "%s/calls"\nexit 1\n' "$TMP_ROOT" > "$fake/fm-tasks-axi.sh"
  chmod +x "$fake/fm-tasks-axi.sh"
  rm -f -- "$TMP_ROOT/calls"
  SCRIPT_DIR=$fake
  captain_hold_due_tick 1794614400
  captain_hold_due_tick 1794614500
  SCRIPT_DIR=$saved
  [ "$(wc -l < "$TMP_ROOT/calls" | tr -d ' ')" = 1 ] || fail "a failed read was retried inside the throttle window"
  [ ! -e "$STATE/.captain-hold-due" ] || fail "a failed read rewrote the ledger"
  pass "a failed backlog read still counts as an attempt"
}

test_captain_hold_hung_read_is_bounded() {
  reset_case
  touch "$CONFIG/open-decision-reminders"
  local fake="$TMP_ROOT/fake-scripts" saved=$SCRIPT_DIR start
  mkdir -p "$fake"
  printf '#!/bin/sh\nexec sleep 30\n' > "$fake/fm-tasks-axi.sh"
  chmod +x "$fake/fm-tasks-axi.sh"
  SCRIPT_DIR=$fake
  CAPTAIN_HOLD_DUE_READ_TIMEOUT_SECS=1
  start=$SECONDS
  captain_hold_due_tick 1794614400
  SCRIPT_DIR=$saved
  [ "$((SECONDS - start))" -lt 10 ] || fail "a hung backlog read was not bounded"
  pass "a hung backlog read is cut off by the time limit"
}

fm_test_run test_disabled test_oldest_and_backoff test_numeric_keys_are_distinct \
  test_numeric_tasks_are_distinct test_resolution_and_reopen \
  test_origin_linked_captain_call test_wait_exemptions test_relayed_captain_hold_is_exempt_by_key \
  test_relayed_captain_hold_until_rearms test_unchanged_republish_keeps_backoff \
  test_resolved_same_text_reopen_starts_fresh test_republish_updates_until_date \
  test_unknown_times_and_keyless test_timed_fold_is_incremental \
  test_invalid_settings test_timed_cursor_retirement test_watcher_loop \
  test_captain_hold_due_wakes_once test_captain_hold_done_row_stays_quiet test_captain_hold_redate_fires_again \
  test_captain_hold_failed_read_is_throttled test_captain_hold_hung_read_is_bounded
