#!/usr/bin/env bash
# Behavior tests for a retired endpoint leaving the watcher's liveness ledger
# (bin/fm-watch.sh, bin/fm-watch-key-lib.sh, bin/fm-backlog-transition-lib.sh).
#
# The defect: a task is cleaned up - its record, status file, and pane are all
# gone - yet the pane sweep keeps producing stale rows for that endpoint, so the
# supervisor pays a drain and a manual reconciliation for a task that no longer
# exists. The ledger is the record set the sweep inventories plus the per-endpoint
# markers it keeps for each inventoried endpoint, and cleanup can land after a
# pass has already inventoried an endpoint. So the sweep re-proves ownership after
# it has read the pane and before it classifies anything, and a record removal
# retires that endpoint's marker families with the record that named it.
#
# Both directions are pinned: a live task's endpoint must still surface its stale,
# and a torn-down one must never surface, nor keep a marker family standing.
set -u

# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-retired-endpoint-tests)

# The verdict a live, busy-looking crew reports: provably working, so the pane is
# not a candidate for a stale surface on its own - the wedge ladder is what
# surfaces it once the idle timer crosses its threshold.
LIVE_VERDICT='state: working · source: run-step · validating (running)'

# One fixture lane, already surfaced once at a stable hash, which is exactly the
# population the wedge ladder owns: the first poll arms its idle timer and every
# later poll at threshold escalates.
ladder_lane_fixture() {  # <name>
  wedge_threshold_fixture "$1" 'working: handing the lane back' 0
}

# A hook for the fake tmux capture: cleanup landing while this very pass's capture
# of the endpoint it inventoried is in flight. It removes the task record - the one
# thing that claims the endpoint - and only once the ladder is armed, so the pass it
# interrupts is the pass that would have surfaced.
write_midpass_cleanup_hook() {  # <dir> <state> <key>
  local dir=$1 state=$2 key=$3
  cat > "$dir/midpass-cleanup" <<SH
#!/usr/bin/env bash
[ -e "$state/.stale-since-$key" ] || exit 0
rm -f "$state/wedge.meta"
SH
  chmod +x "$dir/midpass-cleanup"
  printf '%s\n' "$dir/midpass-cleanup"
}

test_a_live_task_endpoint_still_surfaces_its_stale() {
  local dir state fakebin out capture window
  window="test:fm-wedge"
  dir=$(ladder_lane_fixture live-endpoint)
  state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"; capture="$dir/pane.txt"

  # Arm the idle timer first, so the second round is the one at threshold.
  FM_TEST_STALE_ESCALATE=999 wedge_threshold_round \
    "$state" "$fakebin" "$out" "$capture" "$window" "$LIVE_VERDICT" absorb \
    || fail "a live endpoint's lane did not survive an ordinary poll: $(cat "$out")"

  FM_TEST_STALE_ESCALATE=1 wedge_threshold_round \
    "$state" "$fakebin" "$out" "$capture" "$window" "$LIVE_VERDICT" exit \
    || fail "a live task's endpoint stopped surfacing its stale: $(cat "$out")"
  [ "$(wedge_stale_wakes "$state" "$window")" -ge 1 ] \
    || fail "a live task's endpoint queued no stale row: $(cat "$out")"
  pass "a live task's endpoint still surfaces its stale row"
}

test_cleanup_mid_pass_drops_the_retired_endpoint_and_its_markers() {
  local dir state fakebin out capture window key hook name
  window="test:fm-wedge"; key=$(watch_window_key "$window")
  dir=$(ladder_lane_fixture retired-midpass)
  state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"; capture="$dir/pane.txt"

  FM_TEST_STALE_ESCALATE=999 wedge_threshold_round \
    "$state" "$fakebin" "$out" "$capture" "$window" "$LIVE_VERDICT" absorb \
    || fail "a live endpoint's lane did not survive an ordinary poll: $(cat "$out")"
  [ -s "$state/.stale-since-$key" ] \
    || fail "fixture did not arm the idle timer the next round escalates from"
  hook=$(write_midpass_cleanup_hook "$dir" "$state" "$key")

  # The pass that would have escalated instead finds no record claiming its
  # endpoint: it must not surface, and it must leave nothing of that endpoint.
  FM_TEST_STALE_ESCALATE=1 FM_TEST_CAPTURE_HOOK="$hook" wedge_threshold_round \
    "$state" "$fakebin" "$out" "$capture" "$window" "$LIVE_VERDICT" absorb \
    || fail "the sweep surfaced a stale row for an endpoint whose task record was already gone: $(cat "$out")"
  [ ! -e "$state/wedge.meta" ] || fail "the fixture's mid-pass cleanup never ran"
  [ "$(wedge_stale_wakes "$state" "$window")" -eq 0 ] \
    || fail "a torn-down task's endpoint queued a stale row: $(cat "$state/.wake-queue")"
  for name in hash count stale stale-since; do
    assert_absent "$state/.$name-$key" \
      "a torn-down task's endpoint kept its .$name marker, so the ledger still holds it"
  done
  pass "cleanup landing mid-pass drops the retired endpoint and its marker families"
}

test_record_removal_retires_every_endpoint_marker_family() {
  local dir state window key other_key families family kept
  window="test:fm-retired"; key=$(watch_window_key "$window")
  other_key=$(watch_window_key "test:fm-still-live")
  dir=$(make_case retired-record-removal)
  state="$dir/state"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/retired.meta"
  # Every per-endpoint family this home writes for an inventoried endpoint, plus
  # two markers that belong to the TASK rather than the endpoint and one family
  # that belongs to a DIFFERENT, still-live endpoint.
  families='.hash- .count- .stale- .stale-since- .churn-since- .dead-reported-
.wedge-escalations- .wedge-permanent- .wedge-terminal-queued-
.wedge-rollback-failed- .paused- .paused-rechecked- .paused-resurfaced-
.waiting-resurfaced- .writing-since- .writing-resurfaced- .validating-since-
.validating-resurfaced- .guard-deferrals- .model-stream-episode-'
  for family in $families; do
    printf 'x\n' > "$state/$family$key"
  done
  printf 'x\n' > "$state/.hash-$other_key"
  printf 'x\n' > "$state/.paused-overdue-retired"
  printf 'x\n' > "$state/.subsuper-dialog-retired"

  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash -c '
    # shellcheck source=/dev/null
    . "$1/bin/fm-backend.sh"
    # shellcheck source=/dev/null
    . "$1/bin/fm-backlog-transition-lib.sh"
    fm_backlog_atomic_transition remove "$2/retired.meta" "task record" "$2"
  ' _ "$ROOT" "$state" > "$dir/remove.out" 2>&1 \
    || fail "removing the task record failed: $(cat "$dir/remove.out")"
  assert_absent "$state/retired.meta" "the fixture's task record was not removed"

  for family in $families; do
    assert_absent "$state/$family$key" \
      "record removal left the retired endpoint's $family marker standing"
  done
  assert_present "$state/.hash-$other_key" \
    "record removal cleared a still-live endpoint's marker"
  for kept in "$state/.paused-overdue-retired" "$state/.subsuper-dialog-retired"; do
    assert_present "$kept" \
      "record removal cleared a task-keyed marker that is not endpoint state"
  done
  pass "removing a task record retires every per-endpoint marker family and nothing else"
}

if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
  exit 0
fi

fm_test_run \
  test_a_live_task_endpoint_still_surfaces_its_stale \
  test_cleanup_mid_pass_drops_the_retired_endpoint_and_its_markers \
  test_record_removal_retires_every_endpoint_marker_family
