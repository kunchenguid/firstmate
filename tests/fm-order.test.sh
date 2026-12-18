#!/usr/bin/env bash
# tests/fm-order.test.sh - durable captain orders (bin/fm-order.sh).
#
# Covers idempotency (a sender retry and a resend never make or run a second
# order, and concurrent acks yield exactly one reader), the two-stage ack
# (acked on read, then done or parked with an outcome), a sender retry that
# repairs a wake the first send could not append, the sender's exit-code ack
# verification (`verify`), the captain handle
# resolved at send time and a doorbell that never rings over an unproven
# composer, the restart gate read from the handoff document, standing holds
# that override older orders, the leash sweep's re-delivery cap and one-time
# escalation (a sender resend never starves it), and backward compatibility:
# a legacy inbox note still works unchanged and is never rewritten.
# The mid-restart pickup by a new captain session is covered in
# tests/fm-session-start.test.sh, where the real session start runs.
set -euo pipefail

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-order)
trap fm_test_cleanup EXIT
ORDER_BIN="$ROOT/bin/fm-order.sh"
INBOX_BIN="$ROOT/bin/fm-inbox.sh"

make_home() {
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/data" "$home/config"
  printf '%s\n' "$home"
}

run_order() {
  local home=$1
  shift
  env -u FM_ORDER_NUDGE_CMD FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" ${ORDER_ENV:+$ORDER_ENV} bash "$ORDER_BIN" "$@"
}

count_in() {  # <home> <state>
  find "$1/data/orders/$2" -maxdepth 1 -name '*.order' 2>/dev/null | wc -l | tr -d ' '
}

only_id() {  # <home> <state>
  find "$1/data/orders/$2" -maxdepth 1 -name '*.order' | sed 's#.*/##; s/\.order$//'
}

count_events() {  # <home> <event>
  awk -F '\t' -v e="$2" '$4 == e { n++ } END { print n + 0 }' "$1/data/orders/log.tsv"
}

order_wakes() {  # <home>
  if [ -f "$1/state/.wake-queue" ]; then
    grep -c 'order:' "$1/state/.wake-queue" || true
  else
    printf '0\n'
  fi
}

# A nudge stand-in that records which handle each doorbell reached.
NUDGE_LOG="$TMP_ROOT/nudges.log"
NUDGE_STUB="$TMP_ROOT/nudge-stub.sh"
cat >"$NUDGE_STUB" <<SH
#!/usr/bin/env bash
printf '%s %s\n' "\$1" "\$2" >>"$NUDGE_LOG"
SH
chmod +x "$NUDGE_STUB"

# Move every logged event <secs> into the past, so a window has elapsed.
age_log() {  # <home> <secs>
  awk -F '\t' -v OFS='\t' -v secs="$2" '{ $2 -= secs; print }' "$1/data/orders/log.tsv" >"$1/data/orders/log.tsv.new"
  mv "$1/data/orders/log.tsv.new" "$1/data/orders/log.tsv"
}

write_handle() {  # <home> <backend> <target>
  printf 'backend=%s\ntarget=%s\nat=%s\n' "$2" "$3" "$(date +%s)" >"$1/state/captain-handle"
}

# --- (a) idempotency --------------------------------------------------------

test_send_retry_and_resend_never_run_twice() {
  local home out id i acked
  home=$(make_home idempotent)
  out=$(run_order "$home" send --from shipcontent "nightly: publish the report")
  assert_contains "$out" "queued " "a first send queues the order"
  id=$(only_id "$home" pending)
  case "$id" in [0-9]*-????????) ;; *) fail "order id must be <ts>-<sha8>, got $id" ;; esac
  out=$(run_order "$home" send --from shipcontent "nightly: publish the report")
  assert_contains "$out" "replay $id" "a retry of the same open order replays its id"
  assert_equals 1 "$(count_in "$home" pending)" "a retry must not create a second order"
  out=$(run_order "$home" resend "$id")
  assert_contains "$out" "resent $id" "a resend points at the same file"
  assert_equals 1 "$(count_in "$home" pending)" "a resend must not create a second order"
  assert_equals 2 "$(order_wakes "$home")" "send and resend each append one wake"

  out=$(run_order "$home" ack "$id")
  assert_contains "$out" "acked $id" "the first ack reads the order"
  assert_contains "$out" "nightly: publish the report" "ack prints the order body"
  out=$(run_order "$home" ack "$id")
  assert_contains "$out" "skip $id acked" "an id already in acked/ is skipped"
  out=$(run_order "$home" resend "$id")
  assert_contains "$out" "already acked" "resending an acked order delivers nothing"
  out=$(run_order "$home" send --from shipcontent "nightly: publish the report")
  assert_contains "$out" "replay $id" "a late retry of an acked order replays rather than re-running"
  assert_equals 1 "$(count_events "$home" acked)" "the order is acknowledged exactly once"

  home=$(make_home concurrent-ack)
  run_order "$home" send "one order, many readers" >/dev/null
  id=$(only_id "$home" pending)
  for i in 1 2 3 4 5 6; do
    run_order "$home" ack "$id" >"$TMP_ROOT/ack.$i" 2>&1 &
  done
  wait
  acked=$(cat "$TMP_ROOT"/ack.* | grep -c "^acked $id" || true)
  assert_equals 1 "$acked" "six concurrent acks must yield exactly one reader"
  pass "(a) a retry or resend never makes or runs a second order; concurrent acks read it once"
}

# --- (b) two-stage ack -------------------------------------------------------

test_two_stage_ack_separates_receipt_from_completion() {
  local home id out
  home=$(make_home two-stage)
  run_order "$home" send --from bot "rotate the logs" >/dev/null
  id=$(only_id "$home" pending)
  assert_contains "$(run_order "$home" status "$id")" "$id pending" "an unread order reports pending"
  if run_order "$home" finish "$id" "done" "too early" >/dev/null 2>&1; then
    fail "an order cannot be finished before it is acknowledged"
  fi
  run_order "$home" ack "$id" >/dev/null
  assert_contains "$(run_order "$home" status "$id")" "$id acked" "a read order reports acked (receipt)"
  out=$(run_order "$home" finish "$id" "done" "logs rotated")
  assert_contains "$out" "done $id" "finish records completion"
  assert_contains "$(run_order "$home" status "$id")" "$id done" "a finished order reports done (completion)"
  assert_contains "$(run_order "$home" show "$id")" "logs rotated" "show carries the outcome"

  run_order "$home" send "deploy friday" >/dev/null
  id=$(only_id "$home" pending)
  run_order "$home" ack "$id" >/dev/null
  run_order "$home" finish "$id" parked "waiting on the captain's merge call" >/dev/null
  assert_contains "$(run_order "$home" status "$id")" "$id parked" "parked is a distinct completion state"
  out=$(run_order "$home" send "deploy friday")
  assert_contains "$out" "queued " "the same text after completion is a new order"
  pass "(b) acked on read, then done or parked with an outcome; senders can tell them apart"
}

# --- (c) handle resolved at send time ----------------------------------------

test_handle_is_resolved_at_send_time() {
  local home id out
  home=$(make_home handle)
  : >"$NUDGE_LOG"
  out=$(ORDER_ENV="FM_ORDER_NUDGE_CMD=$NUDGE_STUB" run_order "$home" send --from leash "check the box")
  assert_contains "$out" "nudge=none" "with no captain handle recorded the order is still saved"
  id=$(only_id "$home" pending)
  write_handle "$home" orca term_old
  ORDER_ENV="FM_ORDER_NUDGE_CMD=$NUDGE_STUB" run_order "$home" resend "$id" >/dev/null
  write_handle "$home" orca term_new
  out=$(ORDER_ENV="FM_ORDER_NUDGE_CMD=$NUDGE_STUB" run_order "$home" resend "$id")
  assert_contains "$out" "nudge=sent" "a nudge reaches the recorded handle"
  assert_equals "orca term_old
orca term_new" "$(cat "$NUDGE_LOG")" "each delivery resolves the newest handle at send time"
  out=$(FM_SUPERVISOR_TARGET=pane_7 FM_SUPERVISOR_BACKEND=tmux run_order "$home" claim-handle)
  assert_contains "$out" "handle: tmux:pane_7" "claim-handle records this session's terminal"
  : >"$NUDGE_LOG"
  ORDER_ENV="FM_ORDER_NUDGE_CMD=$NUDGE_STUB" run_order "$home" resend "$id" >/dev/null
  assert_equals "tmux pane_7" "$(cat "$NUDGE_LOG")" "the newest claim wins at the next send"
  pass "(c) one helper resolves the current captain handle at every send"
}

# The doorbell rings only into a composer proven empty. A terminal whose
# composer state cannot be proven (here a backend this host cannot read) may
# hold a draft, so the doorbell defers and the order stays durable.
test_doorbell_defers_over_an_unproven_composer() {
  local home out
  home=$(make_home unproven-composer)
  write_handle "$home" no-such-backend term_x
  out=$(run_order "$home" send --from leash "do not type over my draft")
  assert_contains "$out" "nudge=deferred" "an unproven composer defers the doorbell"
  assert_equals 1 "$(count_in "$home" pending)" "the deferred order is still saved"
  assert_equals 1 "$(order_wakes "$home")" "the deferred order still appends its wake"
  pass "(c) the doorbell never rings over a composer it cannot prove empty"
}

# --- restart gate -------------------------------------------------------------

test_restart_gate_requires_every_open_order_in_the_handoff() {
  local home rc=0 first second out doc
  home=$(make_home gate)
  run_order "$home" gate >/dev/null || fail "with no open orders the gate is clear"
  run_order "$home" send "first" >/dev/null
  first=$(only_id "$home" pending)
  out=$(run_order "$home" gate) || rc=$?
  assert_equals 3 "$rc" "an open order with no recorded handoff blocks the gate"
  assert_contains "$out" "wrote no handoff" "the gate says this session wrote no handoff"
  # A document that names the order but was not recorded by this session's
  # handoff never satisfies the gate.
  printf 'an earlier handoff that lists %s\n' "$first" >"$home/data/handoff-20261030-0900-captain-restart.md"
  rc=0
  run_order "$home" gate >/dev/null || rc=$?
  assert_equals 3 "$rc" "an unrecorded handoff document does not satisfy the gate"
  rc=0
  run_order "$home" handoff >/dev/null 2>&1 || rc=$?
  assert_equals 2 "$rc" "handoff without --doc is invalid use"

  # Any document path works, not only data/handoff-*.md.
  doc="$home/data/session-handoff.md"
  printf '# Handoff\n\nWork under way: none.\n' >"$doc"
  out=$(run_order "$home" handoff --doc "$doc")
  assert_contains "$out" "wrote 1 open order(s)" "handoff --doc reports what it wrote"
  assert_contains "$(cat "$doc")" "Work under way: none." "handoff --doc keeps the document's own text"
  assert_contains "$(cat "$doc")" "$first pending" "handoff --doc appends the open order"
  out=$(run_order "$home" gate) || fail "the gate clears once the recorded handoff lists every order"
  assert_contains "$out" "gate: clear (1 open order(s)" "the gate reports a clear verdict"

  sleep 1
  run_order "$home" send "second, after the handoff" >/dev/null
  second=$(find "$home/data/orders/pending" -name '*.order' | sed 's#.*/##; s/\.order$//' | grep -v "$first")
  rc=0
  out=$(run_order "$home" gate) || rc=$?
  assert_equals 3 "$rc" "an order that arrived after the handoff blocks the gate again"
  assert_contains "$out" "$second" "the gate names the missing order"
  assert_not_contains "$out" "$first" "the gate names only the missing order"
  run_order "$home" handoff --doc "$doc" >/dev/null
  run_order "$home" gate >/dev/null || fail "a fresh handoff --doc clears the gate again"

  mv "$doc" "$doc.moved"
  rc=0
  out=$(run_order "$home" gate) || rc=$?
  assert_equals 3 "$rc" "a recorded handoff document that is gone blocks the gate"
  assert_contains "$out" "is gone" "the gate says the recorded document is gone"
  mv "$doc.moved" "$doc"
  run_order "$home" gate >/dev/null || fail "the restored document clears the gate"

  # A new session start clears the record, so the old session's document
  # never clears the new session's gate.
  run_order "$home" claim-handle >/dev/null
  rc=0
  out=$(run_order "$home" gate) || rc=$?
  assert_equals 3 "$rc" "after a new session start the previous handoff no longer counts"
  assert_contains "$out" "wrote no handoff" "the new session has written no handoff yet"
  rc=0
  run_order "$home" gate --doc "$doc" >/dev/null 2>&1 || rc=$?
  assert_equals 2 "$rc" "gate takes no document argument"
  pass "the restart gate passes only while this session's recorded handoff lists every open order"
}

# --- holds ---------------------------------------------------------------------

test_hold_overrides_older_orders_and_travels_with_relays() {
  local home older hold newer out
  home=$(make_home holds)
  out=$(run_order "$home" holds --relay)
  assert_equals "" "$out" "with no hold in force the relay block is empty"
  assert_contains "$(run_order "$home" holds)" "no holds in force" "holds says when none is in force"
  run_order "$home" send --from council "close the stale PRs" >/dev/null
  older=$(only_id "$home" pending)
  sleep 1
  out=$(run_order "$home" send --hold --from captain "close nothing")
  assert_contains "$out" "kind=hold" "a hold is sent as kind=hold"
  hold=$(find "$home/data/orders/pending" -name '*.order' | sed 's#.*/##; s/\.order$//' | grep -v "$older")
  out=$(run_order "$home" send --from captain "close nothing")
  assert_contains "$out" "queued " "an order with a hold's text is a separate order, not a hold replay"
  newer=$(find "$home/data/orders/pending" -name '*.order' | sed 's#.*/##; s/\.order$//' | grep -v "$older" | grep -v "$hold")
  [ -n "$newer" ] && [ "$newer" != "$hold" ] || fail "an order with a hold's text must get its own id, got hold=$hold newer=$newer"
  assert_equals 3 "$(count_in "$home" pending)" "the hold and the order with its text are both kept"
  assert_contains "$(run_order "$home" send --hold "close nothing")" "replay $hold" "a hold retry replays the open hold"

  out=$(run_order "$home" ack "$older")
  assert_contains "$out" "$hold NEWER - overrides this order" "acking an older order names the newer hold over it"
  out=$(run_order "$home" ack "$newer")
  assert_contains "$out" "$hold older - still in force" "acking a newer order still lists the older hold"
  out=$(run_order "$home" pickup)
  case "$out" in
    "Holds in force"*) ;;
    *) fail "pickup must list holds first, got: $out" ;;
  esac
  assert_contains "$out" "$hold pending kind=hold" "pickup lists the hold as an open item too"
  out=$(run_order "$home" holds --relay)
  assert_contains "$out" "Standing captain holds" "the relay block opens with its heading"
  assert_contains "$out" "- hold $hold" "the relay block names the hold id"
  assert_contains "$out" "close nothing" "the relay block carries the hold text"
  assert_not_contains "$out" "close the stale PRs" "the relay block carries holds only"

  out=$(run_order "$home" ack "$hold")
  assert_contains "$out" "stays in force until lifted" "an acked hold stays in force"
  assert_contains "$(run_order "$home" holds --relay)" "$hold" "an acked hold still travels with relays"
  run_order "$home" finish "$hold" "done" "lifted by the captain" >/dev/null
  assert_equals "" "$(run_order "$home" holds --relay)" "a lifted hold no longer travels"
  assert_not_contains "$(run_order "$home" show "$older")" "$hold" "a lifted hold no longer overrides"
  pass "a hold overrides older orders, is listed first, and travels with every relay until lifted"
}

# An unreadable order store must fail the holds read: an empty answer means no
# hold is in force, and senders would relay work without its limits.
assert_holds_read_fails() {  # <home> <path> <mode> <label>
  local rc=0 before out
  before=$(stat -c %a "$2" 2>/dev/null || stat -f %Lp "$2")
  chmod "$3" "$2"
  out=$(run_order "$1" holds --relay 2>/dev/null) || rc=$?
  chmod "$before" "$2"
  [ "$rc" -ne 0 ] || fail "holds --relay must fail when $4, got rc=0 out=[$out]"
  assert_equals "" "$out" "a failed holds read prints no block when $4"
}

test_holds_read_fails_when_the_store_is_unreadable() {
  local home hold orders
  if [ "$(id -u)" = 0 ]; then
    pass "SKIP unreadable holds read: root ignores file modes"
    return 0
  fi
  home=$(make_home holds-unreadable)
  orders="$home/data/orders"
  run_order "$home" send --hold --from captain "close nothing" >/dev/null
  hold=$(only_id "$home" pending)
  assert_holds_read_fails "$home" "$orders/pending" 000 "pending has no permissions"
  assert_holds_read_fails "$home" "$orders/pending" 300 "pending cannot be listed"
  assert_holds_read_fails "$home" "$orders/pending" 600 "pending cannot be searched"
  assert_holds_read_fails "$home" "$orders/acked" 000 "acked is unreadable"
  assert_holds_read_fails "$home" "$orders" 000 "the orders directory is unreadable"
  assert_holds_read_fails "$home" "$orders/pending/$hold.order" 000 "an order file is unreadable"
  assert_contains "$(run_order "$home" holds --relay)" "- hold $hold" "a readable store relays the hold again"
  pass "holds --relay fails when an order directory or file cannot be read"
}

# Finishing an order frees its idempotency reservation only when that
# reservation still names it, so a retry of another open order never duplicates.
test_finish_frees_only_its_own_reservation() {
  local home first second
  home=$(make_home reservation)
  run_order "$home" send "same text" >/dev/null
  first=$(only_id "$home" pending)
  run_order "$home" ack "$first" >/dev/null
  run_order "$home" finish "$first" "done" "finished once" >/dev/null
  sleep 1
  run_order "$home" send "same text" >/dev/null
  second=$(only_id "$home" pending)
  [ "$second" != "$first" ] || fail "the same text after completion must be a new order"
  # Re-finishing the old order is a no-op and must not free the new reservation.
  run_order "$home" finish "$first" "done" "again" >/dev/null
  assert_contains "$(run_order "$home" send "same text")" "replay $second" \
    "a retry of the open order still replays after an old order was finished again"
  assert_equals 1 "$(count_in "$home" pending)" "no duplicate order was created"
  pass "finishing an order frees only the reservation that names it"
}

# --- (e) leash sweep cap -------------------------------------------------------

test_sweep_redelivers_twice_then_escalates_once() {
  local home id out filed="$TMP_ROOT/filed.log" stub="$TMP_ROOT/self-heal-stub.sh" i
  home=$(make_home sweep)
  cat >"$stub" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$filed"
printf 'created 99 https://example.invalid/issues/99\n'
SH
  chmod +x "$stub"
  : >"$filed"
  run_order "$home" send "stuck order" >/dev/null
  id=$(only_id "$home" pending)
  out=$(run_order "$home" sweep)
  assert_contains "$out" "nothing due" "a fresh order is not re-delivered"
  age_log "$home" 1500
  out=$(run_order "$home" sweep)
  assert_contains "$out" "nothing due" "an order pending under 30 minutes is not re-delivered"
  for i in 1 2 3 4 5; do
    age_log "$home" 1800
    FM_ORDER_SELF_HEAL_BIN="$stub" run_order "$home" sweep >/dev/null
  done
  assert_equals 2 "$(count_events "$home" redelivered)" "the sweep re-delivers at most twice"
  assert_equals 1 "$(count_events "$home" escalated)" "the sweep escalates exactly once"
  assert_equals 1 "$(wc -l <"$filed" | tr -d ' ')" "the self-heal issue is filed once"
  assert_contains "$(cat "$filed")" "--failure-class captain-order-undelivered" "the issue names the failure class"
  assert_not_contains "$(cat "$filed")" "stuck order" "the issue never carries the order body"
  out=$(run_order "$home" status "$id")
  assert_contains "$out" "redeliveries=2/2" "status shows the re-delivery count against the cap"
  assert_contains "$out" " escalated " "status shows the escalation"

  home=$(make_home sweep-fail)
  run_order "$home" send "another stuck order" >/dev/null
  for i in 1 2 3 4; do
    age_log "$home" 1800
    FM_ORDER_SELF_HEAL_BIN=/bin/false run_order "$home" sweep >/dev/null
  done
  assert_equals 1 "$(count_events "$home" escalate-failed)" "a failed escalation is recorded once and not retried"
  assert_equals 2 "$(count_events "$home" redelivered)" "a failed escalation does not reopen re-delivery"
  pass "(e) the sweep re-delivers at most twice, then escalates once and never loops"
}

# A sender's resend must not reset the leash clock: a sender that re-checks and
# resends forever would otherwise keep the sweep from ever re-delivering.
test_sender_resend_never_starves_the_sweep() {
  local home id out
  home=$(make_home starve)
  run_order "$home" send "keep resending me" >/dev/null
  id=$(only_id "$home" pending)
  age_log "$home" 7200
  run_order "$home" resend "$id" >/dev/null
  out=$(run_order "$home" sweep)
  assert_contains "$out" "redelivered $id" "a fresh sender resend does not hold back a due re-delivery"
  assert_equals 1 "$(count_events "$home" redelivered)" "the sweep re-delivered once"
  pass "(e) a sender's resend never resets the sweep's re-delivery clock"
}

# The supervision watcher runs the sweep on its own poll while an order is
# pending, so re-delivery needs no separate leash process.
test_watcher_poll_runs_the_sweep() {
  local home i=0
  home=$(make_home watcher-sweep)
  run_order "$home" send "re-deliver me from the watcher" >/dev/null
  rm -f "$home/state/.wake-queue"
  age_log "$home" 1800
  env -u FM_DATA_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE FM_HOME="$home" FM_WATCH_ONCE=1 \
    FM_HEARTBEAT=999999 FM_CHECK_INTERVAL=999999 FM_POLL=1 \
    FM_ORDER_SELF_HEAL_BIN=/bin/false bash "$ROOT/bin/fm-watch.sh" >"$home/watch.out" 2>&1 || true
  while [ "$(count_events "$home" redelivered)" -lt 1 ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  assert_equals 1 "$(count_events "$home" redelivered)" "one watcher poll re-delivers the due order"
  [ -e "$home/state/.order-sweep" ] || fail "the watcher records when it last ran the sweep"
  pass "the supervision watcher runs the order sweep while an order is pending"
}

# Two sweep runners (the watcher and an external leash) must never both read
# the same re-delivery count: only one sweep runs at a time, and a lock left by
# a dead sweep does not block the next one.
test_one_sweep_runs_at_a_time() {
  local home id lock ready holder out i=0
  home=$(make_home sweep-lock)
  run_order "$home" send "sweep me once" >/dev/null
  id=$(only_id "$home" pending)
  age_log "$home" 1800
  lock="$home/data/orders/.sweep.lock"
  ready="$home/holder.ready"
  FM_ROOT_OVERRIDE="$ROOT" STATE="$home/state" bash -c \
    '. "$1/bin/fm-wake-lib.sh"; fm_lock_try_acquire "$2" || exit 1; : >"$3"; exec sleep 60' \
    _ "$ROOT" "$lock" "$ready" &
  holder=$!
  while [ ! -e "$ready" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$ready" ] || fail "the test could not take the sweep lock"
  out=$(run_order "$home" sweep)
  assert_contains "$out" "another sweep is running" "a second sweep stands down"
  assert_equals 0 "$(count_events "$home" redelivered)" "the standing-down sweep re-delivered nothing"
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  out=$(run_order "$home" sweep)
  assert_contains "$out" "redelivered $id" "a lock left by a dead sweep does not block the next one"
  assert_equals 1 "$(count_events "$home" redelivered)" "the next sweep re-delivered once"
  [ ! -e "$lock" ] || fail "a finished sweep releases its lock"
  pass "(e) one sweep runs at a time, so two runners never exceed the re-delivery cap"
}

test_sender_retry_repairs_a_lost_wake_and_verify_reports_the_ack() {
  local home id out rc=0
  home=$(make_home verify)
  # Wake outage: the wake queue path is a directory, so the append fails and
  # the first send saves the order but cannot wake any captain session.
  mkdir -p "$home/state/.wake-queue"
  out=$(run_order "$home" send --from nightly "nightly: start the goals" 2>&1) || rc=$?
  assert_equals 3 "$rc" "a send whose wake cannot be appended exits 3"
  assert_contains "$out" "wake=FAILED" "the failed send says its wake failed"
  id=$(only_id "$home" pending)
  rmdir "$home/state/.wake-queue"
  rc=0
  out=$(run_order "$home" verify "$id") || rc=$?
  assert_equals 3 "$rc" "verify of an order no captain has read exits 3"
  assert_contains "$out" "unacked $id state=pending" "verify names the unacknowledged order"
  # The sender's idempotent retry must repair the lost wake, not report
  # success over an order no session was ever woken for.
  out=$(run_order "$home" send --from nightly "nightly: start the goals")
  assert_contains "$out" "replay $id" "a retry after a lost wake re-delivers the same order"
  assert_contains "$out" "wake=ok" "the retry appended the lost wake"
  assert_equals 1 "$(count_in "$home" pending)" "the retry created no second order"
  assert_equals 1 "$(order_wakes "$home")" "the retry appended the lost wake exactly once"
  out=$(run_order "$home" send --from nightly "nightly: start the goals")
  assert_contains "$out" "replay $id" "a retry of a delivered order is a plain replay"
  assert_equals 1 "$(order_wakes "$home")" "a delivered order's retry appends no second wake"
  rc=0
  run_order "$home" verify "$id" >/dev/null || rc=$?
  assert_equals 3 "$rc" "verify still exits 3 while the order is pending"
  run_order "$home" ack "$id" >/dev/null
  out=$(run_order "$home" verify "$id")
  assert_contains "$out" "acked $id state=acked" "verify exits 0 once a captain has read the order"
  run_order "$home" finish "$id" "done" "goals started" >/dev/null
  assert_contains "$(run_order "$home" verify "$id")" "acked $id state=done" "verify still exits 0 after completion"
  rc=0
  run_order "$home" verify "1700000000-deadbeef" >/dev/null 2>&1 || rc=$?
  assert_equals 1 "$rc" "verify of an unknown id fails"
  rc=0
  run_order "$home" verify "not-an-id" >/dev/null 2>&1 || rc=$?
  assert_equals 2 "$rc" "verify of a malformed id is invalid use"
  pass "a sender retry repairs a lost wake and verify reports the ack by exit code"
}

test_status_flags_resend_due_for_the_sender_recheck() {
  local home
  home=$(make_home recheck)
  run_order "$home" send "re-check me" >/dev/null
  assert_contains "$(run_order "$home" status)" "resend_due=no" "a fresh order is not due for a resend"
  age_log "$home" 800
  assert_contains "$(run_order "$home" status)" "resend_due=no" "an order under 15 minutes old is not due for a resend"
  age_log "$home" 100
  assert_contains "$(run_order "$home" status)" "resend_due=yes" "a pending order past the re-check window is due"
  pass "status tells a sender when its 15-minute re-check is due"
}

# --- (f) backward compatibility ------------------------------------------------

test_legacy_inbox_note_still_works() {
  local home out note_id
  home=$(make_home legacy)
  run_order "$home" send "a durable order already open" >/dev/null
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$INBOX_BIN" note "legacy: restart the nightly")
  assert_contains "$out" "queued " "a legacy inbox note is still queued"
  assert_contains "$out" "firstmate will pick this up at its next check." "a legacy note keeps its announcement"
  note_id=$(printf '%s\n' "$out" | sed -n 's/^queued //p')
  grep -q "inbox:$note_id" "$home/state/.wake-queue" || fail "a legacy note still appends its own wake"
  [ -f "$home/state/inbox/$note_id.note" ] || fail "a legacy note still writes its record"
  assert_contains "$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$INBOX_BIN" list)" "legacy: restart the nightly" "the legacy note is listed"
  assert_equals 1 "$(count_in "$home" pending)" "a legacy note never becomes or alters a durable order"
  assert_equals 0 "$(count_in "$home" acked)" "a legacy note acknowledges nothing"
  run_order "$home" gate >/dev/null 2>&1 && fail "the durable order still gates a restart"
  assert_not_contains "$(run_order "$home" pickup)" "legacy: restart the nightly" "pickup lists durable orders only"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$INBOX_BIN" drain --ack "$note_id" >/dev/null \
    || fail "a legacy note is still acknowledged through fm-inbox"
  assert_not_contains "$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$INBOX_BIN" list)" "legacy: restart the nightly" "an acknowledged legacy note leaves the list"
  pass "(f) a legacy inbox note works unchanged beside durable orders"
}

# covers checks a named document, the one the fresh-start launcher hashes,
# rather than this session's recorded handoff, and writes nothing.
test_covers_checks_the_named_handoff_document() {
  local home rc=0 first second out doc
  home=$(make_home covers)
  doc="$home/data/handoff-launch.md"
  printf '# Handoff\n' >"$doc"
  cp "$doc" "$TMP_ROOT/covers-doc.md"
  out=$(run_order "$home" covers --doc "$doc") || fail "with no open orders any readable handoff is covered"
  assert_contains "$out" "covers: clear (0 open order(s)" "covers reports a clear verdict with no orders"
  run_order "$home" send "first" >/dev/null
  first=$(only_id "$home" pending)
  run_order "$home" send "second" >/dev/null
  second=$(find "$home/data/orders/pending" -name '*.order' | sed 's#.*/##; s/\.order$//' | grep -v "$first")
  run_order "$home" ack "$second" >/dev/null
  out=$(run_order "$home" covers --doc "$doc") || rc=$?
  assert_equals 3 "$rc" "a handoff that omits open orders is blocked"
  assert_contains "$out" "$first" "covers names the missing pending order"
  assert_contains "$out" "$second" "covers names the missing acked order"
  assert_contains "$out" "bin/fm-order.sh handoff --doc $doc" "covers names the command that repairs the handoff"
  printf 'lists %s only\n' "$first" >>"$doc"
  rc=0
  out=$(run_order "$home" covers --doc "$doc") || rc=$?
  assert_equals 3 "$rc" "a handoff that lists only some open orders is blocked"
  assert_contains "$out" "$second" "covers names the order still missing"
  assert_not_contains "$out" "$first" "covers does not name the order the handoff lists"
  # Another document that lists every order, even this session's recorded
  # handoff, never covers the named document.
  run_order "$home" handoff --doc "$home/data/other.md" >/dev/null
  rc=0
  run_order "$home" covers --doc "$doc" >/dev/null || rc=$?
  assert_equals 3 "$rc" "the recorded handoff does not stand in for the named document"
  rm -f "$home/state/.order-handoff"
  printf 'and %s\n' "$second" >>"$doc"
  out=$(run_order "$home" covers --doc "$doc") || fail "a handoff that lists every open order is covered"
  assert_contains "$out" "covers: clear (2 open order(s)" "covers counts every open order"
  [ ! -e "$home/state/.order-handoff" ] || fail "covers must not record a handoff"
  run_order "$home" finish "$second" "done" finished >/dev/null
  run_order "$home" covers --doc "$doc" >/dev/null || fail "a finished order no longer needs listing"

  rc=0
  run_order "$home" covers --doc "$home/data/absent.md" >/dev/null 2>&1 || rc=$?
  assert_equals 1 "$rc" "an unreadable handoff cannot be verified"
  if [ "$(id -u)" != 0 ]; then
    chmod 000 "$home/data/orders/pending"
    rc=0
    run_order "$home" covers --doc "$doc" >/dev/null 2>&1 || rc=$?
    chmod 755 "$home/data/orders/pending"
    assert_equals 1 "$rc" "an unreadable order store cannot be verified"
    # An unsearchable data directory hides the whole store, which must not
    # read as a store with no orders.
    chmod 000 "$home/data"
    rc=0
    run_order "$home" covers --doc "$TMP_ROOT/covers-doc.md" >/dev/null 2>&1 || rc=$?
    chmod 755 "$home/data"
    assert_equals 1 "$rc" "an unsearchable data directory cannot be verified"
  fi
  rc=0
  FM_DATA_OVERRIDE=/dev/null FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    bash "$ORDER_BIN" covers --doc "$doc" >/dev/null 2>&1 || rc=$?
  assert_equals 1 "$rc" "a data path that is not a directory cannot be verified"
  rc=0
  out=$(FM_DATA_OVERRIDE="$home/no-data-yet" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    bash "$ORDER_BIN" covers --doc "$doc" 2>&1) || rc=$?
  assert_equals 0 "$rc" "a provably absent order store holds no orders: $out"
  for args in "" "--doc" "$doc" "--doc $doc extra"; do
    rc=0
    # shellcheck disable=SC2086 # Each case is a word list.
    run_order "$home" covers $args >/dev/null 2>&1 || rc=$?
    assert_equals 2 "$rc" "covers $args is invalid use"
  done
  pass "covers verifies that a named handoff lists every open order and writes nothing"
}

test_invalid_use() {
  local home rc=0
  home=$(make_home invalid)
  run_order "$home" send "   " >/dev/null 2>&1 || rc=$?
  assert_equals 2 "$rc" "an empty order is invalid use"
  rc=0
  run_order "$home" ack "not-an-id" >/dev/null 2>&1 || rc=$?
  assert_equals 2 "$rc" "a malformed id is invalid use"
  rc=0
  run_order "$home" ack "1700000000-deadbeef" >/dev/null 2>&1 || rc=$?
  assert_equals 1 "$rc" "an unknown id fails"
  pass "invalid use and unknown ids are refused"
}

make_order_board_stub() {  # <stub> <log> <store>
  cat > "$1" <<'SH'
#!/usr/bin/env bash
set -eu
if [ -n "${BOARD_STUB_LOG:-}" ]; then
  printf '%s\n' "$*" >> "$BOARD_STUB_LOG"
fi
[ "${1:-}" = board ] && shift
cmd=${1:-}; [ $# -gt 0 ] && shift
python3 - "$cmd" "$@" <<'PY'
import json, os, sys
store = os.environ.get("BOARD_STUB_STORE", "")
cmd = sys.argv[1]
args = sys.argv[2:]
def load():
    if not store or not os.path.exists(store):
        return {"next_id": 1, "idem": {}, "messages": {}}
    return json.load(open(store, encoding="utf-8"))
def save(data):
    json.dump(data, open(store, "w"))
def take_flag(flag):
    global args
    i = 0
    while i < len(args):
        if args[i] == flag and i + 1 < len(args):
            val = args[i + 1]
            args = args[:i] + args[i + 2:]
            return val
        i += 1
    return None
def take_labels():
    global args
    labels = {}
    i = 0
    while i < len(args):
        if args[i] == "--label" and i + 1 < len(args):
            raw = args[i + 1]
            if "=" in raw:
                k, v = raw.split("=", 1)
                labels[k] = v
            args = args[:i] + args[i + 2:]
            continue
        i += 1
    return labels
labels = take_labels()
i = 0
while i < len(args):
    if args[i] in ("--url", "--as", "--after", "--limit", "--before", "--if-revision", "--file", "--idempotency-key") and i + 1 < len(args):
        args = args[:i] + args[i + 2:]
        continue
    if args[i] in ("--json",):
        args = args[:i] + args[i + 1:]
        continue
    i += 1
if cmd == "read":
    data = load()
    print(json.dumps({"threads": [{"message": {"id": m["id"], "text": m["text"], "revision": m.get("revision", 1), "labels": m.get("labels") or {}}, "replies": 0} for m in data.get("messages", {}).values()], "cursor": 0, "older": None}))
    sys.exit(0)
if cmd == "post":
    data = load()
    mid = str(data["next_id"]); data["next_id"] += 1
    data["messages"][mid] = {"id": mid, "text": "", "revision": 1, "channel": "fm/dispatch", "replies": [], "labels": labels}
    save(data)
    print(json.dumps({"id": mid}))
    sys.exit(0)
if cmd in ("edit", "reply", "label"):
    print(json.dumps({"id": "1"}))
    sys.exit(0)
sys.stderr.write("stub: unknown %s\n" % cmd)
sys.exit(1)
PY
SH
  chmod +x "$1"
  : > "$2"
}

order_store_has_dispatch() {  # <store> <dispatch_id>
  python3 -c '
import json, sys
store, want = sys.argv[1], sys.argv[2]
d = json.load(open(store))
for m in d.get("messages", {}).values():
    if (m.get("labels") or {}).get("dispatch_id") == want:
        sys.exit(0)
sys.exit(1)
' "$1" "$2"
}

test_order_send_without_dispatch_record_on_does_not_call_the_board() {
  local home stub log store out
  home=$(make_home order-board-off)
  printf '{"v":1,"scope_id":"11111111-1111-4111-8111-111111111111","host_digest":null,"created_at":1}\n' \
    > "$home/state/producer-identity.json"
  printf 'url=http://127.0.0.1:9/api/board\nprofile=tester\n' > "$home/config/board"
  chmod 600 "$home/config/board"
  log="$home/board.log"
  store="$home/board-store.json"
  stub="$home/fake-board"
  make_order_board_stub "$stub" "$log" "$store"
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_STORE="$store" BOARD_STUB_LOG="$log" \
    run_order "$home" send --from bot "nightly: publish the report")
  case "$out" in *'queued '*) ;; *) fail "send without dispatch-record=on must still queue: $out" ;; esac
  [ ! -s "$log" ] || fail "absent dispatch-record=on still invoked the board: $(cat "$log")"
  pass "an order send with config/board but no dispatch-record=on does not call the board"
}

test_order_send_with_dispatch_record_on_writes_a_board_record() {
  local home stub log store out id
  home=$(make_home order-board-on)
  printf '{"v":1,"scope_id":"11111111-1111-4111-8111-111111111111","host_digest":null,"created_at":1}\n' \
    > "$home/state/producer-identity.json"
  printf 'url=http://127.0.0.1:9/api/board\nprofile=tester\ndispatch-record=on\n' > "$home/config/board"
  chmod 600 "$home/config/board"
  log="$home/board.log"
  store="$home/board-store.json"
  stub="$home/fake-board"
  make_order_board_stub "$stub" "$log" "$store"
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_STORE="$store" BOARD_STUB_LOG="$log" \
    run_order "$home" send --from bot "nightly: publish the report")
  case "$out" in *'queued '*) ;; *) fail "send with dispatch-record=on must queue: $out" ;; esac
  id=$(printf '%s\n' "$out" | sed -n 's/^queued //p')
  [ -n "$id" ] || fail "send did not print a queued id: $out"
  order_store_has_dispatch "$store" "$id" \
    || fail "stub store has no record with dispatch_id=$id: $(cat "$store")"
  pass "an order send with dispatch-record=on writes a board record"
}

test_order_send_writes_a_board_record_when_wake_append_fails() {
  local home stub log store out rc=0 id
  home=$(make_home order-board-wake-fail)
  printf '{"v":1,"scope_id":"11111111-1111-4111-8111-111111111111","host_digest":null,"created_at":1}\n' \
    > "$home/state/producer-identity.json"
  printf 'url=http://127.0.0.1:9/api/board\nprofile=tester\ndispatch-record=on\n' > "$home/config/board"
  chmod 600 "$home/config/board"
  log="$home/board.log"
  store="$home/board-store.json"
  stub="$home/fake-board"
  make_order_board_stub "$stub" "$log" "$store"
  mkdir -p "$home/state/.wake-queue"
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_STORE="$store" BOARD_STUB_LOG="$log" \
    run_order "$home" send --from bot "nightly: publish the report" 2>&1) || rc=$?
  assert_equals 3 "$rc" "a send whose wake cannot be appended still exits 3"
  id=$(printf '%s\n' "$out" | sed -n 's/^queued //p')
  [ -n "$id" ] || fail "exit 3 send did not print a queued id: $out"
  order_store_has_dispatch "$store" "$id" \
    || fail "exit 3 skipped the board record for $id: $(cat "$store")"
  pass "an order send that exits 3 still writes a board record"
}

test_concurrent_finish_is_serialized_with_no_orphan_outcome() {
  local home id i winner_count=0 already_count=0 winner_state="" loser_state="" rc
  local pids=()
  home=$(make_home concurrent-finish)
  run_order "$home" send "race finish me" >/dev/null
  id=$(only_id "$home" pending)
  run_order "$home" ack "$id" >/dev/null
  for i in 1 2 3; do
    (
      rc=0
      run_order "$home" finish "$id" "done" "done-by-$i" >"$TMP_ROOT/fin-done.$i.out" 2>&1 || rc=$?
      printf '%s\n' "$rc" >"$TMP_ROOT/fin-done.$i.rc"
    ) &
    pids+=("$!")
    (
      rc=0
      run_order "$home" finish "$id" "parked" "parked-by-$i" >"$TMP_ROOT/fin-parked.$i.out" 2>&1 || rc=$?
      printf '%s\n' "$rc" >"$TMP_ROOT/fin-parked.$i.rc"
    ) &
    pids+=("$!")
  done
  for i in "${pids[@]}"; do wait "$i"; done
  for f in "$TMP_ROOT"/fin-*.rc; do
    assert_equals 0 "$(cat "$f")" "every concurrent finish exits 0 ($f: $(cat "${f%.rc}.out"))"
  done
  for f in "$TMP_ROOT"/fin-*.out; do
    out=$(cat "$f")
    case "$out" in
      "done $id") winner_count=$((winner_count + 1)); winner_state="done" ;;
      "parked $id") winner_count=$((winner_count + 1)); winner_state="parked" ;;
      "already done $id"|"already parked $id") already_count=$((already_count + 1)) ;;
      *) fail "unexpected concurrent finish output in $f: $out" ;;
    esac
  done
  assert_equals 1 "$winner_count" "exactly one concurrent finish wins"
  assert_equals 5 "$already_count" "all losing concurrent finishes report already finished"
  if [ "$winner_state" = "done" ]; then loser_state="parked"; else loser_state="done"; fi
  assert_present "$home/data/orders/$winner_state/$id.order" "winner directory holds the finished order"
  assert_present "$home/data/orders/$winner_state/$id.outcome" "winner directory holds the outcome"
  assert_absent "$home/data/orders/$loser_state/$id.order" "loser directory has no order file"
  assert_absent "$home/data/orders/$loser_state/$id.outcome" "loser directory has no orphan outcome file"
  assert_equals 1 "$(( $(count_events "$home" "done") + $(count_events "$home" "parked") ))" \
    "exactly one completion event is logged"
  assert_absent "$home/data/orders/.finish-$id.lock" "finish lock is released"
  pass "concurrent finish is serialized and leaves no orphan outcome"
}

test_corrupt_order_kind_fails_closed() {
  local home id file rc out
  home=$(make_home corrupt-kind)
  run_order "$home" send --hold --from operator "do not silently downgrade me" >/dev/null
  id=$(only_id "$home" pending)
  file="$home/data/orders/pending/$id.order"
  sed 's/^kind=hold$/kind=HOLD/' "$file" >"$file.tmp" && mv "$file.tmp" "$file"
  for sub in "holds --relay" "holds" "pickup" "status $id" "ack $id"; do
    rc=0
    # shellcheck disable=SC2086 # Each case is a word list.
    out=$(run_order "$home" $sub 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "$sub must fail closed on corrupt kind=HOLD (got rc=0 out=$out)"
    assert_contains "$out" "invalid kind" "$sub names the invalid kind"
  done
  # Missing kind header must also fail closed, even on an acked order before finish.
  sed '/^kind=/d' "$file" >"$file.tmp" && mv "$file.tmp" "$home/data/orders/acked/$id.order"
  rm -f "$file"
  rc=0
  out=$(run_order "$home" finish "$id" "done" "attempt" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "finish must fail closed when kind header is missing (got rc=0 out=$out)"
  assert_contains "$out" "invalid kind" "finish names the missing/invalid kind"
  assert_present "$home/data/orders/acked/$id.order" "failed finish leaves acked order untouched"
  assert_absent "$home/data/orders/done/$id.outcome" "failed finish writes no outcome"

  # sweep and wake-repair send must also fail closed when deliver() sees corrupt kind=.
  home=$(make_home corrupt-deliver)
  mkdir -p "$home/state/.wake-queue"
  rc=0
  run_order "$home" send --from operator "deliver fail closed" >/dev/null 2>&1 || rc=$?
  assert_equals 3 "$rc" "initial send exits 3 while wake queue is blocked"
  rmdir "$home/state/.wake-queue"
  id=$(only_id "$home" pending)
  file="$home/data/orders/pending/$id.order"
  sed 's/^kind=order$/kind=corrupt/' "$file" >"$file.tmp" && mv "$file.tmp" "$file"
  rc=0
  out=$(run_order "$home" send --from operator "deliver fail closed" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "wake-repair send must fail closed on corrupt kind (got rc=0 out=$out)"
  assert_contains "$out" "invalid kind" "wake-repair send names the invalid kind"
  assert_equals 0 "$(order_wakes "$home")" "failed wake-repair send appends no wake"
  assert_equals 0 "$(count_events "$home" resent)" "failed wake-repair send logs no resent event"
  age_log "$home" 3600
  rc=0
  out=$(run_order "$home" sweep 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "sweep must fail closed on corrupt kind (got rc=0 out=$out)"
  assert_contains "$out" "invalid kind" "sweep names the invalid kind"
  assert_equals 0 "$(order_wakes "$home")" "failed sweep appends no wake"
  assert_equals 0 "$(count_events "$home" redelivered)" "failed sweep logs no redelivered event"
  assert_absent "$home/data/orders/.sweep.lock" "failed sweep releases its lock"
  pass "corrupt or missing order kind fails closed everywhere"
}

test_duplicate_order_state_directories_fail_closed() {
  local home id rc out
  home=$(make_home dup-state)
  run_order "$home" send --hold --from operator "must exist in only one state" >/dev/null
  id=$(only_id "$home" pending)
  cp "$home/data/orders/pending/$id.order" "$home/data/orders/acked/$id.order"
  for sub in "status $id" "status" "show $id" "verify $id" "resend $id" "ack $id" "pickup" "holds" "holds --relay"; do
    rc=0
    # shellcheck disable=SC2086 # Each case is a word list.
    out=$(run_order "$home" $sub 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "$sub must fail closed on duplicate pending+acked dirs (got rc=0 out=$out)"
    assert_contains "$out" "multiple states" "$sub reports the duplicate state dirs"
  done
  rc=0
  out=$(run_order "$home" finish "$id" "done" "nope" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "finish must fail closed on duplicate state dirs (got rc=0 out=$out)"
  assert_contains "$out" "multiple states" "finish reports the duplicate state dirs"
  assert_absent "$home/data/orders/done/$id.outcome" "failed finish on duplicate state writes no outcome"
  # Open + terminal duplicate (acked + done) must also fail closed on open scans and holds.
  rm -f "$home/data/orders/pending/$id.order"
  cp "$home/data/orders/acked/$id.order" "$home/data/orders/done/$id.order"
  for sub in "status" "pickup" "holds" "holds --relay" "sweep"; do
    rc=0
    # shellcheck disable=SC2086 # Each case is a word list.
    out=$(run_order "$home" $sub 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "$sub must fail closed on duplicate acked+done dirs (got rc=0 out=$out)"
    assert_contains "$out" "multiple states" "$sub reports duplicate acked+done dirs"
  done
  pass "duplicate state directories fail closed instead of silently masking state"
}

test_bug_c_acked_order_lease_expiry_and_sweep_recovery() {
  local home id out rc=0 body_line='ack_owner=literal-body-line'
  home=$(make_home bug-c-lease)
  : >"$NUDGE_LOG"
  write_handle "$home" orca term_pred
  printf '42424\n' >"$home/state/.lock"
  printf 'pred-session-1\nanchor_pid=42424\nbackend=orca\nterminal=term_pred\n' >"$home/state/.lock-session"

  # Step 1 (OrderSend): send order with a body line that mimics an ack header.
  FM_ORDER_NOW_EPOCH=1700000000 ORDER_ENV="FM_ORDER_NUDGE_CMD=$NUDGE_STUB" \
    run_order "$home" send --from scheduler -- "$(printf 'run migration\n--\n%s' "$body_line")" >/dev/null
  id=$(only_id "$home" pending)

  # Step 2 (OrderAckByPred): predecessor acks with bounded lease.
  out=$(FM_ORDER_NOW_EPOCH=1700000000 run_order "$home" ack --lease-secs 600 "$id")
  assert_contains "$out" "acked $id" "predecessor acks the order"
  assert_contains "$out" "ack_owner=session:pred-session-1" "ack reports recorded session owner"
  assert_contains "$out" "ack_lease_secs=600" "ack reports recorded lease duration"
  assert_contains "$(run_order "$home" show "$id")" "ack_owner=session:pred-session-1" "show displays ack_owner"
  assert_contains "$(run_order "$home" show "$id")" "ack_at=1700000000" "show displays ack_at"
  assert_contains "$(run_order "$home" show "$id")" "ack_lease_secs=600" "show displays ack_lease_secs"
  bash "$ROOT/bin/fm-state-verify.sh" --home "$home" >/dev/null \
    || fail "state-verify must pass after leased ack"

  # Step 3 (Active / non-expired window): verify exits 0 with exact ledger-compatible output and sweep must NOT escalate.
  out=$(FM_ORDER_NOW_EPOCH=1700000300 run_order "$home" verify "$id")
  assert_equals "acked $id state=acked" "$out" "verify exits 0 with exact state=acked line while ack lease is fresh"
  out=$(FM_ORDER_NOW_EPOCH=1700000300 run_order "$home" status "$id")
  assert_contains "$out" "ack_owner=session:pred-session-1" "status reports ack_owner"
  assert_contains "$out" "ack_lease=fresh" "status reports fresh lease"
  # Backward clock skew (now < ack_at) must remain fresh and never falsely expire.
  out=$(FM_ORDER_NOW_EPOCH=1699999900 run_order "$home" status "$id")
  assert_contains "$out" "ack_lease=fresh" "backward clock skew remains fresh"
  out=$(FM_ORDER_NOW_EPOCH=1700000300 ORDER_ENV="FM_ORDER_NUDGE_CMD=$NUDGE_STUB" run_order "$home" sweep)
  assert_contains "$out" "nothing due" "sweep must not falsely escalate an active non-expired acked order"
  assert_equals 1 "$(count_in "$home" acked)" "active order stays in acked/"
  assert_equals 0 "$(count_in "$home" pending)" "active order is not moved to pending/"

  # Step 4 (OrderStall): predecessor stays idle past lease expiry while still holding state/.lock.
  rc=0
  out=$(FM_ORDER_NOW_EPOCH=1700000600 run_order "$home" verify "$id") || rc=$?
  assert_equals 4 "$rc" "verify exits 4 once ack lease expires"
  assert_contains "$out" "stalled $id state=acked" "verify reports stalled acked order"
  assert_contains "$out" "ack_lease=expired" "verify reports expired ack lease"
  out=$(FM_ORDER_NOW_EPOCH=1700000600 run_order "$home" status "$id")
  assert_contains "$out" "ack_lease=expired" "status flags expired ack lease"

  # Step 5 (OrderSweepWhileStalled): sweep recovers stalled acked order back to pending/.
  write_handle "$home" orca term_succ
  out=$(FM_ORDER_NOW_EPOCH=1700000600 ORDER_ENV="FM_ORDER_NUDGE_CMD=$NUDGE_STUB" run_order "$home" sweep)
  assert_contains "$out" "requeued $id" "sweep recovers expired acked order instead of skipping it"
  assert_contains "$out" "prev_owner=session:pred-session-1" "sweep reports previous owner on requeue"
  assert_equals 1 "$(count_in "$home" pending)" "requeued order lives in pending/"
  assert_equals 0 "$(count_in "$home" acked)" "requeued order is removed from acked/ with zero duplicate state"
  assert_equals 1 "$(count_events "$home" redelivered)" "requeue logs redelivered event"
  assert_equals 2 "$(order_wakes "$home")" "requeue appends a recovery wake"
  assert_contains "$(cat "$NUDGE_LOG")" "orca term_succ" "requeue nudges the newest handle"
  assert_contains "$(run_order "$home" show "$id")" "$body_line" "requeue preserves body lines verbatim"
  assert_not_contains "$(sed -n '/^--$/q;p' "$home/data/orders/pending/$id.order")" "ack_owner=" \
    "requeued pending order strips stale ack_owner header"
  bash "$ROOT/bin/fm-state-verify.sh" --home "$home" >/dev/null \
    || fail "state-verify must pass after sweep requeue"

  # Step 6 (Recovery & completion): successor picks up, acks with new owner, and finishes.
  printf '53535\n' >"$home/state/.lock"
  printf 'succ-session-2\nanchor_pid=53535\nbackend=orca\nterminal=term_succ\n' >"$home/state/.lock-session"
  assert_contains "$(FM_ORDER_NOW_EPOCH=1700000610 run_order "$home" pickup)" "$id pending" \
    "pickup lists requeued order as pending"
  out=$(FM_ORDER_NOW_EPOCH=1700000610 run_order "$home" ack --lease-secs 600 "$id")
  assert_contains "$out" "acked $id" "successor acks the requeued order"
  assert_contains "$out" "ack_owner=session:succ-session-2" "successor records its own owner on re-ack"
  assert_contains "$(FM_ORDER_NOW_EPOCH=1700000620 run_order "$home" verify "$id")" "acked $id state=acked" \
    "verify passes again under successor's fresh lease"
  run_order "$home" finish "$id" "done" "recovered by successor" >/dev/null
  assert_contains "$(FM_ORDER_NOW_EPOCH=1700000630 run_order "$home" verify "$id")" "acked $id state=done" \
    "verify exits 0 after completion"
  out=$(FM_ORDER_NOW_EPOCH=1700010000 run_order "$home" sweep)
  assert_contains "$out" "nothing due" "completed order never regresses on later sweeps"
  bash "$ROOT/bin/fm-state-verify.sh" --home "$home" >/dev/null \
    || fail "state-verify must pass after recovery completion"
  pass "bug_c: owner-leased ack expires cleanly, sweep requeues stalled orders, and successor finishes"
}

test_acked_order_lease_backward_compat_and_edge_cases() {
  local home id hold file out rc=0 filed="$TMP_ROOT/bugc-filed.log" stub="$TMP_ROOT/bugc-self-heal.sh" i
  home=$(make_home bug-c-compat)

  # 1. Legacy acked/ file without ack_* headers remains backward-compatible and never falsely escalated.
  FM_ORDER_NOW_EPOCH=1700000000 run_order "$home" send --from legacy "legacy order before leases" >/dev/null
  id=$(only_id "$home" pending)
  mv "$home/data/orders/pending/$id.order" "$home/data/orders/acked/$id.order"
  out=$(FM_ORDER_NOW_EPOCH=1700099999 run_order "$home" verify "$id")
  assert_contains "$out" "acked $id state=acked" "legacy acked order without lease headers passes verify"
  out=$(FM_ORDER_NOW_EPOCH=1700099999 run_order "$home" sweep)
  assert_contains "$out" "nothing due" "sweep does not falsely escalate legacy acked order"
  assert_equals 1 "$(count_in "$home" acked)" "legacy acked order stays in acked/"
  run_order "$home" finish "$id" "done" "legacy done" >/dev/null

  # 2. Explicit --owner flag, FM_ORDER_ACK_LEASE_SECS, and invalid CLI flags (including empty values).
  FM_ORDER_NOW_EPOCH=1700001000 run_order "$home" send --from bot "explicit owner test" >/dev/null
  id=$(only_id "$home" pending)
  rc=0
  run_order "$home" ack --lease-secs 0 "$id" >/dev/null 2>&1 || rc=$?
  assert_equals 2 "$rc" "ack --lease-secs 0 is invalid use"
  rc=0
  run_order "$home" ack --lease-secs "" "$id" >/dev/null 2>&1 || rc=$?
  assert_equals 2 "$rc" "ack --lease-secs '' is invalid use"
  rc=0
  run_order "$home" ack --lease-secs abc "$id" >/dev/null 2>&1 || rc=$?
  assert_equals 2 "$rc" "ack --lease-secs abc is invalid use"
  rc=0
  run_order "$home" ack --owner "" "$id" >/dev/null 2>&1 || rc=$?
  assert_equals 2 "$rc" "ack --owner '' is invalid use"
  rc=0
  run_order "$home" ack --owner "bad owner" "$id" >/dev/null 2>&1 || rc=$?
  assert_equals 2 "$rc" "ack --owner with whitespace is invalid use"
  rc=0
  FM_ORDER_ACK_LEASE_SECS=0 run_order "$home" ack "$id" >/dev/null 2>&1 || rc=$?
  assert_equals 2 "$rc" "FM_ORDER_ACK_LEASE_SECS=0 is invalid use"
  out=$(FM_ORDER_NOW_EPOCH=1700001000 FM_ORDER_ACK_LEASE_SECS=240 run_order "$home" ack --owner worker:alpha "$id")
  assert_contains "$out" "ack_owner=worker:alpha" "explicit --owner overrides fallback"
  assert_contains "$out" "ack_lease_secs=240" "FM_ORDER_ACK_LEASE_SECS sets default lease duration"

  # 3. Corrupt ack lease headers (non-numeric, leading-zero octal, partial) fail closed across verify, status, and sweep.
  file="$home/data/orders/acked/$id.order"
  for bad_at in corrupt 08 01700000000; do
    sed "s/^ack_at=.*/ack_at=$bad_at/" "$file" >"$file.tmp" && mv "$file.tmp" "$file"
    for sub in "verify $id" "status $id" "sweep"; do
      rc=0
      # shellcheck disable=SC2086 # Each case is a word list.
      out=$(FM_ORDER_NOW_EPOCH=1700002000 run_order "$home" $sub 2>&1) || rc=$?
      [ "$rc" -ne 0 ] || fail "$sub must fail closed on ack_at=$bad_at (got rc=0 out=$out)"
      assert_contains "$out" "invalid ack" "$sub reports corrupt ack_at=$bad_at"
    done
  done
  # Partial lease header (ack_at present without ack_lease_secs) must fail closed.
  sed 's/^ack_at=.*/ack_at=1700001000/; /^ack_lease_secs=/d' "$file" >"$file.tmp" && mv "$file.tmp" "$file"
  rc=0
  out=$(FM_ORDER_NOW_EPOCH=1700002000 run_order "$home" verify "$id" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "verify must fail closed on partial lease header (got rc=0 out=$out)"
  assert_contains "$out" "invalid ack_lease_secs" "verify reports missing ack_lease_secs when ack_at is present"
  rm -f "$file"

  # 3b. Symlinked order files and symlinked destination paths fail closed before read or move.
  local ext_dir="$TMP_ROOT/ext-target"
  mkdir -p "$ext_dir"
  FM_ORDER_NOW_EPOCH=1700001500 run_order "$home" send --from bot "symlink safety test" >/dev/null
  id=$(only_id "$home" pending)
  ln -s "$ext_dir" "$home/data/orders/acked/$id.order"
  rc=0
  out=$(FM_ORDER_NOW_EPOCH=1700001500 run_order "$home" ack --lease-secs 60 "$id" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "ack must refuse symlinked destination path (got rc=0 out=$out)"
  assert_contains "$out" "symlink" "ack reports symlinked destination refusal"
  assert_present "$home/data/orders/pending/$id.order" "failed ack leaves pending order in place"
  assert_absent "$ext_dir/$id.order" "failed ack does not move order into external target"
  rm -f "$home/data/orders/acked/$id.order"
  FM_ORDER_NOW_EPOCH=1700001500 run_order "$home" ack --lease-secs 60 "$id" >/dev/null
  ln -s "$ext_dir" "$home/data/orders/pending/$id.order"
  rc=0
  out=$(FM_ORDER_NOW_EPOCH=1700001600 run_order "$home" sweep 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "sweep must refuse symlinked pending destination path (got rc=0 out=$out)"
  assert_contains "$out" "symlink" "sweep reports symlinked pending destination refusal"
  assert_present "$home/data/orders/acked/$id.order" "failed requeue preserves acked order"
  rm -f "$home/data/orders/pending/$id.order"
  mv "$home/data/orders/acked/$id.order" "$ext_dir/$id.order"
  ln -s "$ext_dir/$id.order" "$home/data/orders/acked/$id.order"
  for sub in "verify $id" "status $id" "sweep"; do
    rc=0
    # shellcheck disable=SC2086 # Each case is a word list.
    out=$(FM_ORDER_NOW_EPOCH=1700001600 run_order "$home" $sub 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "$sub must refuse symlinked acked order file (got rc=0 out=$out)"
    assert_contains "$out" "symlink" "$sub reports symlink refusal"
  done
  rm -f "$home/data/orders/acked/$id.order" "$ext_dir/$id.order"

  # 3c. Owner fallback tiers: pid:<lock>, handle:<backend>:<target>, and unrecorded.
  local tier_home
  tier_home=$(make_home bug-c-owner-tiers)
  printf '77777\n' >"$tier_home/state/.lock"
  FM_ORDER_NOW_EPOCH=1700001700 run_order "$tier_home" send --from bot "pid tier" >/dev/null
  id=$(only_id "$tier_home" pending)
  out=$(FM_ORDER_NOW_EPOCH=1700001700 run_order "$tier_home" ack "$id")
  assert_contains "$out" "ack_owner=pid:77777" "lock pid fallback populates ack_owner"
  rm -f "$tier_home/state/.lock"
  write_handle "$tier_home" orca term_fb
  FM_ORDER_NOW_EPOCH=1700001701 run_order "$tier_home" send --from bot "handle tier" >/dev/null
  id=$(only_id "$tier_home" pending)
  out=$(FM_ORDER_NOW_EPOCH=1700001701 run_order "$tier_home" ack "$id")
  assert_contains "$out" "ack_owner=handle:orca:term_fb" "handle fallback populates ack_owner"
  local tier_unrec
  tier_unrec=$(make_home bug-c-owner-unrecorded)
  FM_ORDER_NOW_EPOCH=1700001702 run_order "$tier_unrec" send --from bot "unrecorded tier" >/dev/null
  id=$(only_id "$tier_unrec" pending)
  out=$(FM_ORDER_NOW_EPOCH=1700001702 run_order "$tier_unrec" ack "$id")
  assert_contains "$out" "ack_owner=unrecorded" "unrecorded fallback populates deterministic ack_owner"

  # 4. Standing hold in acked/ stays in force and never expires on sweep.
  FM_ORDER_NOW_EPOCH=1700002000 run_order "$home" send --hold --from operator "freeze deploys" >/dev/null
  hold=$(only_id "$home" pending)
  FM_ORDER_NOW_EPOCH=1700002000 run_order "$home" ack --lease-secs 60 "$hold" >/dev/null
  out=$(FM_ORDER_NOW_EPOCH=1700099999 run_order "$home" verify "$hold")
  assert_contains "$out" "acked $hold state=acked" "acked standing hold stays valid past lease window"
  out=$(FM_ORDER_NOW_EPOCH=1700099999 run_order "$home" sweep)
  assert_contains "$out" "nothing due" "sweep does not requeue an acked standing hold"
  assert_equals 1 "$(count_in "$home" acked)" "acked standing hold stays in acked/"
  run_order "$home" finish "$hold" "done" "hold lifted" >/dev/null

  # 5. Repeated ack-stall cycles past REDELIVER_MAX escalate once and never loop.
  home=$(make_home bug-c-escalate)
  cat >"$stub" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$filed"
printf 'created 101 https://example.invalid/issues/101\n'
SH
  chmod +x "$stub"
  : >"$filed"
  FM_ORDER_NOW_EPOCH=1700000000 run_order "$home" send --from scheduler "flaky owner loop" >/dev/null
  id=$(only_id "$home" pending)
  for i in 0 1 2 3; do
    FM_ORDER_NOW_EPOCH=$((1700000000 + i * 1000)) run_order "$home" ack --owner "flaky:$i" --lease-secs 100 "$id" >/dev/null
    FM_ORDER_NOW_EPOCH=$((1700000000 + i * 1000 + 200)) FM_ORDER_SELF_HEAL_BIN="$stub" \
      run_order "$home" sweep >/dev/null
  done
  assert_equals 1 "$(count_events "$home" escalated)" "repeated ack-stall cycles escalate exactly once"
  assert_equals 1 "$(wc -l <"$filed" | tr -d ' ')" "self-heal issue is filed once across repeated stalls"
  assert_not_contains "$(cat "$filed")" "flaky owner loop" "escalation never leaks order body"
  bash "$ROOT/bin/fm-state-verify.sh" --home "$home" >/dev/null \
    || fail "state-verify must pass after repeated stall escalation"
  pass "acked order leases preserve legacy compat, exempt standing holds, fail closed on corruption, and escalate once"
}

test_watcher_poll_sweeps_expired_acked_orders_without_spurious_work() {
  local home id hold ext_dir i=0

  # 1. Empty pending/ and acked/ stay on the zero-fork fast path (no sweep stamp).
  home=$(make_home watch-acked-empty)
  env -u FM_DATA_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_ORDER_NUDGE_CMD \
    FM_HOME="$home" FM_WATCH_ONCE=1 FM_HEARTBEAT=999999 FM_CHECK_INTERVAL=999999 FM_POLL=1 \
    FM_ORDER_SELF_HEAL_BIN=/bin/false bash "$ROOT/bin/fm-watch.sh" >"$home/watch.out" 2>&1 || true
  assert_absent "$home/state/.order-sweep" "empty pending and acked dirs skip order sweep"

  # 2. Standing hold in acked/ (with pending/ empty) skips sweep with no wake or alert.
  home=$(make_home watch-acked-hold)
  : >"$NUDGE_LOG"
  write_handle "$home" orca term_hold
  FM_ORDER_NOW_EPOCH=1700000000 run_order "$home" send --hold --from operator "freeze deploys" >/dev/null
  hold=$(only_id "$home" pending)
  FM_ORDER_NOW_EPOCH=1700000000 run_order "$home" ack --owner session:hold-owner --lease-secs 60 "$hold" >/dev/null
  rm -f "$home/state/.wake-queue" "$home/state/.order-sweep"
  : >"$NUDGE_LOG"
  env -u FM_DATA_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE \
    FM_HOME="$home" FM_WATCH_ONCE=1 FM_HEARTBEAT=999999 FM_CHECK_INTERVAL=999999 FM_POLL=1 \
    FM_ORDER_NOW_EPOCH=1700099999 FM_ORDER_NUDGE_CMD="$NUDGE_STUB" \
    FM_ORDER_SELF_HEAL_BIN=/bin/false bash "$ROOT/bin/fm-watch.sh" >"$home/watch.out" 2>&1 || true
  assert_absent "$home/state/.order-sweep" "standing hold in acked/ does not trigger sweep"
  assert_equals 1 "$(count_in "$home" acked)" "standing hold remains in acked/"
  assert_equals 0 "$(count_in "$home" pending)" "standing hold is never requeued to pending/"
  assert_equals 0 "$(order_wakes "$home")" "standing hold triggers no wake"
  assert_equals "" "$(cat "$NUDGE_LOG")" "standing hold triggers no nudge"

  # 3. Legacy pre-lease acked order (even with lease-like body text) skips sweep.
  home=$(make_home watch-acked-legacy)
  FM_ORDER_NOW_EPOCH=1700000000 run_order "$home" send --from legacy -- \
    "$(printf 'legacy body\nack_at=1700000000\nack_lease_secs=60')" >/dev/null
  id=$(only_id "$home" pending)
  mv "$home/data/orders/pending/$id.order" "$home/data/orders/acked/$id.order"
  rm -f "$home/state/.wake-queue" "$home/state/.order-sweep"
  env -u FM_DATA_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_ORDER_NUDGE_CMD \
    FM_HOME="$home" FM_WATCH_ONCE=1 FM_HEARTBEAT=999999 FM_CHECK_INTERVAL=999999 FM_POLL=1 \
    FM_ORDER_NOW_EPOCH=1700099999 \
    FM_ORDER_SELF_HEAL_BIN=/bin/false bash "$ROOT/bin/fm-watch.sh" >"$home/watch.out" 2>&1 || true
  assert_absent "$home/state/.order-sweep" "legacy pre-lease acked order does not trigger sweep"
  assert_equals 1 "$(count_in "$home" acked)" "legacy acked order stays in acked/"
  assert_equals 0 "$(order_wakes "$home")" "legacy acked order triggers no wake"

  # 4. Symlinked file in acked/ is ignored without triggering sweep.
  home=$(make_home watch-acked-symlink)
  ext_dir="$TMP_ROOT/watch-acked-ext"
  mkdir -p "$ext_dir" "$home/data/orders/acked"
  printf 'id=1700000000-deadbeef\nkind=order\nack_at=1700000000\nack_lease_secs=60\n--\nbody\n' \
    >"$ext_dir/1700000000-deadbeef.order"
  ln -s "$ext_dir/1700000000-deadbeef.order" "$home/data/orders/acked/1700000000-deadbeef.order"
  env -u FM_DATA_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_ORDER_NUDGE_CMD \
    FM_HOME="$home" FM_WATCH_ONCE=1 FM_HEARTBEAT=999999 FM_CHECK_INTERVAL=999999 FM_POLL=1 \
    FM_ORDER_NOW_EPOCH=1700099999 \
    FM_ORDER_SELF_HEAL_BIN=/bin/false bash "$ROOT/bin/fm-watch.sh" >"$home/watch.out" 2>&1 || true
  assert_absent "$home/state/.order-sweep" "symlinked acked order file does not trigger sweep"

  # 5. Fresh non-expired leased work order in acked/ runs sweep cleanly with no requeue or alert.
  home=$(make_home watch-acked-fresh)
  : >"$NUDGE_LOG"
  write_handle "$home" orca term_fresh
  FM_ORDER_NOW_EPOCH=1700000000 run_order "$home" send --from scheduler "active leased task" >/dev/null
  id=$(only_id "$home" pending)
  FM_ORDER_NOW_EPOCH=1700000000 run_order "$home" ack --owner session:active-owner --lease-secs 600 "$id" >/dev/null
  rm -f "$home/state/.wake-queue" "$home/state/.order-sweep"
  : >"$NUDGE_LOG"
  env -u FM_DATA_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE \
    FM_HOME="$home" FM_WATCH_ONCE=1 FM_HEARTBEAT=999999 FM_CHECK_INTERVAL=999999 FM_POLL=1 \
    FM_ORDER_NOW_EPOCH=1700000300 FM_ORDER_NUDGE_CMD="$NUDGE_STUB" \
    FM_ORDER_SELF_HEAL_BIN=/bin/false bash "$ROOT/bin/fm-watch.sh" >"$home/watch.out" 2>&1 || true
  i=0
  while [ -d "$home/data/orders/.sweep.lock" ] && [ "$i" -lt 50 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  assert_present "$home/state/.order-sweep" "leased work order in acked/ arms the sweep stamp"
  assert_equals 1 "$(count_in "$home" acked)" "fresh leased work order stays in acked/"
  assert_equals 0 "$(count_in "$home" pending)" "fresh leased work order is not requeued"
  assert_equals 0 "$(count_events "$home" redelivered)" "fresh leased work order logs no redelivery"
  assert_equals 0 "$(order_wakes "$home")" "fresh leased work order appends no wake"
  assert_equals "" "$(cat "$NUDGE_LOG")" "fresh leased work order sends no nudge"

  # 6. Expired leased work order in acked/ with pending/ empty is recovered by watcher sweep,
  #    even when an older standing hold also sits in acked/.
  home=$(make_home watch-acked-expired)
  : >"$NUDGE_LOG"
  write_handle "$home" orca term_watch_succ
  FM_ORDER_NOW_EPOCH=1699999900 run_order "$home" send --hold --from operator "standing hold before task" >/dev/null
  hold=$(only_id "$home" pending)
  FM_ORDER_NOW_EPOCH=1699999900 run_order "$home" ack --owner session:hold-owner --lease-secs 60 "$hold" >/dev/null
  FM_ORDER_NOW_EPOCH=1700000000 run_order "$home" send --from scheduler "recover stalled acked task" >/dev/null
  id=$(only_id "$home" pending)
  FM_ORDER_NOW_EPOCH=1700000000 run_order "$home" ack --owner session:stalled-pred --lease-secs 600 "$id" >/dev/null
  rm -f "$home/state/.wake-queue" "$home/state/.order-sweep"
  : >"$NUDGE_LOG"
  assert_equals 0 "$(count_in "$home" pending)" "precondition: pending/ is empty"
  assert_equals 2 "$(count_in "$home" acked)" "precondition: standing hold and leased work order sit in acked/"
  env -u FM_DATA_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE \
    FM_HOME="$home" FM_WATCH_ONCE=1 FM_HEARTBEAT=999999 FM_CHECK_INTERVAL=999999 FM_POLL=1 \
    FM_ORDER_NOW_EPOCH=1700000600 FM_ORDER_NUDGE_CMD="$NUDGE_STUB" \
    FM_ORDER_SELF_HEAL_BIN=/bin/false bash "$ROOT/bin/fm-watch.sh" >"$home/watch.out" 2>&1 || true
  i=0
  while [ "$(count_events "$home" redelivered)" -lt 1 ] && [ "$i" -lt 50 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  assert_present "$home/state/.order-sweep" "watcher records sweep stamp for expired acked order"
  assert_equals 1 "$(count_events "$home" redelivered)" "watcher poll triggers sweep recovery of expired acked order"
  assert_equals 1 "$(count_in "$home" pending)" "expired acked order is requeued to pending/"
  assert_equals 1 "$(count_in "$home" acked)" "standing hold remains in acked/ while expired order moves to pending/"
  assert_present "$home/data/orders/pending/$id.order" "expired work order lives in pending/"
  assert_present "$home/data/orders/acked/$hold.order" "standing hold stays untouched in acked/"
  assert_equals 1 "$(order_wakes "$home")" "watcher-triggered sweep appends recovery wake"
  assert_contains "$(cat "$NUDGE_LOG")" "orca term_watch_succ" "watcher-triggered sweep nudges newest handle"
  bash "$ROOT/bin/fm-state-verify.sh" --home "$home" >/dev/null \
    || fail "state-verify must pass after watcher-triggered acked sweep recovery"
  pass "watcher poll sweeps expired leased acked orders when pending/ is empty without spurious work"
}


# A tmux pane id names a pane only on its own server, and every server numbers
# its panes from %0. Two real private servers each hold a %0 here: the "default"
# one (this test's own TMUX_TMPDIR, never the user's) and the captain's.
# claim-handle records the captain's socket, and the doorbell reaches %0 on that
# server; without a recorded socket it reaches the default server's %0, and a
# socket it cannot address is never rung at all.
test_tmux_handle_names_its_server() {
  command -v tmux >/dev/null 2>&1 || { pass "(t) tmux handle server (skip: tmux not installed)"; return 0; }
  local home
  home=$(make_home tmux-socket)
  # The body runs in a subshell whose EXIT trap stops both private servers even
  # when an assertion fails.
  (
  local out id tdir sock dflt seam rang
  # AF_UNIX paths cap near 104 bytes, so the sockets live under a short /tmp dir.
  tdir=$(mktemp -d /tmp/fm-ordsk.XXXXXX) || fail "mktemp for the socket dir failed"
  tdir=$(cd -P -- "$tdir" && pwd -P)
  sock="$tdir/captain.sock"
  dflt="$tdir/tmux-$(id -u)/default"
  rang="$TMP_ROOT/rang"
  trap 'tx -S "$sock" kill-server 2>/dev/null; tx -S "$dflt" kill-server 2>/dev/null; rm -rf "$tdir"' EXIT
  tx() { env -u TMUX -u TMUX_PANE TMUX_TMPDIR="$tdir" tmux -f /dev/null "$@"; }
  tx -S "$sock" new-session -d -s captain 'sleep 600'
  tx new-session -d -s other 'sleep 600'
  [ "$(tx -S "$sock" display-message -p -t %0 '#{socket_path}')" = "$sock" ] || fail "the captain server must hold %0"
  [ "$(tx display-message -p -t %0 '#{socket_path}')" = "$dflt" ] || fail "the default server must hold its own %0"
  seam="$TMP_ROOT/socket-seam.sh"
  # shellcheck disable=SC2016 # $2 expands when the seam runs.
  printf '#!/usr/bin/env bash\ntmux display-message -p -t "$2" "#{socket_path}" >> %q\n' "$rang" > "$seam"
  chmod +x "$seam"

  out=$(unset TMUX_PANE; TMUX="$sock,4242,0" FM_SUPERVISOR_TARGET=%0 FM_SUPERVISOR_BACKEND=tmux \
    TMUX_TMPDIR="$tdir" run_order "$home" claim-handle)
  assert_contains "$out" "handle: tmux:%0 on $sock" "claim-handle names the pane's server"
  assert_equals "$sock" "$(sed -n 's/^tmux_socket=//p' "$home/state/captain-handle")" "the handle records the server socket"

  out=$(unset TMUX TMUX_PANE; TMUX_TMPDIR="$tdir" ORDER_ENV="FM_ORDER_NUDGE_CMD=$seam" run_order "$home" send --from leash "check the socket")
  id=$(only_id "$home" pending)
  assert_contains "$out" "nudge=sent" "the doorbell rings"
  assert_equals "$sock" "$(cat "$rang")" "the doorbell reaches %0 on the recorded server, not the default server's %0"

  : > "$rang"
  write_handle "$home" tmux %0
  (unset TMUX TMUX_PANE; TMUX_TMPDIR="$tdir" ORDER_ENV="FM_ORDER_NUDGE_CMD=$seam" run_order "$home" resend "$id" >/dev/null)
  assert_equals "$dflt" "$(cat "$rang")" "a handle with no recorded socket keeps the default server"

  : > "$rang"
  printf 'tmux_socket=relative.sock\n' >> "$home/state/captain-handle"
  out=$(unset TMUX TMUX_PANE; TMUX_TMPDIR="$tdir" ORDER_ENV="FM_ORDER_NUDGE_CMD=$seam" run_order "$home" resend "$id")
  assert_contains "$out" "nudge=failed" "a socket that cannot be addressed is reported"
  assert_equals "" "$(cat "$rang")" "and no pane on any server is rung"

  out=$(unset TMUX_PANE; TMUX="$tdir/a,b.sock,4242,0" FM_SUPERVISOR_TARGET=%0 FM_SUPERVISOR_BACKEND=tmux \
    TMUX_TMPDIR="$tdir" run_order "$home" claim-handle)
  assert_contains "$out" "handle: none" "a tmux pane whose server cannot be recorded is no handle"
  [ ! -e "$home/state/captain-handle" ] || fail "no handle may remain for a pane without its server: $(cat "$home/state/captain-handle")"

  ) || exit 1
  pass "(t) a tmux handle records its server and the doorbell rings only there"
}

test_send_retry_and_resend_never_run_twice
test_two_stage_ack_separates_receipt_from_completion
test_handle_is_resolved_at_send_time
test_doorbell_defers_over_an_unproven_composer
test_restart_gate_requires_every_open_order_in_the_handoff
test_covers_checks_the_named_handoff_document
test_one_sweep_runs_at_a_time
test_hold_overrides_older_orders_and_travels_with_relays
test_holds_read_fails_when_the_store_is_unreadable
test_finish_frees_only_its_own_reservation
test_sweep_redelivers_twice_then_escalates_once
test_sender_resend_never_starves_the_sweep
test_watcher_poll_runs_the_sweep
test_sender_retry_repairs_a_lost_wake_and_verify_reports_the_ack
test_status_flags_resend_due_for_the_sender_recheck
test_legacy_inbox_note_still_works
test_invalid_use
test_order_send_without_dispatch_record_on_does_not_call_the_board
test_order_send_with_dispatch_record_on_writes_a_board_record
test_order_send_writes_a_board_record_when_wake_append_fails
test_concurrent_finish_is_serialized_with_no_orphan_outcome
test_corrupt_order_kind_fails_closed
test_duplicate_order_state_directories_fail_closed
test_bug_c_acked_order_lease_expiry_and_sweep_recovery
test_acked_order_lease_backward_compat_and_edge_cases
test_watcher_poll_sweeps_expired_acked_orders_without_spurious_work
test_tmux_handle_names_its_server
