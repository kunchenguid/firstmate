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
  mv "$state" "$dir/physical"
  ln -s "$dir/physical" "$state"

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
  assert_present "$dir/physical/.watch-doorbell" "inbox did not publish a token through the state symlink"
  pass "config/watch-fast-wake: inbox wakes a 15s-poll watcher through a state symlink (${elapsed}ms)"
}

test_inbox_note_interrupts_signal_grace() {
  local dir state cfg out t0 elapsed
  dir=$(make_case inbox-during-grace)
  state="$dir/state"
  cfg="$dir/config"
  out="$dir/watch.out"
  mkdir -p "$cfg" "$dir/data"
  : > "$cfg/watch-fast-wake"
  printf 'kind=ship\nharness=codex\nbackend=tmux\n' > "$state/cdx.meta"

  start_fast_watcher "$dir" "$out" FM_SIGNAL_GRACE=8
  printf 'done [at=1700000000]: waiting for Codex notify\n' > "$state/cdx.status"
  "$DOORBELL" "$state" "$cfg"
  sleep 0.5
  kill -0 "$FAST_WATCH_PID" 2>/dev/null || fail "watcher exited before Codex notify or inbox note"
  t0=$(now_ms)
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" "$INBOX" note "urgent during settle" >/dev/null \
    || fail "fm-inbox.sh note failed"
  wait_for_exit "$FAST_WATCH_PID" 12 || fail "inbox note did not interrupt signal grace"
  elapsed=$(($(now_ms) - t0))
  [ "$elapsed" -lt 1000 ] || fail "inbox note took ${elapsed}ms during signal grace"
  assert_contains "$(cat "$out")" "check: rearm-resurface" "inbox wake was not delivered"
  assert_absent "$state/.seen-cdx_status" "inbox wake consumed the unsettled Codex status"
  pass "config/watch-fast-wake: inbox note interrupts crew settling (${elapsed}ms)"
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

test_pi_bare_turnend_survives_delayed_agent_settled_idle() {
  local grace=$1 dir state cfg out window gen t0 t1 elapsed i
  dir=$(make_case "pi-bare-delayed-idle-$grace")
  state="$dir/state"
  cfg="$dir/config"
  out="$dir/watch.out"
  window="test:fm-pi-bare"
  mkdir -p "$cfg" "$dir/data"
  : > "$cfg/watch-fast-wake"
  printf 'pi awaiting reply\n' > "$dir/pane.txt"
  printf 'window=%s\nkind=ship\nharness=pi\nbackend=tmux\n' "$window" > "$state/pibare1.meta"
  printf 'working [at=1700000000]: working\n' > "$state/pibare1.status"
  printf '%s' "$(seen_sig "$state/pibare1.status")" > "$state/.seen-pibare1_status"
  # Prime stale suppressor on the rendered pane so only the bare .turn-ended
  # signal can wake the watcher within FM_POLL=15.
  printf '%s' "$(hash_text "pi awaiting reply")" > "$state/.stale-$(watch_window_key "$window")"
  gen=$("$BUSY_EVENT" arm "$state" pibare1)
  "$BUSY_EVENT" apply "$state" pibare1 busy --gen "$gen" --source pi-ext --event agent-start

  start_fast_watcher "$dir" "$out" FM_SIGNAL_GRACE="$grace" \
    FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt"
  touch "$state/pibare1.turn-ended"
  "$DOORBELL" "$state" "$cfg"
  if [ "$grace" -eq 1 ]; then sleep 1.6; else sleep 0.5; fi
  kill -0 "$FAST_WATCH_PID" 2>/dev/null || fail "watcher woke for a still-busy Pi task"
  assert_absent "$state/.seen-pibare1_turn-ended" "grace expiry consumed the pending Pi marker"

  printf 'done [at=1700000000]: unrelated task completed\n' > "$state/other.status"
  t0=$(now_ms)
  "$DOORBELL" "$state" "$cfg"
  i=0
  while [ ! -s "$out" ] && [ "$i" -lt 50 ]; do
    sleep 0.02
    i=$((i + 1))
  done
  elapsed=$(($(now_ms) - t0))
  wait_for_exit "$FAST_WATCH_PID" 13 || fail "unrelated completion did not wake the watcher"
  [ "$elapsed" -lt 1000 ] || fail "unrelated completion took ${elapsed}ms (FM_SIGNAL_GRACE=$grace)"
  assert_contains "$(cat "$out")" "other.status" "wake omitted unrelated completion"
  assert_absent "$state/.seen-pibare1_turn-ended" "unrelated wake consumed the pending Pi marker"
  case "$(cat "$state/.wake-queue")" in *pibare1.turn-ended*) fail "unrelated wake queued the pending Pi marker" ;; esac
  ack_stopped_cycle "$state" >/dev/null || fail "could not acknowledge unrelated wake"
  start_fast_watcher "$dir" "$out" FM_SIGNAL_GRACE=1 FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt"

  t0=$(now_ms)
  FM_HOME="$dir" "$BUSY_EVENT" apply "$state" pibare1 idle --gen "$gen" \
    --source pi-ext --event agent-settled || fail "Pi idle event failed"
  wait_for_exit "$FAST_WATCH_PID" 80 \
    || { reap "$FAST_WATCH_PID"; fail "bare .turn-ended was swallowed across delayed busy->idle transition: $(cat "$out")"; }
  t1=$(now_ms)
  elapsed=$((t1 - t0))
  [ "$elapsed" -lt 1000 ] \
    || fail "bare .turn-ended after delayed idle took ${elapsed}ms (FM_POLL=15)"
  assert_contains "$(cat "$out")" "signal:" "delayed-idle bare .turn-ended did not emit signal: wake"
  assert_contains "$(cat "$out")" "pibare1.turn-ended" "delayed-idle wake omitted pibare1.turn-ended"
  pass "config/watch-fast-wake: bare Pi .turn-ended stays pending across delayed agent_settled idle (${elapsed}ms)"
}

test_frequent_progress_doorbells_cannot_starve_inactive_reconcile() {
  local dir state cfg out window old_window gen old_gen feeder_pid lock_holder i
  dir=$(make_case doorbell-no-starve-inactive)
  state="$dir/state"
  cfg="$dir/config"
  out="$dir/watch.out"
  window="test:fm-chatty"
  old_window="test:fm-oldfail"
  mkdir -p "$cfg" "$dir/data" "$dir/wt-old"
  : > "$cfg/watch-fast-wake"
  printf 'chatty working...\n' > "$dir/pane.txt"
  printf 'window=%s\nkind=ship\nharness=pi\nbackend=tmux\n' "$window" > "$state/chatty1.meta"
  printf 'working [at=1700000000]: boot\n' > "$state/chatty1.status"
  printf '%s' "$(seen_sig "$state/chatty1.status")" > "$state/.seen-chatty1_status"
  printf '%s' "$(hash_text "chatty working...")" > "$state/.stale-$(watch_window_key "$old_window")"
  gen=$("$BUSY_EVENT" arm "$state" chatty1)
  "$BUSY_EVENT" apply "$state" chatty1 busy --gen "$gen" --source pi-ext --event agent-start

  start_fast_watcher "$dir" "$out" \
    FM_POLL=.2 \
    FM_SIGNAL_GRACE=1 \
    FM_STALE_ESCALATE_SECS=9999 \
    FM_INACTIVE_RECONCILE_SECS=60 \
    FM_FAKE_TMUX_WINDOWS="fm-chatty"$'\n'"fm-oldfail" \
    FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_FAKE_CREW_STATE="state: working · source: pane · harness busy"

  # Keep ringing progress doorbells every 0.05s (< FM_POLL=.2s) so every cycle
  # after startup is doorbell-driven.
  (
    n=1
    while [ "$n" -le 100 ]; do
      printf 'working [at=%s]: progress %s\n' "$((1700000100 + n))" "$n" >> "$state/chatty1.status"
      "$DOORBELL" "$state" "$cfg"
      sleep 0.05
      n=$((n + 1))
    done
  ) &
  feeder_pid=$!

  # Introduce an aged inactive failed sibling whose status signature was already
  # seen earlier, and age .inactive-outcome-reconcile past its 60s cadence so
  # only fm-inactive-reconcile.sh scan can surface it.
  sleep 0.2
  # Hold the scan's own lock while the sibling is introduced and aged: a scan
  # that started before the sibling existed would otherwise rewrite the cadence
  # marker after it is aged, and the next scan would be 60s away.
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    fm_lock_acquire_wait "$2/.inactive-outcome-reconcile.lock" || exit 1
    : > "$3/scan-lock-held"
    while [ ! -e "$3/release-scan-lock" ]; do sleep 0.02; done
    fm_lock_release "$2/.inactive-outcome-reconcile.lock"
  ' _ "$ROOT" "$state" "$dir" &
  lock_holder=$!
  i=0
  while [ "$i" -lt 300 ] && [ ! -e "$dir/scan-lock-held" ]; do sleep 0.02; i=$((i + 1)); done
  [ -e "$dir/scan-lock-held" ] || { : > "$dir/release-scan-lock"; reap "$lock_holder"; reap "$feeder_pid"; reap "$FAST_WATCH_PID"; fail "could not take the inactive scan lock"; }
  printf 'window=%s\nworktree=%s\nkind=scout\nharness=pi\nbackend=tmux\n' "$old_window" "$dir/wt-old" > "$state/oldfail1.meta"
  printf 'failed [at=1700000000]: crashed earlier\n' > "$state/oldfail1.status"
  old_gen=$("$BUSY_EVENT" arm "$state" oldfail1)
  "$BUSY_EVENT" apply "$state" oldfail1 idle --gen "$old_gen" --source pi-ext --event agent-settled
  touch -t 202001010000 "$state/oldfail1.meta" "$state/oldfail1.status" "$state/.inactive-outcome-reconcile"
  printf '%s' "$(seen_sig "$state/oldfail1.status")" > "$state/.seen-oldfail1_status"
  : > "$dir/release-scan-lock"
  wait "$lock_holder" 2>/dev/null || true

  if ! wait_for_exit "$FAST_WATCH_PID" 100; then
    kill "$feeder_pid" 2>/dev/null || true
    wait "$feeder_pid" 2>/dev/null || true
    reap "$FAST_WATCH_PID"
    fail "frequent progress doorbells starved fm-inactive-reconcile.sh scan: $(cat "$out")"
  fi
  kill "$feeder_pid" 2>/dev/null || true
  wait "$feeder_pid" 2>/dev/null || true
  assert_contains "$(cat "$out")" "check: inactive-outcome" \
    "watcher did not emit check: inactive-outcome under continuous progress doorbells"
  pass "config/watch-fast-wake: frequent progress doorbells cannot starve fm-inactive-reconcile.sh past FM_POLL"
}

test_inbox_note_wakes_fast_under_15s_poll
test_inbox_note_interrupts_signal_grace
test_crew_completion_wakes_fast_under_30s_signal_grace
test_midturn_working_and_inner_turnend_produce_zero_false_wakes
test_midturn_done_coalesces_with_trailing_turnend_once
test_codex_unarmed_done_coalesces_with_notify_turnend
test_pi_bare_turnend_survives_delayed_agent_settled_idle 30
test_pi_bare_turnend_survives_delayed_agent_settled_idle 1
test_frequent_progress_doorbells_cannot_starve_inactive_reconcile
