#!/usr/bin/env bash
# End-to-end behavior tests for opt-in fast watcher wakes (config/watch-fast-wake)
# under production FM_POLL=15 and FM_SIGNAL_GRACE=30 cadences: inbox arrivals,
# crew completion, zero false wakes on mid-turn signals, and single-wake
# coalescing when done: precedes the trailing turn-end hook.
set -u

# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-fast-wake)
INBOX="$ROOT/bin/fm-inbox.sh"
BUSY_EVENT="$ROOT/bin/fm-busy-event.sh"
DOORBELL="$ROOT/bin/fm-watch-doorbell.sh"

now_ms() {
  python3 -c 'import time; print(int(time.time() * 1000))'
}

wait_first_beacon() {  # <state> <pid>
  local state=$1 pid=$2 i=0
  while [ "$i" -lt 100 ]; do
    kill -0 "$pid" 2>/dev/null || return 1
    if [ -f "$state/.last-watcher-beat" ] && [ -s "$state/.watch.lock/pid-identity" ]; then
      return 0
    fi
    sleep 0.05
    i=$((i + 1))
  done
  return 1
}

start_fast_watcher() {  # <dir> <out> [extra-env...]
  local dir=$1 out=$2
  shift 2
  rm -f "$dir/state/.last-watcher-beat"
  env \
    PATH="$dir/fakebin:$PATH" \
    FM_HOME="$dir" \
    FM_STATE_OVERRIDE="$dir/state" \
    FM_CONFIG_OVERRIDE="$dir/config" \
    FM_DATA_OVERRIDE="$dir/data" \
    FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
    FM_POLL=15 \
    FM_SIGNAL_GRACE=30 \
    FM_CHECK_INTERVAL=999999 \
    FM_HEARTBEAT=999999 \
    FM_SECONDMATE_LIVENESS_SECS=99999999 \
    "$@" "$BASH" "$WATCH" > "$out" &
  FAST_WATCH_PID=$!
  wait_first_beacon "$dir/state" "$FAST_WATCH_PID" \
    || { reap "$FAST_WATCH_PID"; fail "fast watcher did not reach initial poll cycle: $(cat "$out")"; }
  # Let the initial cycle finish and park inside event_wait_or_sleep.
  sleep 0.35
}

test_inbox_note_wakes_fast_under_15s_poll() {
  local dir state cfg out t0 t1 elapsed
  dir=$(make_case inbox-fast)
  state="$dir/state"
  cfg="$dir/config"
  out="$dir/watch.out"
  mkdir -p "$cfg" "$dir/data"
  : > "$cfg/watch-fast-wake"

  start_fast_watcher "$dir" "$out"
  t0=$(now_ms)
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$cfg" \
    "$INBOX" note "check urgent deployment" >/dev/null \
    || { reap "$FAST_WATCH_PID"; fail "fm-inbox.sh note failed"; }
  wait_for_exit "$FAST_WATCH_PID" 80 \
    || { reap "$FAST_WATCH_PID"; fail "watcher did not wake promptly on fm-inbox.sh note"; }
  t1=$(now_ms)
  elapsed=$((t1 - t0))
  [ "$elapsed" -lt 4500 ] \
    || fail "fm-inbox.sh note took ${elapsed}ms despite config/watch-fast-wake (FM_POLL=15)"
  assert_contains "$(cat "$out")" "check: rearm-resurface" \
    "inbox fast wake did not emit expected rearm-resurface wake"
  pass "config/watch-fast-wake: fm-inbox.sh note wakes a 15s-poll watcher immediately (${elapsed}ms)"
}

test_crew_completion_wakes_fast_under_30s_signal_grace() {
  local dir state cfg out window gen epoch t0 t1 elapsed
  dir=$(make_case done-fast)
  state="$dir/state"
  cfg="$dir/config"
  out="$dir/watch.out"
  window="test:fm-done-fast"
  mkdir -p "$cfg" "$dir/data"
  : > "$cfg/watch-fast-wake"
  printf 'idle prompt\n' > "$dir/pane.txt"
  printf 'window=%s\nkind=ship\nharness=pi\nbackend=tmux\n' "$window" > "$state/ship1.meta"
  printf 'working [at=1700000000]: started\n' > "$state/ship1.status"
  printf '%s' "$(seen_sig "$state/ship1.status")" > "$state/.seen-ship1_status"
  gen=$("$BUSY_EVENT" arm "$state" ship1)

  start_fast_watcher "$dir" "$out" \
    FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt"

  epoch=$(date +%s)
  t0=$(now_ms)
  printf 'done [at=%s]: PR https://github.com/example/repo/pull/1\n' "$epoch" >> "$state/ship1.status"
  "$DOORBELL" "$state" "$cfg"
  "$BUSY_EVENT" apply "$state" ship1 idle --gen "$gen" \
    --source pi-ext --event agent-settled --turn-ended \
    || { reap "$FAST_WATCH_PID"; fail "fm-busy-event.sh apply idle failed"; }
  wait_for_exit "$FAST_WATCH_PID" 80 \
    || { reap "$FAST_WATCH_PID"; fail "watcher did not wake promptly on crew completion"; }
  t1=$(now_ms)
  elapsed=$((t1 - t0))
  [ "$elapsed" -lt 4500 ] \
    || fail "crew completion took ${elapsed}ms despite config/watch-fast-wake (FM_POLL=15, FM_SIGNAL_GRACE=30)"
  assert_contains "$(cat "$out")" "signal:" "completion wake did not emit signal: reason"
  assert_contains "$(cat "$out")" "ship1.status" "completion wake omitted ship1.status"
  assert_contains "$(cat "$out")" "ship1.turn-ended" "completion wake omitted ship1.turn-ended"
  pass "config/watch-fast-wake: crew completion wakes a 15s-poll/30s-grace watcher immediately (${elapsed}ms)"
}

test_midturn_working_and_inner_turnend_produce_zero_false_wakes() {
  local dir state cfg out window gen epoch t0 t1 elapsed
  dir=$(make_case zero-false-wakes)
  state="$dir/state"
  cfg="$dir/config"
  out="$dir/watch.out"
  window="test:fm-midturn"
  mkdir -p "$cfg" "$dir/data"
  : > "$cfg/watch-fast-wake"
  printf 'working...\n' > "$dir/pane.txt"
  printf 'window=%s\nkind=ship\nharness=pi\nbackend=tmux\n' "$window" > "$state/mid1.meta"
  printf 'working [at=1700000000]: boot\n' > "$state/mid1.status"
  printf '%s' "$(seen_sig "$state/mid1.status")" > "$state/.seen-mid1_status"
  gen=$("$BUSY_EVENT" arm "$state" mid1)
  "$BUSY_EVENT" apply "$state" mid1 busy --gen "$gen" --source pi-ext --event agent-start

  start_fast_watcher "$dir" "$out" \
    FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_FAKE_CREW_STATE="state: working · source: pane · harness busy"

  # 1. Mid-turn working: append + doorbell ring must be absorbed without waking.
  epoch=$(date +%s)
  printf 'working [at=%s]: running unit suite\n' "$epoch" >> "$state/mid1.status"
  "$DOORBELL" "$state" "$cfg"
  sleep 0.7
  kill -0 "$FAST_WATCH_PID" 2>/dev/null \
    || fail "mid-turn working: status falsely woke the watcher: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] \
    || fail "mid-turn working: status queued a false wake: $(cat "$state/.wake-queue")"

  # 2. Inner tool-boundary turn_end touch while still busy must also be absorbed.
  touch "$state/mid1.turn-ended"
  "$DOORBELL" "$state" "$cfg"
  sleep 0.7
  kill -0 "$FAST_WATCH_PID" 2>/dev/null \
    || fail "inner busy .turn-ended falsely woke the watcher: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] \
    || fail "inner busy .turn-ended queued a false wake: $(cat "$state/.wake-queue")"

  # 3. Real completion on the same watcher wakes promptly.
  epoch=$((epoch + 1))
  t0=$(now_ms)
  printf 'done [at=%s]: complete\n' "$epoch" >> "$state/mid1.status"
  "$BUSY_EVENT" apply "$state" mid1 idle --gen "$gen" \
    --source pi-ext --event agent-settled --turn-ended
  wait_for_exit "$FAST_WATCH_PID" 80 \
    || { reap "$FAST_WATCH_PID"; fail "watcher did not wake on subsequent real completion"; }
  t1=$(now_ms)
  elapsed=$((t1 - t0))
  [ "$elapsed" -lt 4500 ] || fail "subsequent completion took ${elapsed}ms"
  pass "config/watch-fast-wake: mid-turn working: and inner busy .turn-ended produce zero false wakes"
}

test_midturn_done_coalesces_with_trailing_turnend_once() {
  local dir state cfg out out2 window gen epoch t0 t1 elapsed
  dir=$(make_case coalesce-armed)
  state="$dir/state"
  cfg="$dir/config"
  out="$dir/watch1.out"
  out2="$dir/watch2.out"
  window="test:fm-coalesce"
  mkdir -p "$cfg" "$dir/data"
  : > "$cfg/watch-fast-wake"
  printf 'finishing...\n' > "$dir/pane.txt"
  printf 'window=%s\nkind=ship\nharness=claude\nbackend=tmux\n' "$window" > "$state/coal1.meta"
  printf 'working [at=1700000000]: coding\n' > "$state/coal1.status"
  printf '%s' "$(seen_sig "$state/coal1.status")" > "$state/.seen-coal1_status"
  gen=$("$BUSY_EVENT" arm "$state" coal1)
  # Prime stale suppressor on current pane text so the successor watcher below
  # tests only signal coalescing, not an unprimed first-sight stale hash.
  printf '%s' "$(hash_text "finishing...")" > "$state/.stale-$(watch_window_key "$window")"

  start_fast_watcher "$dir" "$out" \
    FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt"

  # Worker appends done: during its final Bash tool call while still busy,
  # then finishes its turn 0.5s later.
  epoch=$(date +%s)
  t0=$(now_ms)
  printf 'done [at=%s]: report written\n' "$epoch" >> "$state/coal1.status"
  "$DOORBELL" "$state" "$cfg"
  (
    sleep 0.5
    "$BUSY_EVENT" apply "$state" coal1 idle --gen "$gen" \
      --source claude-hook --event stop --turn-ended
  ) &
  wait_for_exit "$FAST_WATCH_PID" 80 \
    || { reap "$FAST_WATCH_PID"; fail "watcher did not wake after trailing turn-end settled"; }
  t1=$(now_ms)
  elapsed=$((t1 - t0))
  [ "$elapsed" -ge 400 ] \
    || fail "watcher exited (${elapsed}ms) before the trailing turn-end settled, risking a duplicate wake"
  [ "$elapsed" -lt 5500 ] \
    || fail "coalesced done + trailing turn-end took ${elapsed}ms instead of waking on settle"
  assert_contains "$(cat "$out")" "coal1.status" "coalesced wake omitted coal1.status"
  assert_contains "$(cat "$out")" "coal1.turn-ended" "coalesced wake omitted coal1.turn-ended"

  ack_stopped_cycle "$state" >/dev/null || fail "could not acknowledge coalesced wake cycle"

  # Successor watcher must stay quiet: no leftover .turn-ended duplicate wake.
  start_fast_watcher "$dir" "$out2" \
    FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt"
  sleep 0.6
  kill -0 "$FAST_WATCH_PID" 2>/dev/null \
    || fail "successor watcher fired a duplicate wake after coalesced turn-end: $(cat "$out2")"
  reap "$FAST_WATCH_PID"
  pass "config/watch-fast-wake: mid-turn done: coalesces with trailing turn-end into one wake (${elapsed}ms)"
}

test_codex_unarmed_done_coalesces_with_notify_turnend() {
  local dir state cfg out window epoch t0 t1 elapsed
  dir=$(make_case coalesce-codex)
  state="$dir/state"
  cfg="$dir/config"
  out="$dir/watch.out"
  window="test:fm-codex"
  mkdir -p "$cfg" "$dir/data"
  : > "$cfg/watch-fast-wake"
  printf 'codex idle\n' > "$dir/pane.txt"
  printf 'window=%s\nkind=ship\nharness=codex\nbackend=tmux\n' "$window" > "$state/cdx1.meta"
  printf 'working [at=1700000000]: coding\n' > "$state/cdx1.status"
  printf '%s' "$(seen_sig "$state/cdx1.status")" > "$state/.seen-cdx1_status"
  printf '%s' "$(hash_text "codex idle")" > "$state/.stale-$(watch_window_key "$window")"

  start_fast_watcher "$dir" "$out" \
    FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt"

  epoch=$(date +%s)
  t0=$(now_ms)
  printf 'done [at=%s]: PR https://github.com/example/repo/pull/2\n' "$epoch" >> "$state/cdx1.status"
  "$DOORBELL" "$state" "$cfg"
  (
    sleep 0.45
    touch "$state/cdx1.turn-ended"
    "$DOORBELL" "$state" "$cfg"
  ) &
  wait_for_exit "$FAST_WATCH_PID" 80 \
    || { reap "$FAST_WATCH_PID"; fail "watcher did not wake on codex notify turn-end"; }
  t1=$(now_ms)
  elapsed=$((t1 - t0))
  [ "$elapsed" -ge 350 ] \
    || fail "codex done: woke (${elapsed}ms) before notify turn-end landed"
  [ "$elapsed" -lt 5500 ] \
    || fail "codex coalesced wake took ${elapsed}ms"
  assert_contains "$(cat "$out")" "cdx1.status" "codex coalesced wake omitted cdx1.status"
  assert_contains "$(cat "$out")" "cdx1.turn-ended" "codex coalesced wake omitted cdx1.turn-ended"
  pass "config/watch-fast-wake: unarmed Codex done: coalesces with notify turn-end (${elapsed}ms)"
}

test_inbox_note_wakes_fast_under_15s_poll
test_crew_completion_wakes_fast_under_30s_signal_grace
test_midturn_working_and_inner_turnend_produce_zero_false_wakes
test_midturn_done_coalesces_with_trailing_turnend_once
test_codex_unarmed_done_coalesces_with_notify_turnend
