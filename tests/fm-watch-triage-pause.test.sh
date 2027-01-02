#!/usr/bin/env bash
# Behavior tests for watcher declared-wait, pause, and captain-hold rechecks
# (bin/fm-watch.sh, bin/fm-classify-lib.sh). Shared fixtures live in
# tests/watch-triage-helpers.sh.
#
# Classifier tests in fm-watch-triage.test.sh export FM_CREW_STATE_BIN pointing
# at a hermetic make_fake_crew_state stub and never unset it. Three launches in
# this file pass no FM_CREW_STATE_BIN, so in the original run they inherited
# that stub's default unknown verdict. Install the same hermetic fake here so
# those launches keep that verdict instead of hitting the real
# bin/fm-crew-state.sh.
set -u

# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-triage-pause-tests)
mkdir -p "$TMP_ROOT/crew-state-bin"
FM_CREW_STATE_BIN=$(make_fake_crew_state "$TMP_ROOT/crew-state-bin")
export FM_CREW_STATE_BIN

mkdir -p "$TMP_ROOT/opt-in-config"
: > "$TMP_ROOT/opt-in-config/pause-cadence"

test_pause_cadence_default_keeps_liveness_gate() {
  local settings command cached dir state fakebin out capture_file window key sig pid flag class
  for settings in unconfigured existing; do
    for command in zsh grok node; do
      for cached in fresh cached; do
        dir=$(make_case "default-$settings-$command-$cached")
        state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
        capture_file="$dir/pane.txt"; window="test:fm-default"; key=$(watch_window_key "$window")
        mkdir -p "$dir/config"
        if [ "$settings" = existing ]; then
          for flag in pause-ceiling wedge-defer-worker-wait wedge-defer-parked-gate wedge-defer-validating turnend-churn-absorb; do
            : > "$dir/config/$flag"
          done
          printf 'FM_PAUSE_RESURFACE_SECS=999\n' > "$dir/config/watch.env"
        fi
        printf 'idle declared wait\n' > "$capture_file"
        printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/default.meta"
        printf 'paused: waiting for an external result\n' > "$state/default.status"
        sig=$(seen_sig "$state/default.status"); printf '%s' "$sig" > "$state/.seen-default_status"
        printf '%s' "$(hash_text "$(cat "$capture_file")")" > "$state/.hash-$key"
        printf '1\n' > "$state/.count-$key"
        if [ "$cached" = cached ]; then
          : > "$state/.paused-$key"
          date +%s > "$state/.paused-rechecked-$key"
        fi
        PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
          FM_CONFIG_OVERRIDE="$dir/config" FM_FAKE_TMUX_CURRENT_COMMAND="$command" \
          FM_FAKE_CREW_STATE='state: paused · source: status-log · waiting' \
          watch_bg "$state" "$fakebin" "$out" env FM_PAUSE_RESURFACE_SECS=999
        pid=$!
        if [ "$command" = zsh ]; then
          wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "$settings/$cached: default dead-agent wait surfaced: $(cat "$out")"; }
          reap "$pid"
          [ ! -s "$out" ] && [ ! -s "$state/.wake-queue" ] || fail "$settings/$cached: default dead-agent wait emitted a wake"
          [ -e "$state/.paused-rechecked-$key" ] || fail "$settings/$cached: dead-agent wait lost its recheck cache"
          ack_stopped_cycle "$state" || fail "could not acknowledge the default dead-agent test stop"
          printf 'idle declared wait, changed display\n' > "$capture_file"
          PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
            FM_CONFIG_OVERRIDE="$dir/config" FM_FAKE_TMUX_CURRENT_COMMAND="$command" \
            FM_FAKE_CREW_STATE='state: paused · source: status-log · waiting' \
            watch_bg "$state" "$fakebin" "$out" env FM_PAUSE_RESURFACE_SECS=999
          pid=$!
          wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "$settings/$cached: default changing dead-agent wait surfaced"; }
          reap "$pid"
          [ "$(cat "$state/.stale-$key" 2>/dev/null)" = "$(hash_text "$(cat "$capture_file")")" ] \
            || fail "$settings/$cached: default changing-pane handling lost its stale suppressor"
          [ ! -s "$out" ] && [ ! -s "$state/.wake-queue" ] || fail "$settings/$cached: default changing pane emitted a wake"
        else
          wait_for_exit "$pid" 100 || { reap "$pid"; fail "$settings/$command/$cached: default live or unknown wait did not surface"; }
          grep -Fx "stale: $window" "$out" >/dev/null || fail "$settings/$command/$cached: default first-sight wording changed"
          # First sight writes a cache for either policy; the next classification
          # must still apply the default liveness gate rather than trust that cache.
          if [ "$cached" = fresh ]; then rm -f "$state/.paused-rechecked-$key"; fi
          class=$(PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$dir/config" FM_STATE_OVERRIDE="$state" \
            FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
            FM_FAKE_TMUX_CURRENT_COMMAND="$command" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
            FM_FAKE_CREW_STATE='state: paused · source: status-log · waiting' \
            bash -c '. "$1"; pause_state_class "$2" default' _ "$WATCH" "$window")
          [ "$class" = none ] || fail "$settings/$command/$cached: default liveness gate returned $class"
          [ ! -e "$state/.paused-rechecked-$key" ] || fail "$settings/$command/$cached: default liveness gate retained its recheck cache"
        fi
        [ ! -e "$state/.stale-since-$key" ] || fail "$settings/$command/$cached: default declared wait started a wedge timer"
      done
    done
  done
  pass "without pause-cadence, new and existing homes retain both liveness gates and main's first-sight output"
}

# --- non-terminal stale, crew NOT provably working: surfaced immediately ------
# The key requirement: a crew with no running pipeline that has gone quiet (and is
# not busy) has stopped - it may be done via interactive menus, waiting, or wedged.
# It must surface at once, never wait out the wedge timer, so these users (a
# non-no-mistakes crew, or any crew with no running pipeline) are never left hanging.

test_nonterminal_stale_not_working_surfaced() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid
  dir=$(make_case nonterminal-stale-stopped); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-stopped"
  printf 'idle prompt, finished' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/stopped.meta"
  # Non-terminal status (the crew never wrote a captain-relevant verb), .seen-*
  # primed so the signal scan does not pre-empt the stale path.
  printf 'working: implementing\n' > "$state/stopped.status"
  sig=$(seen_sig "$state/stopped.status"); printf '%s' "$sig" > "$state/.seen-stopped_status"
  key=$(watch_window_key "$window")
  pane_hash=$(hash_text "idle prompt, finished")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # No running pipeline; the pane is idle. NOT provably working.
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'

  # Even with a high wedge threshold, a not-provably-working stale surfaces at once.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher did not surface a not-provably-working non-terminal stale at once"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "watcher did not print the immediate stale wake"
  grep -F "possible wedge" "$out" >/dev/null && fail "an immediate stopped-crew stale was mislabeled a wedge"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor was not advanced on surface"
  [ ! -e "$state/.stale-since-$key" ] || fail "stale-since timer should not be set when surfacing immediately"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the immediate stale failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "immediate stale wake was not queued"
  pass "a not-provably-working non-terminal stale is surfaced immediately (never left to wait out the timer)"
}

# --- non-terminal stale, crew DECLARED a pause: absorbed, re-surfaced on a long
#     cadence, never wedge-escalated ------------------------------------------
# The live 2026-07-09/10 case: a crew intentionally held awaiting an upstream tool
# release (paused: ...) whose idle pane tripped repeated possible-wedge escalations
# all day. With the paused verb, its stale is absorbed like a working crew but never
# uses the wedge timer; it re-surfaces once past PAUSE_RESURFACE_SECS (anchored on
# the pause's own status-file age, so a churny idle pane cannot reset the cadence)
# for a recheck, so a forgotten pause cannot rot invisibly.
test_nonterminal_stale_paused_absorbed_then_resurfaced() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid back statusf
  dir=$(make_case nonterminal-stale-paused); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-held"
  printf 'idle, holding for upstream' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/held.meta"
  statusf="$state/held.status"
  # A DECLARED pause (not captain-relevant), .seen-* primed so the signal scan does
  # not pre-empt the stale path.
  printf 'paused: holding for the upstream tool release\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held_status"
  key=$(watch_window_key "$window")
  pane_hash=$(hash_text "idle, holding for upstream")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # crew_absorb_class reads the declared pause from fm-crew-state.sh.
  export FM_FAKE_CREW_STATE='state: paused · source: status-log · holding for the upstream tool release'

  # Phase A: a fresh pause (status file just written) under a high re-surface
  # threshold is absorbed - no wake, no wedge timer.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "watcher exited for a fresh declared pause (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "fresh paused stale printed a wake reason during absorb"
  [ ! -s "$state/.wake-queue" ] || fail "fresh paused stale enqueued a wake during absorb"
  back=0
  while [ "$back" -lt 100 ] && [ ! -e "$state/.paused-$key" ]; do sleep 0.1; back=$((back + 1)); done
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor not advanced on paused absorb"
  [ -e "$state/.paused-$key" ] || fail "paused flag not recorded on absorb"
  [ ! -e "$state/.stale-since-$key" ] || fail "a paused absorb must not start the wedge timer"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional paused phase-A stop"

  # Phase B: age the pause past the (now normal) threshold by backdating its
  # status file, re-prime .seen-* to the new signature so the signal scan stays
  # quiet, and confirm it re-surfaces as a paused recheck - never a wedge.
  back=$(( $(date +%s) - 500 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held_status"
  : > "$out"
  printf 'idle, holding for upstream (token 2)' > "$capture_file"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher did not re-surface a declared pause past the threshold"
  grep -F "stale: $window" "$out" >/dev/null || fail "re-surface did not print a stale wake"
  grep -F "awaiting external" "$out" >/dev/null || fail "re-surface was not labeled a paused/awaiting-external recheck"
  grep -F "possible wedge" "$out" >/dev/null && fail "a declared pause was mislabeled a possible wedge"
  [ -e "$state/.paused-resurfaced-$key" ] || fail "the paused re-surface throttle marker was not recorded"
  [ ! -e "$state/.stale-since-$key" ] || fail "a paused re-surface must not use the wedge timer"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the paused re-surface failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "paused re-surface was not queued"
  pass "a declared pause is absorbed on first sight, then re-surfaced as a recheck past the threshold, never wedge-escalated"
}

# With config/pause-cadence the same declared pause takes one first sight, then
# the long cadence. The first stable sight surfaces once and later sights stay
# on the pause cadence instead of the wedge timer. The pane command below is a
# dead agent, so this is not limited to a live waiter.
test_pause_cadence_declared_pause_surfaces_once_then_resurfaces() {
  local FM_CONFIG_OVERRIDE="$TMP_ROOT/opt-in-config"
  export FM_CONFIG_OVERRIDE
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid back statusf
  dir=$(make_case opt-in-nonterminal-stale-paused); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-held"
  printf 'idle, holding for upstream' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/held.meta"
  statusf="$state/held.status"
  # A DECLARED pause (not captain-relevant), .seen-* primed so the signal scan does
  # not pre-empt the stale path.
  printf 'paused: holding for the upstream tool release\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held_status"
  key=$(watch_window_key "$window")
  pane_hash=$(hash_text "idle, holding for upstream")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # crew_absorb_class reads the declared pause from fm-crew-state.sh.
  export FM_FAKE_CREW_STATE='state: paused · source: status-log · holding for the upstream tool release'

  # Phase A: the first stable sight of a fresh pause surfaces once, including
  # when the agent is already dead, and does not start the wedge timer.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "a fresh declared pause lost its first-sight wake: $(cat "$out")"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "first sight of a declared pause was not a plain stale wake"
  grep -F "possible wedge" "$out" >/dev/null && fail "a declared pause was mislabeled a possible wedge"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor not advanced on the first sight"
  [ -e "$state/.paused-$key" ] || fail "paused flag not recorded on the first sight"
  [ -e "$state/.paused-resurfaced-$key" ] || fail "the first sight recorded no re-surface throttle"
  [ ! -e "$state/.stale-since-$key" ] || fail "a paused first sight must not start the wedge timer"
  ack_stopped_cycle "$state" || fail "could not acknowledge the paused first sight"

  # Phase B: age that throttle past the cadence without rewriting the
  # declaration. A new hash re-surfaces once on the same plain identity.
  set_mtime "$(( $(date +%s) - 500 ))" "$state/.paused-resurfaced-$key"
  : > "$out"
  printf 'idle, holding for upstream (token 2)' > "$capture_file"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher did not re-surface a declared pause past the threshold"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "re-surface did not print a plain stale wake"
  grep -F "possible wedge" "$out" >/dev/null && fail "a declared pause was mislabeled a possible wedge"
  [ ! -e "$state/.stale-since-$key" ] || fail "a paused re-surface must not use the wedge timer"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the paused re-surface failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "paused re-surface was not queued"
  pass "a declared pause surfaces once, then re-surfaces on the cadence, never wedge-escalated"
}

# Own background work is a declared wait using the same existing paused verb.
# This intentionally keeps the first-sight alert, then uses the long cadence.
# The backend/current-state fixtures are not live-harness evidence.
test_own_work_wait_keeps_first_alert_then_long_cadence() {
  local wait_kind dir state fakebin out capture_file statusf window key sig pid round
  for wait_kind in background-shell pipeline-run foreground-command; do
    dir=$(make_case "own-work-$wait_kind"); state="$dir/state"; fakebin="$dir/fakebin"
    out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/own-work.status"
    window="test:fm-own-work"; key=$(watch_window_key "$window")
    printf 'idle worker awaiting its own %s\n' "$wait_kind" > "$capture_file"
    printf 'window=%s\nkind=scout\nharness=grok\nbackend=tmux\n' "$window" > "$state/own-work.meta"
    printf 'paused: waiting for my %s to finish; resume on completion\n' "$wait_kind" > "$statusf"
    # Age before the first observation: backdating later can change the birth
    # time on macOS and accidentally turn this into a replacement declaration.
    set_mtime "$(( $(date +%s) - 500 ))" "$statusf"
    sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-own-work_status"
    printf '%s' "$(hash_text "$(cat "$capture_file")")" > "$state/.hash-$key"
    printf '1\n' > "$state/.count-$key"

    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_FAKE_TMUX_CURRENT_COMMAND=grok \
      FM_FAKE_CREW_STATE='state: paused · source: status-log · waiting for own work' \
      watch_bg "$state" "$fakebin" "$out" env FM_PAUSE_RESURFACE_SECS=999
    pid=$!
    wait_for_exit "$pid" 100 || { reap "$pid"; fail "$wait_kind lost its first-sight alert"; }
    grep -Fx "stale: $window" "$out" >/dev/null || fail "$wait_kind did not surface as a plain stale"
    ack_stopped_cycle "$state" || fail "could not acknowledge $wait_kind first alert"

    # Cross the ordinary wedge threshold twice without aging the declaration
    # past the long pause cadence. Neither re-arm may add a second alert.
    for round in 1 2; do
      printf '%s\n' $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
      PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
        FM_FAKE_TMUX_CURRENT_COMMAND=grok \
        FM_FAKE_CREW_STATE='state: paused · source: status-log · waiting for own work' \
        watch_bg "$state" "$fakebin" "$dir/recheck.out" env \
          FM_STALE_ESCALATE_SECS=240 FM_PAUSE_RESURFACE_SECS=999
      pid=$!
      wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "$wait_kind repeated an alert: $(cat "$dir/recheck.out")"; }
      [ ! -s "$dir/recheck.out" ] || { reap "$pid"; fail "$wait_kind printed a repeated alert"; }
      [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "$wait_kind queued a repeated alert"; }
      [ ! -e "$state/.wedge-escalations-$key" ] || { reap "$pid"; fail "$wait_kind counted a wedge"; }
      reap "$pid"
      ack_stopped_cycle "$state" || fail "could not acknowledge $wait_kind test stop"
    done

    # Both the unchanged declaration and its first alert must be older than
    # the 240s cadence for a forgotten wait to get its bounded recheck.
    set_mtime "$(( $(date +%s) - 500 ))" "$state/.paused-resurfaced-$key"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_FAKE_TMUX_CURRENT_COMMAND=grok \
      FM_FAKE_CREW_STATE='state: paused · source: status-log · waiting for own work' \
      watch_bg "$state" "$fakebin" "$dir/long-cadence.out" env \
        FM_STALE_ESCALATE_SECS=1 FM_PAUSE_RESURFACE_SECS=240
    pid=$!
    wait_for_exit "$pid" 100 || { reap "$pid"; fail "$wait_kind never rechecked on the long cadence"; }
    grep -F 'awaiting external' "$dir/long-cadence.out" >/dev/null || fail "$wait_kind recheck lost its pause reason"
    grep -F 'possible wedge' "$dir/long-cadence.out" >/dev/null && fail "$wait_kind recheck became a wedge"
  done
  # Disconfirming control: an idle worker with no declaration must still alarm.
  dir=$(make_case own-work-undeclared); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/own-work.status"
  printf 'idle worker without a declared wait\n' > "$capture_file"
  printf 'window=%s\nkind=scout\nharness=grok\nbackend=tmux\n' "$window" > "$state/own-work.meta"
  printf 'working: implementing\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-own-work_status"
  printf '%s' "$(hash_text "$(cat "$capture_file")")" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok \
    FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available' \
    watch_bg "$state" "$fakebin" "$out" env FM_STALE_ESCALATE_SECS=999
  pid=$!
  wait_for_exit "$pid" 100 || { reap "$pid"; fail "undeclared idle worker no longer alarms"; }
  grep -Fx "stale: $window" "$out" >/dev/null || fail "undeclared idle worker did not surface"
  grep -F "stale: $window" "$state/.wake-queue" >/dev/null || fail "undeclared idle worker's wake was not queued"
  pass "own-work waits keep one first alert, then bounded rechecks without wedges; undeclared idle still alarms"
}

# A captain-held crew can leave a stable backend endpoint after its agent exits.
# fm-crew-state then authoritatively reports stopped rather than paused, but the
# confirmed-dead agent plus the declared wait or captain-held transfer must retain
# bounded pause handling.
# A still-live agent at an external-decision gate is the disconfirming case: it
# must surface once, while the unchanged hash must not append the same wake on
# every watcher re-arm.
test_exited_declared_pause_is_bounded_but_live_gate_surfaces() {
  local dir state fakebin out capture_file statusf window key pane_hash sig pid back round wakes bare
  dir=$(make_case exited-declared-pause); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/held.status"
  window="test:fm-held"
  printf 'idle bare shell after agent exit\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/held.meta"
  printf 'paused: held per captain while an external decision is pending\n' > "$statusf"
  back=$(( $(date +%s) - 500 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held_status"
  key=$(watch_window_key "$window")
  pane_hash=$(hash_text "idle bare shell after agent exit")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"

  round=1
  while [ "$round" -le 6 ]; do
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_FAKE_CREW_STATE='state: stopped · source: pane · bare shell' \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
    pid=$!
    if wait_poll_cycle "$state" "$pid"; then
      reap "$pid"
    elif kill -0 "$pid" 2>/dev/null; then
      reap "$pid"
      fail "dead-agent watcher round $round timed out before completing a poll cycle"
    else
      wait "$pid" || fail "dead-agent watcher round $round failed"
    fi
    round=$((round + 1))
  done
  # A watcher that queues nothing never creates .wake-queue, so these counts
  # read a path that may legitimately be absent. awk aborts on a missing file
  # before END runs, which collapses the count to the empty string and turns the
  # next comparison into an "integer expression expected" error - reported as a
  # flood of an unprintable number of wakes instead of the real contract breach
  # the grep below names. No queue means no wakes, per the drain-count read at
  # the end of this file.
  wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
  bare=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w && $5 == "stale: " w { n++ } END { print n + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
  [ "$wakes" -le 1 ] || fail "dead-agent declared pause flooded $wakes stale wakes across six unchanged polls"
  [ "$bare" -eq 0 ] || fail "dead-agent declared pause surfaced as $bare bare stopped-crew wakes"
  grep -F "awaiting external" "$state/.wake-queue" >/dev/null \
    || fail "dead-agent declared pause did not use the bounded paused recheck"

  dir=$(make_case exited-captain-held); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/held.status"
  window="test:fm-held"
  printf 'idle bare shell after captain-held transfer\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/held.meta"
  printf 'captain-held [key=route]: tracked by held-decision-route\n' > "$statusf"
  back=$(( $(date +%s) - 500 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held_status"
  key=$(watch_window_key "$window")
  pane_hash=$(hash_text "idle bare shell after captain-held transfer")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_FAKE_CREW_STATE='state: stopped · source: pane · bare shell' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "captain-held dead-agent pane did not re-surface on the bounded cadence"
  grep -F "awaiting the captain" "$state/.wake-queue" >/dev/null \
    || fail "captain-held dead-agent pane surfaced as a stopped crew instead of a captain-owned recheck: $(cat "$state/.wake-queue")"
  grep -F "awaiting external" "$state/.wake-queue" >/dev/null \
    && fail "captain-held dead-agent pane borrowed the pause verb's external-wait wording"

  dir=$(make_case alive-decision-gate); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/gate.status"
  window="test:fm-gate"
  printf 'idle external-decision gate\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/gate.meta"
  printf 'paused: waiting at an active external-decision gate\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-gate_status"
  key=$(watch_window_key "$window")
  pane_hash=$(hash_text "idle external-decision gate")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"

  # First sight must surface promptly so a live external-decision gate is not
  # hidden behind the pause cadence.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE='state: paused · source: status-log · waiting at an active external-decision gate' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "live external-decision gate did not surface immediately"
  ack_stopped_cycle "$state" || fail "could not acknowledge the immediate external-decision surface"

  # Re-arm with the stale timer already beyond the wedge threshold. This is the
  # exact unchanged-hash fallback after the immediate surface: it must retain
  # the pause cadence and discard any residual wedge timer instead of emitting
  # a second possible-wedge wake.
  printf '%s\n' $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE='state: paused · source: status-log · waiting at an active external-decision gate' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"
    fail "live external-decision gate escalated on the wedge timer after its immediate surface: $(cat "$out")"
  fi
  [ -e "$state/.paused-$key" ] || { reap "$pid"; fail "live external-decision gate lost its pause cadence marker"; }
  [ ! -e "$state/.stale-since-$key" ] || { reap "$pid"; fail "live external-decision gate retained the wedge timer"; }
  reap "$pid"
  wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
  bare=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w && $5 == "stale: " w { n++ } END { print n + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
  [ "$wakes" -eq 0 ] || fail "acknowledged external-decision surface replayed $wakes wakes"
  [ "$bare" -eq 0 ] || fail "acknowledged external-decision bare stale remained queued"
  pass "exited declared-pause and captain-held panes use bounded pause cadence while a live decision gate still surfaces once"
}

# With config/pause-cadence a dead-agent declaration keeps its one plain first
# sight before the bounded recheck, and the live gate still surfaces.
test_pause_cadence_exited_declared_pause_keeps_one_first_sight() {
  local FM_CONFIG_OVERRIDE="$TMP_ROOT/opt-in-config"
  export FM_CONFIG_OVERRIDE
  local dir state fakebin out capture_file statusf window key pane_hash sig pid back round wakes bare
  dir=$(make_case opt-in-exited-declared-pause); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/held.status"
  window="test:fm-held"
  printf 'idle bare shell after agent exit\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/held.meta"
  printf 'paused: held per captain while an external decision is pending\n' > "$statusf"
  back=$(( $(date +%s) - 500 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held_status"
  key=$(watch_window_key "$window")
  pane_hash=$(hash_text "idle bare shell after agent exit")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"

  round=1
  while [ "$round" -le 6 ]; do
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_FAKE_CREW_STATE='state: stopped · source: pane · bare shell' \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
    pid=$!
    if wait_poll_cycle "$state" "$pid"; then
      reap "$pid"
    elif kill -0 "$pid" 2>/dev/null; then
      reap "$pid"
      fail "dead-agent watcher round $round timed out before completing a poll cycle"
    else
      wait "$pid" || fail "dead-agent watcher round $round failed"
    fi
    round=$((round + 1))
  done
  # A watcher that queues nothing never creates .wake-queue, so these counts
  # read a path that may legitimately be absent. awk aborts on a missing file
  # before END runs, which collapses the count to the empty string and turns the
  # next comparison into an "integer expression expected" error - reported as a
  # flood of an unprintable number of wakes instead of the real contract breach
  # the grep below names. No queue means no wakes, per the drain-count read at
  # the end of this file.
  wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
  bare=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w && $5 == "stale: " w { n++ } END { print n + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
  [ "$wakes" -eq 1 ] || fail "dead-agent declared pause produced $wakes first sights across six unchanged polls"
  [ "$bare" -eq 1 ] || fail "dead-agent declared pause did not keep the one plain first sight"
  ack_stopped_cycle "$state" || fail "could not acknowledge the dead-agent first sight"
  set_mtime "$(( $(date +%s) - 500 ))" "$state/.paused-resurfaced-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_FAKE_CREW_STATE='state: stopped · source: pane · bare shell' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "dead-agent declared pause did not recheck once the cadence elapsed"
  grep -F "awaiting external" "$state/.wake-queue" >/dev/null \
    || fail "dead-agent declared pause did not use the bounded paused recheck"

  dir=$(make_case opt-in-exited-captain-held); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/held.status"
  window="test:fm-held"
  printf 'idle bare shell after captain-held transfer\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/held.meta"
  printf 'captain-held [key=route]: tracked by held-decision-route\n' > "$statusf"
  back=$(( $(date +%s) - 500 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held_status"
  key=$(watch_window_key "$window")
  pane_hash=$(hash_text "idle bare shell after captain-held transfer")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_FAKE_CREW_STATE='state: stopped · source: pane · bare shell' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "captain-held dead-agent pane lost its first sight"
  ack_stopped_cycle "$state" || fail "could not acknowledge the captain-held first sight"
  set_mtime "$(( $(date +%s) - 500 ))" "$state/.paused-resurfaced-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_FAKE_CREW_STATE='state: stopped · source: pane · bare shell' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "captain-held dead-agent pane did not recheck once the cadence elapsed"
  grep -F "awaiting the captain" "$state/.wake-queue" >/dev/null \
    || fail "captain-held dead-agent pane surfaced as a stopped crew instead of a captain-owned recheck: $(cat "$state/.wake-queue")"
  grep -F "awaiting external" "$state/.wake-queue" >/dev/null \
    && fail "captain-held dead-agent pane borrowed the pause verb's external-wait wording"

  dir=$(make_case opt-in-alive-decision-gate); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/gate.status"
  window="test:fm-gate"
  printf 'idle external-decision gate\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/gate.meta"
  printf 'paused: waiting at an active external-decision gate\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-gate_status"
  key=$(watch_window_key "$window")
  pane_hash=$(hash_text "idle external-decision gate")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"

  # First sight must surface promptly so a live external-decision gate is not
  # hidden behind the pause cadence.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE='state: paused · source: status-log · waiting at an active external-decision gate' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "live external-decision gate did not surface immediately"
  ack_stopped_cycle "$state" || fail "could not acknowledge the immediate external-decision surface"

  # Re-arm with the stale timer already beyond the wedge threshold. This is the
  # exact unchanged-hash fallback after the immediate surface: it must retain
  # the pause cadence and discard any residual wedge timer instead of emitting
  # a second possible-wedge wake.
  printf '%s\n' $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE='state: paused · source: status-log · waiting at an active external-decision gate' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"
    fail "live external-decision gate escalated on the wedge timer after its immediate surface: $(cat "$out")"
  fi
  [ -e "$state/.paused-$key" ] || { reap "$pid"; fail "live external-decision gate lost its pause cadence marker"; }
  [ ! -e "$state/.stale-since-$key" ] || { reap "$pid"; fail "live external-decision gate retained the wedge timer"; }
  reap "$pid"
  wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
  bare=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w && $5 == "stale: " w { n++ } END { print n + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
  [ "$wakes" -eq 0 ] || fail "acknowledged external-decision surface replayed $wakes wakes"
  [ "$bare" -eq 0 ] || fail "acknowledged external-decision bare stale remained queued"
  pass "exited declared-pause and captain-held panes use bounded pause cadence while a live decision gate still surfaces once"
}

# A dead worker reaches handle_paused_stale rather than the live fallback above.
# When one declared wait directly replaces another, the existing
# throttle belongs to the old declaration and must not suppress the new wait's
# first inspection merely because its timestamp is still young.
test_absorbed_replacement_wait_does_not_inherit_the_old_throttle() {
  local spec name initial replacement expected dir state fakebin out capture_file
  local statusf window key sig back pid wakes
  for spec in \
    'paused-replacement|paused: waiting on validation run one|paused: waiting on validation run two|awaiting external' \
    'captain-held-replacement|captain-held [key=route]: awaiting the routing call|captain-held [key=release]: awaiting the release call|awaiting the captain'
  do
    name=${spec%%|*}; spec=${spec#*|}
    initial=${spec%%|*}; spec=${spec#*|}
    replacement=${spec%%|*}; expected=${spec#*|}
    dir=$(make_case "$name"); state="$dir/state"; fakebin="$dir/fakebin"
    out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/held.status"
    window="test:fm-held"
    printf 'idle after agent exit\n' > "$capture_file"
    printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/held.meta"
    printf '%s\n' "$initial" > "$statusf"
    back=$(( $(date +%s) - 500 ))
    if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
    else touch -m -d "@$back" "$statusf"; fi
    sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held_status"
    key=$(watch_window_key "$window")
    printf '%s' "$(hash_text 'idle after agent exit')" > "$state/.hash-$key"
    printf '1\n' > "$state/.count-$key"

    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_FAKE_CREW_STATE='state: stopped · source: pane · bare shell' \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
      FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
    pid=$!
    wait_for_exit "$pid" 100 || fail "[$name] initial declared wait did not re-surface"
    ack_stopped_cycle "$state" || fail "[$name] could not acknowledge the initial declared wait"

    printf '%s\n' "$replacement" >> "$statusf"
    sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held_status"
    printf 'idle after replacement wait\n' > "$capture_file"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_FAKE_CREW_STATE='state: stopped · source: pane · bare shell' \
      FM_WATCH_HANDLING_SUCCESSOR=1 \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
      FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
    pid=$!
    wait_for_exit "$pid" 100 \
      || { reap "$pid"; fail "[$name] replacement declared wait inherited the old throttle"; }
    wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' \
      "$state/.wake-queue" 2>/dev/null || echo 0)
    [ "$wakes" -eq 1 ] || fail "[$name] replacement declared wait produced $wakes wakes instead of one"
    grep -F "$expected" "$state/.wake-queue" >/dev/null \
      || fail "[$name] replacement declared wait used the wrong recheck reason: $(cat "$state/.wake-queue")"
  done
  pass "absorbed paused and captain-held replacements each start their own re-surface cadence"
}

# With config/pause-cadence a replacement declaration surfaces as its own plain
# first sight instead of inheriting the old declaration's throttle.
test_pause_cadence_replacement_wait_gets_its_own_first_sight() {
  local FM_CONFIG_OVERRIDE="$TMP_ROOT/opt-in-config"
  export FM_CONFIG_OVERRIDE
  local spec name initial replacement expected dir state fakebin out capture_file
  local statusf window key sig back pid wakes
  for spec in \
    'paused-replacement|paused: waiting on validation run one|paused: waiting on validation run two|awaiting external' \
    'captain-held-replacement|captain-held [key=route]: awaiting the routing call|captain-held [key=release]: awaiting the release call|awaiting the captain'
  do
    name=${spec%%|*}; spec=${spec#*|}
    initial=${spec%%|*}; spec=${spec#*|}
    replacement=${spec%%|*}; expected=${spec#*|}
    dir=$(make_case "opt-in-$name"); state="$dir/state"; fakebin="$dir/fakebin"
    out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/held.status"
    window="test:fm-held"
    printf 'idle after agent exit\n' > "$capture_file"
    printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/held.meta"
    printf '%s\n' "$initial" > "$statusf"
    back=$(( $(date +%s) - 500 ))
    if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
    else touch -m -d "@$back" "$statusf"; fi
    sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held_status"
    key=$(watch_window_key "$window")
    printf '%s' "$(hash_text 'idle after agent exit')" > "$state/.hash-$key"
    printf '1\n' > "$state/.count-$key"

    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_FAKE_CREW_STATE='state: stopped · source: pane · bare shell' \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
      FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
    pid=$!
    wait_for_exit "$pid" 100 || fail "[$name] initial declared wait did not re-surface"
    ack_stopped_cycle "$state" || fail "[$name] could not acknowledge the initial declared wait"

    printf '%s\n' "$replacement" >> "$statusf"
    sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held_status"
    printf 'idle after replacement wait\n' > "$capture_file"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_FAKE_CREW_STATE='state: stopped · source: pane · bare shell' \
      FM_WATCH_HANDLING_SUCCESSOR=1 \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
      FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
    pid=$!
    wait_for_exit "$pid" 100 \
      || { reap "$pid"; fail "[$name] replacement declared wait inherited the old throttle"; }
    wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' \
      "$state/.wake-queue" 2>/dev/null || echo 0)
    [ "$wakes" -eq 1 ] || fail "[$name] replacement declared wait produced $wakes wakes instead of one"
    grep -F "stale: $window" "$state/.wake-queue" >/dev/null \
      || fail "[$name] replacement declared wait did not surface its own first sight ($expected): $(cat "$state/.wake-queue")"
  done
  pass "paused and captain-held replacements each get their own first sight"
}

# Run one watcher round against a parked-worker fixture, so a round differs only
# in the pane contents the case just wrote. Armed the way fm-watch-arm.sh arms a
# successor after firstmate handled a wake, because that is what a supervision
# turn actually does and it is the only arm that stays in the poll loop instead of
# re-announcing the previous round's downtime - without it a round exits on
# `check: rearm-resurface` before it ever reaches the stale path, and every
# absorb assertion below passes vacuously. A live agent (pane_current_command
# matching the recorded harness) on an idle pane is the exact population
# pause_state_class answers `none` for.
# <mode> `exit` requires the watcher to surface and exit; `absorb` requires it to
# survive whole poll cycles - enough to see the new hash, count it stable, and
# reach the stale path. Returns 1 when the watcher does the other thing.
parked_watch_round() {  # <state> <fakebin> <out> <capture> <window> <exit|absorb>
  local state=$1 fakebin=$2 out=$3 capture=$4 window=$5 mode=$6 pid cycles=0
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok \
    FM_FAKE_CREW_STATE='state: paused · source: status-log · parked' \
    FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_PAUSE_RESURFACE_SECS="${FM_TEST_PAUSE_RESURFACE:-999}" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
  pid=$!
  if [ "$mode" = exit ]; then
    wait_for_exit "$pid" 100 || { reap "$pid"; return 1; }
    return 0
  fi
  while [ "$cycles" -lt 4 ]; do
    wait_poll_cycle "$state" "$pid" 300 || { reap "$pid"; return 1; }
    cycles=$((cycles + 1))
  done
  reap "$pid"
  return 0
}

# --- a live worker parked on a declared wait: pane churn must not re-alarm ----
# The 2026-08/09 alarm loop, in both observed forms - a worker parked on the
# CAPTAIN (captain-held, five consecutive alarms) and one parked on the PIPELINE
# (paused:, dozens across one day). pause_state_class deliberately returns `none`
# for either while the agent is still ALIVE, so that a worker genuinely waiting on
# a decision is never silenced; first sight of each distinct stale hash therefore
# reaches surface_nonterminal_stale. An idle parked pane still churns its hash (a
# clock, a token counter), so every tick used to re-enter that first-sight path and
# wake firstmate - the throttle was written by the very wake it should have
# prevented, and the hash-change path cleared it again before it was ever read.
# The contract pinned here: the FIRST sight still surfaces, further sights inside
# PAUSE_RESURFACE_SECS are absorbed, and the window's end still re-surfaces once,
# so a forgotten wait cannot rot invisibly.
test_live_declared_wait_churn_honors_the_resurface_throttle() {
  local spec name status_line dir state fakebin out capture_file statusf window key
  local sig round wakes bare text throttle replacement
  for spec in \
    'paused-pipeline-churn|paused: waiting on the validation run to finish' \
    'captain-held-churn|captain-held [key=route]: awaiting the captain on the routing call'
  do
    name=${spec%%|*}; status_line=${spec#*|}
    dir=$(make_case "$name"); state="$dir/state"; fakebin="$dir/fakebin"
    out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/parked.status"
    window="test:fm-parked"
    printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/parked.meta"
    printf '%s\n' "$status_line" > "$statusf"
    sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-parked_status"
    key=$(watch_window_key "$window")
    throttle="$state/.paused-resurfaced-$key"

    # First sight of a parked-but-live worker must still surface: the state is
    # inconclusive and firstmate has to look at it.
    text='parked, elapsed 1s'
    printf '%s' "$text" > "$capture_file"
    printf '%s' "$(hash_text "$text")" > "$state/.hash-$key"
    printf '1\n' > "$state/.count-$key"
    parked_watch_round "$state" "$fakebin" "$out" "$capture_file" "$window" exit \
      || fail "[$name] first sight of a parked live worker did not surface"
    ack_stopped_cycle "$state" || fail "[$name] could not acknowledge the first surface"
    [ -e "$throttle" ] || fail "[$name] the first surface recorded no re-surface throttle"

    # The pane now churns while the SAME declared wait stands, each round fully
    # handled as a real supervision turn would. Every one of these used to alarm.
    round=2
    while [ "$round" -le 4 ]; do
      printf 'parked, elapsed %ss' "$round" > "$capture_file"
      parked_watch_round "$state" "$fakebin" "$out" "$capture_file" "$window" absorb \
        || fail "[$name] watcher exited during churn round $round instead of supervising through it"
      wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' \
        "$state/.wake-queue" 2>/dev/null || echo 0)
      [ "$wakes" -eq 0 ] \
        || fail "[$name] pane churn re-alarmed a parked worker $wakes time(s) inside the re-surface window"
      [ -e "$throttle" ] || fail "[$name] pane churn cleared the re-surface throttle"
      round=$((round + 1))
    done

    # A direct wait-to-wait transition starts a NEW declaration even though the
    # same window remains parked. Its first sight must not inherit the previous
    # declaration's throttle, or an unrelated replacement wait can stay silent
    # for nearly the whole old cadence window.
    case "$name" in
      paused-pipeline-churn) replacement='paused: waiting on the replacement validation run' ;;
      captain-held-churn) replacement='captain-held [key=release]: awaiting the captain on the release call' ;;
    esac
    printf '%s\n' "$replacement" >> "$statusf"
    sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-parked_status"
    printf 'replacement wait, elapsed 1s' > "$capture_file"
    parked_watch_round "$state" "$fakebin" "$out" "$capture_file" "$window" exit \
      || fail "[$name] a replacement declared wait inherited the previous wait's re-surface throttle"
    wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' \
      "$state/.wake-queue" 2>/dev/null || echo 0)
    bare=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w && $5 == "stale: " w { n++ } END { print n + 0 }' \
      "$state/.wake-queue" 2>/dev/null || echo 0)
    [ "$wakes" -eq 1 ] || fail "[$name] replacement declared wait produced $wakes first wakes instead of one"
    [ "$bare" -eq 1 ] || fail "[$name] replacement declared wait changed the wake identity: $(cat "$state/.wake-queue")"
    ack_stopped_cycle "$state" || fail "[$name] could not acknowledge the replacement wait's first surface"

    printf 'replacement wait, elapsed 2s' > "$capture_file"
    parked_watch_round "$state" "$fakebin" "$out" "$capture_file" "$window" absorb \
      || fail "[$name] replacement wait re-alarmed inside its own re-surface window"
    wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' \
      "$state/.wake-queue" 2>/dev/null || echo 0)
    [ "$wakes" -eq 0 ] || fail "[$name] replacement wait re-alarmed $wakes time(s) inside its own re-surface window"

    # End of the window: the wait must re-surface exactly once, on the same plain
    # identity as before, so absorbing churn never becomes silence.
    set_mtime "$(( $(date +%s) - 2000 ))" "$throttle"
    printf 'parked, elapsed 5s' > "$capture_file"
    parked_watch_round "$state" "$fakebin" "$out" "$capture_file" "$window" exit \
      || fail "[$name] a parked worker did not re-surface once its re-surface window elapsed"
    wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' \
      "$state/.wake-queue" 2>/dev/null || echo 0)
    bare=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w && $5 == "stale: " w { n++ } END { print n + 0 }' \
      "$state/.wake-queue" 2>/dev/null || echo 0)
    [ "$wakes" -eq 1 ] || fail "[$name] elapsed re-surface window produced $wakes wakes instead of one"
    [ "$bare" -eq 1 ] || fail "[$name] elapsed re-surface changed the wake identity: $(cat "$state/.wake-queue")"
  done
  pass "a parked live worker surfaces once, absorbs pane churn for the whole re-surface window, then re-surfaces when it elapses"
}

# A parked pane that never settles: its display ticks on every capture (a
# clock), so no hash is ever seen twice and the stable-hash surface, which owns
# both the first sight and the cadence, is never reached. The declaration must
# still get its bounded recheck from the changed-hash path, and only once it has
# stood a whole cadence.
test_declared_wait_on_a_never_settling_pane_keeps_the_bounded_recheck() {
  local FM_CONFIG_OVERRIDE="$TMP_ROOT/opt-in-config"
  export FM_CONFIG_OVERRIDE
  local spec name status_line wording dir state fakebin out statusf window key sig wakes
  for spec in \
    'paused-ticking-pane|paused: waiting on the validation run to finish|awaiting external' \
    'captain-held-ticking-pane|captain-held [key=route]: awaiting the captain on the routing call|awaiting the captain'
  do
    name=${spec%%|*}; status_line=${spec#*|}; wording=${status_line#*|}; status_line=${status_line%%|*}
    dir=$(make_case "$name"); state="$dir/state"; fakebin="$dir/fakebin"
    out="$dir/watch.out"; statusf="$state/parked.status"
    window="test:fm-parked"
    key=$(watch_window_key "$window")
    printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/parked.meta"
    printf '%s\n' "$status_line" > "$statusf"
    # Aged before the first observation, as the own-work case above explains.
    set_mtime "$(( $(date +%s) - 500 ))" "$statusf"
    sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-parked_status"
    mv "$fakebin/tmux" "$fakebin/tmux.real"
    cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = capture-pane ]; then
  tick_file="$(dirname "$0")/capture-tick"
  tick=$(( $(cat "$tick_file" 2>/dev/null || echo 0) + 1 ))
  printf '%s\n' "$tick" > "$tick_file"
  printf 'parked, clock %s\n' "$tick"
  exit 0
fi
exec "$(dirname "$0")/tmux.real" "$@"
SH
    chmod +x "$fakebin/tmux"

    # Inside the cadence the ticking pane stays quiet.
    FM_TEST_PAUSE_RESURFACE=999 parked_watch_round "$state" "$fakebin" "$out" "$dir/unused-pane.txt" "$window" absorb \
      || fail "[$name] a ticking pane woke a declared wait inside its recheck cadence: $(cat "$out")"
    wakes=$(wedge_stale_wakes "$state" "$window")
    [ "$wakes" -eq 0 ] || fail "[$name] a ticking pane queued $wakes wake(s) inside the recheck cadence"
    [ ! -e "$state/.stale-$key" ] || fail "[$name] an unsettled hash kept a stale suppressor"

    # The declaration has now stood a whole cadence: exactly one recheck.
    FM_TEST_PAUSE_RESURFACE=240 parked_watch_round "$state" "$fakebin" "$out" "$dir/unused-pane.txt" "$window" exit \
      || fail "[$name] a declared wait on a never-settling pane got no bounded recheck"
    wakes=$(wedge_stale_wakes "$state" "$window")
    [ "$wakes" -eq 1 ] || fail "[$name] the bounded recheck queued $wakes wakes instead of one"
    grep -F "$wording" "$state/.wake-queue" >/dev/null \
      || fail "[$name] the recheck lost its declared-wait wording: $(cat "$state/.wake-queue")"
    grep -F 'possible wedge' "$state/.wake-queue" >/dev/null && fail "[$name] the recheck became a wedge"
    ack_stopped_cycle "$state" || fail "[$name] could not acknowledge the bounded recheck"

    # The pane keeps ticking: the recheck just fired holds the next cadence.
    FM_TEST_PAUSE_RESURFACE=240 parked_watch_round "$state" "$fakebin" "$out" "$dir/unused-pane.txt" "$window" absorb \
      || fail "[$name] a ticking pane rechecked again inside the cadence: $(cat "$out")"
    wakes=$(wedge_stale_wakes "$state" "$window")
    [ "$wakes" -eq 0 ] || fail "[$name] a ticking pane rechecked $wakes more time(s) inside the cadence"
  done
  pass "a declared wait on a pane whose hash changes every poll is rechecked once per cadence"
}

# The same never-settling pane, but the declaration names an `until` time that
# has already passed. An elapsed clearing time is owed its recheck now, once
# per declaration (handle_paused_stale), so the changed-hash path must not hold
# it to the status-age cadence the way it holds an open-ended declaration.
test_elapsed_until_on_a_never_settling_pane_is_rechecked_before_the_cadence() {
  local FM_CONFIG_OVERRIDE="$TMP_ROOT/opt-in-config"
  export FM_CONFIG_OVERRIDE
  local dir state fakebin out statusf window key sig wakes
  dir=$(make_case paused-until-passed-ticking-pane); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; statusf="$state/parked.status"
  window="test:fm-parked"
  key=$(watch_window_key "$window")
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/parked.meta"
  printf 'paused: rate limit until %s\n' "$(iso_utc_at "$(( $(date +%s) - 30 ))")" > "$statusf"
  # Written well inside the cadence, so only the elapsed time can admit the recheck.
  set_mtime "$(( $(date +%s) - 500 ))" "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-parked_status"
  mv "$fakebin/tmux" "$fakebin/tmux.real"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = capture-pane ]; then
  tick_file="$(dirname "$0")/capture-tick"
  tick=$(( $(cat "$tick_file" 2>/dev/null || echo 0) + 1 ))
  printf '%s\n' "$tick" > "$tick_file"
  printf 'parked, clock %s\n' "$tick"
  exit 0
fi
exec "$(dirname "$0")/tmux.real" "$@"
SH
  chmod +x "$fakebin/tmux"

  FM_TEST_PAUSE_RESURFACE=999 parked_watch_round "$state" "$fakebin" "$out" "$dir/unused-pane.txt" "$window" exit \
    || fail "an elapsed until time on a never-settling pane was held to the cadence instead of rechecked at once: $(cat "$out")"
  wakes=$(wedge_stale_wakes "$state" "$window")
  [ "$wakes" -eq 1 ] || fail "the due recheck queued $wakes wakes instead of one"
  grep -F 'declared clearing time has passed' "$state/.wake-queue" >/dev/null \
    || fail "the due recheck did not say the declared time passed: $(cat "$state/.wake-queue")"
  grep -F 'possible wedge' "$state/.wake-queue" >/dev/null && fail "the due recheck became a wedge"
  case "$(cat "$state/.paused-resurfaced-$key" 2>/dev/null)" in
    *:due) ;;
    *) fail "the due recheck was not recorded as the passed declared time" ;;
  esac
  ack_stopped_cycle "$state" || fail "could not acknowledge the due recheck"

  # Once per declaration: the pane keeps ticking and the same elapsed time stays quiet.
  FM_TEST_PAUSE_RESURFACE=999 parked_watch_round "$state" "$fakebin" "$out" "$dir/unused-pane.txt" "$window" absorb \
    || fail "the due recheck repeated on a ticking pane instead of firing once per declaration: $(cat "$out")"
  wakes=$(wedge_stale_wakes "$state" "$window")
  [ "$wakes" -eq 0 ] || fail "a ticking pane repeated the due recheck $wakes time(s)"
  pass "an elapsed until time on a pane whose hash changes every poll is rechecked before the cadence, then once per declaration"
}

test_live_paused_until_controls_recheck_time() {
  local dir state fakebin out capture_file statusf window key sig wakes future past
  dir=$(make_case live-paused-until); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/parked.status"
  window="test:fm-parked"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/parked.meta"
  future=$(iso_utc_at "$(( $(date +%s) + 7200 ))")
  printf 'paused: rate limit until %s\n' "$future" > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-parked_status"
  key=$(watch_window_key "$window")
  printf 'parked, elapsed 1s' > "$capture_file"
  printf '%s' "$(hash_text 'parked, elapsed 1s')" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  parked_watch_round "$state" "$fakebin" "$out" "$capture_file" "$window" absorb \
    || fail "a live worker woke before its declared future time"
  printf 'parked, elapsed 2s' > "$capture_file"
  parked_watch_round "$state" "$fakebin" "$out" "$capture_file" "$window" absorb \
    || fail "pane churn bypassed a live worker's declared future time"
  wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' \
    "$state/.wake-queue" 2>/dev/null || echo 0)
  [ "$wakes" -eq 0 ] || fail "a live worker produced $wakes wakes before its declared time"

  past=$(iso_utc_at "$(( $(date +%s) - 120 ))")
  printf 'paused: rate limit until %s\n' "$past" >> "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-parked_status"
  printf 'parked, elapsed 3s' > "$capture_file"
  parked_watch_round "$state" "$fakebin" "$out" "$capture_file" "$window" exit \
    || fail "a live worker did not wake when its declared time passed"
  wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' \
    "$state/.wake-queue" 2>/dev/null || echo 0)
  [ "$wakes" -eq 1 ] || fail "a passed declared time produced $wakes wakes instead of one"
  ack_stopped_cycle "$state" || fail "could not acknowledge the due declared-time recheck"
  printf 'parked, elapsed 4s' > "$capture_file"
  parked_watch_round "$state" "$fakebin" "$out" "$capture_file" "$window" absorb \
    || fail "a due declared time bypassed the reset long cadence"
  wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' \
    "$state/.wake-queue" 2>/dev/null || echo 0)
  [ "$wakes" -eq 0 ] || fail "a due declared time rechecked again inside the long cadence"
  pass "a live paused worker stays absorbed until its declared time, then rechecks"
}


# --- work the captain is already holding: pane churn must not re-alarm -------
# The other record of a legitimate wait. The declared-wait bound above reads the
# status LINE, and a delivered task's line stays `done: PR ...` while the wait
# itself lives in the BACKLOG, written there by bin/fm-captain-hold.sh. No line
# predicate can see that record, so both stale alarms - the captain-relevant one
# and the inconclusive one - re-fired on every new pane hash for as long as the
# captain was deciding, which is the 2026-09 loop observed on delivered work
# awaiting their merge word.
# Pinned here, in both directions: while the call stands the first sight still
# alarms, further sights of the SAME call and status-log state are absorbed, and
# a new pane hash after the window's end alarms once more; and the identical
# fixture WITHOUT the hold keeps alarming on every hash, because a bound that
# swallowed an unheld delivery or blocker would be worse than the churn it removes.
#
# The backlog is real rather than a fixture file: bin/fm-captain-hold.sh is the
# only writer of a hold and tasks-axi the only reader, so a hand-written row
# would pin this test's idea of a hold instead of the one the watcher consults.
# These four cases require tasks-axi on PATH and fail if it is absent, so a
# missing backlog reader cannot turn unexercised safety checks into a green run.
#
# Cost: every case below drives churn through ONE watcher process rather than
# relaunching per pane change. Watcher startup dominates a round here, and an
# absorbing watcher stays in its poll loop across churn in production anyway, so
# the cheaper shape is also the more faithful one.

# The window key every hold fixture uses, derived the way fm-watch.sh derives it.
hold_key() {
  watch_window_key test:fm-held-merge
}

make_hold_home() {  # <name> <status-line> <hold|nohold>
  local name=$1 line=$2 hold=$3 dir state
  dir=$(make_case "$name"); state="$dir/state"
  mkdir -p "$dir/data" "$dir/config"
  fm_test_tasks_toml "$dir/.tasks.toml" || return 1
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$dir/data/backlog.md"
  (cd "$dir" && tasks-axi add held-merge 'delivered work' --file data/backlog.md) >/dev/null 2>&1 \
    || return 1
  if [ "$hold" = hold ]; then
    run_hold "$dir" hold held-merge --reason 'awaiting the captain on the merge' || return 1
  fi
  printf 'window=test:fm-held-merge\nkind=ship\nharness=grok\nbackend=tmux\n' \
    > "$state/held-merge.meta"
  printf '%s\n' "$line" > "$state/held-merge.status"
  printf '%s' "$(seen_sig "$state/held-merge.status")" > "$state/.seen-held-merge_status"
  printf '%s\n' "$dir"
}

# Launch one watcher against a hold fixture, armed the way parked_watch_round
# arms one, plus the home the backlog read resolves against. The crew reads
# stopped: a delivered worker's agent has exited, and that is the population
# whose alarm the call must bound. The pid lands in HOLD_WATCH_PID rather than on
# stdout: a command substitution would background the watcher inside a subshell,
# leaving the caller unable to wait on or reap its own watcher.
HOLD_WATCH_PID=
hold_watch_launch() {  # <dir> <out> <capture>
  local dir=$1 out=$2 capture=$3
  PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW=test:fm-held-merge \
    FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURRENT_COMMAND="${HOLD_PANE_COMMAND-zsh}" \
    FM_FAKE_CREW_STATE='state: stopped · source: pane · bare shell' \
    FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_HOME="$dir" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_STATE_OVERRIDE="$dir/state" FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
    FM_PAUSE_RESURFACE_SECS="${FM_HOLD_PAUSE_RESURFACE_SECS:-999}" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" 2>&1 &
  HOLD_WATCH_PID=$!
}

# One sighting that must surface and exit the cycle.
hold_watch_surface() {  # <dir> <out> <capture> <pane-text>
  local dir=$1 out=$2 capture=$3 text=$4
  printf '%s\n' "$text" > "$capture"
  hold_watch_launch "$dir" "$out" "$capture"
  wait_for_exit "$HOLD_WATCH_PID" 100 || { reap "$HOLD_WATCH_PID"; return 1; }
  return 0
}

# <count> successive pane changes driven through ONE watcher, each given three
# poll cycles: one to see the new hash, one to count it stable and classify, one
# to prove the classification held. The watcher must stay in the loop throughout.
hold_watch_churn() {  # <dir> <out> <capture> <label> <count>
  local dir=$1 out=$2 capture=$3 label=$4 count=$5 i=1 c
  local state="$dir/state"
  printf '%s 0\n' "$label" > "$capture"
  hold_watch_launch "$dir" "$out" "$capture"
  while [ "$i" -le "$count" ]; do
    printf '%s %s\n' "$label" "$i" > "$capture"
    c=0
    while [ "$c" -lt 3 ]; do
      wait_poll_cycle "$state" "$HOLD_WATCH_PID" 300 \
        || { reap "$HOLD_WATCH_PID"; return 1; }
      c=$((c + 1))
    done
    i=$((i + 1))
  done
  reap "$HOLD_WATCH_PID"
  return 0
}

hold_stale_wakes() {  # <state>
  awk -F '\t' '$3 == "stale" && $4 == "test:fm-held-merge" { n++ } END { print n + 0 }' \
    "$1/.wake-queue" 2>/dev/null || echo 0
}

# Both status lines a held task really carries: the delivery that routes through
# the captain-relevant stale branch, and a worker line that routes through the
# inconclusive one. The hold is invisible to the status line in both, so both
# branches had the same blindness and both are covered.
test_open_captain_call_bounds_stale_churn() {
  local spec name line dir state out capture throttle wakes
  command -v tasks-axi >/dev/null 2>&1 \
    || fail "tasks-axi is required (captain-hold stale bound)"
  for spec in \
    'held-delivery|done: PR https://example.invalid/pull/1 checks green' \
    'held-worker-line|working: still tidying the branch'
  do
    name=${spec%%|*}; line=${spec#*|}
    dir=$(make_hold_home "$name" "$line" hold) \
      || fail "[$name] could not build a captain-held backlog fixture"
    state="$dir/state"; out="$dir/watch.out"; capture="$dir/pane.txt"
    throttle="$state/.paused-resurfaced-$(hold_key)"

    # First sight still alarms: the call bounds repetition, never the first look.
    hold_watch_surface "$dir" "$out" "$capture" 'idle, elapsed 1s' \
      || fail "[$name] first sight of held work did not surface"
    wakes=$(hold_stale_wakes "$state")
    [ "$wakes" -eq 1 ] || fail "[$name] first sight produced $wakes wakes instead of one"
    ack_stopped_cycle "$state" || fail "[$name] could not acknowledge the first surface"

    # The pane churns while the SAME call stands. Every one of these alarmed.
    hold_watch_churn "$dir" "$out" "$capture" 'idle, tick' 2 \
      || fail "[$name] watcher exited during pane churn instead of supervising through it: $(cat "$out")"
    wakes=$(hold_stale_wakes "$state")
    [ "$wakes" -eq 0 ] \
      || fail "[$name] pane churn re-alarmed held work $wakes time(s) inside the re-surface window"

    # After the window ends, the next new pane hash re-surfaces held work exactly
    # once, so a forgotten call on a churning pane cannot hide behind the bound.
    [ -e "$throttle" ] || fail "[$name] the absorbed churn recorded no re-surface cadence to elapse"
    set_mtime "$(( $(date +%s) - 5000 ))" "$throttle"
    hold_watch_surface "$dir" "$out" "$capture" 'idle, elapsed 9s' \
      || fail "[$name] held work did not re-surface once its re-surface window elapsed"
    wakes=$(hold_stale_wakes "$state")
    [ "$wakes" -eq 1 ] \
      || fail "[$name] elapsed re-surface window produced $wakes wakes instead of one"
  done
  pass "work under an open captain call surfaces once, absorbs pane churn, then re-surfaces when the window elapses"
}


# The other half of the same bound, and the one that decides whether widening the
# wait was safe: the identical fixtures with NO hold must keep alarming on every
# new hash, on both branches.
test_stale_churn_without_a_captain_call_still_alarms() {
  local spec name line dir state out capture round wakes
  command -v tasks-axi >/dev/null 2>&1 \
    || fail "tasks-axi is required (unheld stale alarm)"
  for spec in \
    'unheld-delivery|done: PR https://example.invalid/pull/1 checks green' \
    'unheld-blocker|blocked: cannot reach the release host' \
    'unheld-worker-line|working: still tidying the branch'
  do
    name=${spec%%|*}; line=${spec#*|}
    dir=$(make_hold_home "$name" "$line" nohold) \
      || fail "[$name] could not build an unheld backlog fixture"
    state="$dir/state"; out="$dir/watch.out"; capture="$dir/pane.txt"
    round=1
    while [ "$round" -le 2 ]; do
      hold_watch_surface "$dir" "$out" "$capture" "idle, elapsed ${round}s" \
        || fail "[$name] an unheld stale window stopped alarming on round $round"
      wakes=$(hold_stale_wakes "$state")
      [ "$wakes" -eq 1 ] \
        || fail "[$name] round $round produced $wakes wakes instead of one"
      ack_stopped_cycle "$state" || fail "[$name] could not acknowledge round $round"
      round=$((round + 1))
    done
  done
  pass "a stale window with no open captain call keeps alarming on every new hash"
}


# The cadence marker may never outlive the wake it claims to record. Recording it
# before publishing the durable wake turned a delayed alarm into a lost one: the
# append fails, the watcher exits with nothing queued, and the next sighting
# reads that fresh marker and absorbs the retry. An unwritable queue is the real
# failure, so it is the one this drives.
test_failed_wake_append_does_not_arm_the_captain_hold_throttle() {
  local dir state out capture wakes rc
  command -v tasks-axi >/dev/null 2>&1 \
    || fail "tasks-axi is required (failed wake append)"
  dir=$(make_hold_home append-failure 'done: PR https://example.invalid/pull/1 checks green' hold) \
    || fail "could not build a captain-held backlog fixture"
  state="$dir/state"; out="$dir/watch.out"; capture="$dir/pane.txt"

  # A directory where the queue file belongs: every append fails, whatever the
  # caller does, so the watcher cannot publish the wake it just decided to send.
  # Its exit code is read directly here because a refusing watcher exits NON-zero,
  # which is the correct outcome and not the "surfaced" one hold_watch_surface means.
  rm -f "$state/.wake-queue"
  mkdir -p "$state/.wake-queue"
  printf 'idle, elapsed 1s\n' > "$capture"
  hold_watch_launch "$dir" "$out" "$capture"
  wait_for_exit "$HOLD_WATCH_PID" 100
  rc=$?
  rmdir "$state/.wake-queue"
  [ "$rc" -ne 124 ] || fail "the watcher did not exit when its durable queue could not be written"
  [ "$rc" -ne 0 ] || fail "the watcher reported success despite an unwritable durable queue"
  [ -e "$state/.paused-resurfaced-$(hold_key)" ] \
    && fail "a wake that never reached the durable queue still armed the re-surface throttle"

  # The retry must alarm: nothing was ever delivered, so nothing may be absorbed.
  hold_watch_surface "$dir" "$out" "$capture" 'idle, elapsed 2s' \
    || fail "the retry after a failed wake append was absorbed instead of alarming"
  wakes=$(hold_stale_wakes "$state")
  [ "$wakes" -eq 1 ] \
    || fail "the retry after a failed wake append produced $wakes wakes instead of one"
  pass "a wake that never reached the durable queue arms no re-surface throttle"
}

# The task id is not the captain call. A task can be answered with `--release`
# and held again as a genuinely different call with NO status append, and binding
# the throttle to the status-log signature alone let the second call inherit the
# first one's silence and absorbed its first sight. That is the one alarm this
# bound must never swallow: a delivery announced twice is noise, but a decision
# waiting on the captain that is never surfaced is invisible.
# Measured at base c499f84 this fixture alarms on every sighting, so the
# suppression was introduced by the bound itself rather than pre-existing.
test_reheld_captain_call_starts_its_own_resurface_window() {
  local dir state out capture wakes
  command -v tasks-axi >/dev/null 2>&1 \
    || fail "tasks-axi is required (re-held captain call)"
  dir=$(make_hold_home reheld-call 'done: PR https://example.invalid/pull/1 checks green' hold) \
    || fail "could not build a captain-held backlog fixture"
  state="$dir/state"; out="$dir/watch.out"; capture="$dir/pane.txt"

  hold_watch_surface "$dir" "$out" "$capture" 'idle, elapsed 1s' \
    || fail "first sight of the first captain call did not surface"
  ack_stopped_cycle "$state" || fail "could not acknowledge the first call's surface"
  hold_watch_churn "$dir" "$out" "$capture" 'idle, tick' 1 \
    || fail "the first call's churn was not absorbed"
  [ "$(hold_stale_wakes "$state")" -eq 0 ] \
    || fail "the first call's churn re-alarmed inside its own window"

  # Answer and release, then re-hold: a second, distinct captain call on the same
  # task id, with no status append, so the status signature cannot tell them apart.
  printf 'go ahead\n' > "$dir/decision.txt"
  run_hold "$dir" answer held-merge --decision-file "$dir/decision.txt" --release \
    || fail "could not record the captain's answer"
  run_hold "$dir" hold held-merge --reason 'awaiting the captain a second time' \
    || fail "could not re-hold the task as a second captain call"

  hold_watch_surface "$dir" "$out" "$capture" 'idle, elapsed 3s' \
    || fail "the second captain call inherited the first call's silence"
  wakes=$(hold_stale_wakes "$state")
  [ "$wakes" -eq 1 ] \
    || fail "the second captain call produced $wakes first wakes instead of one"
  pass "a released-then-re-held task is a distinct captain call whose first sight still alarms"
}


# config/pause-cadence gives only an ordinary un-parked crew the plain first
# sight. A secondmate's endpoint is never read and a lane parked on review is
# woken by bin/fm-park.sh's tick alone, so both keep the absorbed handling they
# have without the flag (docs/configuration.md, "Pause cadence").
test_pause_cadence_keeps_secondmate_and_review_park_absorbed() {
  local FM_CONFIG_OVERRIDE="$TMP_ROOT/opt-in-config"
  export FM_CONFIG_OVERRIDE
  local spec name kind status_line parked agent_env dir state fakebin out capture_file statusf window key pane_hash sig pid
  for spec in \
    'secondmate|secondmate|paused: awaiting the upstream release|no' \
    'review-park|ship|paused [at=NOW]: parked on review: PR 12 clean at 0123456789ab; agent stopped, relaunches on review activity|yes'
  do
    name=${spec%%|*}; spec=${spec#*|}
    kind=${spec%%|*}; spec=${spec#*|}
    status_line=${spec%%|*}; parked=${spec#*|}
    status_line=${status_line/NOW/$(date +%s)}
    dir=$(make_case "opt-in-absorbed-$name"); state="$dir/state"; fakebin="$dir/fakebin"
    out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/lane.status"
    window="test:fm-lane"
    printf 'idle on a declared wait\n' > "$capture_file"
    printf '%s\n' "$status_line" > "$statusf"
    # The parked lane's agent was stopped on purpose, so its pane is a bare shell.
    agent_env=()
    if [ "$parked" = no ]; then
      printf 'window=%s\nkind=%s\n' "$window" "$kind" > "$state/lane.meta"
    else
      printf 'window=%s\nkind=%s\nharness=grok\nbackend=tmux\n' "$window" "$kind" > "$state/lane.meta"
      agent_env=(FM_FAKE_TMUX_CURRENT_COMMAND=zsh)
    fi
    [ "$parked" = no ] || printf 'pr=12\nhead=0123456789ab\nparked_at=%s\nslot_leased=yes\n' "$(date +%s)" > "$state/lane.review-park"
    sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-lane_status"
    key=$(watch_window_key "$window")
    pane_hash=$(hash_text "idle on a declared wait")
    printf '%s' "$pane_hash" > "$state/.hash-$key"
    printf '1\n' > "$state/.count-$key"
    env ${agent_env[@]+"${agent_env[@]}"} \
      PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_FAKE_CREW_STATE='state: paused · source: status-log · declared wait' \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
    pid=$!
    if ! wait_poll_cycle "$state" "$pid"; then
      reap "$pid"; fail "[$name] opted-in watcher woke for a wait it must absorb: $(cat "$out")"
    fi
    [ ! -s "$out" ] || fail "[$name] opted-in watcher printed a wake reason: $(cat "$out")"
    [ ! -s "$state/.wake-queue" ] || fail "[$name] opted-in watcher queued a wake: $(cat "$state/.wake-queue")"
    [ -e "$state/.paused-$key" ] || fail "[$name] the absorbed wait was not flagged paused"
    [ ! -e "$state/.stale-since-$key" ] || fail "[$name] the absorbed wait started the wedge timer"
    reap "$pid"
    ack_stopped_cycle "$state" || fail "[$name] could not acknowledge the intentional stop"
  done
  pass "with pause-cadence, a secondmate and a lane parked on review stay absorbed on first sight"
}

test_secondmate_paused_resurfaces_in_normal_mode() {
  local dir state fakebin out capture_file statusf window key pane_hash sig pid back
  dir=$(make_case secondmate-paused-resurface); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/secondmate-held.status"
  window="test:fm-secondmate-held"
  printf 'idle awaiting external\n' > "$capture_file"
  printf 'window=%s\nkind=secondmate\n' "$window" > "$state/secondmate-held.meta"
  printf 'paused: awaiting the upstream release\nThe release window opens tomorrow.\n\n' > "$statusf"
  back=$(( $(date +%s) - 500 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-secondmate-held_status"
  key=$(watch_window_key "$window")
  pane_hash=$(hash_text "idle awaiting external")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: paused · source: status-log · awaiting the upstream release'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher did not re-surface a paused secondmate"
  grep -F "stale: $window" "$out" >/dev/null || fail "paused secondmate did not emit a stale recheck"
  grep -F "awaiting external" "$out" >/dev/null || fail "paused secondmate recheck omitted its external-wait reason"
  grep -F "awaiting the captain" "$out" >/dev/null && fail "paused secondmate recheck named the captain instead of its external dependency"
  grep -F "possible wedge" "$out" >/dev/null && fail "paused secondmate was mislabeled a wedge"
  unset FM_FAKE_CREW_STATE
  pass "a declared paused secondmate re-surfaces on the bounded normal-mode cadence"
}

# A captain hold is the other declared wait, but unlike paused: it has no
# current-state mapping, so a held mate reports `unknown` rather than `paused`.
# The bounded re-surface must still reach it, or a mate's hold rots invisibly:
# nothing else re-reads a quiet mate's endpoint.
test_secondmate_captain_held_resurfaces_in_normal_mode() {
  local dir state fakebin out capture_file statusf window key pane_hash sig pid back
  dir=$(make_case secondmate-held-resurface); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/secondmate-hold.status"
  window="test:fm-secondmate-hold"
  printf 'idle awaiting the captain\n' > "$capture_file"
  printf 'window=%s\nkind=secondmate\n' "$window" > "$state/secondmate-hold.meta"
  printf 'captain-held [key=route]: tracked by task-decision-route\n' > "$statusf"
  back=$(( $(date +%s) - 500 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-secondmate-hold_status"
  key=$(watch_window_key "$window")
  pane_hash=$(hash_text "idle awaiting the captain")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher did not re-surface a captain-held secondmate"
  grep -F "stale: $window" "$out" >/dev/null || fail "captain-held secondmate did not emit a stale recheck"
  grep -F "awaiting the captain" "$out" >/dev/null || fail "captain-held secondmate recheck did not name the captain as the blocker: $(cat "$out")"
  grep -F "awaiting external" "$out" >/dev/null && fail "captain-held secondmate recheck claimed an external wait"
  grep -F "possible wedge" "$out" >/dev/null && fail "captain-held secondmate was mislabeled a wedge"
  unset FM_FAKE_CREW_STATE
  pass "a captain-held secondmate re-surfaces on the bounded normal-mode cadence"
}

test_secondmate_nonpaused_stale_remains_suppressed() {
  local dir state fakebin out capture_file statusf window key pane_hash sig pid
  dir=$(make_case secondmate-stale-suppressed); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/secondmate-working.status"
  window="test:fm-secondmate-working"
  printf 'idle while the parent supervises\n' > "$capture_file"
  printf 'window=%s\nkind=secondmate\n' "$window" > "$state/secondmate-working.meta"
  printf 'working: the parent supervises this secondmate\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-secondmate-working_status"
  key=$(watch_window_key "$window")
  pane_hash=$(hash_text "idle while the parent supervises")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "watcher surfaced an ordinary secondmate stale pane: $(cat "$out")"
  fi
  [ ! -s "$out" ] || { reap "$pid"; fail "ordinary secondmate stale pane printed a wake reason: $(cat "$out")"; }
  reap "$pid"
  pass "a non-paused secondmate retains normal stale suppression"
}

test_secondmate_unpause_clears_pause_tracking() {
  local dir state fakebin out statusf window key pid
  dir=$(make_case secondmate-unpause-clears); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; statusf="$state/secondmate-resumed.status"; window="test:fm-secondmate-resumed"
  printf 'window=%s\nkind=secondmate\n' "$window" > "$state/secondmate-resumed.meta"
  printf 'working: upstream landed\n' > "$statusf"
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-secondmate-resumed_status"
  key=$(watch_window_key "$window")
  : > "$state/.paused-$key"
  : > "$state/.paused-rechecked-$key"
  : > "$state/.paused-resurfaced-$key"
  : > "$state/.stale-$key"
  : > "$state/.stale-since-$key"
  : > "$state/.wedge-escalations-$key"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_poll_cycle "$state" "$pid" || fail "watcher exited while reconciling a resumed secondmate: $(cat "$out")"
  [ ! -e "$state/.paused-$key" ] || { reap "$pid"; fail "resumed secondmate retained the pause marker"; }
  [ ! -e "$state/.stale-$key" ] || { reap "$pid"; fail "resumed secondmate retained stale tracking"; }
  [ ! -e "$state/.wedge-escalations-$key" ] || { reap "$pid"; fail "resumed secondmate retained wedge tracking"; }
  reap "$pid"
  pass "a resumed secondmate clears pause and stale tracking before stale exemption"
}

test_nonterminal_stale_pause_transitions_reclassify_unchanged_hash() {
  local dir state fakebin out capture_file window key pane_hash sig pid i
  dir=$(make_case nonterminal-stale-pause-transition); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-transition"
  printf 'idle awaiting external\n' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/transition.meta"
  printf 'paused: awaiting the upstream release\n' > "$state/transition.status"
  sig=$(seen_sig "$state/transition.status"); printf '%s' "$sig" > "$state/.seen-transition_status"
  key=$(watch_window_key "$window")
  pane_hash=$(hash_text "idle awaiting external")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s\n' $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  export FM_FAKE_CREW_STATE='state: paused · source: status-log · awaiting the upstream release'

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  i=0
  while [ "$i" -lt 100 ] && kill -0 "$pid" 2>/dev/null; do
    [ -e "$state/.paused-$key" ] && [ ! -e "$state/.stale-since-$key" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  kill -0 "$pid" 2>/dev/null || { reap "$pid"; fail "a stale hash that entered pause was wedge-escalated: $(cat "$out")"; }
  [ -e "$state/.paused-$key" ] || { reap "$pid"; fail "unchanged stale hash did not enter paused mode"; }
  [ ! -e "$state/.stale-since-$key" ] || { reap "$pid"; fail "pause transition retained its wedge timer"; }
  wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "a stale hash that entered pause was wedge-escalated: $(cat "$out")"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional entered-pause watcher stop"

  printf 'working: upstream landed, resuming\n' > "$state/transition.status"
  sig=$(seen_sig "$state/transition.status"); printf '%s' "$sig" > "$state/.seen-transition_status"
  FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  i=0
  while [ "$i" -lt 100 ] && kill -0 "$pid" 2>/dev/null; do
    [ ! -e "$state/.paused-$key" ] && [ -s "$state/.stale-since-$key" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  kill -0 "$pid" 2>/dev/null || { reap "$pid"; fail "a stale hash that left pause did not resume wedge tracking: $(cat "$out")"; }
  [ ! -e "$state/.paused-$key" ] || { reap "$pid"; fail "unchanged stale hash retained paused mode after resume"; }
  [ -s "$state/.stale-since-$key" ] || { reap "$pid"; fail "unchanged stale hash did not restart wedge tracking after resume"; }
  wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "a stale hash that left pause did not resume wedge tracking: $(cat "$out")"; }
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "unchanged stale hashes reclassify when a crew enters or leaves pause"
}

test_nonterminal_paused_rechecks_authoritative_state() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case nonterminal-paused-recheck); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-pause-recheck"
  printf 'idle awaiting external\n' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/pause-recheck.meta"
  printf 'paused: awaiting the upstream release\n' > "$state/pause-recheck.status"
  sig=$(seen_sig "$state/pause-recheck.status"); printf '%s' "$sig" > "$state/.seen-pause-recheck_status"
  key=$(watch_window_key "$window")
  pane_hash=$(hash_text "idle awaiting external")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  printf '1\n' > "$state/.count-$key"
  : > "$state/.paused-$key"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "an active run behind a declared pause surfaced instead of resuming wedge tracking: $(cat "$out")"
  fi
  [ ! -e "$state/.paused-$key" ] || { reap "$pid"; fail "authoritative active run retained paused mode"; }
  [ -s "$state/.stale-since-$key" ] || { reap "$pid"; fail "authoritative active run did not resume wedge tracking"; }
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "a declared pause is periodically rechecked against authoritative active-run state"
}

test_paused_authoritative_working_preserves_wedge_timer() {
  local dir state fakebin out capture_file window key pane_hash sig pid since
  dir=$(make_case paused-working-preserves-wedge-timer); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-paused-working"
  printf 'idle awaiting external\n' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/paused-working.meta"
  printf 'paused: awaiting the upstream release\n' > "$state/paused-working.status"
  sig=$(seen_sig "$state/paused-working.status"); printf '%s' "$sig" > "$state/.seen-paused-working_status"
  key=$(watch_window_key "$window")
  pane_hash=$(hash_text "idle awaiting external")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  printf '1\n' > "$state/.count-$key"
  : > "$state/.paused-$key"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_numeric_file "$state/.stale-since-$key" 30 || { reap "$pid"; fail "authoritative working state did not start wedge tracking"; }
  since=$(cat "$state/.stale-since-$key")
  sleep 2
  [ "$(cat "$state/.stale-since-$key" 2>/dev/null || true)" = "$since" ] \
    || { reap "$pid"; fail "repeat authoritative working recheck reset the wedge timer"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional authoritative-working stop"

  # Past the threshold the timer asks whether the pane can explain its own quiet
  # before it escalates, and the worker's declaration is that explanation: the
  # override decides which BOOKKEEPING owns the pane, not whether the wait the
  # worker declared still stands. This is the idle-pane counterpart of the busy
  # pane's declared-wait exception above, which the two paths used to disagree on.
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 \
    FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "a still-declared wait wedge-escalated past the threshold under a working verdict: $(cat "$out")"
  fi
  reap "$pid"
  grep -F "possible wedge" "$out" >/dev/null \
    && fail "a still-declared wait was reported as a possible wedge: $(cat "$out")"
  [ ! -e "$state/.wedge-escalations-$key" ] \
    || fail "a still-declared wait counted $(cat "$state/.wedge-escalations-$key") wedge escalation(s)"

  # Lifting the declaration restores the unchanged escalation, which is what
  # keeps the deferral above from being indistinguishable from no detection.
  printf 'working: resumed after the release landed\n' >> "$state/paused-working.status"
  sig=$(seen_sig "$state/paused-working.status"); printf '%s' "$sig" > "$state/.seen-paused-working_status"
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "authoritative working state did not wedge-escalate past the threshold once the declaration was lifted"
  grep -F "possible wedge" "$out" >/dev/null || fail "authoritative working wedge escalation omitted its reason"
  [ ! -e "$state/.stale-since-$key" ] || fail "wedge timer remained after authoritative working escalation"
  unset FM_FAKE_CREW_STATE
  pass "a paused status overridden by authoritative working preserves its wedge timer, is rechecked rather than wedge-escalated while the declaration stands, and escalates once it is lifted"
}

test_captain_held_never_rechecked_while_away_record_exists() {
  local dir state fakebin out capture_file statusf window key pane_hash sig pid back
  dir=$(make_case away-record-held-secondmate); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/secondmate-hold.status"
  window="test:fm-secondmate-hold"
  printf 'idle awaiting the captain\n' > "$capture_file"
  printf 'window=%s\nkind=secondmate\n' "$window" > "$state/secondmate-hold.meta"
  printf 'captain-held [key=route]: tracked by task-decision-route\n' > "$statusf"
  back=$(( $(date +%s) - 500 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-secondmate-hold_status"
  key=$(watch_window_key "$window")
  pane_hash=$(hash_text "idle awaiting the captain")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  write_away_record "$state"
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'
  # Phase A: the record exists, the hold is well past the cadence, and the
  # watcher still absorbs it across whole poll cycles: no wake, no throttle.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_poll_cycle "$state" "$pid" || ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "watcher rechecked a captain-held item while the away-posture record exists: $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "a captain-held recheck was printed while the away-posture record exists"
  [ ! -s "$state/.wake-queue" ] || fail "a captain-held recheck was queued while the away-posture record exists"
  [ ! -e "$state/.paused-resurfaced-$key" ] || fail "the recheck throttle was armed for an item that must never be rechecked"
  grep -F 'never rechecked while the away-posture record exists' "$state/.watch-triage.log" >/dev/null \
    || fail "the silent absorb did not name the away-posture rule in the triage log"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional phase-A stop"
  # Phase B: archiving the record (the return) restores the bounded recheck.
  archive_away_record "$state"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || { reap "$pid"; fail "archiving the away-posture record did not restore the captain-held recheck"; }
  grep -F "awaiting the captain" "$out" >/dev/null || fail "the restored recheck did not name the captain: $(cat "$out")"
  unset FM_FAKE_CREW_STATE
  pass "a captain-held item is never rechecked while the away-posture record exists, and the recheck returns once the record is archived"
}

# Quiet mode's record is a present captain (bin/fm-afk-contract.sh AWAY OR
# QUIET), so it silences nothing: the same hold is rechecked with that record
# live, both on the watcher's own cadence and through the one-shot handoff a
# running quiet daemon owns.
write_quiet_record() {  # <state>
  if ! FM_HOME="$(dirname "$1")" FM_STATE_OVERRIDE="$1" FM_AFK_MODE=quiet "$ROOT/bin/fm-afk-contract.sh" enter --words 'keep routine wakes off my main' >/dev/null 2>&1; then
    fail "could not write quiet mode's record in $1"
  fi
}

test_captain_held_rechecked_under_a_quiet_record() {
  local dir state fakebin out capture_file statusf window key back pid
  dir=$(make_case quiet-record-held); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/secondmate-hold.status"
  window="test:fm-secondmate-hold"
  printf 'idle awaiting the captain\n' > "$capture_file"
  printf 'window=%s\nkind=secondmate\n' "$window" > "$state/secondmate-hold.meta"
  printf 'captain-held [key=route]: tracked by task-decision-route\n' > "$statusf"
  back=$(( $(date +%s) - 500 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-secondmate-hold_status"
  key=$(watch_window_key "$window")
  printf '%s' "$(hash_text "idle awaiting the captain")" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  write_quiet_record "$state"
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || { reap "$pid"; fail "a captain-held item was not rechecked beside quiet mode's record"; }
  unset FM_FAKE_CREW_STATE
  grep -F "awaiting the captain" "$out" >/dev/null || fail "the recheck beside a quiet record did not name the captain: $(cat "$out")"
  ! grep -F 'never rechecked while the away-posture record exists' "$state/.watch-triage.log" >/dev/null 2>&1 \
    || fail "quiet mode's record silenced a captain-held item as if the captain were away: $(cat "$state/.watch-triage.log")"
  [ -f "$state/.afk-contract" ] || fail "fixture: quiet mode's record is gone"
  ack_stopped_cycle "$state" || fail "could not acknowledge the captain-held recheck"

  dir=$(make_case quiet-daemon-held-oneshot); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/held-afk.status"
  window="test:fm-held-afk"
  printf 'idle awaiting the captain\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/held-afk.meta"
  printf 'captain-held [key=route]: tracked by task-decision-route\n' > "$statusf"
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-held-afk_status"
  key=$(watch_window_key "$window")
  printf 'quiet\n' > "$state/.afk"
  write_quiet_record "$state"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
    FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || { reap "$pid"; fail "the quiet daemon's one-shot never handed off a captain-held pane"; }
  grep -F "stale: $window" "$state/.wake-queue" >/dev/null \
    || fail "the quiet daemon's one-shot did not queue the captain-held pane for the daemon: $(cat "$state/.wake-queue" 2>/dev/null)"
  pass "quiet mode's record silences no captain-held recheck, on the watcher's cadence or through a quiet daemon's one-shot"
}

test_live_captain_held_first_sight_silenced_by_away_record() {
  local dir state fakebin out capture_file statusf window key sig pid
  dir=$(make_case away-record-held-live); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/held-live.status"
  window="test:fm-held-live"
  printf 'parked at the decision gate\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/held-live.meta"
  printf 'captain-held [key=route]: tracked by task-decision-route\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held-live_status"
  key=$(watch_window_key "$window")
  write_away_record "$state"
  # A LIVE agent at the gate: without the record pause_state_class answers none
  # and the first sight surfaces (test_exited_declared_pause_is_bounded_but_live_gate_surfaces).
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_poll_cycle "$state" "$pid" || ! wait_poll_cycle "$state" "$pid" || ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "a live captain-held pane surfaced on first sight while the away-posture record exists: $(cat "$out")"
  fi
  [ ! -s "$state/.wake-queue" ] || fail "a live captain-held pane was queued while the away-posture record exists"
  [ -e "$state/.stale-$key" ] || fail "the silenced first sight did not advance the stale suppressor"
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "a live captain-held pane is absorbed on first sight while the away-posture record exists"
}

test_backlog_hold_never_rechecked_while_away_record_exists() {
  local dir out capture wakes
  command -v tasks-axi >/dev/null 2>&1 \
    || { echo "skip: tasks-axi not found (away-record backlog hold)"; return 0; }
  dir=$(make_hold_home away-record-backlog-hold 'done: PR https://example.test/pr/9 checks green' hold) \
    || fail "could not build the backlog-hold fixture"
  out="$dir/watch.out"; capture="$dir/pane.txt"
  write_away_record "$dir/state"
  # Without the record the FIRST sight of a held delivery alarms
  # (test_stale_churn_without_a_captain_call_still_alarms and its siblings). With
  # it, even the first sight and every later hash are absorbed.
  hold_watch_churn "$dir" "$out" "$capture" 'held delivery, pane tick' 3 \
    || fail "watcher exited while churning a backlog-held delivery under the away-posture record: $(cat "$out")"
  wakes=$(hold_stale_wakes "$dir/state")
  [ "$wakes" -eq 0 ] || fail "a backlog-held delivery was rechecked $wakes time(s) while the away-posture record exists"
  pass "a delivery the captain already holds is never rechecked while the away-posture record exists"
}

test_afk_one_shot_never_hands_off_captain_held_under_away_record() {
  local dir state fakebin out capture_file statusf window key sig pid
  dir=$(make_case away-record-held-afk-oneshot); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/held-afk.status"
  window="test:fm-held-afk"
  printf 'idle awaiting the captain\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/held-afk.meta"
  printf 'captain-held [key=route]: tracked by task-decision-route\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held-afk_status"
  key=$(watch_window_key "$window")
  date '+%s' > "$state/.afk"
  write_away_record "$state"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
    FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_poll_cycle "$state" "$pid" || ! wait_poll_cycle "$state" "$pid" || ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "the daemon-owned one-shot handed off a captain-held pane while the away-posture record exists: $(cat "$out")"
  fi
  [ ! -s "$state/.wake-queue" ] || fail "the daemon-owned one-shot queued a captain-held pane while the away-posture record exists"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$(hash_text 'idle awaiting the captain')" ] \
    || fail "the silenced one-shot did not advance the stale suppressor to the pane hash"
  reap "$pid"
  pass "the daemon-owned one-shot never hands off a captain-held pane while the away-posture record exists"
}

# --- declared waits are condition-aware: `until <UTC ISO 8601>` --------------
# A paused: line naming when the wait clears is rechecked at that time when it
# falls within the flat cadence, but a distant or mistyped time cannot extend
# the cadence, and a time that has passed is rechecked at once.
paused_until_fixture() {  # <name> <until-epoch> <status-age-secs>
  local name=$1 until=$2 age=$3 dir state statusf window key back
  dir=$(make_case "$name"); state="$dir/state"
  window="test:fm-until"
  statusf="$state/until.status"
  printf 'idle, waiting for the reset\n' > "$dir/pane.txt"
  printf 'window=%s\nkind=secondmate\n' "$window" > "$state/until.meta"
  printf 'paused: rate limit resets, until %s, then resuming\n' "$(iso_utc_at "$until")" > "$statusf"
  back=$(( $(date +%s) - age ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-until_status"
  key=$(watch_window_key "$window")
  printf '%s' "$(hash_text 'idle, waiting for the reset')" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s\n' "$dir"
}

# The pause ceiling is opt-in; a case that exercises it arms the home's presence flag.
arm_pause_ceiling() {  # <home-dir>
  mkdir -p "$1/config" && : > "$1/config/pause-ceiling"
}

until_watch() {  # <dir> <cadence> -> pid in UNTIL_PID
  local dir=$1
  PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW=test:fm-until FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_FAKE_CREW_STATE=${UNTIL_CREW_STATE:-'state: unknown · source: none · no current-state source available'} \
    FM_FAKE_TMUX_CURRENT_COMMAND=${UNTIL_AGENT_CMD:-${FM_FAKE_TMUX_CURRENT_COMMAND:-}} \
    FM_STATE_OVERRIDE="$dir/state" FM_CONFIG_OVERRIDE="$dir/config" FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
    FM_PAUSE_RESURFACE_SECS="$2" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$dir/watch.out" 2>&1 &
  UNTIL_PID=$!
}

test_paused_until_near_future_is_quiet_before_the_cadence() {
  local dir state
  dir=$(paused_until_fixture until-near-future "$(( $(date +%s) + 120 ))" 60); state="$dir/state"
  until_watch "$dir" 240
  if ! wait_poll_cycle "$state" "$UNTIL_PID" || ! wait_poll_cycle "$state" "$UNTIL_PID"; then
    reap "$UNTIL_PID"; fail "a declared wait with a near-future until time was rechecked before that time: $(cat "$dir/watch.out")"
  fi
  [ ! -s "$state/.wake-queue" ] || fail "a declared wait with a near-future until time was queued for a recheck"
  grep -F 'declared time not reached' "$state/.watch-triage.log" >/dev/null \
    || fail "the absorb did not cite the declared time in the triage log"
  reap "$UNTIL_PID"
  pass "a declared wait naming a near-future until time stays quiet until that time"
}

test_paused_until_wrong_year_is_bounded_by_the_cadence() {
  local dir state
  dir=$(paused_until_fixture until-wrong-year "$(( $(date +%s) + 31536000 ))" 300); state="$dir/state"
  until_watch "$dir" 240
  wait_for_exit "$UNTIL_PID" 100 \
    || { reap "$UNTIL_PID"; fail "a wrong-year declared time silenced the wait beyond the recheck cadence"; }
  grep -F 'stale: test:fm-until' "$dir/watch.out" >/dev/null \
    || fail "the bounded wrong-year recheck did not print a stale wake: $(cat "$dir/watch.out")"
  grep -F 'declared time is beyond the recheck cadence' "$dir/watch.out" >/dev/null \
    || fail "the bounded recheck gave the wrong reason: $(cat "$dir/watch.out")"
  grep -F 'declared clearing time has passed' "$dir/watch.out" >/dev/null \
    && fail "the bounded recheck falsely claimed the future declared time passed"
  pass "a wrong-year declared time cannot silence the watcher beyond the recheck cadence"
}

test_paused_until_that_passed_is_rechecked_before_the_cadence() {
  local dir state
  dir=$(paused_until_fixture until-passed "$(( $(date +%s) - 30 ))" 60); state="$dir/state"
  until_watch "$dir" 999
  wait_for_exit "$UNTIL_PID" 100 || { reap "$UNTIL_PID"; fail "a declared wait whose until time passed was not rechecked ahead of the cadence"; }
  grep -F 'stale: test:fm-until' "$dir/watch.out" >/dev/null || fail "the due recheck did not print a stale wake: $(cat "$dir/watch.out")"
  grep -F 'declared clearing time has passed' "$dir/watch.out" >/dev/null \
    || fail "the due recheck did not say the declared time passed: $(cat "$dir/watch.out")"
  grep -F 'possible wedge' "$dir/watch.out" >/dev/null && fail "a due declared wait was mislabeled a possible wedge"
  # The due recheck fires once per declaration: a second watcher on the same
  # unchanged declaration absorbs it again.
  ack_stopped_cycle "$state" || fail "could not acknowledge the due recheck"
  : > "$dir/watch.out"
  until_watch "$dir" 999
  if ! wait_poll_cycle "$state" "$UNTIL_PID" || ! wait_poll_cycle "$state" "$UNTIL_PID"; then
    reap "$UNTIL_PID"; fail "the due recheck repeated on every poll instead of once per declaration: $(cat "$dir/watch.out")"
  fi
  reap "$UNTIL_PID"
  pass "a declared wait whose until time has passed is rechecked at once, then held to the cadence"
}

test_pause_ceiling_dated_overdue_pause_opens_one_decision() {
  local dir state class
  dir=$(paused_until_fixture until-overdue "$(( $(date +%s) - 90000 ))" 90000); state="$dir/state"
  arm_pause_ceiling "$dir"
  class=$(FM_STATE_OVERRIDE="$state" FM_HOME="$dir" FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" FM_FAKE_CREW_STATE='state: working · source: active run' bash -c '. "$1"; pause_state_class test:fm-until until' _ "$WATCH")
  [ "$class" = paused ] || fail "overdue dated pause classified as working: $class"
  until_watch "$dir" 240
  wait_for_exit "$UNTIL_PID" 100 || { reap "$UNTIL_PID"; fail "a declared wait whose until time passed was not rechecked ahead of the cadence"; }
  grep -F 'stale: test:fm-until' "$dir/watch.out" >/dev/null || fail "the due recheck did not print a stale wake: $(cat "$dir/watch.out")"
  grep -F 'wait overdue - decide or release' "$dir/watch.out" >/dev/null \
    || fail "the overdue recheck did not request a decision: $(cat "$dir/watch.out")"
  grep -F 'possible wedge' "$dir/watch.out" >/dev/null && fail "a due declared wait was mislabeled a possible wedge"
  grep -F 'paused-overdue-until' < <(status_open_decisions "$state/until.status") >/dev/null \
    || fail "the overdue pause did not open a keyed decision"
  local heartbeat
  heartbeat=$(FM_STATE_OVERRIDE="$state" FM_HOME="$dir" bash -c '. "$1"; STATE="$2"; heartbeat_scan_finds_actionable; printf "%s" "$FM_HEARTBEAT_SURFACE_ENDPOINTS"' _ "$WATCH" "$state") \
    || fail "heartbeat did not classify the overdue pause as actionable"
  case "$heartbeat" in *until.status*) ;; *) fail "heartbeat omitted overdue pause status: $heartbeat" ;; esac
  # The due recheck fires once per declaration: a second watcher on the same
  # unchanged declaration absorbs it again.
  ack_stopped_cycle "$state" || fail "could not acknowledge the due recheck"
  : > "$dir/watch.out"
  until_watch "$dir" 240
  if ! wait_poll_cycle "$state" "$UNTIL_PID" || ! wait_poll_cycle "$state" "$UNTIL_PID"; then
    reap "$UNTIL_PID"; fail "the due recheck repeated on every poll instead of once per declaration: $(cat "$dir/watch.out")"
  fi
  reap "$UNTIL_PID"
  printf 'working: resumed\n' >> "$state/until.status"
  # A fresh watcher observes the resumed status and closes the keyed decision.
  : > "$dir/watch.out"
  until_watch "$dir" 240
  wait_for_exit "$UNTIL_PID" 100 || { reap "$UNTIL_PID"; fail "resumed worker did not clear the overdue decision"; }
  [ -z "$(status_open_decisions "$state/until.status")" ] \
    || fail "resuming the worker did not close the overdue pause decision"
  pass "with config/pause-ceiling, a dated pause past its ceiling opens one keyed decision that a worker event closes"
}

test_pending_park_record_still_rechecks_an_overdue_declared_wait() {
  local dir state
  dir=$(paused_until_fixture until-pending-park "$(( $(date +%s) - 30 ))" 60); state="$dir/state"
  printf 'window=%s\nkind=ship\n' test:fm-until > "$state/until.meta"
  printf 'pr=https://github.com/example/repo/pull/7\nhead=abc\nparked_at=%s\npending=1\n' "$(date +%s)" > "$state/until.review-park"
  printf '%s' "$(hash_text 'idle, waiting for the reset')" > "$state/.stale-$(watch_window_key test:fm-until)"
  touch "$state/.last-check"
  UNTIL_CREW_STATE='state: paused · source: review-park · parked on review' UNTIL_AGENT_CMD=claude until_watch "$dir" 999
  wait_for_exit "$UNTIL_PID" 100 || { reap "$UNTIL_PID"; fail "a pending park record hid an overdue declared wait"; }
  grep -F 'stale: test:fm-until' "$dir/watch.out" >/dev/null || fail "the overdue recheck did not print a stale wake: $(cat "$dir/watch.out")"
  grep -F 'declared clearing time has passed' "$dir/watch.out" >/dev/null \
    || fail "the overdue recheck gave the wrong reason: $(cat "$dir/watch.out")"
  grep -qx 'pending=1' "$state/until.review-park" || fail "the pending park record did not survive the watcher"
  pass "a pending park record still lets an overdue declared wait reach the supervisor"
}

test_confirmed_park_record_keeps_an_overdue_declared_wait_quiet() {
  local dir state
  dir=$(paused_until_fixture until-confirmed-park "$(( $(date +%s) - 30 ))" 60); state="$dir/state"
  printf 'window=%s\nkind=ship\n' test:fm-until > "$state/until.meta"
  printf 'pr=https://github.com/example/repo/pull/7\nhead=abc\nparked_at=1\n' > "$state/until.review-park"
  touch "$state/.last-check"
  UNTIL_CREW_STATE='state: paused · source: review-park · parked on review' UNTIL_AGENT_CMD=zsh until_watch "$dir" 999
  if ! wait_poll_cycle "$state" "$UNTIL_PID" || ! wait_poll_cycle "$state" "$UNTIL_PID"; then
    reap "$UNTIL_PID"; fail "a confirmed park record did not keep the watcher polling: $(cat "$dir/watch.out")"
  fi
  [ ! -s "$state/.wake-queue" ] || fail "a confirmed park record let a declared wait wake the supervisor"
  grep -F 'parked on review' "$state/.watch-triage.log" >/dev/null || fail "the park absorb was not logged"
  reap "$UNTIL_PID"
  pass "a confirmed park record keeps a declared wait quiet"
}

test_pause_ceiling_absent_keeps_old_pauses_on_the_recheck() {
  local dir state statusf before
  dir=$(paused_until_fixture pause-ceiling-absent "" 90000); state="$dir/state"; statusf="$state/until.status"
  printf 'paused: waiting for an external dependency\n' > "$statusf"
  set_mtime "$(( $(date +%s) - 90000 ))" "$statusf"
  before=$(cat "$statusf")
  # A marker left by an earlier opt-in must not change anything once the flag is gone.
  FM_STATE_OVERRIDE="$state" FM_HOME="$dir" FM_PAUSE_UNDATED_MAX_SECS=1 bash -c '
    . "$1"
    wake() { :; }
    printf "%s:%s\n" "$(stat_devino "$2")" "$(_fm_status_file_size "$2")" > "$STATE/.paused-overdue-until"
    status_pause_is_overdue "paused: waiting for an external dependency" 90000 "$(date +%s)" && exit 3
    pause_overdue_reconcile until "$2" && exit 4
    handle_paused_stale test:fm-until until hash
  ' _ "$WATCH" "$statusf" || fail "without config/pause-ceiling an old pause was treated as overdue"
  [ "$(cat "$statusf")" = "$before" ] || fail "without config/pause-ceiling the watcher wrote to the status log: $(cat "$statusf")"
  [ -e "$state/.paused-overdue-until" ] || fail "without config/pause-ceiling the watcher touched a leftover overdue marker"
  grep -F 'stale: test:fm-until' "$state/.wake-queue" >/dev/null || fail "without config/pause-ceiling the old pause was not rechecked"
  grep -F 'wait overdue' "$state/.wake-queue" >/dev/null && fail "without config/pause-ceiling the recheck asked for an overdue decision"
  pass "without config/pause-ceiling an old pause keeps the plain recheck and opens no decision"
}

test_overdue_resume_race_uses_pause_snapshot() {
  local dir state statusf timing
  for timing in before after; do
    dir=$(paused_until_fixture "overdue-resume-race-$timing" "$(( $(date +%s) - 90000 ))" 90000); state="$dir/state"; statusf="$state/until.status"
    arm_pause_ceiling "$dir"
    FM_STATE_OVERRIDE="$state" FM_HOME="$dir" FM_PAUSE_UNDATED_MAX_SECS=1 bash -c '
      . "$1"
      original_append=$(declare -f fm_wake_status_append_self_announced)
      eval "${original_append/fm_wake_status_append_self_announced ()/original_append_impl ()}"
      fm_wake_status_append_self_announced() {
        case "$3" in blocked*)
          [ "$timing" != before ] || printf "working: resumed\n" >> "$2"
          original_append_impl "$@"
          [ "$timing" != after ] || printf "working: resumed\n" >> "$2"
          return 1 ;;
        esac
        original_append_impl "$@"
      }
      timing=$3
      handle_paused_stale test:fm-until until hash
      [ ! -s "$STATE/.wake-queue" ] || exit 1
      [ ! -e "$STATE/.paused-overdue-until" ] || exit 1
      [ -z "$(status_open_decisions "$2")" ] || exit 1
      grep -Fq "resolved [key=paused-overdue-until]" "$2"
    ' _ "$WATCH" "$statusf" "$timing" || fail "initial overdue publication missed a resume ($timing)"
  done
  pass "overdue publication reconciles resumes before or after the blocker append without a stale alert"
}

test_busy_overdue_pause_does_not_enter_wedge_ladder() {
  local dir state statusf
  dir=$(paused_until_fixture busy-overdue "$(( $(date +%s) - 90000 ))" 90000); state="$dir/state"; statusf="$state/until.status"
  arm_pause_ceiling "$dir"
  FM_STATE_OVERRIDE="$state" FM_HOME="$dir" FM_PAUSE_UNDATED_MAX_SECS=1 bash -c '
    . "$1"
    wake() { :; }
    key=$(window_key test:fm-until)
    since="$STATE/.stale-since-$key"; escalations="$STATE/.escalated-$key"
    busy_turn_bound_check test:fm-until until first "$since" "$escalations" || exit 1
    status_open_decisions "$2" | grep -Fq paused-overdue-until || exit 1
    before=$(wc -l < "$STATE/.wake-queue")
    busy_turn_bound_check test:fm-until until second "$since" "$escalations" || exit 1
    busy_turn_bound_check test:fm-until until third "$since" "$escalations" || exit 1
    [ "$(wc -l < "$STATE/.wake-queue")" = "$before" ] || exit 1
    [ ! -e "$since" ] && [ ! -e "$escalations" ] || exit 1
    printf "working: resumed\n" >> "$2"
    STALE_ESCALATE_SECS=999999
    busy_turn_bound_check test:fm-until until resumed "$since" "$escalations"
    [ "$?" -eq 1 ] && [ -e "$since" ] || exit 1
    [ -z "$(status_open_decisions "$2")" ]
  ' _ "$WATCH" "$statusf" || fail "busy overdue pause repeated a wake or lost normal wedge tracking after resume"
  pass "busy overdue decisions suppress wedge alerts until a worker event, then restore ordinary tracking"
}

test_overdue_marker_survives_reconcile_and_closes_on_working() {
  local dir state statusf
  dir=$(paused_until_fixture overdue-marker-eof "" 90000); state="$dir/state"; statusf="$state/overdue-marker-eof.status"
  arm_pause_ceiling "$dir"
  printf 'holding: waiting for an external dependency\n' > "$statusf"
  FM_STATE_OVERRIDE="$state" FM_HOME="$dir" FM_CLASSIFY_PAUSED_VERB=holding bash -c '
    . "$1"
    fm_wake_status_append_self_announced() { printf "%s\n" "$3" >> "$2"; }
    fm_wake_append() { :; }
    wake() { :; }
    resurface_absorbed test:fm-overdue "$STATE/.paused-resurfaced-overdue-marker-eof" 90000 overdue "" 0 "$2" \
      "blocked [key=paused-overdue-overdue-marker-eof]: paused 90000s, wait overdue - decide or release" \
      "$STATE/.paused-overdue-overdue-marker-eof" "$(stat_devino "$2"):$(_fm_status_file_size "$2")"
    [ -s "$STATE/.paused-overdue-overdue-marker-eof" ] || exit 1
    pause_overdue_reconcile overdue-marker-eof "$2"; [ "$?" -eq 0 ] || exit 1
    printf "blocked [key=other]: unrelated decision\n" >> "$2"
    pause_overdue_reconcile overdue-marker-eof "$2"; [ "$?" -eq 0 ] || exit 1
    [ -s "$STATE/.paused-overdue-overdue-marker-eof" ] || exit 1
    printf "holding [at=200]: waiting for an external dependency\n" >> "$2"
    pause_overdue_reconcile overdue-marker-eof "$2"; [ "$?" -eq 0 ] || exit 1
    [ -s "$STATE/.paused-overdue-overdue-marker-eof" ] || exit 1
    printf "Still waiting for the dependency\n" >> "$2"
    pause_overdue_reconcile overdue-marker-eof "$2"; [ "$?" -eq 0 ] || exit 1
    [ -s "$STATE/.paused-overdue-overdue-marker-eof" ] || exit 1
    printf "working: resumed\n" >> "$2"
    FM_CLASSIFY_RESOLVE_VERB=answered pause_overdue_reconcile overdue-marker-eof "$2"; [ "$?" -eq 1 ] || exit 1
    [ ! -e "$STATE/.paused-overdue-overdue-marker-eof" ] || exit 1
    grep -Fq "answered [key=paused-overdue-overdue-marker-eof]" "$2" || exit 1
    ! FM_CLASSIFY_RESOLVE_VERB=answered status_open_decisions "$2" | grep -Fq paused-overdue-overdue-marker-eof || exit 1
    printf "holding: waiting for an external dependency\n" >> "$2"
    offset=$(_fm_status_file_size "$2")
    identity=$(stat_devino "$2")
    printf "%s:%s\n" "$identity" "$offset" > "$STATE/.paused-overdue-overdue-marker-eof"
    printf "blocked [key=paused-overdue-overdue-marker-eof]: overdue\n" >> "$2"
    printf "merged\n" >> "$2"
    pause_overdue_reconcile overdue-marker-eof "$2"; [ "$?" -eq 1 ] || exit 1
    [ ! -e "$STATE/.paused-overdue-overdue-marker-eof" ] || exit 1
    printf "holding: waiting for an external dependency\n" >> "$2"
    offset=$(_fm_status_file_size "$2")
    identity=$(stat_devino "$2")
    printf "%s:%s\n" "$identity" "$offset" > "$STATE/.paused-overdue-overdue-marker-eof"
    printf "blocked [key=paused-overdue-overdue-marker-eof]: overdue\n" >> "$2"
    printf "holding [at=300]: waiting for an external dependency\n" >> "$2"
    pause_overdue_reconcile overdue-marker-eof "$2"; [ "$?" -eq 0 ] || exit 1
    [ -s "$STATE/.paused-overdue-overdue-marker-eof" ] || exit 1
    printf "needs-decision: captain input required\n" >> "$2"
    pause_overdue_reconcile overdue-marker-eof "$2"; [ "$?" -eq 1 ] || exit 1
    [ ! -e "$STATE/.paused-overdue-overdue-marker-eof" ] || exit 1
    grep -Fq "resolved [key=paused-overdue-overdue-marker-eof]" "$2"
  ' _ "$WATCH" "$statusf" || fail "a freshly written overdue marker did not survive reconcile and close on working"
  pass "a fresh overdue marker survives reconciliation and closes when the worker resumes"
}

test_overdue_terminal_status_ignores_pane_display_churn() {
  local dir state statusf pid
  dir=$(paused_until_fixture overdue-display-churn "$(( $(date +%s) - 90000 ))" 90000); state="$dir/state"; statusf="$state/until.status"
  arm_pause_ceiling "$dir"
  printf 'window=test:fm-until\nkind=ship\n' > "$state/until.meta"
  set_mtime "$(( $(date +%s) - 90000 ))" "$statusf"
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-until_status"
  until_watch "$dir" 240
  wait_for_exit "$UNTIL_PID" 100 || { reap "$UNTIL_PID"; fail "overdue pause did not open its decision"; }
  grep -Fq 'paused-overdue-until' < <(status_open_decisions "$statusf") || fail "overdue decision was not opened"
  ack_stopped_cycle "$state" || fail "could not acknowledge overdue decision"

  printf 'idle, waiting for the reset; display changed\n' > "$dir/pane.txt"
  until_watch "$dir" 240
  pid=$UNTIL_PID
  if ! wait_poll_cycle "$state" "$pid" || ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "terminal overdue pause repeated a stale wake after pane display changed: $(cat "$dir/watch.out")"
  fi
  [ ! -s "$dir/watch.out" ] || fail "pane display churn printed another stale wake"
  [ ! -s "$state/.wake-queue" ] || fail "pane display churn queued another stale wake"
  reap "$pid"
  pass "an open overdue decision suppresses terminal stale wakes caused only by pane display churn"
}

test_reused_task_id_does_not_inherit_overdue_pause() {
  local dir state statusf
  dir=$(paused_until_fixture reused-overdue-task "" 90000); state="$dir/state"; statusf="$state/until.status"
  arm_pause_ceiling "$dir"
  printf 'paused: waiting for an external dependency\n' > "$statusf"
  FM_STATE_OVERRIDE="$state" FM_HOME="$dir" FM_FAKE_CREW_STATE='state: working · source: active run' bash -c '
    . "$1"
    fm_wake_status_append_self_announced() { printf "%s\n" "$3" >> "$2"; }
    fm_wake_append() { :; }
    wake() { :; }
    resurface_absorbed test:fm-until "$STATE/.paused-resurfaced-reused" 90000 overdue "" 0 "$2" "blocked [key=paused-overdue-until]: paused 90000s, wait overdue - decide or release" "$STATE/.paused-overdue-until" "$(stat_devino "$2"):$(_fm_status_file_size "$2")"
    mv "$2" "$2.retired"
    printf "working: fresh task\n" > "$2"
    result=$(pause_state_class test:fm-until until)
    [ "$result" != paused ] || exit 1
    [ ! -e "$STATE/.paused-overdue-until" ]
  ' _ "$WATCH" "$statusf" || fail "a reused task id inherited its prior overdue pause marker"
  pass "a reused task id with fresh working status does not inherit overdue pause state"
}

test_malformed_dated_pause_is_not_undated_overdue() {
  local dir state result class statusf
  dir=$(paused_until_fixture malformed-until "" 90000); state="$dir/state"; statusf="$state/until.status"
  arm_pause_ceiling "$dir"
  printf 'paused: waiting until not-a-time\n' > "$statusf"
  set_mtime "$(( $(date +%s) - 90000 ))" "$statusf"
  result=$(FM_STATE_OVERRIDE="$state" FM_HOME="$dir" FM_PAUSE_UNDATED_MAX_SECS=60 bash -c '. "$1"; status_pause_is_overdue "paused: waiting until not-a-time" 90000 "$(date +%s)"; printf "%s" "$?"' _ "$WATCH")
  [ "$result" = 1 ] || fail "malformed dated pause entered the undated overdue path"
  class=$(FM_STATE_OVERRIDE="$state" FM_HOME="$dir" FM_PAUSE_UNDATED_MAX_SECS=60 FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" FM_FAKE_CREW_STATE='state: working · source: run-step' bash -c '. "$1"; pause_state_class test:fm-until until' _ "$WATCH")
  [ "$class" = working ] || fail "watcher classification treated a malformed dated pause as overdue: $class"
  pass "malformed dated pauses remain on bounded recheck"
}

test_undated_pause_age_uses_the_pause_line() {
  local now=1800000000 age
  age=$(bash -c '. "$1/bin/fm-classify-lib.sh"; status_pause_age "$2" 7200 "$3"' _ "$ROOT" "paused [at=$((now - 90000))]: waiting" "$now")
  [ "$age" = 90000 ] || fail "a later file touch moved the pause age ($age)"
  age=$(bash -c '. "$1/bin/fm-classify-lib.sh"; status_pause_age "$2" 7200 "$3"' _ "$ROOT" "paused: waiting" "$now")
  [ "$age" = 7200 ] || fail "an unstamped pause did not keep the file age ($age)"
  arm_pause_ceiling "$TMP_ROOT/undated-age-home"
  result=$(FM_CONFIG_OVERRIDE="$TMP_ROOT/undated-age-home/config" FM_PAUSE_UNDATED_MAX_SECS=0 bash -c '. "$1/bin/fm-classify-lib.sh"; status_pause_is_overdue "paused: waiting" 9 1800000000; printf "%s" "$?"' _ "$ROOT")
  [ "$result" = 1 ] || fail "zero bound made a fresh pause overdue"
  pass "the undated bound uses the pause timestamp and rejects zero"
}

test_undated_pause_overdue_bound() {
  local dir state statusf class
  dir=$(paused_until_fixture undated-overdue "" 30); state="$dir/state"; statusf="$state/until.status"
  arm_pause_ceiling "$dir"
  printf 'paused: waiting for an external dependency\n' > "$statusf"
  set_mtime "$(( $(date +%s) - 30 ))" "$statusf"
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-until_status"
  export FM_PAUSE_UNDATED_MAX_SECS=60 FM_PAUSE_RESURFACE_SECS=240
  until_watch "$dir" 240
  wait_poll_cycle "$state" "$UNTIL_PID" || { reap "$UNTIL_PID"; fail "fresh undated pause exited before its ceiling"; }
  wait_poll_cycle "$state" "$UNTIL_PID" || { reap "$UNTIL_PID"; fail "undated pause exited before its ceiling"; }
  [ -z "$(status_open_decisions "$statusf")" ] || fail "undated pause opened a decision before its bound"

  set_mtime "$(( $(date +%s) - 61 ))" "$statusf"
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-until_status"
  class=$(FM_STATE_OVERRIDE="$state" FM_HOME="$dir" FM_PAUSE_UNDATED_MAX_SECS=60 FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" FM_FAKE_CREW_STATE='state: working · source: active run' bash -c '. "$1"; pause_state_class test:fm-until until' _ "$WATCH")
  [ "$class" = paused ] || fail "overdue undated pause classified as working: $class"
  wait_for_exit "$UNTIL_PID" 100 || { reap "$UNTIL_PID"; fail "overdue undated pause did not surface"; }
  grep -Fq 'paused-overdue-until' < <(status_open_decisions "$statusf") || fail "overdue undated pause did not open a decision"
  class=$(FM_STATE_OVERRIDE="$state" FM_HOME="$dir" bash -c '. "$1"; status_open_decisions() { printf called > "$3"; return 1; }; pause_state_class test:fm-until until' _ "$WATCH" "$state" "$dir/open-fold-called")
  [ "$class" = paused ] || fail "unchanged overdue pause did not stay classified as paused: $class"
  [ ! -e "$dir/open-fold-called" ] || fail "unchanged overdue poll folded the full status log"
  ack_stopped_cycle "$state" || fail "could not acknowledge the overdue undated wake"

  printf 'resolved [key=unrelated]: another decision closed\n' >> "$statusf"
  class=$(FM_STATE_OVERRIDE="$state" FM_HOME="$dir" bash -c '. "$1"; pause_overdue_reconcile until "$2"; printf "%s" "$?"' _ "$WATCH" "$statusf")
  [ "$class" = 0 ] || fail "an unrelated resolved key cleared the overdue pause decision"
  grep -Fq 'paused-overdue-until' < <(status_open_decisions "$statusf") || fail "the overdue decision closed on an unrelated resolution"

  printf 'working: resumed\n' >> "$statusf"
  until_watch "$dir" 240
  wait_for_exit "$UNTIL_PID" 100 || { reap "$UNTIL_PID"; fail "undated resume did not close decision"; }
  [ -z "$(status_open_decisions "$statusf")" ] || fail "undated resume left decision open"
  unset FM_PAUSE_UNDATED_MAX_SECS FM_PAUSE_RESURFACE_SECS
  pass "undated pauses stay quiet through the bound and close their overdue decision on resume"
}

# Opt-in config/paused-recheck-silent: an unchanged paused declaration that was
# already surfaced once is rechecked without a wake; first sight, a changed
# declaration, a due declared time, and an open decision still wake.
silent_recheck_fixture() {  # <name> <until-epoch> <status-age-secs> -> dir
  local dir state window key
  dir=$(make_case "$1"); state="$dir/state"; window="test:fm-until"
  printf 'idle, waiting for the reset\n' > "$dir/pane.txt"
  printf 'window=%s\nkind=secondmate\n' "$window" > "$state/until.meta"
  printf 'paused: rate limit resets, until %s, then resuming\n' "$(iso_utc_at "$2")" > "$state/until.status"
  set_mtime "$(( $(date +%s) - $3 ))" "$state/until.status"
  printf '%s' "$(seen_sig "$state/until.status")" > "$state/.seen-until_status"
  key=$(watch_window_key "$window")
  printf '%s' "$(hash_text 'idle, waiting for the reset')" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  mkdir -p "$dir/config"
  printf '%s\n' "$dir"
}

silent_recheck_case() {  # <name> <flag:on|off> <status-body> -> dir; leaves the first-sight wake acked
  local name=$1 flag=$2 body=$3 dir state key
  dir=$(silent_recheck_fixture "$name" "$(( $(date +%s) + 86400 ))" 500); state="$dir/state"
  printf '%s\n' "$body" > "$state/until.status"
  set_mtime "$(( $(date +%s) - 500 ))" "$state/until.status"
  printf '%s' "$(seen_sig "$state/until.status")" > "$state/.seen-until_status"
  mkdir -p "$dir/config"
  [ "$flag" = on ] && : > "$dir/config/paused-recheck-silent"
  until_watch "$dir" 240
  wait_for_exit "$UNTIL_PID" 100 || { reap "$UNTIL_PID"; fail "first sight of a declared pause did not wake ($name): $(cat "$dir/watch.out")"; }
  ack_stopped_cycle "$state" || fail "could not acknowledge the first-sight wake ($name)"
  key=$(watch_window_key test:fm-until)
  set_mtime "$(( $(date +%s) - 600 ))" "$state/.paused-resurfaced-$key"
  : > "$dir/watch.out"
  printf '%s\n' "$dir"
}

test_silent_recheck_flag_on_absorbs_unchanged_pause() {
  local dir state key before
  dir=$(silent_recheck_case silent-on on 'paused: rate limit resets, until 2999-01-01T00:00Z, then resuming'); state="$dir/state"
  key=$(watch_window_key test:fm-until)
  before=$(cat "$state/.paused-resurfaced-$key")
  until_watch "$dir" 240
  if ! wait_poll_cycle "$state" "$UNTIL_PID" || ! wait_poll_cycle "$state" "$UNTIL_PID"; then
    reap "$UNTIL_PID"; fail "an unchanged paused recheck woke the supervisor with the flag on: $(cat "$dir/watch.out")"
  fi
  reap "$UNTIL_PID"
  [ "$(cat "$state/.paused-resurfaced-$key")" = "$before" ] || fail "the recheck changed the declaration scope"
  [ "$state/.paused-resurfaced-$key" -nt "$state/until.status" ] || fail "the recheck was not recorded in the throttle marker"
  grep -F 'rechecked without a wake' "$state/.watch-triage.log" >/dev/null || fail "the silent recheck was not logged"
  pass "with paused-recheck-silent on, an unchanged paused declaration is rechecked without a wake"
}

test_silent_recheck_flag_off_still_wakes() {
  local dir state
  dir=$(silent_recheck_case silent-off off 'paused: rate limit resets, until 2999-01-01T00:00Z, then resuming'); state="$dir/state"
  until_watch "$dir" 240
  wait_for_exit "$UNTIL_PID" 100 || { reap "$UNTIL_PID"; fail "an unchanged paused recheck did not wake with the flag off"; }
  grep -F 'stale: test:fm-until' "$dir/watch.out" >/dev/null || fail "the recheck wake was not printed with the flag off: $(cat "$dir/watch.out")"
  pass "with paused-recheck-silent absent, the unchanged paused recheck still wakes"
}

test_silent_recheck_flag_on_wakes_for_an_open_decision() {
  local dir state body
  body=$(printf 'needs-decision [at=%s] [key=open-q]: which option\npaused: rate limit resets, until 2999-01-01T00:00Z, then resuming' "$(date +%s)")
  dir=$(silent_recheck_case silent-open-decision on "$body"); state="$dir/state"
  until_watch "$dir" 240
  wait_for_exit "$UNTIL_PID" 100 || { reap "$UNTIL_PID"; fail "an open decision did not wake an unchanged pause with the flag on"; }
  pass "with paused-recheck-silent on, an open decision still wakes"
}

test_silent_recheck_flag_on_wakes_for_a_changed_declaration() {
  local dir state
  dir=$(silent_recheck_case silent-changed on 'paused: rate limit resets, until 2999-01-01T00:00Z, then resuming'); state="$dir/state"
  printf 'paused: a different wait, until 2999-01-01T00:00Z\n' > "$state/until.status"
  set_mtime "$(( $(date +%s) - 500 ))" "$state/until.status"
  printf '%s' "$(seen_sig "$state/until.status")" > "$state/.seen-until_status"
  until_watch "$dir" 240
  wait_for_exit "$UNTIL_PID" 100 || { reap "$UNTIL_PID"; fail "a changed declaration did not wake with the flag on"; }
  pass "with paused-recheck-silent on, a changed declaration still wakes"
}

test_silent_recheck_flag_on_absorbs_unchanged_pause_for_a_live_ship_agent() {
  local dir state
  dir=$(silent_recheck_case silent-live-ship on 'paused: rate limit resets, until 2999-01-01T00:00Z, then resuming'); state="$dir/state"
  printf 'window=test:fm-until\nkind=ship\nharness=grok\nbackend=tmux\n' > "$state/until.meta"
  FM_FAKE_TMUX_CURRENT_COMMAND=grok until_watch "$dir" 240
  if ! wait_poll_cycle "$state" "$UNTIL_PID" || ! wait_poll_cycle "$state" "$UNTIL_PID"; then
    reap "$UNTIL_PID"; fail "an unchanged paused recheck woke the supervisor for a live ship agent with the flag on: $(cat "$dir/watch.out")"
  fi
  reap "$UNTIL_PID"
  pass "with paused-recheck-silent on, an unchanged paused recheck for a live ship agent is silent"
}

test_silent_recheck_flag_on_absorbs_a_ticking_pane_for_a_live_ship_agent() {
  local dir state
  dir=$(silent_recheck_case silent-ticking on 'paused: waiting on the vendor reply'); state="$dir/state"
  printf 'window=test:fm-until\nkind=ship\nharness=grok\nbackend=tmux\n' > "$state/until.meta"
  printf 'idle, waiting for the reset 12:01\n' > "$dir/pane.txt"
  printf '%s' "$(hash_text 'idle, waiting for the reset 12:01')" > "$state/.hash-$(watch_window_key test:fm-until)"
  FM_FAKE_TMUX_CURRENT_COMMAND=grok until_watch "$dir" 240
  if ! wait_poll_cycle "$state" "$UNTIL_PID" || ! wait_poll_cycle "$state" "$UNTIL_PID"; then
    reap "$UNTIL_PID"; fail "a changed pane on an unchanged paused declaration woke the supervisor with the flag on: $(cat "$dir/watch.out")"
  fi
  reap "$UNTIL_PID"
  pass "with paused-recheck-silent on, a ticking pane on an unchanged paused declaration is silent"
}

test_silent_recheck_flag_on_wakes_when_the_agent_exited() {
  local dir state
  dir=$(silent_recheck_case silent-dead on 'paused: rate limit resets, until 2999-01-01T00:00Z, then resuming'); state="$dir/state"
  printf 'window=test:fm-until\nkind=ship\nharness=grok\nbackend=tmux\n' > "$state/until.meta"
  FM_FAKE_TMUX_CURRENT_COMMAND=zsh until_watch "$dir" 240
  wait_for_exit "$UNTIL_PID" 100 || { reap "$UNTIL_PID"; fail "a paused recheck for an exited agent did not wake with the flag on"; }
  grep -F 'stale: test:fm-until' "$dir/watch.out" >/dev/null || fail "the exited-agent recheck wake was not printed: $(cat "$dir/watch.out")"
  pass "with paused-recheck-silent on, a paused recheck for an exited agent still wakes"
}

test_silent_recheck_flag_on_wakes_when_declared_time_is_due() {
  local dir state
  dir=$(silent_recheck_fixture silent-due "$(( $(date +%s) - 30 ))" 500); state="$dir/state"
  mkdir -p "$dir/config"; : > "$dir/config/paused-recheck-silent"
  until_watch "$dir" 240
  wait_for_exit "$UNTIL_PID" 100 || { reap "$UNTIL_PID"; fail "a due declared time did not wake with the flag on"; }
  grep -F 'declared clearing time has passed' "$dir/watch.out" >/dev/null || fail "the due wake was not the declared-time recheck"
  pass "with paused-recheck-silent on, a due declared time still wakes"
}

# --- a live worker paused on its own background job --------------------------
# A worker declared `paused:` on its own background job and the job then ended
# without a new status line, so only the passage of time can tell the watcher
# the wait should be over. Without `until`, the first-sight alert spends the
# declaration's re-surface throttle and every later sight - including the one
# after the job ended - is held for PAUSE_RESURFACE_SECS. Naming the job's
# start plus its timeout as `until` gives that same declaration one recheck once
# the job can no longer be running.
bg_job_paused_case() {  # <name> <status-line> -> dir
  local dir state window key
  dir=$(make_case "$1"); state="$dir/state"; window="test:fm-parked"
  printf 'window=%s\nkind=scout\nharness=grok\nbackend=tmux\n' "$window" > "$state/parked.meta"
  printf '%s\n' "$2" > "$state/parked.status"
  printf '%s' "$(seen_sig "$state/parked.status")" > "$state/.seen-parked_status"
  key=$(watch_window_key "$window")
  printf 'nightly build running' > "$dir/pane.txt"
  printf '%s' "$(hash_text 'nightly build running')" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s\n' "$dir"
}

bg_job_stale_wakes() {  # <state> -> count of stale wakes queued for the parked window
  awk -F '\t' '$3 == "stale" && $4 == "test:fm-parked" { n++ } END { print n + 0 }' \
    "$1/.wake-queue" 2>/dev/null || echo 0
}

test_paused_bg_job_without_until_stays_silent_after_the_job_ends() {
  local dir state
  dir=$(bg_job_paused_case bg-job-no-until \
    "paused [key=nightly-build] [at=$(date +%s)]: nightly build; resume when the job finishes")
  state="$dir/state"
  parked_watch_round "$state" "$dir/fakebin" "$dir/watch.out" "$dir/pane.txt" test:fm-parked exit \
    || fail "first sight of a worker paused on its background job did not surface"
  ack_stopped_cycle "$state" || fail "could not acknowledge the first-sight alert"
  printf '[bg failed] nightly build - Exited with code 1' > "$dir/pane.txt"
  parked_watch_round "$state" "$dir/fakebin" "$dir/watch.out" "$dir/pane.txt" test:fm-parked absorb \
    || fail "the ended job surfaced although the declaration names no time"
  [ "$(bg_job_stale_wakes "$state")" -eq 0 ] \
    || fail "the ended job surfaced inside the cadence although the declaration names no time"
  pass "without until, a worker paused on its own ended background job is not rechecked inside the cadence"
}

test_paused_bg_job_until_timeout_rechecks_after_the_job_ends() {
  local dir state started
  started=$(date +%s)
  dir=$(bg_job_paused_case bg-job-until-running \
    "paused [key=nightly-build] [at=$started]: nightly build (background job, 600s timeout); resume when it ends, until $(iso_utc_at "$(( started + 600 ))")")
  state="$dir/state"
  parked_watch_round "$state" "$dir/fakebin" "$dir/watch.out" "$dir/pane.txt" test:fm-parked absorb \
    || fail "a worker paused on its running background job woke before the job's timeout"
  [ "$(bg_job_stale_wakes "$state")" -eq 0 ] || fail "the running job surfaced before its timeout"
  started=$(( $(date +%s) - 180 ))
  dir=$(bg_job_paused_case bg-job-until \
    "paused [key=nightly-build] [at=$started]: nightly build (background job, 120s timeout); resume when it ends, until $(iso_utc_at "$(( started + 120 ))")")
  state="$dir/state"
  printf '[bg failed] nightly build - Exited with code 1' > "$dir/pane.txt"
  parked_watch_round "$state" "$dir/fakebin" "$dir/watch.out" "$dir/pane.txt" test:fm-parked exit \
    || fail "the job's timeout passed without a recheck of the worker paused on it"
  [ "$(bg_job_stale_wakes "$state")" -eq 1 ] || fail "the passed timeout queued the wrong number of rechecks"
  awk -F '\t' '$3 == "stale" && $5 == "stale: test:fm-parked" { found = 1 } END { exit !found }' \
    "$state/.wake-queue" || fail "the recheck carried an unexpected reason: $(cat "$state/.wake-queue")"
  case "$(cat "$state/.paused-resurfaced-$(watch_window_key test:fm-parked)" 2>/dev/null)" in
    *:due) ;;
    *) fail "the recheck was not recorded as the passed declared time" ;;
  esac
  ack_stopped_cycle "$state" || fail "could not acknowledge the due recheck"
  printf '[bg failed] nightly build - Exited with code 1 (idle)' > "$dir/pane.txt"
  parked_watch_round "$state" "$dir/fakebin" "$dir/watch.out" "$dir/pane.txt" test:fm-parked absorb \
    || fail "the due recheck repeated instead of returning to the cadence"
  pass "until set to a background job's timeout rechecks the worker paused on it once the job must have ended"
}

test_required_captain_hold_tests_fail_without_tasks_axi() {
  local name out
  out="$TMP_ROOT/missing-tasks-axi.out"
  for name in \
    test_open_captain_call_bounds_stale_churn \
    test_stale_churn_without_a_captain_call_still_alarms \
    test_failed_wake_append_does_not_arm_the_captain_hold_throttle \
    test_reheld_captain_call_starts_its_own_resurface_window
  do
    # Hide only this dependency's discovery in the child, regardless of where
    # the host installed it, while keeping the suite's setup tools available.
    if (
      # shellcheck disable=SC2329 # Exported for dependency discovery in the child Bash.
      command() {
        if [ "$#" -eq 2 ] && [ "$1" = -v ] && [ "$2" = tasks-axi ]; then
          return 1
        fi
        builtin command "$@"
      }
      export -f command
      FM_TEST_ONLY="$name" bash "$ROOT/tests/fm-watch-triage-pause.test.sh"
    ) > "$out" 2>&1; then
      fail "$name passed without required tasks-axi: $(cat "$out")"
    fi
    grep -F 'not ok - tasks-axi is required' "$out" >/dev/null \
      || fail "$name failed without the dependency diagnostic: $(cat "$out")"
    grep -F 'skip:' "$out" >/dev/null \
      && fail "$name skipped a required test: $(cat "$out")"
  done
  pass "all four required captain-hold tests fail when tasks-axi is unavailable"
}

# The superseded-wait check is opt-in through config/paused-wait-supersession;
# cases arm it unless asked for the flag-absent default.
make_superseded_pause_case() {  # <name> <status-line> [armed|unarmed]
  local name=$1 status_line=$2 arm=${3:-armed} dir state window key sig
  dir=$(make_case "$name"); state="$dir/state"; window="test:fm-superseded"
  mkdir -p "$dir/config"
  [ "$arm" = unarmed ] || : > "$dir/config/paused-wait-supersession"
  printf 'idle at declared wait\n' > "$dir/pane.txt"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/paused.meta"
  printf '%s\n' "$status_line" > "$state/paused.status"
  sig=$(seen_sig "$state/paused.status"); printf '%s' "$sig" > "$state/.seen-paused_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  printf '%s' "$(hash_text 'idle at declared wait')" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s\n' "$dir"
}

superseded_pause_round() {  # <dir> <crew-state-line> <exit|absorb> [busy]
  local dir=$1 crew_state=$2 mode=$3 busy=${4:-no} state="$1/state" out="$1/watch.out" pid
  local command=zsh busy_max=999999
  case "$busy" in
    yes|recent) command=grok; [ "$busy" = yes ] && busy_max=1; printf 'working\nCtrl+c:cancel\n' > "$dir/pane.txt" ;;
  esac
  PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW=test:fm-superseded \
    FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" FM_FAKE_TMUX_CURRENT_COMMAND="$command" \
    FM_FAKE_CREW_STATE="$crew_state" FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" FM_FAKE_CREW_STATE_LOG="$dir/crew-state.log" \
    FM_BUSY_TURN_MAX_SECS="$busy_max" FM_PAUSE_RESURFACE_SECS=240 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$WATCH" >> "$out" 2>&1 &
  pid=$!
  if [ "$mode" = exit ]; then
    wait_for_exit "$pid" 100 || { reap "$pid"; return 1; }
  else
    wait_poll_cycle "$state" "$pid" 100 || { reap "$pid"; return 1; }
    reap "$pid"
  fi
}

test_declared_wait_surfaces_superseding_state() {
  local dir state window
  dir=$(make_superseded_pause_case gate-unreported 'paused: waiting for validation run R')
  state="$dir/state"; window=test:fm-superseded
  superseded_pause_round "$dir" \
    'state: parked · source: run-step · ask-user: authority decision · run: R' exit \
    || fail "idle paused run parked at an unreported human gate did not surface"
  grep -F "stale: $window (paused wait superseded: run R is parked at a human-owed gate with no open decision)" \
    "$dir/watch.out" >/dev/null || fail "gate wake did not identify the run and missing decision"
  ack_stopped_cycle "$state" || fail "could not acknowledge the idle gate wake"
  superseded_pause_round "$dir" \
    'state: parked · source: run-step · ask-user: authority decision · run: R' absorb \
    || fail "the same declaration and run re-alarmed inside the cadence"
  [ ! -s "$state/.wake-queue" ] || fail "the same declaration and run produced a duplicate wake"

  dir=$(make_superseded_pause_case gate-reported 'paused: waiting for validation run R')
  state="$dir/state"
  printf 'needs-decision [key=nm-R-review]: decide the ask-user finding\npaused: waiting for validation run R\n' > "$state/paused.status"
  sig=$(seen_sig "$state/paused.status"); printf '%s' "$sig" > "$state/.seen-paused_status"
  superseded_pause_round "$dir" \
    'state: parked · source: run-step · ask-user: authority decision · run: R' absorb \
    || fail "an already-open decision did not preserve the declared-wait cadence"
  [ ! -s "$state/.wake-queue" ] || fail "gate with an open needs-decision generated a stale wake"

  dir=$(make_superseded_pause_case gate-working 'paused: waiting for validation run R')
  state="$dir/state"
  superseded_pause_round "$dir" 'state: working · source: run-step · validating (running) · run: R' absorb \
    || fail "a working validation run did not preserve the declared-wait cadence"
  [ ! -s "$state/.wake-queue" ] || fail "working run generated a stale wake"

  dir=$(make_superseded_pause_case gate-terminal 'paused: waiting for validation run R')
  state="$dir/state"
  superseded_pause_round "$dir" 'state: done · source: run-step · run: R' exit \
    || fail "terminal validation run did not supersede the declared wait"
  grep -F 'paused wait superseded: current run R is terminal (done)' "$dir/watch.out" >/dev/null \
    || fail "terminal wake did not identify the superseded wait"

  dir=$(make_superseded_pause_case gate-terminal-pr 'paused: waiting for validation run R')
  state="$dir/state"
  superseded_pause_round "$dir" 'state: done · source: run-step · run: R1 · pr=https://example.test/1' exit \
    || fail "terminal run with PR did not supersede the declared wait"
  grep -F 'current run R1 is terminal (done)' "$dir/watch.out" >/dev/null \
    || fail "PR suffix obscured the first terminal run id"
  ack_stopped_cycle "$state" || fail "could not acknowledge the first terminal wake"
  superseded_pause_round "$dir" 'state: done · source: run-step · run: R2 · pr=https://example.test/2' exit \
    || fail "second terminal run with PR did not supersede the declared wait"
  grep -F 'current run R2 is terminal (done)' "$dir/watch.out" >/dev/null \
    || fail "different terminal run shared the first run's throttle"

  dir=$(make_superseded_pause_case gate-busy-recent 'paused: waiting for validation run R')
  superseded_pause_round "$dir" \
    'state: parked · source: run-step · ask-user: authority decision · run: R' exit recent \
    || fail "recent busy paused run parked at an unreported human gate did not surface"
  grep -F 'run R is parked at a human-owed gate' "$dir/watch.out" >/dev/null \
    || fail "recent busy gate wake did not identify the run"

  dir=$(make_superseded_pause_case gate-busy-old 'paused: waiting for validation run R')
  state="$dir/state"
  set_mtime "$(( $(date +%s) - 500 ))" "$state/paused.meta"
  superseded_pause_round "$dir" \
    'state: parked · source: run-step · ask-user: authority decision · run: R' exit yes \
    || fail "old busy paused run parked at an unreported human gate did not surface"
  grep -F 'run R is parked at a human-owed gate' "$dir/watch.out" >/dev/null \
    || fail "old busy gate wake did not identify the run"
  ack_stopped_cycle "$state" || fail "could not acknowledge the busy gate wake"
  superseded_pause_round "$dir" \
    'state: parked · source: run-step · ask-user: authority decision · run: R' absorb yes \
    || fail "the repeated busy poll failed"
  [ ! -s "$state/.wake-queue" ] || fail "the busy gate repeated inside the cadence"

  pass "declared waits surface unreported gates and terminal runs once, while working runs and answered gates keep the pause cadence on idle and busy paths"
}

# Absent config/paused-wait-supersession the same superseding states keep main's
# declared-wait handling: no superseded wake, nothing queued, and no crew-state
# read beyond the one the idle declared-wait recheck already spends (none on the
# busy paths), counted through the stub's read log.
test_superseded_wait_check_is_opt_in() {
  local c n crew_state busy reads got dir state
  for c in "idle-gate|state: parked · source: run-step · ask-user: authority decision · run: R|no|1" \
           "idle-terminal|state: done · source: run-step · run: R|no|1" \
           "busy-recent|state: parked · source: run-step · ask-user: authority decision · run: R|recent|0" \
           "busy-old|state: parked · source: run-step · ask-user: authority decision · run: R|yes|0"; do
    IFS='|' read -r n crew_state busy reads <<< "$c"
    dir=$(make_superseded_pause_case "unarmed-$n" 'paused: waiting for validation run R' unarmed)
    state="$dir/state"
    [ "$busy" != yes ] || set_mtime "$(( $(date +%s) - 500 ))" "$state/paused.meta"
    superseded_pause_round "$dir" "$crew_state" absorb "$busy" \
      || fail "$n: flag-absent watcher round failed"
    ! grep -F 'paused wait superseded' "$dir/watch.out" >/dev/null \
      || fail "$n: flag-absent watcher surfaced a superseded wait"
    [ ! -s "$state/.wake-queue" ] || fail "$n: flag-absent watcher queued a wake"
    got=0
    [ ! -f "$dir/crew-state.log" ] || got=$(wc -l < "$dir/crew-state.log" | tr -d ' ')
    [ "$got" = "$reads" ] || fail "$n: flag-absent watcher read crew state $got times, want $reads"
  done
  pass "without config/paused-wait-supersession superseding states keep the declared-wait cadence and spend no extra crew-state read"
}

# The flag scopes the check to the foreground watcher: while the away-mode flag
# exists, a busy paused worker whose run is parked at an unreported human gate
# gets no superseded wake and no crew-state read, exactly as with the flag absent.
test_superseded_wait_check_skips_away_mode() {
  local c busy mode arm got dir out
  for c in recent:absorb yes:exit; do
    busy=${c%%:*} mode=${c#*:} out=''
    for arm in unarmed armed; do
      dir=$(make_superseded_pause_case "away-busy-$busy-$arm" 'paused: waiting for validation run R' "$arm")
      date '+%s' > "$dir/state/.afk"
      [ "$busy" != yes ] || set_mtime "$(( $(date +%s) - 500 ))" "$dir/state/paused.meta"
      superseded_pause_round "$dir" \
        'state: parked · source: run-step · ask-user: authority decision · run: R' "$mode" "$busy" \
        || fail "busy-$busy $arm: away-mode watcher round failed: $(cat "$dir/watch.out")"
      ! grep -F 'paused wait superseded' "$dir/watch.out" >/dev/null \
        || fail "busy-$busy $arm: away-mode watcher surfaced a superseded wait"
      got=0
      [ ! -f "$dir/crew-state.log" ] || got=$(wc -l < "$dir/crew-state.log" | tr -d ' ')
      [ "$got" = 0 ] || fail "busy-$busy $arm: away-mode watcher read crew state $got times, want 0"
      if [ "$arm" = unarmed ]; then
        out=$(cat "$dir/watch.out")
      else
        [ "$(cat "$dir/watch.out")" = "$out" ] \
          || fail "busy-$busy: armed away-mode output differs from flag-absent: $(cat "$dir/watch.out") vs $out"
      fi
    done
  done
  pass "with the away-mode flag present an armed busy paused worker at a human gate behaves exactly as with the flag absent: no superseded wake and no crew-state read"
}

paused_turnend_case() {
  local mode=$1 dir state fakebin out pid sig until back crew=
  dir=$(make_case "paused-turnend-$mode"); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  until=
  if [ "$mode" = expiry ] || [ "$mode" = seen ]; then
    back=$(( $(date +%s) + 15 ))
    until=$(date -u -r "$back" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) \
      || until=$(date -u -d "@$back" +%Y-%m-%dT%H:%M:%SZ)
  fi
  printf 'paused: waiting for upstream%s\n' "${until:+ until $until}" > "$state/held.status"
  case "$mode" in
    working|grace) crew='state: working · source: run-step · validating (running)' ;;
  esac
  [ "$mode" != grace ] || printf 'working: building\n' > "$state/held.status"
  if [ "$mode" = bounded ] || [ "$mode" = working ]; then
    set_mtime "$(( $(date +%s) - 500 ))" "$state/held.status"
  fi
  if [ "$mode" != pair ]; then
    sig=$(seen_sig "$state/held.status"); printf '%s' "$sig" > "$state/.seen-held_status"
  fi
  printf 'first turn\n' > "$state/held.turn-ended"
  if [ "$mode" = seen ]; then
    if [ "$(uname)" = Darwin ]; then
      sig=$(/usr/bin/stat -f '%z:%Fm' "$state/held.turn-ended")
    else
      sig=$(stat -c '%s:%Y' "$state/held.turn-ended")
    fi
    printf '%s' "$sig" > "$state/.seen-held_turn-ended"
  fi
  mkdir -p "$dir/config"
  [ "$mode" = off ] || : > "$dir/config/paused-turnend-bound"
  if [ "$mode" = grace ]; then
    cat > "$fakebin/sleep" <<SH
#!/usr/bin/env bash
[ "\$1" != 7 ] || { printf 'paused: waiting for upstream\\n' >> "$state/held.status"; exit 0; }
exec "$(command -v sleep)" "\$@"
SH
    chmod +x "$fakebin/sleep"
  fi
  watch_bg "$state" "$fakebin" "$out" env FM_CONFIG_OVERRIDE="$dir/config" FM_PAUSE_RESURFACE_SECS=240 \
    FM_FAKE_CREW_STATE="$crew" FM_SIGNAL_GRACE="$([ "$mode" = grace ] && echo 7 || echo 1)"
  pid=$!
  if [ "$mode" = grace ]; then
    back=0
    while [ "$back" -lt 300 ] && [ ! -e "$state/.seen-held_turn-ended" ] && kill -0 "$pid" 2>/dev/null; do
      sleep 0.1; back=$((back + 1))
    done
    wait_poll_cycle "$state" "$pid" \
      || { reap "$pid"; fail "a pause inside its bound forced a wake from a working crew: $(cat "$out")"; }
    [ ! -s "$out" ] || { reap "$pid"; fail "absorbed grace-window turn-end printed a wake: $(cat "$out")"; }
    [ -e "$state/.seen-held_turn-ended" ] || { reap "$pid"; fail "grace-window turn-end was never absorbed"; }
    reap "$pid"
    pass "a fresh pause landing in the grace window leaves a working crew's turn-end absorbed"
    return
  fi
  if [ "$mode" = off ]; then
    wait_for_exit "$pid" 200 || { reap "$pid"; fail "without the switch a paused turn-end did not wake"; }
    grep -F 'held.turn-ended' "$out" >/dev/null || fail "without the switch the wake lost the turn-end"
    [ ! -e "$state/.paused-resurfaced-turnend-held" ] \
      || fail "without the switch the watcher recorded a turn-end throttle"
    pass "without config/paused-turnend-bound a paused worker's turn-end wakes at once"
    return
  fi
  if [ "$mode" = pair ]; then
    wait_for_exit "$pid" 200 || { reap "$pid"; fail "a new pause and its turn-end did not wake"; }
    grep -F 'held.status' "$out" | grep -F 'held.turn-ended' >/dev/null \
      || fail "the pause status and its turn-end did not coalesce: $(cat "$out")"
    ack_stopped_cycle "$state" || fail "cannot acknowledge the paired wake"
    watch_bg "$state" "$fakebin" "$out" env FM_CONFIG_OVERRIDE="$dir/config" FM_PAUSE_RESURFACE_SECS=3
    pid=$!
    sleep 5
    if ! wait_poll_cycle "$state" "$pid" || ! wait_poll_cycle "$state" "$pid"; then
      reap "$pid"; fail "the reported turn-end woke again: $(cat "$out")"
    fi
    [ ! -s "$out" ] || { reap "$pid"; fail "the reported turn-end printed a second wake: $(cat "$out")"; }
    reap "$pid"
    pass "a pause arriving with its turn-end wakes once and is never rechecked as a turn-end"
    return
  fi
  if [ "$mode" = bounded ] || [ "$mode" = working ]; then
    wait_for_exit "$pid" 200 || { reap "$pid"; fail "old pause did not re-surface its turn-end"; }
    grep -F 'held.turn-ended' "$out" >/dev/null || fail "bounded recheck lost the turn-end"
    ack_stopped_cycle "$state" || fail "cannot acknowledge bounded turn-end recheck"
    printf 'second turn\n' >> "$state/held.turn-ended"
    watch_bg "$state" "$fakebin" "$out" env FM_CONFIG_OVERRIDE="$dir/config" FM_PAUSE_RESURFACE_SECS=240 \
      FM_FAKE_CREW_STATE="$crew"
    pid=$!
  fi
  if ! wait_poll_cycle "$state" "$pid" || ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "$mode: paused turn-end woke before its recheck: $(cat "$out")"
  fi
  [ ! -s "$out" ] || { reap "$pid"; fail "$mode: absorbed turn-end printed a wake"; }
  case "$mode" in
    absorb)
      reap "$pid"
      ;;
    bounded|working)
      set_mtime "$(( $(date +%s) - 500 ))" "$state/.paused-resurfaced-turnend-held"
      wait_for_exit "$pid" 200 || { reap "$pid"; fail "turn-end did not re-surface after the cadence"; }
      grep -F 'held.turn-ended' "$out" >/dev/null || fail "cadence wake lost the turn-end"
      ;;
    expiry)
      wait_for_exit "$pid" 300 || { reap "$pid"; fail "pause expiry did not wake without a new turn-end"; }
      grep -F 'held.turn-ended' "$out" >/dev/null || fail "expiry wake lost the turn-end"
      ;;
    seen)
      sleep 17
      [ ! -s "$out" ] || { reap "$pid"; fail "expiry re-emitted an already reported turn-end: $(cat "$out")"; }
      reap "$pid"
      ;;
    status)
      printf 'needs-decision: choose the release\n' >> "$state/held.status"
      wait_for_exit "$pid" 200 || { reap "$pid"; fail "genuine status event was absorbed with the turn-end"; }
      grep -F 'held.status' "$out" >/dev/null || fail "status wake lost the status file"
      ;;
  esac
  pass "$mode: declared waits bound turn-end wakes and preserve real events"
}

# Intent: fewer wake-ups from paused workers (issue #8097) only for a home that
# opts in; every other home wakes as before.
test_paused_turnend_off_wakes() { paused_turnend_case off; }
test_paused_turnend_absorbed() { paused_turnend_case absorb; }
test_paused_turnend_bounded_resurface() { paused_turnend_case bounded; }
test_paused_turnend_expiry_wakes() { paused_turnend_case expiry; }
test_paused_turnend_seen_not_reemitted() { paused_turnend_case seen; }
test_paused_turnend_status_wakes() { paused_turnend_case status; }
test_paused_turnend_due_wakes_working_crew() { paused_turnend_case working; }
test_paused_turnend_grace_pause_not_due() { paused_turnend_case grace; }
test_paused_turnend_paired_wakes_once() { paused_turnend_case pair; }

# Leave the park record fm-control exit writes, and set the opt-in switch the
# watcher's park bound needs (on) or leave it absent (off).
park_fixture() {  # <dir> <on|off>
  printf 'parked_at=%s outcome=stopped\n' "$(date +%s)" > "$1/state/held-merge.control-parked"
  [ "$2" = off ] || : > "$1/config/control-park-stale-bound"
}

# The park bound is opt-in through config/control-park-stale-bound. Without it a
# park record changes nothing: the stopped worker's churn alarms on every new
# hash on both stale branches, and in away mode each new hash is handed off as
# before, all with the plain wording.
test_control_park_bound_is_off_without_the_switch() {
  local spec name line dir state out capture round wakes
  command -v tasks-axi >/dev/null 2>&1 \
    || fail "tasks-axi is required (park switch off)"
  for spec in \
    'park-off-worker-line|working: implementing the fix|' \
    'park-off-delivery|done: PR https://example.invalid/pull/6 checks green|' \
    'park-off-away|working: implementing the fix|afk'
  do
    name=${spec%%|*}; line=${spec#*|}; line=${line%|*}
    dir=$(make_hold_home "$name" "$line" nohold) || fail "[$name] could not build a parked fixture"
    state="$dir/state"; out="$dir/watch.out"; capture="$dir/pane.txt"
    park_fixture "$dir" off
    [ "${spec##*|}" != afk ] || date '+%s' > "$state/.afk"
    round=1
    while [ "$round" -le 2 ]; do
      hold_watch_surface "$dir" "$out" "$capture" "prompt clock $round" \
        || fail "[$name] without the switch a parked worker stopped alarming on round $round"
      wakes=$(hold_stale_wakes "$state")
      [ "$wakes" -eq 1 ] || fail "[$name] round $round produced $wakes wakes instead of one"
      grep -q 'by fm-control exit' "$state/.wake-queue" \
        && fail "[$name] without the switch the wake used park wording: $(cat "$state/.wake-queue")"
      ack_stopped_cycle "$state" || fail "[$name] could not acknowledge round $round"
      round=$((round + 1))
    done
    grep -q 'parked by fm-control exit' "$state/.watch-triage.log" 2>/dev/null \
      && fail "[$name] without the switch the triage log recorded a park absorb"
  done
  pass "without config/control-park-stale-bound a parked worker alarms on every new hash as before"
}

# A worker firstmate stopped with fm-control exit sits at a shell whose prompt
# can still churn, and its last line is whatever the worker wrote before the
# stop. The park record that exit leaves makes that deliberate stop quiet on
# both stale branches, then re-surfaces it once when the park outlives the long
# cadence; the same fixtures without the record keep alarming on every new hash
# (test_stale_churn_without_a_captain_call_still_alarms).
test_control_parked_worker_churn_stays_quiet() {
  local spec name line dir state out capture park wakes
  command -v tasks-axi >/dev/null 2>&1 \
    || fail "tasks-axi is required (parked worker churn)"
  for spec in \
    'parked-worker-line|working: implementing the fix' \
    'parked-delivery|done: PR https://example.invalid/pull/3 checks green'
  do
    name=${spec%%|*}; line=${spec#*|}
    dir=$(make_hold_home "$name" "$line" nohold) || fail "[$name] could not build a parked fixture"
    state="$dir/state"; out="$dir/watch.out"; capture="$dir/pane.txt"
    park="$state/held-merge.control-parked"
    park_fixture "$dir" on

    hold_watch_churn "$dir" "$out" "$capture" 'prompt clock' 2 \
      || fail "[$name] watcher exited on the idle display of a parked worker: $(cat "$out")"
    wakes=$(hold_stale_wakes "$state")
    [ "$wakes" -eq 0 ] || fail "[$name] a parked worker alarmed $wakes time(s)"

    set_mtime "$(( $(date +%s) - 5000 ))" "$park"
    hold_watch_surface "$dir" "$out" "$capture" 'prompt clock, much later' \
      || fail "[$name] a park past the recheck cadence did not re-surface"
    [ "$(hold_stale_wakes "$state")" -eq 1 ] || fail "[$name] the park recheck did not queue exactly one wake"
    grep -q 'parked .* by fm-control exit' "$state/.wake-queue" \
      || fail "[$name] the park recheck did not say the worker was parked: $(cat "$state/.wake-queue")"
    ack_stopped_cycle "$state" || fail "[$name] could not acknowledge the park recheck"

    hold_watch_churn "$dir" "$out" "$capture" 'prompt clock again' 2 \
      || fail "[$name] watcher exited on churn after the park recheck: $(cat "$out")"
    wakes=$(hold_stale_wakes "$state")
    [ "$wakes" -eq 0 ] || fail "[$name] churn after the park recheck alarmed $wakes time(s)"
  done
  pass "a worker parked by fm-control exit stays quiet through display churn and rechecks once per cadence"
}

# A park absorbed on a pane that then never redraws must still resurface on the
# park's long cadence: the forgotten park cannot go quiet for good just because
# its shell prompt stopped changing.
test_control_parked_quiet_pane_still_rechecks() {
  local dir state out capture park
  command -v tasks-axi >/dev/null 2>&1 \
    || fail "tasks-axi is required (parked quiet pane)"
  dir=$(make_hold_home parked-quiet 'done: PR https://example.invalid/pull/4 checks green' nohold) \
    || fail "could not build a parked fixture"
  state="$dir/state"; out="$dir/watch.out"; capture="$dir/pane.txt"
  park="$state/held-merge.control-parked"
  park_fixture "$dir" on

  hold_watch_churn "$dir" "$out" "$capture" 'quiet prompt' 1 \
    || fail "watcher exited on the first sight of a parked worker: $(cat "$out")"
  [ "$(hold_stale_wakes "$state")" -eq 0 ] || fail "a fresh park alarmed"

  set_mtime "$(( $(date +%s) - 5000 ))" "$park"
  FM_STALE_ESCALATE_SECS=1 hold_watch_surface "$dir" "$out" "$capture" 'quiet prompt 1' \
    || fail "a park past the recheck cadence on an unchanged pane never re-surfaced"
  [ "$(hold_stale_wakes "$state")" -eq 1 ] || fail "the quiet park recheck did not queue exactly one wake"
  grep -q 'parked .* by fm-control exit' "$state/.wake-queue" \
    || fail "the quiet park recheck did not say the worker was parked: $(cat "$state/.wake-queue")"
  pass "a parked worker whose pane never redraws still rechecks on the park cadence"
}

# While .afk exists the daemon owns stale triage, but a control park is still
# bounded before that handoff: a stopped worker's churning prompt queues nothing.
test_control_parked_churn_stays_quiet_in_away_mode() {
  local dir state out capture
  command -v tasks-axi >/dev/null 2>&1 \
    || fail "tasks-axi is required (parked away churn)"
  dir=$(make_hold_home parked-afk 'working: implementing the fix' nohold) \
    || fail "could not build a parked fixture"
  state="$dir/state"; out="$dir/watch.out"; capture="$dir/pane.txt"
  park_fixture "$dir" on
  date '+%s' > "$state/.afk"

  hold_watch_churn "$dir" "$out" "$capture" 'prompt clock' 2 \
    || fail "watcher handed a parked worker's churn to the away daemon: $(cat "$out")"
  [ "$(hold_stale_wakes "$state")" -eq 0 ] || fail "a parked worker queued stale wakes in away mode"
  pass "a worker parked by fm-control exit stays quiet through churn while .afk exists"
}

# A park first absorbed while .afk exists keeps its long-cadence recheck on a
# pane that never redraws, both while the away record stands and after it goes.
control_parked_away_quiet_recheck() {  # <name> <keep-afk: 0|1>
  local name=$1 keep_afk=$2 dir state out capture park
  command -v tasks-axi >/dev/null 2>&1 \
    || fail "[$name] tasks-axi is required (parked away quiet pane)"
  dir=$(make_hold_home "$name" 'done: PR https://example.invalid/pull/5 checks green' nohold) \
    || fail "[$name] could not build a parked fixture"
  state="$dir/state"; out="$dir/watch.out"; capture="$dir/pane.txt"
  park="$state/held-merge.control-parked"
  park_fixture "$dir" on
  date '+%s' > "$state/.afk"

  hold_watch_churn "$dir" "$out" "$capture" 'quiet prompt' 1 \
    || fail "[$name] watcher exited on the first sight of a parked worker in away mode: $(cat "$out")"
  [ "$(hold_stale_wakes "$state")" -eq 0 ] || fail "[$name] a fresh park alarmed in away mode"

  [ "$keep_afk" -eq 1 ] || rm -f "$state/.afk"
  set_mtime "$(( $(date +%s) - 5000 ))" "$park"
  FM_STALE_ESCALATE_SECS=1 hold_watch_surface "$dir" "$out" "$capture" 'quiet prompt 1' \
    || fail "[$name] a park past the recheck cadence on an unchanged pane never re-surfaced"
  [ "$(hold_stale_wakes "$state")" -eq 1 ] || fail "[$name] the quiet park recheck did not queue exactly one wake"
  grep -q 'parked .* by fm-control exit' "$state/.wake-queue" \
    || fail "[$name] the quiet park recheck did not say the worker was parked: $(cat "$state/.wake-queue")"
}

test_control_parked_quiet_pane_rechecks_in_away_mode() {
  control_parked_away_quiet_recheck parked-afk-quiet 1
  pass "a park absorbed in away mode on a pane that never redraws still rechecks on the park cadence"
}

test_control_parked_quiet_pane_rechecks_after_away_mode() {
  control_parked_away_quiet_recheck parked-afk-back 0
  pass "a park absorbed in away mode still rechecks on an unchanged pane after .afk is removed"
}

# While .afk exists an unchanged parked pane is rechecked only by the dead-record
# probe: an endpoint that does not read dead or missing re-arms the park timer and
# never falls through to the wedge ladder's escalation wake.
test_control_parked_unreadable_endpoint_never_escalates_in_away_mode() {
  local dir state out capture c=0
  command -v tasks-axi >/dev/null 2>&1 \
    || fail "tasks-axi is required (parked away unreadable endpoint)"
  dir=$(make_hold_home parked-afk-unreadable 'done: PR https://example.invalid/pull/7 checks green' nohold) \
    || fail "could not build a parked fixture"
  state="$dir/state"; out="$dir/watch.out"; capture="$dir/pane.txt"
  park_fixture "$dir" on
  date '+%s' > "$state/.afk"

  hold_watch_churn "$dir" "$out" "$capture" 'quiet prompt' 1 \
    || fail "watcher exited on the first sight of a parked worker in away mode: $(cat "$out")"
  [ "$(hold_stale_wakes "$state")" -eq 0 ] || fail "a fresh park alarmed in away mode"

  printf '%s\n' 'quiet prompt 1' > "$capture"
  HOLD_PANE_COMMAND='' FM_STALE_ESCALATE_SECS=1 hold_watch_launch "$dir" "$out" "$capture"
  while [ "$c" -lt 6 ]; do
    wait_poll_cycle "$state" "$HOLD_WATCH_PID" 300 \
      || { reap "$HOLD_WATCH_PID"; fail "watcher left the loop for an unreadable parked endpoint in away mode: $(cat "$out")"; }
    c=$((c + 1))
  done
  reap "$HOLD_WATCH_PID"
  [ "$(hold_stale_wakes "$state")" -eq 0 ] \
    || fail "an unreadable parked endpoint queued a stale wake in away mode: $(cat "$state/.wake-queue")"
  pass "an unchanged parked pane whose endpoint reads unreadable never escalates while .afk exists"
}

if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
  exit 0
fi

fm_test_run \
  test_paused_turnend_off_wakes \
  test_paused_turnend_absorbed \
  test_paused_turnend_bounded_resurface \
  test_paused_turnend_expiry_wakes \
  test_paused_turnend_seen_not_reemitted \
  test_paused_turnend_status_wakes \
  test_paused_turnend_due_wakes_working_crew \
  test_paused_turnend_grace_pause_not_due \
  test_paused_turnend_paired_wakes_once \
  test_pause_cadence_default_keeps_liveness_gate \
  test_required_captain_hold_tests_fail_without_tasks_axi \
  test_nonterminal_stale_not_working_surfaced \
  test_nonterminal_stale_paused_absorbed_then_resurfaced \
  test_pause_cadence_declared_pause_surfaces_once_then_resurfaces \
  test_declared_wait_surfaces_superseding_state \
  test_superseded_wait_check_is_opt_in \
  test_superseded_wait_check_skips_away_mode \
  test_exited_declared_pause_is_bounded_but_live_gate_surfaces \
  test_pause_cadence_exited_declared_pause_keeps_one_first_sight \
  test_own_work_wait_keeps_first_alert_then_long_cadence \
  test_absorbed_replacement_wait_does_not_inherit_the_old_throttle \
  test_pause_cadence_replacement_wait_gets_its_own_first_sight \
  test_pause_cadence_keeps_secondmate_and_review_park_absorbed \
  test_live_declared_wait_churn_honors_the_resurface_throttle \
  test_declared_wait_on_a_never_settling_pane_keeps_the_bounded_recheck \
  test_elapsed_until_on_a_never_settling_pane_is_rechecked_before_the_cadence \
  test_live_paused_until_controls_recheck_time \
  test_open_captain_call_bounds_stale_churn \
  test_stale_churn_without_a_captain_call_still_alarms \
  test_failed_wake_append_does_not_arm_the_captain_hold_throttle \
  test_reheld_captain_call_starts_its_own_resurface_window \
  test_secondmate_paused_resurfaces_in_normal_mode \
  test_secondmate_captain_held_resurfaces_in_normal_mode \
  test_secondmate_nonpaused_stale_remains_suppressed \
  test_secondmate_unpause_clears_pause_tracking \
  test_nonterminal_stale_pause_transitions_reclassify_unchanged_hash \
  test_nonterminal_paused_rechecks_authoritative_state \
  test_paused_authoritative_working_preserves_wedge_timer \
  test_captain_held_never_rechecked_while_away_record_exists \
  test_live_captain_held_first_sight_silenced_by_away_record \
  test_backlog_hold_never_rechecked_while_away_record_exists \
  test_afk_one_shot_never_hands_off_captain_held_under_away_record \
  test_captain_held_rechecked_under_a_quiet_record \
  test_paused_until_near_future_is_quiet_before_the_cadence \
  test_paused_until_wrong_year_is_bounded_by_the_cadence \
  test_paused_until_that_passed_is_rechecked_before_the_cadence \
  test_pause_ceiling_dated_overdue_pause_opens_one_decision \
  test_pause_ceiling_absent_keeps_old_pauses_on_the_recheck \
  test_pending_park_record_still_rechecks_an_overdue_declared_wait \
  test_confirmed_park_record_keeps_an_overdue_declared_wait_quiet \
  test_overdue_resume_race_uses_pause_snapshot \
  test_busy_overdue_pause_does_not_enter_wedge_ladder \
  test_overdue_marker_survives_reconcile_and_closes_on_working \
  test_overdue_terminal_status_ignores_pane_display_churn \
  test_reused_task_id_does_not_inherit_overdue_pause \
  test_malformed_dated_pause_is_not_undated_overdue \
  test_undated_pause_age_uses_the_pause_line \
  test_undated_pause_overdue_bound \
  test_silent_recheck_flag_on_absorbs_unchanged_pause \
  test_silent_recheck_flag_off_still_wakes \
  test_silent_recheck_flag_on_wakes_for_an_open_decision \
  test_silent_recheck_flag_on_wakes_for_a_changed_declaration \
  test_silent_recheck_flag_on_absorbs_unchanged_pause_for_a_live_ship_agent \
  test_silent_recheck_flag_on_absorbs_a_ticking_pane_for_a_live_ship_agent \
  test_silent_recheck_flag_on_wakes_when_the_agent_exited \
  test_silent_recheck_flag_on_wakes_when_declared_time_is_due \
  test_paused_bg_job_without_until_stays_silent_after_the_job_ends \
  test_paused_bg_job_until_timeout_rechecks_after_the_job_ends \
  test_control_park_bound_is_off_without_the_switch \
  test_control_parked_worker_churn_stays_quiet \
  test_control_parked_quiet_pane_still_rechecks \
  test_control_parked_churn_stays_quiet_in_away_mode \
  test_control_parked_quiet_pane_rechecks_in_away_mode \
  test_control_parked_quiet_pane_rechecks_after_away_mode \
  test_control_parked_unreadable_endpoint_never_escalates_in_away_mode
