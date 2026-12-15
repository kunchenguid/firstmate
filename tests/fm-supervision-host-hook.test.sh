#!/usr/bin/env bash
# Behavior tests for the supervision host Claude Stop-hook re-arm, successor take-over, and hand-back
# (bin/fm-supervision-host.sh, docs/supervision-host.md). Shared fixtures live
# in tests/supervision-host-helpers.sh.
#
# The loop cases run the real host, arm, watcher, wake grant, drain, outcome
# store, and lease scripts in a fixture home. The host runs as a child of a fake
# harness (a bash symlink named "claude") whose pid is the home's session lock,
# and its engine is a stub named by FM_SUPERVISION_ENGINE_CLAUDE_BIN that does
# what a branch turn does through the same scripts, so the real argument
# construction, bounding, and reaping are exercised without a model. A real
# status append drives each wake through the real watcher.
# shellcheck disable=SC2016 # single-quoted scripts expand inside their own shells
set -u

# shellcheck source=tests/supervision-host-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/supervision-host-helpers.sh"


test_main_only_close_after_handled_turn_restores_inherited_handling() {
  assert_main_only_close_after_handled_turn restore
  pass "host+hook: a main-only close after a handled turn restores inherited handling and rewakes main"
}


test_main_only_close_after_handled_turn_delivers_restore_failure() {
  assert_main_only_close_after_handled_turn refuse
  pass "host+hook: a refused inherited handling restore delivers a failure instead of silent success"
}


test_returned_driver_is_caught_attended() {
  assert_returned_driver_is_caught attended
  pass "host+hook: a driver returning to an idle worker is stale-handled while attended"
}


test_returned_driver_is_caught_away() {
  assert_returned_driver_is_caught away
  pass "host+hook: a driver returning to an idle worker is stale-handled while away"
}


test_lost_boundary_handoff() { assert_lost_handoff_keeps_watching boundary; }

test_lost_pass_through_handoff() { assert_lost_handoff_keeps_watching pass-through; }


# A close that turns main-only at its turn hands back through the same opt-in
# path and must keep its pass-through row too. The hand-back stops the successor
# this turn confirmed, and the owner replaces that stopped arm within its poll,
# so the live-watcher check waits for it.
test_acknowledged_handoff_at_the_turn_keeps_the_pass_through_row() {
  local home
  home=$(make_primary_home hook-turns-main-only-ack)
  : > "$home/config/supervision-handoff-ack"
  turn_main_only_at_second_offer "$home"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "ack turns-main-only: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'step one'
  wait_until_deadline 60 hook_exited "$home" || fail "ack turns-main-only: the Stop hook never closed: $(cat "$home/state/.supervision-host.log")"
  [ "$(cat "$home/offer-count" 2>/dev/null)" -ge 2 ] || fail "fixture: the close was not accepted before it turned main-only"
  assert_rewoke_main "$home" "ack turns-main-only"
  [ -f "$home/state/.supervision-handoff-pending" ] || fail "ack turns-main-only: the close was not handed back for acknowledgement"
  assert_re '	pass-through	attended	main-only	signal:' "$home/state/.supervision-host.log" "ack turns-main-only: the hand-back dropped the pass-through row"
  wait_until 150 watcher_live "$home" || fail "ack turns-main-only: the hand-back left no watcher: $(cat "$home/state/.watch-cycle-exits.log")"
  stop_home_processes "$home"
  pass "host+hook: an acknowledged hand-back at the turn keeps its pass-through row"
}


# The transport fixture exercises the existing busy/composer/submit readers,
# not a Claude run: live continuation acceptance remains a documented limit.
test_handoff_retry_respects_the_receiving_pane() {
  local home doorbell record real_ps
  home=$(make_primary_home handoff-doorbell)
  real_ps=$(command -v ps)
  cat > "$home/fakebin/ps" <<SH
#!/usr/bin/env bash
if [ "\$1:\$2" = '-o:pgid=,tpgid=' ]; then
  if [ -f "\$FM_HOME/background-session" ]; then printf '77 88\\n'; else printf '77 77\\n'; fi
  exit 0
fi
exec "$real_ps" "\$@"
SH
  chmod +x "$home/fakebin/ps"
  : > "$home/config/supervision-handoff-ack"
  printf '❯ human draft\n' > "$home/screen"
  cat > "$home/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "$*" in *'%77'*) ;; *) exit 1 ;; esac
case "$1:$*" in
  display-message:*'#{pane_pid}'*)
    if [ -f "$FM_HOME/foreign-pane" ]; then printf '999999\n'; else cat "$FM_HOME/state/.lock"; fi ;;
  display-message:*'#{cursor_y}'*) printf '0\n' ;;
  capture-pane:*) cat "$FM_HOME/screen" ;;
  send-keys:*) printf '%s\n' "$*" >> "$FM_HOME/submits" ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$home/fakebin/tmux"
  TMUX_PANE=%77 FM_SUPERVISION_HANDOFF_RETRY_SECONDS=3 start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "doorbell: no initial watcher"
  append_status "$home" 'which export format?' needs-decision
  wait_until_deadline 60 hook_exited "$home" || fail "doorbell: no hand-back"
  wait_until 150 grep -q 'retry' "$home/state/.supervision-handoff.log" || fail "doorbell: no retry"
  [ ! -s "$home/submits" ] || fail "doorbell: retry overwrote human input"
  printf '❯ \n' > "$home/screen"
  : > "$home/foreign-pane"
  # Observe a complete new retry while the pane does not own this session.
  cp "$home/state/.supervision-handoff.log" "$home/retries-before"
  wait_until 150 bash -c '! cmp -s "$1/retries-before" "$1/state/.supervision-handoff.log"' _ "$home" \
    || fail "doorbell: no foreign-pane retry"
  [ ! -s "$home/submits" ] || fail "doorbell: retry reached another session's pane"
  rm "$home/foreign-pane"
  : > "$home/background-session"
  cp "$home/state/.supervision-handoff.log" "$home/retries-before"
  wait_until 150 bash -c '! cmp -s "$1/retries-before" "$1/state/.supervision-handoff.log"' _ "$home" \
    || fail "doorbell: no background-session retry"
  [ ! -s "$home/submits" ] || fail "doorbell: retry reached a different foreground conversation"
  rm "$home/background-session"
  wait_until 150 grep -q $'\tretry\t.*\tempty$' "$home/state/.supervision-handoff.log" \
    || fail "doorbell: the submit helper did not confirm the idle owning pane's retry"
  [ -s "$home/submits" ] || fail "doorbell: idle owning pane received no retry"
  assert_grep 'Enter' "$home/submits" "the retry must submit, not merely type"
  doorbell=$(grep -- '-l ' "$home/submits" | head -1)
  record=$(printf '%s\n' "$doorbell" | grep -o '/[^ ]*/operational-inbox/[^ ]*\.msg')
  [ -n "$record" ] && [ -f "$record" ] || fail "doorbell: no durable operational record"
  assert_grep 'watcher: check: supervision-handoff' "$record" "the retry must be operational watcher input"
  [ -f "$home/state/.supervision-handoff-pending" ] || fail "doorbell: submission was mistaken for acknowledgement"
  stop_home_processes "$home"
  pass "host+hook: hand-back retry submits only to the idle owning pane without replacing human input"
}


# The herdr transport twin of the tmux case above: the detached owner inherits
# HERDR_ENV/HERDR_PANE_ID/HERDR_SESSION from a Claude primary's pane and must
# reach that exact pane through the real herdr adapter - only after proving the
# pane's shell pid is an ancestor of the pinned session owner, the session is
# the pane's foreground group, the native agent state is not submit-busy, the
# rendered busy footer is idle, and the composer is empty. A typed draft, a
# foreign pane, a different foreground conversation, a working agent, or an
# unreachable server each defer without touching the queued check.
test_handoff_retry_reaches_the_receiving_herdr_pane() {
  local home doorbell record
  home=$(make_primary_home handoff-herdr-doorbell)
  : > "$home/config/supervision-handoff-ack"
  printf '❯ human draft\n' > "$home/screen"
  printf 'idle\n' > "$home/herdr-status"
  cat > "$home/fakebin/herdr" <<'SH'
#!/usr/bin/env bash
set -u
lock_pid() { cat "$FM_HOME/state/.lock"; }
agent_status() { cat "$FM_HOME/herdr-status" 2>/dev/null || printf 'idle\n'; }
arg_value() { # <flag> <args...>
  local flag=$1
  shift
  while [ "$#" -gt 0 ]; do
    if [ "$1" = "$flag" ]; then printf '%s\n' "$2"; return 0; fi
    shift
  done
  return 1
}
case "${1:-}" in
  status)
    if [ -e "$FM_HOME/server-down" ]; then printf '{"server":{"running":false}}\n'; else printf '{"server":{"running":true}}\n'; fi ;;
  agent)
    [ "${2:-}" = get ] || exit 1
    if [ -e "$FM_HOME/foreign-agent" ]; then label=pi; else label=claude; fi
    if [ -e "$FM_HOME/foreign-binding" ]; then binding=pi; else binding=claude; fi
    printf '{"result":{"agent":{"agent":"%s","agent_status":"%s","agent_session":{"agent":"%s"}}}}\n' "$label" "$(agent_status)" "$binding" ;;
  pane)
    case "${2:-}" in
      process-info)
        pane=$(arg_value --pane "$@") || exit 1
        if [ -e "$FM_HOME/foreign-pane" ]; then shell_pid=999999; else shell_pid=$(lock_pid); fi
        if [ -e "$FM_HOME/background-session" ]; then
          fg=999999
        else
          fg=$(ps -o pgid= -p "$(lock_pid)" 2>/dev/null | tr -d ' ')
        fi
        printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"%s","shell_pid":%s,"foreground_process_group_id":%s,"foreground_processes":[{"pid":%s,"name":"claude","argv0":"claude"}]}}}\n' \
          "$pane" "$shell_pid" "$fg" "$(lock_pid)" ;;
      read) cat "$FM_HOME/screen" ;;
      send-text)
        # pane send-text <pane> <text> --session <s>
        shift 3
        text=$1
        printf 'send-text %s\n' "$text" >> "$FM_HOME/submits"
        printf '❯ %s\n' "$text" > "$FM_HOME/screen" ;;
      send-keys)
        # pane send-keys <pane> <key> --session <s>
        shift 3
        key=$1
        printf 'send-keys %s\n' "$key" >> "$FM_HOME/submits"
        case "$key" in
          enter)
            printf 'working\n' > "$FM_HOME/herdr-status"
            printf '❯ \n' > "$FM_HOME/screen" ;;
        esac ;;
      *) exit 1 ;;
    esac ;;
  *) exit 1 ;;
esac
exit 0
SH
  chmod +x "$home/fakebin/herdr"
  HERDR_ENV=1 HERDR_PANE_ID=w1:p1 HERDR_SESSION=fm-lab-doorbell \
    FM_SUPERVISION_HANDOFF_RETRY_SECONDS=3 start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "herdr doorbell: no initial watcher"
  append_status "$home" 'which export format?' needs-decision
  wait_until_deadline 60 hook_exited "$home" || fail "herdr doorbell: no hand-back"
  wait_until 150 grep -q 'retry' "$home/state/.supervision-handoff.log" || fail "herdr doorbell: no retry"
  [ ! -s "$home/submits" ] || fail "herdr doorbell: retry overwrote human input"
  printf '❯ \n' > "$home/screen"
  : > "$home/foreign-pane"
  # Observe a complete new retry while the pane does not own this session.
  cp "$home/state/.supervision-handoff.log" "$home/retries-before"
  wait_until 150 bash -c '! cmp -s "$1/retries-before" "$1/state/.supervision-handoff.log"' _ "$home" \
    || fail "herdr doorbell: no foreign-pane retry"
  [ ! -s "$home/submits" ] || fail "herdr doorbell: retry reached another session's pane"
  rm "$home/foreign-pane"
  : > "$home/background-session"
  cp "$home/state/.supervision-handoff.log" "$home/retries-before"
  wait_until 150 bash -c '! cmp -s "$1/retries-before" "$1/state/.supervision-handoff.log"' _ "$home" \
    || fail "herdr doorbell: no background-session retry"
  [ ! -s "$home/submits" ] || fail "herdr doorbell: retry reached a different foreground conversation"
  rm "$home/background-session"
  : > "$home/foreign-agent"
  cp "$home/state/.supervision-handoff.log" "$home/retries-before"
  wait_until 150 bash -c '! cmp -s "$1/retries-before" "$1/state/.supervision-handoff.log"' _ "$home" \
    || fail "herdr doorbell: no foreign-agent retry"
  [ ! -s "$home/submits" ] || fail "herdr doorbell: retry reached a foreign registered agent"
  rm "$home/foreign-agent"
  # All other delivery conditions pass: Claude, native/rendered idle, empty
  # composer, and the pinned foreground owner. Only its binding is foreign.
  : > "$home/foreign-binding"
  cp "$home/state/.supervision-handoff.log" "$home/retries-before"
  wait_until 150 bash -c '! cmp -s "$1/retries-before" "$1/state/.supervision-handoff.log"' _ "$home" \
    || fail "herdr doorbell: no foreign-binding retry"
  [ ! -s "$home/submits" ] || fail "herdr doorbell: retry reached a foreign session binding"
  [ -f "$home/state/.supervision-handoff-pending" ] || fail "herdr doorbell: foreign binding consumed the pending check"
  rm "$home/foreign-binding"
  printf 'working\n' > "$home/herdr-status"
  cp "$home/state/.supervision-handoff.log" "$home/retries-before"
  wait_until 150 bash -c '! cmp -s "$1/retries-before" "$1/state/.supervision-handoff.log"' _ "$home" \
    || fail "herdr doorbell: no working-agent retry"
  [ ! -s "$home/submits" ] || fail "herdr doorbell: retry reached a busy agent"
  printf 'idle\n' > "$home/herdr-status"
  # Native status is idle and the composer is empty; only the rendered footer
  # says Claude is generating. The intent requires this independent veto.
  printf 'Thinking… (esc to interrupt)\n❯ \n' > "$home/screen"
  cp "$home/state/.supervision-handoff.log" "$home/retries-before"
  wait_until 150 bash -c '! cmp -s "$1/retries-before" "$1/state/.supervision-handoff.log"' _ "$home" \
    || fail "herdr doorbell: no rendered-busy retry"
  [ ! -s "$home/submits" ] || fail "herdr doorbell: retry reached a rendered-busy agent with native idle status"
  [ -f "$home/state/.supervision-handoff-pending" ] || fail "herdr doorbell: rendered busy consumed the pending check"
  printf '❯ \n' > "$home/screen"
  : > "$home/server-down"
  cp "$home/state/.supervision-handoff.log" "$home/retries-before"
  wait_until 150 bash -c '! cmp -s "$1/retries-before" "$1/state/.supervision-handoff.log"' _ "$home" \
    || fail "herdr doorbell: no server-down retry"
  [ ! -s "$home/submits" ] || fail "herdr doorbell: retry reached an unreadable pane"
  rm "$home/server-down"
  wait_until 150 grep -q $'\tretry\t.*\tempty$' "$home/state/.supervision-handoff.log" \
    || fail "herdr doorbell: the submit helper did not confirm the idle owning pane's retry"
  [ -s "$home/submits" ] || fail "herdr doorbell: idle owning pane received no retry"
  assert_grep 'enter' "$home/submits" "the retry must submit, not merely type"
  doorbell=$(grep 'send-text ' "$home/submits" | head -1)
  record=$(printf '%s\n' "$doorbell" | grep -o '/[^ ]*/operational-inbox/[^ ]*\.msg')
  [ -n "$record" ] && [ -f "$record" ] || fail "herdr doorbell: no durable operational record"
  assert_grep 'watcher: check: supervision-handoff' "$record" "the retry must be operational watcher input"
  [ -f "$home/state/.supervision-handoff-pending" ] || fail "herdr doorbell: submission was mistaken for acknowledgement"
  stop_home_processes "$home"
  pass "host+hook: hand-back retry submits only to the idle owning herdr pane without replacing human input"
}


# Close the confirmed handling watcher after the engine has acknowledged its
# wake but before its captain outcome returns to the host.
test_claude_stop_hook_restores_handoff_when_successor_closed_before_exit_to_main() {
  local home
  home=$(make_primary_home hook-successor-closed-before-return)
  ln -s "$ROOT/.agents" "$home/.agents"
  echo captain-close-before-return > "$home/stub-mode"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "closed successor: the Stop hook never started a watcher cycle"
  append_status "$home" 'first actionable wake'
  wait_until_deadline 60 hook_exited "$home" || fail "closed successor: the Stop hook did not finish: $(cat "$home/state/.supervision-host.log")"
  assert_re '^supervision-host: branch-outcome: ' "$home/hook.err" "the host must hand its captain outcome to main"
  expect_code 2 "$(cat "$home/hook.rc")" "the Stop hook must rewake main after the successor closed"
  assert_re '^(pending|announced):downtime:' "$home/state/.watcher-down" \
    "the closed handling successor must leave a deliverable downtime episode"
  pass "host+hook: a successor closed before exit_to_main does not suppress the branch-outcome rewake"
}


test_claude_stop_hook_restores_handoff_when_successor_closed_mid_engine_turn() {
  local home successor
  home=$(make_primary_home hook-successor-closed-before-outcome)
  ln -s "$ROOT/.agents" "$home/.agents"
  echo captain-held > "$home/stub-mode"
  mkfifo "$home/stub-release"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "closed successor: the Stop hook never started a watcher cycle"
  append_status "$home" 'first actionable wake'
  wait_until 600 test -s "$home/stub-ready" || fail "closed successor: the engine did not reach its hold: hook=$(cat "$home/hook.err" 2>/dev/null) host=$(cat "$home/state/.supervision-host.log" 2>/dev/null) mode=$(cat "$home/stub-mode" 2>/dev/null) engine=$(find "$home" -maxdepth 1 -name 'engine-call.*' -exec sh -c 'cat "$1"' _ {} \; 2>/dev/null) errors=$(cat "$home"/engine-errors.* 2>/dev/null)"
  successor=$(cat "$home/state/.watch.lock/pid")
  append_status "$home" 'wake while the engine is handling'
  wait_until 600 bash -c '! kill -0 "$1" 2>/dev/null' _ "$successor" \
    || fail "closed successor: its watcher did not close during the engine turn"
  FM_HOME="$home" bash -c '. "$1"; fm_recovery_marker_begin_handling "$2"' _ \
    "$ROOT/bin/fm-wake-lib.sh" "$home/state/.watcher-down" \
    || fail "fixture: could not model the queued successor wake entering handling"
  assert_re '^pending:handling:' "$home/state/.watcher-down" \
    "fixture: the closed handling successor must leave the marker in handling before the host hands back"
  printf 'continue\n' > "$home/stub-release"
  wait_until_deadline 60 hook_exited "$home" || fail "closed successor: the Stop hook did not finish: $(cat "$home/state/.supervision-host.log")"
  assert_re '^supervision-host: branch-outcome: ' "$home/hook.err" "the host must hand its captain outcome to main"
  expect_code 2 "$(cat "$home/hook.rc")" "the Stop hook must rewake main after the successor closed"
  assert_re '^epoch=[0-9]+ owner_pid=[0-9]+ outcome=rewake ' "$home/state/.claude-autoarm-epoch" \
    "the hand-back must commit the rewake"
  assert_re '^(pending|announced):downtime:' "$home/state/.watcher-down" \
    "the closed handling successor must leave a deliverable downtime episode"
  pass "host+hook: a successor that closes during a held engine turn does not suppress the branch-outcome rewake"
}


test_claude_stop_hook_notifies_when_closed_successor_downtime_restore_fails() {
  assert_claude_stop_hook_notifies_when_closed_successor_downtime_restore_fails pending
  pass "host+hook: a refused hand-back becomes a delivered failure notice"
}


test_claude_stop_hook_notifies_when_closed_announced_successor_downtime_restore_fails() {
  assert_claude_stop_hook_notifies_when_closed_successor_downtime_restore_fails announced
  pass "host+hook: a refused hand-back on an announced handling marker becomes a delivered failure notice"
}


# The live failure (2026-09-27): a main-only pass-through confirmed a handling
# handoff before the close reached main's re-arm owner, so the Stop hook's
# rewake commit refused and it exited 0 in silence. An idle primary was never
# woken, and the detached successor's own later close reached no reader.
test_claude_stop_hook_delivers_a_main_only_pass_through() {
  local home
  home=$(make_primary_home hook-main-only)
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "hook main-only: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'which export format?' needs-decision
  wait_until_deadline 60 hook_exited "$home" || fail "hook main-only: the Stop hook never closed: $(cat "$home/state/.supervision-host.log")"
  assert_re '	pass-through	attended	main-only	signal:' "$home/state/.supervision-host.log" "fixture: the close was not a main-only pass-through"
  assert_rewoke_main "$home" "hook main-only"
  assert_re '^signal: .*demo.status' "$home/hook.err" "the rewake must carry the close"
  watcher_live "$home" || fail "hook main-only: the pass-through left no successor watcher"
  pass "host+hook: an attended main-only pass-through rewakes main and keeps its successor watcher"
}


# The live failure (2026-10-17): after the engine handled a routine wake, the
# host parked on the handling successor it started for that wake, and that
# successor never resurfaced a durable row appended later. Five captain inbox
# notes queued over half an hour reached the queue but woke no one until a
# stale close four hours later. A note queued while the host is parked on a
# handled wake's successor must rewake main.
test_claude_stop_hook_rewakes_main_for_an_inbox_note_after_a_handled_wake() {
  local home drained
  home=$(make_primary_home hook-inbox-after-handled)
  ln -s "$ROOT/.agents" "$home/.agents"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "inbox after handled: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'step one'
  wait_until 600 handled_at_least "$home" 1 \
    || fail "inbox after handled: the routine wake was not handled on the engine: $(cat "$home/state/.supervision-host.log")"
  wait_until 150 watcher_live "$home" || fail "inbox after handled: the host is not parked on a live successor"
  sleep 2
  hook_exited "$home" && fail "fixture: the handled routine wake reached main: $(cat "$home/hook.err")"
  FM_HOME="$home" "$ROOT/bin/fm-inbox.sh" note "the captain sent this from Basecamp" >/dev/null \
    || fail "fixture: the inbox note was not saved and announced"
  assert_grep 'check: captain inbox note' "$home/state/.wake-queue" "fixture: the note queued no wake row"
  wait_until_deadline 60 hook_exited "$home" \
    || fail "inbox after handled: the queued inbox note never woke main: $(cat "$home/state/.supervision-host.log"; cat "$home/state/.watcher-down")"
  assert_rewoke_main "$home" "inbox after handled"
  assert_re '^check: rearm-resurface' "$home/hook.err" "the rewake must carry the recovery close for the queued note"
  [ "$(handled_count "$home")" -eq 1 ] || fail "inbox after handled: the engine took the main-only inbox close"
  drained=$(main_drain "$home")
  assert_contains "$drained" 'check: captain inbox note' "main's drain must present the queued inbox note"
  pass "host+hook: an inbox note queued while the host is parked on a handled wake's successor rewakes main"
}


# The live repro (2026-09-28): a quiet record live with no daemon flag parked a
# present Claude captain, whose worker's captain outcomes waited for a return.
# Through the real Stop hook the outcome now rewakes main, with no away note.
test_claude_stop_hook_rewakes_a_present_captain_beside_a_quiet_record() {
  local home drained
  home=$(make_primary_home hook-quiet-record)
  # This case runs an engine turn from the primary root, whose prompt reads the skills.
  ln -s "$ROOT/.agents" "$home/.agents"
  FM_HOME="$home" FM_AFK_MODE=quiet "$CONTRACT" enter --words 'keep routine wakes off my main' >/dev/null 2>&1 \
    || fail "fixture: could not record quiet mode"
  echo captain > "$home/stub-mode"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "hook quiet: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'ready for review'
  wait_until_deadline 60 hook_exited "$home" || fail "hook quiet: the Stop hook never closed: $(cat "$home/state/.supervision-host.log")"
  assert_re '	handled	turn=[^	]*	posture=attended	' "$home/state/.supervision-host.log" "a quiet record must leave the host's turn attended"
  assert_rewoke_main "$home" "hook quiet"
  assert_re '^supervision-host: branch-outcome: ' "$home/hook.err" "the rewake must carry the captain outcome"
  assert_no_grep 'not a return' "$home/hook.err" "a present captain's rewake must not call itself away-posture supervision"
  drained=$(main_drain "$home")
  assert_contains "$drained" " ago] demo: stub escalated: " "main's drain must present the captain outcome beside a quiet record"
  pass "host+hook: a captain outcome beside a quiet record rewakes the present captain with no away note"
}


# The live failure (2026-11-17): an attended branch turn handled a finished
# scout's wake, recorded a captain outcome, and cleaned up that scout, the last
# task in flight. The host handed the outcome back, but the Stop hook read the
# vanished supervision need as nothing left to deliver and closed clean, so
# main heard of the outcome only when the captain asked.
test_claude_stop_hook_rewakes_main_once_for_an_outcome_that_ended_the_fleet() {
  local home
  home=$(make_primary_home hook-outcome-last-task)
  ln -s "$ROOT/.agents" "$home/.agents"
  echo captain-last > "$home/stub-mode"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "outcome ended the fleet: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'report ready'
  wait_until_deadline 60 hook_exited "$home" || fail "outcome ended the fleet: the Stop hook never closed: $(cat "$home/state/.supervision-host.log")"
  assert_absent "$home/state/demo.meta" "fixture: the branch turn left the task in flight"
  assert_re '^supervision-host: branch-outcome: ' "$home/hook.err" "the host must hand its captain outcome to main"
  assert_rewoke_main "$home" "outcome ended the fleet"
  main_drain "$home" > "$home/main-drain.out"
  assert_grep ' ago] demo: stub escalated: ' "$home/main-drain.out" "main's drain must present the captain outcome"
  # shellcheck disable=SC2086 # the printed acknowledgement arguments
  [ -z "$MAIN_ACK" ] || FM_HOME="$home" "$FAKE_CLAUDE" -c '"$0" "$@" >/dev/null 2>&1' "$ROOT/bin/fm-wake-drain.sh" $MAIN_ACK \
    || fail "outcome ended the fleet: main's acknowledgement failed: $MAIN_ACK"
  turn_end "$home"
  wait_until_deadline 60 hook_exited "$home" || fail "outcome ended the fleet: main's next Stop hook never finished"
  expect_code 0 "$(cat "$home/hook.rc")" "main's next turn end must not rewake it for the same outcome: $(cat "$home/hook.err")"
  pass "host+hook: a captain outcome whose turn ended the last task in flight rewakes main once"
}


# Default-on for Claude (docs/configuration.md "Supervision host"): through the
# real Stop hook and mirror writer, a Claude primary home with no
# config/supervision-host runs the host at the default engine, mirrors the
# captain's dialog, and keeps a routine attended wake off main; a home with
# config/supervision-host-off runs the plain watcher arm, mirrors nothing, and every wake
# reaches main as the arm printed it.
test_claude_stop_hook_runs_the_host_without_the_file_and_off_opts_out() {
  local home first
  home=$(make_primary_home hook-default-on)
  ln -s "$ROOT/.agents" "$home/.agents"
  rm -f "$home/config/supervision-host"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "default-on: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  assert_grep 'watch the fleet for me' "$home/state/.host-mirror.jsonl" "a Claude home without the file must mirror the captain's dialog"
  append_status "$home" 'step one'
  wait_until 250 handled_at_least "$home" 1 \
    || fail "default-on: the wake was not handled on the engine: $(cat "$home/hook.err" 2>/dev/null; cat "$home/state/.supervision-host.log" 2>/dev/null)"
  first="$home/engine-call.1"
  assert_re '^arg=sonnet$' "$first" "a Claude home without the file must run the Claude engine at its default model"
  assert_re '^primary=claude$' "$first" "the engine must carry the Claude primary pin"
  assert_re '	handled	turn=[^	]*	posture=attended	' "$home/state/.supervision-host.log" "the ledger must record the attended turn"
  [ ! -s "$home/hook.rc" ] || fail "a routine attended wake on a Claude home without the file reached main: $(cat "$home/hook.err")"
  watcher_live "$home" || fail "default-on: the host is not parked on a live successor"
  : > "$home/session.stop"
  stop_home_processes "$home"

  home=$(make_primary_home hook-opted-out)
  : > "$home/config/supervision-host-off"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "off: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'step one'
  wait_until_deadline 60 hook_exited "$home" || fail "off: the Stop hook never closed"
  assert_rewoke_main "$home" "off"
  assert_re '^signal: .*demo.status' "$home/hook.err" "off: the rewake must carry the arm's close"
  assert_no_re '^supervision-host' "$home/hook.err" "off: the close must reach main exactly as the arm printed it"
  assert_absent "$home/state/.supervision-host.log" "a home opted out by config/supervision-host-off must never run the host"
  assert_absent "$home/state/.host-mirror.jsonl" "a home opted out by config/supervision-host-off must mirror nothing"
  [ "$(engine_calls "$home")" -eq 0 ] || fail "a home opted out by config/supervision-host-off ran an engine turn"
  : > "$home/session.stop"
  stop_home_processes "$home"
  pass "host+hook: a Claude home without config/supervision-host runs the host at the default engine, and an off file restores the plain arm"
}


test_claude_stop_hook_delivers_a_close_that_turns_main_only_at_its_turn() {
  local home arm
  home=$(make_primary_home hook-turns-main-only)
  turn_main_only_at_second_offer "$home"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "hook turns-main-only: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'step one'
  wait_until_deadline 60 hook_exited "$home" || fail "hook turns-main-only: the Stop hook never closed: $(cat "$home/state/.supervision-host.log")"
  [ "$(cat "$home/offer-count" 2>/dev/null)" -ge 2 ] || fail "fixture: the close was not accepted before it turned main-only"
  [ "$(engine_calls "$home")" -eq 0 ] || fail "hook turns-main-only: the engine ran on a stale offer"
  assert_rewoke_main "$home" "hook turns-main-only"
  # The fixture's decision lands after the successor started, so the one-shot
  # successor closes on it, on a slow runner before a liveness check could run
  # (issue 8516). That close is the proof the successor was left watching.
  arm=$(cut -f1 "$home/state/.supervision-host-left" 2>/dev/null) || arm=
  [ -n "$arm" ] || fail "hook turns-main-only: the pass-through left no successor watcher"
  wait_until 150 grep -q "^arm_pid=$arm	.*	reason=actionable-signal	" "$home/state/.watch-cycle-exits.log" \
    || fail "hook turns-main-only: the pass-through left no successor watcher: $(cat "$home/state/.watch-cycle-exits.log" 2>/dev/null)"
  pass "host+hook: a close that turns main-only at its turn rewakes main and leaves a successor watcher that catches the next event"
}


# The successor a close that turns main-only at its turn leaves for main
# outlives the Stop hook's process group teardown, like the pass-through's.
test_successor_left_at_the_turn_survives_the_hook_process_group_teardown() {
  local home watcher
  home=$(make_primary_home hook-turns-main-only-teardown)
  turn_main_only_at_second_offer "$home" quiet
  : > "$home/hook.own-group"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "at-turn teardown: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'step one'
  wait_until_deadline 60 hook_exited "$home" || fail "at-turn teardown: the Stop hook never closed: $(cat "$home/state/.supervision-host.log")"
  [ "$(cat "$home/offer-count" 2>/dev/null)" -ge 2 ] || fail "fixture: the close was not accepted before it turned main-only"
  assert_rewoke_main "$home" "at-turn teardown"
  watcher=$(cat "$home/state/.watch.lock/pid")
  kill -TERM -- "-$(cat "$home/hook.pgid")" 2>/dev/null || true
  sleep 2
  kill -0 "$watcher" 2>/dev/null || fail "at-turn teardown: the successor watcher (pid $watcher) did not survive the hook's process group teardown"
  stop_home_processes "$home"
  pass "host+hook: the successor a close that turns main-only at its turn leaves for main survives the hook's process group teardown"
}


# If the at-turn hand-back cannot publish downtime, the healthy successor
# cannot turn that undelivered close into a silent Stop-hook success.
test_claude_stop_hook_notifies_when_at_turn_downtime_write_fails() {
  local home real_mktemp
  home=$(make_primary_home hook-turns-main-only-write-fails)
  turn_main_only_at_second_offer "$home"
  real_mktemp=$(command -v mktemp)
  cat > "$home/fakebin/mktemp" <<SH
#!/usr/bin/env bash
case "\$*" in
  *'/state/.watcher-down.tmp.'*)
    [ "\$(cat "\$FM_HOME/offer-count" 2>/dev/null)" != 2 ] || exit 1 ;;
esac
exec "$real_mktemp" "\$@"
SH
  chmod +x "$home/fakebin/mktemp"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "hook write failure: no watcher started"
  append_status "$home" 'step one'
  wait_until_deadline 60 hook_exited "$home" || fail "hook write failure: the Stop hook did not finish"
  [ "$(cat "$home/offer-count" 2>/dev/null)" -ge 2 ] || fail "fixture: the close did not turn main-only at its turn"
  assert_re 'pass-through[[:space:]]+downtime-unrestored' "$home/state/.supervision-host.log" "fixture: downtime publication did not fail"
  assert_re '^(pending|announced):handling:' "$home/state/.watcher-down" "fixture: the marker unexpectedly became downtime"
  expect_code 2 "$(cat "$home/hook.rc")" "the Stop hook must notify main instead of dropping the close"
  assert_grep 'firstmate watcher auto-arm FAILED' "$home/hook.err" "main must receive the failure notification"
  assert_re 'outcome=failed ' "$home/state/.claude-autoarm-epoch" "the failure must be committed"
  pass "host+hook: failed at-turn downtime write notifies main despite a healthy successor"
}


# The successor a pass-through leaves closes while main's rewoken turn is still
# running, so no arm is attached to read it: the next turn end must still
# deliver that close instead of stranding it in the queue.
test_successor_close_during_main_turn_is_delivered_at_the_next_turn_end() {
  local home successor drained
  home=$(make_primary_home hook-successor-close)
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "successor close: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'which export format?' needs-decision
  wait_until_deadline 60 hook_exited "$home" || fail "successor close: the first close never reached the Stop hook: $(cat "$home/state/.supervision-host.log")"
  assert_rewoke_main "$home" "successor close (first)"
  successor=$(cat "$home/state/.watch.lock/pid")
  main_drain "$home" >/dev/null
  append_status "$home" 'which region?' needs-decision
  wait_until 250 bash -c '! kill -0 "$1" 2>/dev/null' _ "$successor" || fail "fixture: the successor did not close on the later decision"
  watcher_live "$home" && fail "the absent opt-in changed the default one-shot successor"
  [ ! -e "$home/state/.supervision-handoff-pending" ] || fail "the absent opt-in queued a hand-back receipt"
  # shellcheck disable=SC2086 # the printed acknowledgement arguments
  [ -z "$MAIN_ACK" ] || FM_HOME="$home" "$FAKE_CLAUDE" -c '"$0" "$@" >/dev/null 2>&1' "$ROOT/bin/fm-wake-drain.sh" $MAIN_ACK \
    || fail "successor close: main's acknowledgement failed: $MAIN_ACK"
  turn_end "$home"
  wait_until_deadline 60 hook_exited "$home" || fail "successor close: the next turn end never closed: $(cat "$home/state/.supervision-host.log")"
  assert_rewoke_main "$home" "successor close (next turn end)"
  drained=$(main_drain "$home")
  assert_contains "$drained" 'which region?' "the successor's close must reach main's drain"
  watcher_live "$home" || fail "successor close: the next turn end left no watcher"
  pass "host+hook: a successor close that lands during main's turn is delivered at the next turn end"
}


# The live loop (2026-10-07): the successor a main-only pass-through leaves
# for main shared the Stop hook's process group, so Claude's teardown of that
# group after the exit-2 rewake stopped it mid-turn. The stop published
# downtime, and the next park's first cycle announced an empty
# "check: rearm-resurface" that woke main again, over and over. The successor
# must outlive that teardown, so the next park takes it over quietly.
test_pass_through_successor_survives_the_hook_process_group_teardown() {
  local home pgid watcher
  home=$(make_primary_home hook-group-teardown)
  : > "$home/hook.own-group"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "group teardown: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'which export format?' needs-decision
  wait_until_deadline 60 hook_exited "$home" || fail "group teardown: the decision close never reached the Stop hook: $(cat "$home/state/.supervision-host.log")"
  assert_re '	pass-through	attended	main-only	signal:' "$home/state/.supervision-host.log" "fixture: the close was not a main-only pass-through"
  assert_rewoke_main "$home" "group teardown (pass-through)"
  watcher=$(cat "$home/state/.watch.lock/pid")
  pgid=$(cat "$home/hook.pgid")
  kill -TERM -- "-$pgid" 2>/dev/null || true
  sleep 2
  kill -0 "$watcher" 2>/dev/null || fail "group teardown: the successor watcher (pid $watcher) did not survive the hook's process group teardown"
  [ "$(cat "$home/state/.watch.lock/pid" 2>/dev/null)" = "$watcher" ] || fail "group teardown: the watcher lock moved"
  stop_home_processes "$home"
  pass "host+hook: the successor a pass-through leaves for main survives the hook's process group teardown"
}


# A long main turn after a main-only pass-through: a registered check prints
# on every sweep at a 2-second check interval. Without
# config/supervision-midturn-sweep the one-shot successor closes on the first
# sweep and no cycle runs until the next turn end. With it, each closed cycle
# is replaced, so the check keeps its cadence, every result lands in the wake
# queue, one arm runs at a time, nothing reaches main mid-turn, and the next
# turn end takes over exactly one cycle. The pass-through is either the one
# before the engine turn or a close that turns main-only at its turn. Opting
# the home out of the host mid-turn (host-off) stops the sweep owner, so no
# cycle replaces the one it leaves.
assert_midturn_sweep() {  # <on|off|host-off> <pass-through|at-turn>
  local mode=$1 path=$2 home rows arms i successor label="midturn $1 $2"
  home=$(make_primary_home "midturn-sweep-$mode-$path")
  [ "$mode" = off ] || : > "$home/config/supervision-midturn-sweep"
  [ "$path" = pass-through ] || turn_main_only_at_second_offer "$home" quiet
  : > "$home/hook.own-group"
  FM_CHECK_INTERVAL=2 start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "$label: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  if [ "$path" = pass-through ]; then
    append_status "$home" 'which export format?' needs-decision
  else
    append_status "$home" 'step one'
  fi
  wait_until_deadline 60 hook_exited "$home" || fail "$label: the close never reached the Stop hook: $(cat "$home/state/.supervision-host.log")"
  [ "$path" = pass-through ] || [ "$(cat "$home/offer-count" 2>/dev/null)" -ge 2 ] \
    || fail "$label: fixture: the close was not accepted before it turned main-only"
  assert_re '	pass-through	attended	main-only	signal:' "$home/state/.supervision-host.log" "$label: fixture: the close was not a main-only pass-through"
  assert_rewoke_main "$home" "$label"
  kill -TERM -- "-$(cat "$home/hook.pgid")" 2>/dev/null || true
  rm -f "$home/hook.rc"
  # Main's turn now runs long: no drain, acknowledgement, or Stop follows.
  wait_until 150 watcher_live "$home" || fail "$label: the pass-through left no successor watcher"
  successor=$(cat "$home/state/.watch.lock/pid")
  printf '#!/usr/bin/env bash\necho probe due\n' > "$home/state/probe.check.sh"
  chmod 700 "$home/state/probe.check.sh"
  FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-check-register.sh" probe >/dev/null \
    || fail "$label: the check could not be registered"
  wait_until 250 bash -c '! kill -0 "$1" 2>/dev/null' _ "$successor" \
    || fail "$label: the successor did not close on the printing check"
  if [ "$mode" = off ]; then
    sleep 8
    watcher_live "$home" && fail "$label: the absent flag changed the default one-shot successor"
    rows=$(grep -c 'probe' "$home/state/.wake-queue" 2>/dev/null || true)
    [ "${rows:-0}" -eq 1 ] || fail "$label: expected one queued check result before the turn end, got ${rows:-0}"
    [ ! -e "$home/state/.supervision-handoff-owner" ] || fail "$label: the absent flag started a detached owner"
    stop_home_processes "$home"
    pass "host+hook: without the mid-turn sweep flag a long turn after a $path keeps the one-shot successor"
    return
  fi
  i=0
  while [ "$i" -lt 300 ]; do
    arms=$(home_arms "$home" | grep -c . || true)
    [ "${arms:-0}" -le 1 ] || fail "$label: $arms arms ran at once:"$'\n'"$(home_arms "$home")"
    rows=$(grep -c 'probe' "$home/state/.wake-queue" 2>/dev/null || true)
    [ "${rows:-0}" -ge 3 ] && break
    sleep 0.1
    i=$((i + 1))
  done
  [ "${rows:-0}" -ge 3 ] || fail "$label: the check did not keep its cadence during the long turn (${rows:-0} queued results):"$'\n'"$(cat "$home/state/.watch-cycle-exits.log" 2>/dev/null)"
  ! hook_exited "$home" || fail "$label: a sweep result reached main mid-turn: $(cat "$home/hook.err")"
  [ ! -e "$home/state/.supervision-handoff-pending" ] || fail "$label: the sweep queued a hand-back receipt"
  [ ! -e "$home/state/.supervision-handoff.log" ] || fail "$label: the sweep attempted a delivery"
  if [ "$mode" = host-off ]; then
    : > "$home/config/supervision-host-off"
    wait_until 100 bash -c '[ ! -e "$1" ]' _ "$home/state/.supervision-handoff-owner" \
      || fail "$label: the sweep owner outlived the host opt-out"
    wait_until 250 bash -c '! kill -0 "$(cat "$1" 2>/dev/null)" 2>/dev/null' _ "$home/state/.watch.lock/pid" \
      || fail "$label: the cycle the owner left did not close on the printing check"
    sleep 8
    watcher_live "$home" && fail "$label: a cycle replaced the one the stopped owner left"
    stop_home_processes "$home"
    pass "host+hook: opting the home out of the host mid-turn stops the mid-turn sweep owner"
    return
  fi
  wait_until 150 watcher_live "$home" || fail "$label: the sweep left supervision down"
  rm -f "$home/state/probe.check.sh"
  turn_end "$home"
  wait_until 250 host_owns_the_only_cycle "$home" \
    || fail "$label: the next park did not take over exactly one cycle:"$'\n'"$(home_arms "$home")"$'\n'"$(cat "$home/state/.supervision-host.log")"
  [ ! -e "$home/state/.supervision-handoff-owner" ] || fail "$label: the next park left the sweep owner running"
  stop_home_processes "$home"
  pass "host+hook: with the mid-turn sweep flag a long turn after a $path keeps checks running and the next park takes over one cycle"
}

# Main acknowledges the hand-back after the owner's arm closed and before the
# owner noticed: the owner is held stopped across that gap, so the window is
# deterministic. The owner must still start and verify one replacement, then
# leave it running.
test_acknowledgement_between_arms_leaves_a_verified_replacement() {
  local home owner arm watcher state
  home=$(make_primary_home ack-between-arms)
  : > "$home/config/supervision-handoff-ack"
  : > "$home/hook.own-group"
  printf 'project=demo\nwindow=fm-other\nharness=claude\n' > "$home/state/other.meta"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "ack between arms: no initial watcher"
  append_status "$home" 'which export format?' needs-decision
  wait_until_deadline 60 hook_exited "$home" || fail "ack between arms: no hand-back"
  assert_rewoke_main "$home" "ack between arms"
  kill -TERM -- "-$(cat "$home/hook.pgid")" 2>/dev/null || true
  wait_until 150 watcher_live "$home" || fail "ack between arms: the hand-back left no watcher"
  wait_until 150 bash -c '[ -s "$1/state/.supervision-handoff-owner" ] && kill -0 "$(cut -f1 "$1/state/.supervision-host-left")"' _ "$home" \
    || fail "ack between arms: the owner recorded no live arm"
  owner=$(cut -f1 "$home/state/.supervision-handoff-owner")
  arm=$(cut -f1 "$home/state/.supervision-host-left")
  watcher=$(cat "$home/state/.watch.lock/pid")
  record_orphan_pid "$home" "$owner"
  kill -STOP "$owner"
  printf 'working [at=%s]: another event\n' "$(date +%s)" >> "$home/state/other.status"
  wait_until 250 bash -c '! kill -0 "$1" 2>/dev/null' _ "$watcher" || { kill -CONT "$owner"; fail "ack between arms: the arm's watcher did not close"; }
  # The stopped owner cannot reap its arm: wait for it to be a zombie or gone.
  wait_until 150 bash -c 'state=$(ps -o stat= -p "$1" 2>/dev/null); [ -z "$state" ] || [ "${state#Z}" != "$state" ]' _ "$arm" \
    || { kill -CONT "$owner"; fail "ack between arms: the arm did not exit"; }
  main_drain "$home" >/dev/null
  # shellcheck disable=SC2086 # The drain's printed arguments.
  FM_HOME="$home" "$FAKE_CLAUDE" -c '"$0" "$@"' "$ROOT/bin/fm-wake-drain.sh" $MAIN_ACK \
    || { kill -CONT "$owner"; fail "ack between arms: main could not acknowledge"; }
  [ ! -e "$home/state/.supervision-handoff-pending" ] || { kill -CONT "$owner"; fail "ack between arms: acknowledgement did not confirm ownership"; }
  kill -CONT "$owner"
  wait_until 150 bash -c '! kill -0 "$1" 2>/dev/null' _ "$owner" || fail "ack between arms: the owner did not stop after the acknowledgement"
  watcher_live "$home" || fail "ack between arms: the owner stopped without a live watcher"
  state=$(cut -f1 "$home/state/.supervision-host-left")
  if [ "$state" = "$arm" ] || ! kill -0 "$state" 2>/dev/null; then
    fail "ack between arms: no recorded replacement arm is running"
  fi
  [ "$(home_arms "$home" | grep -c .)" -eq 1 ] || fail "ack between arms: expected one arm:"$'\n'"$(home_arms "$home")"
  stop_home_processes "$home"
  pass "host+hook: an acknowledgement between arms still leaves one verified replacement running"
}

test_midturn_sweep_flag_off_keeps_the_one_shot_successor() { assert_midturn_sweep off pass-through; }

test_midturn_sweep_flag_keeps_checks_running_during_a_long_turn() { assert_midturn_sweep on pass-through; }

test_midturn_sweep_flag_off_keeps_the_one_shot_successor_at_the_turn() { assert_midturn_sweep off at-turn; }

test_midturn_sweep_flag_keeps_checks_running_after_a_close_turns_main_only() { assert_midturn_sweep on at-turn; }

test_midturn_sweep_owner_stops_when_the_host_is_turned_off() { assert_midturn_sweep host-off pass-through; }


test_next_park_takes_over_the_cycle_a_pass_through_left_for_main() {
  local home left_watcher left_arm
  home=$(make_primary_home hook-takeover)
  leave_a_cycle_for_main_and_restart "$home"
  left_watcher=$LEFT_WATCHER
  left_arm=$LEFT_ARM
  turn_end "$home"
  wait_until 150 host_owns_the_only_cycle "$home" \
    || fail "takeover: the next park did not own the home's only watcher cycle (left arm $left_arm, watcher $left_watcher):"$'\n'"$(home_arms "$home")"$'\n'"$(cat "$home/state/.supervision-host.log")"
  ! kill -0 "$left_arm" 2>/dev/null || fail "takeover: the successor arm a pass-through left still runs (pid $left_arm)"
  ! kill -0 "$left_watcher" 2>/dev/null || fail "takeover: the successor watcher still runs (pid $left_watcher)"
  sleep 2
  ! hook_exited "$home" || fail "takeover: the takeover woke main: $(cat "$home/hook.err")"
  host_owns_the_only_cycle "$home" || fail "takeover: the park did not keep the cycle it took over"
  assert_re '^acked:' "$home/state/.watcher-down" "takeover: the takeover opened a downtime episode"
  assert_no_re 'rearm-resurface' "$home/state/.supervision-host.log" "takeover: the takeover resurfaced a recovery to main"
  append_status "$home" 'which region?' needs-decision
  wait_until_deadline 60 hook_exited "$home" || fail "takeover: the owned cycle did not deliver the next close: $(cat "$home/state/.supervision-host.log")"
  assert_rewoke_main "$home" "takeover (next close)"
  assert_re '^signal: .*demo.status' "$home/hook.err" "takeover: the next close must carry the watcher's reason line"
  pass "host+hook: the next park takes over the cycle a main-only pass-through left, so one arm owns it"
}


# A park stopped before its take-over stops the left cycle (here held in the
# take-over's handover snapshot by the recovery-marker lock) must not forget
# that cycle's arm: the park the Stop hook runs next still takes it over rather
# than attaching to it beside the orphan.
test_a_park_stopped_mid_take_over_leaves_the_take_over_to_the_next_park() {
  local home holder host
  home=$(make_primary_home hook-takeover-interrupted)
  leave_a_cycle_for_main_and_restart "$home"
  FM_STATE_OVERRIDE="$home/state" bash -c '
    . "$1"
    fm_lock_acquire_wait "$2" || exit 1
    : > "$3"
    while [ ! -e "$4" ]; do sleep 0.1; done
    fm_lock_release "$2"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$home/state/.watcher-down.lock" "$home/marker-lock-held" "$home/marker-lock-release" &
  holder=$!
  wait_until 100 test -e "$home/marker-lock-held" || fail "fixture: could not hold the recovery-marker lock"
  turn_end "$home"
  wait_until 150 grep -q "	take-over	arm=$LEFT_ARM\$" "$home/state/.supervision-host.log" \
    || fail "interrupted takeover: the park did not start a take-over of $LEFT_ARM: $(cat "$home/state/.supervision-host.log")"
  host=$(awk -F '\t' '$1 == "host" { print $2; exit }' "$home/state/.supervision-host")
  sleep 1
  kill -0 "$LEFT_WATCHER" 2>/dev/null || fail "fixture: the take-over stopped the left watcher before the park was stopped"
  kill -TERM "$host" 2>/dev/null || fail "fixture: the park host $host was not running"
  wait_until 150 sh -c '! kill -0 "$1" 2>/dev/null' _ "$host" || fail "fixture: the park host did not stop"
  : > "$home/marker-lock-release"
  wait "$holder" 2>/dev/null || true
  # The Stop hook runs the next park in place of the one stopped by a signal.
  wait_until 150 host_owns_the_only_cycle "$home" \
    || fail "interrupted takeover: the next park did not own the home's only watcher cycle (left arm $LEFT_ARM):"$'\n'"$(home_arms "$home")"$'\n'"$(cat "$home/state/.supervision-host.log")"
  ! kill -0 "$LEFT_ARM" 2>/dev/null || fail "interrupted takeover: the left arm still runs (pid $LEFT_ARM)"
  pass "host+hook: a park stopped mid take-over leaves the take-over to the next park"
}


# A successor the host cannot record for the next park's take-over (here the
# record path is a directory the record would land inside) must not be left
# running: the host stops it on exit, the close still reaches main unchanged,
# and main's next turn end owns a fresh cycle with no orphan beside it.
test_unrecorded_successor_is_stopped_rather_than_left_for_main() {
  local home
  home=$(make_primary_home hook-successor-unrecorded)
  mkdir "$home/state/.supervision-host-left"
  start_hook_session "$home"
  turn_end "$home"
  wait_until 150 watcher_live "$home" || fail "unrecorded successor: the Stop hook never started a watcher cycle: $(cat "$home/hook.err" 2>/dev/null)"
  append_status "$home" 'which export format?' needs-decision
  wait_until_deadline 60 hook_exited "$home" || fail "unrecorded successor: the decision close never reached the Stop hook: $(cat "$home/state/.supervision-host.log")"
  assert_re '	pass-through	attended	main-only	signal:' "$home/state/.supervision-host.log" "fixture: the close was not a main-only pass-through"
  assert_re '	pass-through	successor-unrecorded	signal:' "$home/state/.supervision-host.log" "unrecorded successor: the failed record was not logged"
  assert_rewoke_main "$home" "unrecorded successor (pass-through)"
  assert_re '^signal: .*demo.status' "$home/hook.err" "unrecorded successor: the close must carry the watcher's reason line"
  wait_until 100 no_home_arms "$home" || fail "unrecorded successor: an arm outlived the host:"$'\n'"$(home_arms "$home")"
  rmdir "$home/state/.supervision-host-left" \
    || fail "unrecorded successor: the record left inside the directory was not removed: $(ls -A "$home/state/.supervision-host-left")"
  main_drain "$home" >/dev/null
  # shellcheck disable=SC2086 # the printed acknowledgement arguments
  [ -z "$MAIN_ACK" ] || FM_HOME="$home" "$FAKE_CLAUDE" -c '"$0" "$@" >/dev/null 2>&1' "$ROOT/bin/fm-wake-drain.sh" $MAIN_ACK \
    || fail "unrecorded successor: main's acknowledgement failed: $MAIN_ACK"
  turn_end "$home"
  wait_until 150 host_owns_the_only_cycle "$home" \
    || fail "unrecorded successor: main's next turn end did not own the home's only watcher cycle:"$'\n'"$(home_arms "$home")"$'\n'"$(cat "$home/state/.supervision-host.log")"
  pass "host+hook: a successor that cannot be recorded is stopped, and main's next turn end arms a fresh cycle"
}

test_restart_takeover_keeps_a_queued_wake_on_the_default_host() {
  local home old_host old_watcher
  home=$(make_primary_home restart-default-host)
  rm -f "$home/config/supervision-host"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_CREW_STATE_BIN="$home/fakebin/fm-crew-state.sh" \
    PATH="$home/fakebin:$PATH" "$FAKE_CLAUDE" -c '
      printf "%s\n" "$$" > "$FM_HOME/state/.lock"
      printf "%s\n" "$$" >> "$FM_HOME/claude-pids"
      printf "%s\n" "{}" | "$FM_HOME/bin/fm-claude-stop-autoarm.sh" > "$FM_HOME/old.out" 2> "$FM_HOME/old.err" &
      old=$!
      while [ ! -e "$FM_HOME/restart.go" ]; do sleep 0.1; done
      printf "%s\n" "{}" | "$FM_HOME/bin/fm-claude-stop-autoarm.sh" --session-start > "$FM_HOME/hook.out" 2> "$FM_HOME/hook.err"
      printf "%s\n" "$?" > "$FM_HOME/hook.rc"
      wait "$old"
      printf "%s\n" "$?" > "$FM_HOME/old.rc"
    ' 2>> "$home/claude.err" &
  wait_until 150 watcher_live "$home" || fail "restart default: the original host never armed"
  old_host=$(awk -F '\t' '$1 == "host" {print $2; exit}' "$home/state/.supervision-host")
  old_watcher=$(cat "$home/state/.watch.lock/pid")
  record_orphan_pid "$home" "$old_host"
  kill -STOP "$old_host" || fail "restart default: could not pause the old host"
  FM_HOME="$home" bash -c '. "$1"; fm_wake_append check restart-default "check: restart-default queued before replacement"' _ "$ROOT/bin/fm-wake-lib.sh" \
    || fail "restart default: could not queue the wake"
  : > "$home/restart.go"
  wait_until_deadline 60 hook_exited "$home" || fail "restart default: replacement did not deliver the queued close: $(cat "$home/hook.err" 2>/dev/null)"
  assert_rewoke_main "$home" "restart default"
  assert_grep 'restart-default' "$home/state/.wake-queue" "restart default: queued wake was lost during host replacement"
  wait_until 100 bash -c '! kill -0 "$1" 2>/dev/null && ! kill -0 "$2" 2>/dev/null' _ "$old_host" "$old_watcher" \
    || fail "restart default: the predecessor host and watcher were not retired"
  wait_until 100 test -s "$home/old.rc" || fail "restart default: old hook did not finish"
  expect_code 0 "$(cat "$home/old.rc")" "restart default: superseded hook must stay silent"
  assert_no_re 'firstmate watcher wake' "$home/old.err" "restart default: old hook emitted a duplicate wake"
  stop_home_processes "$home"
  pass "host+hook: resume SessionStart replaces the default host and delivers a queued wake for main"
}

test_queue_only_resume_leaves_no_successor() {
  local home mode status
  for mode in plain host acknowledged sweep; do
    home=$(make_primary_home "queue-only-resume-$mode")
    rm -f "$home/state/demo.meta"
    case "$mode" in
      plain) : > "$home/config/supervision-host-off" ;;
      acknowledged) : > "$home/config/supervision-handoff-ack" ;;
      sweep) : > "$home/config/supervision-midturn-sweep" ;;
    esac
    FM_HOME="$home" bash -c '. "$1"; fm_wake_append check procevent:when-fixture:1 "check: when fixture fired"' _ "$ROOT/bin/fm-wake-lib.sh" \
      || fail "$mode: could not queue the terminal result"
    FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_CREW_STATE_BIN="$home/fakebin/fm-crew-state.sh" \
      PATH="$home/fakebin:$PATH" "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        printf "%s\n" "$$" >> "$FM_HOME/claude-pids"
        "$FM_HOME/bin/fm-host-mirror.sh" hook claude < "$FM_HOME/mirror-seed.0"
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh" --session-start </dev/null > "$FM_HOME/hook.out" 2> "$FM_HOME/hook.err"
        printf "%s\n" "$?" > "$FM_HOME/hook.rc"
        if [ -r "$FM_HOME/state/.watch.lock/pid" ] \
          && kill -0 "$(cat "$FM_HOME/state/.watch.lock/pid")" 2>/dev/null; then
          exit 91
        fi
        "$FM_HOME/bin/fm-wake-drain.sh" > "$FM_HOME/main-drain" 2>&1 || exit 92
        ack=$(sed -n "s/^WAKE_ACK_REQUIRED: after handling completes run bin\/fm-wake-drain.sh //p" "$FM_HOME/main-drain" | tail -1)
        [ -n "$ack" ] || exit 93
        read -r -a args <<< "$ack"
        "$FM_HOME/bin/fm-wake-drain.sh" "${args[@]}" > "$FM_HOME/main-ack" 2>&1 || exit 94
      ' 2>> "$home/claude.err"
    status=$?
    expect_code 0 "$status" "$mode: queue-only delivery must leave no watcher and allow acknowledgement: $(cat "$home/hook.err" "$home/claude.err")"
    assert_rewoke_main "$home" "$mode queue-only resume"
    assert_grep 'when fixture fired' "$home/main-drain" "$mode: the original result must reach the handling turn"
    wait_until 100 no_home_arms "$home" || fail "$mode: queue-only delivery left a detached arm"
    [ ! -e "$home/state/.supervision-host-left" ] || fail "$mode: queue-only delivery recorded a successor"
    [ ! -e "$home/state/.supervision-handoff-owner" ] || fail "$mode: queue-only delivery left a handoff owner"
    [ ! -e "$home/engine-call.1" ] || fail "$mode: queue-only delivery launched an engine turn"
    stop_home_processes "$home"
  done
  pass "host+hook: queue-only resume delivers and acknowledges once without a successor on either path"
}

test_cleanup_reaps_a_paused_predecessor() {
  local home pid
  home=$(make_primary_home restart-cleanup)
  bash -c 'trap "exit 0" TERM; printf ready > "$1/paused-ready"; while :; do sleep 0.1; done' _ "$home" &
  pid=$!
  record_orphan_pid "$home" "$pid"
  wait_until 100 test -s "$home/paused-ready" || fail "cleanup: predecessor did not start"
  kill -STOP "$pid" || fail "cleanup: predecessor could not be paused"
  wait_until 100 bash -c 'case "$(ps -o stat= -p "$1")" in *T*) exit 0 ;; *) exit 1 ;; esac' _ "$pid" \
    || fail "cleanup: predecessor never stopped"
  stop_home_processes "$home"
  wait_until 100 bash -c '! kill -0 "$1" 2>/dev/null' _ "$pid" || fail "cleanup: paused predecessor survived teardown"
  wait "$pid" || fail "cleanup: predecessor did not handle TERM"
  pass "host+hook: teardown resumes and reaps a paused predecessor"
}

test_resume_plain_arm_resurfaces_an_undelivered_close() {
  local home
  home=$(make_primary_home restart-plain-closed)
  : > "$home/config/supervision-host-off"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_CREW_STATE_BIN="$home/fakebin/fm-crew-state.sh" \
    PATH="$home/fakebin:$PATH" "$FAKE_CLAUDE" -c '
      printf "%s\n" "$$" > "$FM_HOME/state/.lock"
      printf "%s\n" "$$" >> "$FM_HOME/claude-pids"
      printf "%s\n" "{}" | "$FM_HOME/bin/fm-claude-stop-autoarm.sh" > "$FM_HOME/old.out" 2> "$FM_HOME/old.err"
      printf "%s\n" "$?" > "$FM_HOME/old.rc"
      while [ ! -e "$FM_HOME/restart.go" ]; do sleep 0.1; done
      printf "%s\n" "{}" | "$FM_HOME/bin/fm-claude-stop-autoarm.sh" --session-start > "$FM_HOME/hook.out" 2> "$FM_HOME/hook.err"
      printf "%s\n" "$?" > "$FM_HOME/hook.rc"
    ' 2>> "$home/claude.err" &
  wait_until 150 watcher_live "$home" || fail "plain resume: original watcher never armed"
  append_status "$home" 'unhandled before resume' needs-decision
  wait_until_deadline 60 test -s "$home/old.rc" || fail "plain resume: original hook never closed"
  expect_code 2 "$(cat "$home/old.rc")" "plain resume: original hook must have an undelivered rewake"
  wait_until 150 watcher_live "$home" || fail "plain resume: original hook left no handling successor"
  assert_grep 'demo.status' "$home/state/.wake-queue" "plain resume: original close was not durable"
  : > "$home/restart.go"
  wait_until_deadline 60 hook_exited "$home" || fail "plain resume: replacement attached past the unhandled close"
  assert_rewoke_main "$home" "plain resume"
  assert_grep 'check: rearm-resurface' "$home/hook.err" "plain resume: replacement did not resurface the unacknowledged close"
  assert_grep 'demo.status' "$home/state/.wake-queue" "plain resume: takeover discarded the original wake"
  stop_home_processes "$home"
  pass "host+hook: plain-arm resume resurfaces a close left behind by the old image"
}

test_cleanup_rejects_a_reused_or_identityless_pid() {
  local home pid
  home=$(make_primary_home restart-cleanup-reused)
  bash -c 'trap "exit 0" TERM; while :; do sleep 0.1; done' &
  pid=$!
  printf '%s\twrong-process-identity\n%s\n' "$pid" "$pid" > "$home/orphan-pid"
  stop_home_processes "$home"
  kill -0 "$pid" 2>/dev/null || fail "cleanup: signaled a process without a matching identity"
  [ ! -s "$home/orphan-pid" ] || fail "cleanup: did not retire stale records"
  kill -TERM "$pid"
  wait "$pid" 2>/dev/null || true
  stop_home_processes "$home"
  pass "host+hook: cleanup rejects reused and identityless pids and retires their records"
}

fm_test_run \
  test_queue_only_resume_leaves_no_successor \
  test_resume_plain_arm_resurfaces_an_undelivered_close \
  test_cleanup_rejects_a_reused_or_identityless_pid \
  test_cleanup_reaps_a_paused_predecessor \
  test_restart_takeover_keeps_a_queued_wake_on_the_default_host \
  test_main_only_close_after_handled_turn_restores_inherited_handling \
  test_main_only_close_after_handled_turn_delivers_restore_failure \
  test_returned_driver_is_caught_attended \
  test_returned_driver_is_caught_away \
  test_lost_boundary_handoff \
  test_lost_pass_through_handoff \
  test_acknowledged_handoff_at_the_turn_keeps_the_pass_through_row \
  test_handoff_retry_respects_the_receiving_pane \
  test_handoff_retry_reaches_the_receiving_herdr_pane \
  test_claude_stop_hook_restores_handoff_when_successor_closed_before_exit_to_main \
  test_claude_stop_hook_restores_handoff_when_successor_closed_mid_engine_turn \
  test_claude_stop_hook_notifies_when_closed_successor_downtime_restore_fails \
  test_claude_stop_hook_notifies_when_closed_announced_successor_downtime_restore_fails \
  test_claude_stop_hook_delivers_a_main_only_pass_through \
  test_claude_stop_hook_rewakes_main_for_an_inbox_note_after_a_handled_wake \
  test_claude_stop_hook_rewakes_a_present_captain_beside_a_quiet_record \
  test_claude_stop_hook_rewakes_main_once_for_an_outcome_that_ended_the_fleet \
  test_claude_stop_hook_runs_the_host_without_the_file_and_off_opts_out \
  test_claude_stop_hook_delivers_a_close_that_turns_main_only_at_its_turn \
  test_successor_left_at_the_turn_survives_the_hook_process_group_teardown \
  test_claude_stop_hook_notifies_when_at_turn_downtime_write_fails \
  test_successor_close_during_main_turn_is_delivered_at_the_next_turn_end \
  test_pass_through_successor_survives_the_hook_process_group_teardown \
  test_acknowledgement_between_arms_leaves_a_verified_replacement \
  test_midturn_sweep_flag_off_keeps_the_one_shot_successor \
  test_midturn_sweep_flag_keeps_checks_running_during_a_long_turn \
  test_midturn_sweep_flag_off_keeps_the_one_shot_successor_at_the_turn \
  test_midturn_sweep_flag_keeps_checks_running_after_a_close_turns_main_only \
  test_midturn_sweep_owner_stops_when_the_host_is_turned_off \
  test_next_park_takes_over_the_cycle_a_pass_through_left_for_main \
  test_a_park_stopped_mid_take_over_leaves_the_take_over_to_the_next_park \
  test_unrecorded_successor_is_stopped_rather_than_left_for_main
