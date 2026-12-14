#!/usr/bin/env bash
# tests/fm-watch-inbox-recovery.test.sh - the watcher's automatic bounded
# recovery of a local secondmate's unacknowledged steering-inbox record
# (bin/fm-watch.sh; bin/fm-task-inbox-lib.sh owns the budget, the age bound and
# the answered proof). Each check runs the real watcher's inbox check against a
# fake tmux and a recording stand-in for bin/fm-control.sh, and pins that a
# spent ladder or a stuck-busy pane is interrupted and redirected at most twice
# per record and only past the charter's acknowledgement allowance, before
# exactly one alarm; that crewmates, remote secondmates and a relaunched
# generation keep their own budgets; and that a failed interrupt, failed
# bookkeeping or a busy-bookkeeping failure alarms at once instead of passing
# for a recovery. tests/fm-task-inbox.test.sh owns the inbox records, the
# doorbell, the composer and the ladder itself.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"
# shellcheck source=tests/task-inbox-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/task-inbox-helpers.sh"

WATCH="$ROOT/bin/fm-watch.sh"
TMP_ROOT=$(fm_test_tmproot fm-watch-inbox-recovery)
# The doorbell line canonicalizes its paths, so keep the fixture root
# canonical too (a trailing-slash TMPDIR otherwise yields a double slash).
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)

# Stuck-busy on a local secondmate of a harness whose busy state is verified is
# answered by the same bounded recovery before any alarm.
test_watcher_busy_secondmate_is_recovered_before_alarm() {
  local dir state
  dir=$(busy_case busy-recover)
  state="$dir/state"
  fm_write_meta "$state/t1.meta" "window=sess:fm-t1" "kind=secondmate" "harness=grok"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/control.log"\n' "$dir" > "$dir/fakebin/fm-control"
  chmod +x "$dir/fakebin/fm-control"
  : > "$dir/control.log"
  FM_CONTROL_BIN="$dir/fakebin/fm-control" busy_steer_check "$dir"
  FM_CONTROL_BIN="$dir/fakebin/fm-control" busy_steer_check "$dir"
  [ "$(grep -c '^t1 interrupt$' "$dir/control.log")" = 1 ] \
    || fail "a stuck-busy secondmate was not interrupted once:"$'\n'"$(cat "$dir/control.log")"
  [ ! -s "$state/.wake-queue" ] || fail "a recovered stuck-busy secondmate also alarmed:"$'\n'"$(cat "$state/.wake-queue")"
  pass "watcher: a stuck-busy local secondmate is interrupted and redirected before any alarm"
}

# A local secondmate's unacknowledged record is recovered automatically, at
# most twice per record, through the existing lifecycle interrupt and an
# ordinary doorbell, before exactly one alarm. The control plane is a
# recording stand-in reached through the watcher's real escalation path.
recover_case() {  # <name> [meta lines...]
  local dir
  dir=$(setup_watch_case "$1")
  shift
  fm_write_meta "$dir/state/t1.meta" "window=sess:fm-t1" "$@"
  cat > "$dir/fakebin/fm-control" <<'SH'
#!/usr/bin/env bash
printf 'FM_HOME=%s %s\n' "${FM_HOME:-}" "$*" >> "$FM_CONTROL_LOG"
SH
  chmod +x "$dir/fakebin/fm-control"
  : > "$dir/control.log"; : > "$dir/send.log"
  printf '%s' "$dir"
}

recover_check() {  # <case-dir>  (RECOVER_CAPTURE replaces the idle pane)
  # The age ceiling stays above these fixtures so its one-time report stays out
  # of their wake counts. RECOVER_AGE_SECS= selects the product default (300s).
  PATH="$1/fakebin:$PATH" FM_STATE_OVERRIDE="$1/state" FM_SEND_LOG="$1/send.log" \
    FM_FAKE_TMUX_CAPTURE="${RECOVER_CAPTURE:-$(idle_capture "$1")}" FM_TASK_INBOX_GRACE_SECS=0 FM_TASK_INBOX_RING_MAX="${RECOVER_RING_MAX:-0}" \
    FM_TASK_INBOX_SECONDMATE_ESCALATE_SECS="${RECOVER_AGE_SECS-999999999}" \
    FM_CONTROL_BIN="$1/fakebin/fm-control" FM_CONTROL_LOG="$1/control.log" FM_HOME="$1/home" \
    bash -c '. "$1" && inbox_steer_check sess:fm-t1 t1' _ "$WATCH" > "$1/check.out" 2>&1
}

recover_wakes() { cat "$1/state/.wake-queue" 2>/dev/null | grep -c 'unread firstmate instruction' || true; }
recover_interrupts() { grep -c ' t1 interrupt$' "$1/control.log" || true; }
recover_rings() { grep -cF 'Firstmate instruction waiting' "$1/send.log" || true; }

# A record behind an escalated one gets the watcher's own ladder. The newer
# record here is the fm-send redirect the alarm recommends: it is rung, then
# recovered past the bound with an interrupt and its redirect doorbell, and the
# escalated record is not touched again.
test_watcher_recovers_a_record_behind_an_escalated_one() {
  local dir first second rings
  dir=$(recover_case recover-behind "kind=secondmate" "harness=codex" "spawn_gen=g1")
  first=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "stuck ask")
  age_path "$first"
  inbox_lib "$dir/state" fm_task_inbox_record_escalated "$dir/state" t1 "$first"
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" FM_SEND_LOG="$dir/send.log" \
    FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" \
    "$ROOT/bin/fm-send.sh" t1 "drain your inbox and dispatch independent work" > "$dir/fm-send.out" 2>&1 \
    || fail "the fm-send redirect failed:"$'\n'"$(cat "$dir/fm-send.out")"
  second=$(inbox_lib "$dir/state" fm_task_inbox_records_in "$dir/state/t1.inbox" | tail -n 1)
  [ -n "$second" ] && [ "$second" != "${first##*/}" ] || fail "the fm-send redirect wrote no new record"
  second="$dir/state/t1.inbox/$second"
  age_path "$second"
  rings=$(recover_rings "$dir")
  RECOVER_RING_MAX=1 recover_check "$dir"
  [ "$(recover_rings "$dir")" = $((rings + 1)) ] && [ "$(recover_interrupts "$dir")" = 0 ] \
    || fail "the redirect behind an escalated record was not rung:"$'\n'"$(cat "$dir/send.log" "$dir/control.log" 2>/dev/null)"
  recover_check "$dir"
  [ "$(recover_interrupts "$dir")" = 1 ] || fail "the redirect behind an escalated record was not recovered:"$'\n'"$(cat "$dir/control.log" 2>/dev/null)"
  [ "$(recover_rings "$dir")" = $((rings + 2)) ] || fail "the recovery interrupt was not followed by its redirect doorbell:"$'\n'"$(cat "$dir/send.log")"
  [ "$(cut -f1 "$dir/state/t1.inbox/.recover-state")" = "${second##*/}" ] \
    || fail "recovery claimed a slot for the escalated record instead of the redirect"
  [ "$(recover_wakes "$dir")" = 0 ] || fail "the escalated record alarmed again"
  pass "watcher: an fm-send redirect behind an escalated record is rung, then interrupted and redirected on its own ladder"
}

test_watcher_auto_recovers_a_secondmate_twice_then_alarms_once() {
  local dir rec
  dir=$(recover_case recover-twice "kind=secondmate" "harness=codex" "spawn_gen=g1")
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "routed ask")
  age_path "$rec"
  recover_check "$dir"
  [ "$(recover_interrupts "$dir")" = 1 ] || fail "the first spent ladder should interrupt once:"$'\n'"$(cat "$dir/control.log")"
  grep -qF "FM_HOME=$dir/home t1 interrupt" "$dir/control.log" || fail "the interrupt did not name this home explicitly"
  [ "$(recover_rings "$dir")" = 1 ] || fail "the interrupt should be followed by one redirect doorbell:"$'\n'"$(cat "$dir/send.log")"
  [ "$(recover_wakes "$dir")" = 0 ] || fail "a recovered record must not also alarm:"$'\n'"$(cat "$dir/state/.wake-queue")"
  recover_check "$dir"
  [ "$(recover_interrupts "$dir")" = 2 ] || fail "the second spent ladder should interrupt again"
  [ "$(recover_wakes "$dir")" = 0 ] || fail "the second recovery must not alarm"
  recover_check "$dir"
  [ "$(recover_interrupts "$dir")" = 2 ] || fail "a third interrupt was sent after two recoveries"
  [ "$(recover_wakes "$dir")" = 1 ] || fail "spent recovery should raise exactly one alarm"
  grep -qF 'automatic recovery already interrupted and redirected it 2 times' "$dir/state/.wake-queue" \
    || fail "the alarm does not say automatic recovery was spent:"$'\n'"$(cat "$dir/state/.wake-queue")"
  grep -qF "$rec" "$dir/state/.wake-queue" || fail "the alarm omitted the durable record"
  recover_check "$dir"; recover_check "$dir"
  [ "$(recover_interrupts "$dir")" = 2 ] && [ "$(recover_wakes "$dir")" = 1 ] \
    || fail "an exhausted record kept interrupting or alarming"
  [ -f "$rec" ] || fail "recovery moved or removed the durable record"
  mv "$rec" "$dir/state/t1.inbox/handled/"
  recover_check "$dir"
  [ ! -e "$dir/state/t1.inbox/.recover-state" ] || fail "an emptied inbox kept its recovery budget"
  pass "watcher: a local secondmate's unacked record is interrupted and redirected twice, then alarms exactly once"
}

test_watcher_usage_limit_recover_does_not_interrupt() {
  local dir rec
  dir=$(recover_case recover-usage-limit "kind=secondmate" "harness=claude" "spawn_gen=g1")
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "routed ask")
  age_path "$rec"
  printf '%s\n' \
    'You have hit your weekly limit for Opus.' \
    '' \
    ' ❯ 1. Switch to Sonnet' \
    '   2. Wait' \
    '' \
    'Enter to confirm · Esc to cancel' > "$dir/limit.capture"
  RECOVER_CAPTURE="$dir/limit.capture" recover_check "$dir"
  [ "$(recover_interrupts "$dir")" = 0 ] || fail "a usage-limit session was interrupted:"$'\n'"$(cat "$dir/control.log")"
  [ "$(recover_rings "$dir")" = 0 ] || fail "a usage-limit session was redirected:"$'\n'"$(cat "$dir/send.log")"
  grep -qF 'usage-limit' "$dir/state/.wake-queue" \
    || fail "the wake omitted the usage-limit:"$'\n'"$(cat "$dir/state/.wake-queue" 2>/dev/null)"
  grep -qF 'queue until reset' "$dir/state/.wake-queue" \
    || fail "the pane-text wake omitted queue until reset:"$'\n'"$(cat "$dir/state/.wake-queue")"
  ! grep -qF 'relaunch --harness' "$dir/state/.wake-queue" \
    || fail "a pane-text usage-limit must not send the supervisor to relaunch:"$'\n'"$(cat "$dir/state/.wake-queue")"
  grep -qF 'do not interrupt this usage-limit session' "$dir/state/.wake-queue" \
    || fail "the wake omitted the usage-limit skip:"$'\n'"$(cat "$dir/state/.wake-queue")"
  ! grep -qE 'fm-control\.sh t1 interrupt' "$dir/state/.wake-queue" \
    || fail "the wake still recommended interrupt:"$'\n'"$(cat "$dir/state/.wake-queue")"
  grep -qF "$rec" "$dir/state/.wake-queue" || fail "the wake omitted the durable record"
  pass "watcher: recover skips interrupt on a usage-limit screen"
}

test_watcher_grok_usage_limit_recover_names_relaunch() {
  local dir rec
  dir=$(recover_case recover-grok-usage-limit "kind=secondmate" "harness=grok" "spawn_gen=g1")
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "routed ask")
  age_path "$rec"
  printf '%s\n' \
    '                                                                                             █' \
    '' \
    '  ┃' \
    '  ┃  You hit your weekly limit.' \
    '  ┃' \
    '  ┃' \
    '  ┃  1 (○) Buy more credits  Purchase credits to keep using Grok Build' \
    '  ┃  2 (○) Try Again         Resubmit the last prompt once you have usage again' \
    '  ┃' \
    '  ┃  ↑/↓ navigate · y copy                                                  Enter:submit' \
    '  ┃' \
    '' \
    '  Tab:next answer  │  Esc:scrollback  │  Shift+x:dismiss  │  Ctrl+e:expand thinking' > "$dir/limit.capture"
  RECOVER_CAPTURE="$dir/limit.capture" recover_check "$dir"
  [ "$(recover_interrupts "$dir")" = 0 ] || fail "a Grok weekly-limit session was interrupted:"$'\n'"$(cat "$dir/control.log")"
  [ "$(recover_rings "$dir")" = 0 ] || fail "a Grok weekly-limit session was redirected:"$'\n'"$(cat "$dir/send.log")"
  grep -qF 'relaunch --harness' "$dir/state/.wake-queue" \
    || fail "a Grok weekly-limit wake omitted relaunch:"$'\n'"$(cat "$dir/state/.wake-queue")"
  ! grep -qF 'queue until reset' "$dir/state/.wake-queue" \
    || fail "a Grok weekly-limit must not queue until reset:"$'\n'"$(cat "$dir/state/.wake-queue")"
  grep -qF 'do not interrupt this usage-limit session' "$dir/state/.wake-queue" \
    || fail "the wake omitted the usage-limit skip:"$'\n'"$(cat "$dir/state/.wake-queue")"
  grep -qF "$rec" "$dir/state/.wake-queue" || fail "the wake omitted the durable record"
  pass "watcher: recover names relaunch on a Grok weekly-limit composer"
}

test_watcher_recovery_rings_first_only_for_a_proven_answer() {
  local dir rec now
  dir=$(recover_case recover-answered "kind=secondmate" "harness=codex")
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 $'[from-firstmate]\xe2\x81\xa3corr=ab12cd34 routed ask')
  age_path "$rec"
  now=$(date +%s)
  printf 'working [corr=ab12cd340] [at=%s]: other request\n' "$now" > "$dir/state/t1.status"
  printf 'working [corr=ab12cd34] [at=1500000000]: an answer from before this record was enqueued\n' >> "$dir/state/t1.status"
  recover_check "$dir"
  [ "$(recover_interrupts "$dir")" = 1 ] || fail "a historic or prefix corr match must not suppress the interrupt"
  dir=$(recover_case recover-answered-2 "kind=secondmate" "harness=codex")
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 $'[from-firstmate]\xe2\x81\xa3corr=ab12cd34 routed ask')
  age_path "$rec"
  printf 'working [corr=ab12cd34] [key=x] [at=%s]: dispatched crew-x\n' "$(date +%s)" > "$dir/state/t1.status"
  recover_check "$dir"
  [ "$(recover_interrupts "$dir")" = 0 ] || fail "a proven answer should make the first recovery ring-only"
  [ "$(recover_rings "$dir")" = 1 ] || fail "the ring-only recovery did not ring"
  recover_check "$dir"
  [ "$(recover_interrupts "$dir")" = 1 ] || fail "a record still unacked after the ring-only slot should be interrupted"
  recover_check "$dir"
  [ "$(recover_interrupts "$dir")" = 1 ] && [ "$(recover_wakes "$dir")" = 1 ] \
    || fail "the ring-only slot must count toward the two-recovery budget"
  pass "watcher: only a proven post-enqueue answer makes the first recovery ring-only, and it consumes a slot"
}

# Each recovery restarts the record's ladder, so the redirect is followed by
# ordinary doorbells before the next recovery rather than an immediate repeat.
test_watcher_recovery_restarts_the_ladder() {
  local dir rec
  dir=$(recover_case recover-ladder "kind=secondmate" "harness=codex")
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "routed ask")
  age_path "$rec"
  printf '001.msg\t1\t0\n' > "$dir/state/t1.inbox/.ring-state"
  RECOVER_RING_MAX=1 recover_check "$dir"
  [ "$(recover_interrupts "$dir")" = 1 ] || fail "a spent ladder was not recovered"
  RECOVER_RING_MAX=1 recover_check "$dir"
  [ "$(recover_interrupts "$dir")" = 1 ] || fail "the restarted ladder was skipped: a second interrupt followed at once"
  [ "$(recover_rings "$dir")" = 2 ] || fail "the restarted ladder did not ring after the redirect:"$'\n'"$(cat "$dir/send.log")"
  RECOVER_RING_MAX=1 recover_check "$dir"
  [ "$(recover_interrupts "$dir")" = 2 ] || fail "the restarted ladder did not lead to the second recovery"
  pass "watcher: each recovery restarts the ladder before the next recovery"
}

test_watcher_recovery_scope_and_generation() {
  local dir rec kind
  for kind in ship remote; do
    if [ "$kind" = remote ]; then
      dir=$(recover_case "recover-$kind" "kind=secondmate" "harness=codex" "remote_host=example")
    else
      dir=$(recover_case "recover-$kind" "kind=ship" "harness=codex")
    fi
    rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "steer")
    age_path "$rec"
    recover_check "$dir"
    [ "$(recover_interrupts "$dir")" = 0 ] || fail "a $kind worker was interrupted automatically"
    [ "$(recover_wakes "$dir")" = 1 ] || fail "a $kind worker lost its single alarm"
  done
  dir=$(recover_case recover-gen "kind=secondmate" "harness=codex" "spawn_gen=g1")
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "steer")
  age_path "$rec"
  recover_check "$dir"; recover_check "$dir"
  fm_write_meta "$dir/state/t1.meta" "window=sess:fm-t1" "kind=secondmate" "harness=codex" "spawn_gen=g2"
  recover_check "$dir"
  [ "$(recover_interrupts "$dir")" = 3 ] && [ "$(recover_wakes "$dir")" = 0 ] \
    || fail "a relaunched secondmate should get a fresh recovery budget, not the old worker's alarm"
  rm -f "$dir/state/t1.inbox/.recover-state"
  mkdir "$dir/state/t1.inbox/.recover-state"
  recover_check "$dir"
  [ "$(recover_interrupts "$dir")" = 3 ] || fail "unwritable recovery bookkeeping still interrupted"
  grep -q 'recovery bookkeeping unwritable' "$dir/state/.wake-queue" \
    || fail "unwritable recovery bookkeeping did not surface:"$'\n'"$(cat "$dir/state/.wake-queue" 2>/dev/null)"
  pass "watcher: crewmates and remote secondmates keep one alarm, a relaunch resets the budget, and unwritable bookkeeping alarms without interrupting"
}

age_by() {  # <path> <seconds>: set the mtime that many seconds in the past
  python3 -c 'import os, sys, time; t = time.time() - int(sys.argv[2]); os.utime(sys.argv[1], (t, t))' "$1" "$2"
}

# Recovery never interrupts before the charter's 5-minute acknowledgement
# allowance: a spent ladder or busy budget on a younger record stays quiet
# (no slot, no interrupt, no doorbell, no alarm) and the first recovery
# follows once the record is past the default 300 s bound.
test_watcher_recovery_waits_for_the_charter_bound() {
  local dir rec
  dir=$(recover_case recover-bound "kind=secondmate" "harness=codex")
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "routed ask")
  age_by "$rec" 290
  recover_check "$dir"; recover_check "$dir"
  [ "$(recover_interrupts "$dir")" = 0 ] && [ "$(recover_rings "$dir")" = 0 ] && [ "$(recover_wakes "$dir")" = 0 ] \
    || fail "a 290 s record was interrupted, rung or alarmed before the bound:"$'\n'"$(cat "$dir/control.log" "$dir/send.log" "$dir/state/.wake-queue" 2>/dev/null)"
  [ ! -e "$dir/state/t1.inbox/.recover-state" ] || fail "a record younger than the bound claimed a recovery slot"
  age_by "$rec" 310
  recover_check "$dir"
  [ "$(recover_interrupts "$dir")" = 1 ] && [ "$(recover_wakes "$dir")" = 0 ] \
    || fail "a 310 s record was not recovered once:"$'\n'"$(cat "$dir/control.log" "$dir/state/.wake-queue" 2>/dev/null)"
  pass "watcher: automatic recovery of a spent ladder waits until the record is 300 s old"
}

# The same bound holds for a busy-verified non-Codex secondmate (Claude, Pi or
# Grok) whose busy budget is spent: no interrupt at 120 s, exactly one past
# 300 s.
test_watcher_busy_recovery_waits_for_the_charter_bound() {
  local harness
  for harness in claude pi grok; do
    busy_recovery_bound_case "$harness"
  done
  pass "watcher: automatic recovery of a stuck-busy Claude, Pi or Grok secondmate waits until the record is 300 s old"
}

busy_recovery_bound_case() {  # <harness>
  local dir gen source event
  dir=$(busy_case "busy-bound-$1")
  fm_write_meta "$dir/state/t1.meta" "window=sess:fm-t1" "kind=secondmate" "harness=$1"
  # Claude and Pi report busy through their own trusted semantic source;
  # Grok's busy read is its pane regex.
  case "$1" in
    claude) source=claude-hook event=user-prompt-submit ;;
    pi) source=pi-ext event=agent-start ;;
    *) source='' ;;
  esac
  if [ -n "$source" ]; then
    gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/state" t1) || fail "$1: could not arm the busy record"
    "$ROOT/bin/fm-busy-event.sh" apply "$dir/state" t1 busy --gen "$gen" --source "$source" --event "$event" \
      || fail "$1: could not record a busy turn"
    [ "$(bash -c '. "$1" && fm_busy_classify tmux sess:fm-t1 "$2" t1 "$3"' _ "$ROOT/bin/fm-busy-lib.sh" "$1" "$dir/state")" = "busy $source" ] \
      || fail "$1: the fixture pane is not verified busy"
  fi
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/control.log"\n' "$dir" > "$dir/fakebin/fm-control"
  chmod +x "$dir/fakebin/fm-control"
  : > "$dir/control.log"
  age_by "$dir/state/t1.inbox/001.msg" 120
  FM_CONTROL_BIN="$dir/fakebin/fm-control" busy_steer_check "$dir"
  FM_CONTROL_BIN="$dir/fakebin/fm-control" busy_steer_check "$dir"
  FM_CONTROL_BIN="$dir/fakebin/fm-control" busy_steer_check "$dir"
  [ ! -s "$dir/control.log" ] && [ ! -s "$dir/state/.wake-queue" ] \
    || fail "$1: a stuck-busy secondmate was interrupted or alarmed at 120 s:"$'\n'"$(cat "$dir/control.log" "$dir/state/.wake-queue" 2>/dev/null)"
  [ "$(cut -f2 "$dir/state/t1.inbox/.busy-state" 2>/dev/null)" -ge 2 ] 2>/dev/null \
    || fail "$1: the watcher never counted the pane busy, so the stuck-busy path did not run"
  age_by "$dir/state/t1.inbox/001.msg" 310
  FM_CONTROL_BIN="$dir/fakebin/fm-control" busy_steer_check "$dir"
  [ "$(grep -c '^t1 interrupt$' "$dir/control.log")" = 1 ] || fail "$1: a stuck-busy secondmate past the bound was not interrupted once"
}

# An interrupt that fails or outlives its bound rings nothing: the slot stays
# spent and the same poll raises one alarm naming the failure and its status.
test_watcher_recovery_interrupt_failure_alarms_at_once() {
  local dir rec kind start elapsed
  for kind in exit hang; do
    dir=$(recover_case "recover-ctl-$kind" "kind=secondmate" "harness=codex")
    # The stand-in logs like recover_case's, then fails or hangs.
    if [ "$kind" = exit ]; then
      printf 'exit 1\n' >> "$dir/fakebin/fm-control"
    else
      printf 'sleep 30\nexit 1\n' >> "$dir/fakebin/fm-control"
    fi
    rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "routed ask")
    age_path "$rec"
    start=$(date +%s)
    FM_WATCH_RECOVER_INTERRUPT_SECS=2 recover_check "$dir"
    elapsed=$(( $(date +%s) - start ))
    [ "$elapsed" -le 8 ] || fail "$kind: the recovery interrupt held the poll for ${elapsed}s against a 2 s bound"
    [ "$(recover_interrupts "$dir")" = 1 ] || fail "$kind: the recovery interrupt was not attempted once"
    [ "$(recover_rings "$dir")" = 0 ] || fail "$kind: a failed interrupt was followed by a doorbell:"$'\n'"$(cat "$dir/send.log")"
    grep -c 'steering-inbox recovery interrupt failed' "$dir/state/.wake-queue" 2>/dev/null | grep -qx 1 \
      || fail "$kind: a failed interrupt did not alarm exactly once on the same poll:"$'\n'"$(cat "$dir/state/.wake-queue" 2>/dev/null)"
    [ "$(cat "$dir/state/t1.inbox/.escalated" 2>/dev/null)" = 001.msg ] || fail "$kind: the alarm did not mark the record escalated"
    if [ "$kind" = exit ]; then
      grep -qF 'interrupt exited 1 ' "$dir/state/.wake-queue" || fail "the alarm did not name the interrupt's exit status 1"
    else
      grep -qF 'interrupt exited 124 ' "$dir/state/.wake-queue" || fail "the alarm did not name the timed-out interrupt's status 124"
    fi
    recover_check "$dir"
    [ "$(recover_interrupts "$dir")" = 1 ] && [ "$(grep -c 'recovery interrupt failed' "$dir/state/.wake-queue")" = 1 ] \
      || fail "$kind: the escalated record was interrupted or alarmed again"
  done
  pass "watcher: a failed or timed-out recovery interrupt rings nothing and alarms once at once, within the interrupt bound"
}

# The spent budget comes from the recovery result, not from the slot count in
# the bookkeeping: a second slot whose interrupt failed is not reported as a
# second completed interrupt-and-redirect.
test_watcher_failed_second_recovery_is_not_reported_spent() {
  local dir rec
  dir=$(recover_case recover-second-fails "kind=secondmate" "harness=codex")
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "routed ask")
  age_path "$rec"
  recover_check "$dir"
  [ "$(recover_interrupts "$dir")" = 1 ] && [ "$(recover_rings "$dir")" = 1 ] || fail "the first recovery did not interrupt and ring once"
  printf 'exit 1\n' >> "$dir/fakebin/fm-control"
  recover_check "$dir"
  grep -qF 'steering-inbox recovery interrupt failed' "$dir/state/.wake-queue" 2>/dev/null \
    || fail "the failed second interrupt did not alarm:"$'\n'"$(cat "$dir/state/.wake-queue" 2>/dev/null)"
  ! grep -qF 'automatic recovery already interrupted and redirected it' "$dir/state/.wake-queue" \
    || fail "a failed second interrupt was reported as a completed recovery:"$'\n'"$(cat "$dir/state/.wake-queue")"
  pass "watcher: a failed second recovery interrupt is not reported as a spent interrupt-and-redirect budget"
}

# A redirect doorbell that cannot be typed after a successful interrupt is a
# failed recovery on that same poll: an unrelated composer draft is left alone,
# nothing is typed over it, and one alarm names the doorbell's status instead
# of passing the spent slot off as a delivered redirect.
test_watcher_recovery_doorbell_failure_alarms_at_once() {
  local dir rec draft
  dir=$(recover_case recover-ring-fails "kind=secondmate" "harness=codex")
  draft="$dir/draft.capture"
  printf '╭────────────────────╮\n│ a half-typed draft │\n╰────────────────────╯\n' > "$draft"
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "routed ask")
  age_path "$rec"
  RECOVER_CAPTURE=$draft recover_check "$dir"
  [ "$(recover_interrupts "$dir")" = 1 ] || fail "the recovery interrupt was not sent once:"$'\n'"$(cat "$dir/control.log")"
  [ ! -s "$dir/send.log" ] || fail "the doorbell was typed over an unrelated composer draft:"$'\n'"$(cat "$dir/send.log")"
  grep -c 'steering-inbox recovery doorbell failed' "$dir/state/.wake-queue" 2>/dev/null | grep -qx 1 \
    || fail "a failed recovery doorbell did not alarm exactly once on the same poll:"$'\n'"$(cat "$dir/state/.wake-queue" 2>/dev/null)"
  grep -qF 'doorbell exited 1,' "$dir/state/.wake-queue" || fail "the alarm did not name the doorbell's status 1"
  ! grep -qF 'automatic recovery already interrupted and redirected it' "$dir/state/.wake-queue" \
    || fail "a failed doorbell was reported as a completed redirect:"$'\n'"$(cat "$dir/state/.wake-queue")"
  [ "$(cat "$dir/state/t1.inbox/.escalated" 2>/dev/null)" = 001.msg ] || fail "the alarm did not mark the record escalated"
  RECOVER_CAPTURE=$draft recover_check "$dir"
  [ "$(recover_interrupts "$dir")" = 1 ] && [ "$(grep -c 'recovery doorbell failed' "$dir/state/.wake-queue")" = 1 ] \
    || fail "the escalated record was interrupted or alarmed again"
  pass "watcher: a recovery doorbell that cannot be typed after a successful interrupt alarms at once and leaves the composer draft alone"
}

# Claiming a slot and restarting the ladder are one step: when the ladder
# cannot be restarted after the slot would be written, no slot is spent and
# no interrupt is sent, and the alarm names the bookkeeping it could not write.
test_watcher_recovery_ladder_failure_spends_no_slot() {
  local dir rec
  dir=$(recover_case recover-ladder-unwritable "kind=secondmate" "harness=codex" "spawn_gen=g1")
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "routed ask")
  age_path "$rec"
  mkdir "$dir/state/t1.inbox/.ring-state"
  recover_check "$dir"
  [ "$(recover_interrupts "$dir")" = 0 ] || fail "unwritable ladder bookkeeping still interrupted"
  grep -q 'recovery bookkeeping unwritable' "$dir/state/.wake-queue" \
    || fail "unwritable ladder bookkeeping did not surface:"$'\n'"$(cat "$dir/state/.wake-queue" 2>/dev/null)"
  rmdir "$dir/state/t1.inbox/.ring-state"
  [ "$(inbox_lib "$dir/state" fm_task_inbox_recover_next "$dir/state" t1 "$rec" g1)" = 1 ] \
    || fail "a failed ladder restart silently spent a recovery slot"
  grep -qF '.ring-state' "$dir/state/.wake-queue" \
    || fail "the alarm did not name the ladder it could not write:"$'\n'"$(cat "$dir/state/.wake-queue")"
  pass "watcher: a ladder that cannot be restarted spends no recovery slot, sends no interrupt and alarms naming it"
}

# Recovery is chosen from the stuck-busy flag, never by searching the reason
# text, so a busy-bookkeeping failure whose paths contain "stuck-busy" still
# alarms as bookkeeping and interrupts nothing.
test_watcher_busy_bookkeeping_failure_never_recovers() {
  local dir
  dir=$(busy_case busy-stuck-busy-unwritable)
  fm_write_meta "$dir/state/t1.meta" "window=sess:fm-t1" "kind=secondmate" "harness=grok"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/control.log"\n' "$dir" > "$dir/fakebin/fm-control"
  chmod +x "$dir/fakebin/fm-control"
  : > "$dir/control.log"
  mkdir "$dir/state/t1.inbox/.busy-state"
  FM_CONTROL_BIN="$dir/fakebin/fm-control" busy_steer_check "$dir"
  grep -q 'busy bookkeeping unwritable' "$dir/state/.wake-queue" \
    || fail "a busy-bookkeeping failure did not alarm as bookkeeping:"$'\n'"$(cat "$dir/state/.wake-queue" 2>/dev/null)"
  [ ! -s "$dir/control.log" ] || fail "a busy-bookkeeping failure interrupted the secondmate"
  pass "watcher: a busy-bookkeeping failure alarms as bookkeeping and never triggers recovery"
}

# The product ceiling is 300s. It reports once before the recovery ladder and
# leaves the record on that ladder. These cases do not export the fixture opt-out.
test_due_action_age_ceiling_leaves_a_young_record_on_the_ladder() {
  local dir state rec out
  dir=$(setup_watch_case due-young)
  state="$dir/state"
  fm_write_meta "$state/t1.meta" "window=sess:fm-t1" "kind=secondmate" "harness=grok"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "young steer")
  age_by "$rec" 10
  out=$(FM_TASK_INBOX_GRACE_SECS=0 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  case "$out" in
    ring\ *) ;;
    *) fail "a 10s secondmate record left the ring ladder: $out" ;;
  esac

  dir=$(setup_watch_case due-old)
  state="$dir/state"
  fm_write_meta "$state/t1.meta" "window=sess:fm-t1" "kind=secondmate" "harness=grok"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "old steer")
  age_by "$rec" 310
  out=$(FM_TASK_INBOX_GRACE_SECS=0 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  case "$out" in
    escalate-age\ *) ;;
    *) fail "a 310s secondmate record did not hit the age ceiling: $out" ;;
  esac
  inbox_lib "$state" fm_task_inbox_record_age_escalated "$state" t1 "$rec"
  out=$(FM_TASK_INBOX_GRACE_SECS=0 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  case "$out" in
    ring\ *) ;;
    *) fail "a reported aged secondmate record left the ring ladder: $out" ;;
  esac

  dir=$(setup_watch_case due-ship)
  state="$dir/state"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "ship steer")
  age_path "$rec"
  out=$(FM_TASK_INBOX_GRACE_SECS=0 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  case "$out" in
    ring\ *) ;;
    *) fail "a non-secondmate record hit the secondmate age ceiling: $out" ;;
  esac
  pass "due action escalates only an aged secondmate record and still rings a younger one"
}

test_secondmate_unread_age_ceiling_reports_once_then_recovers() {
  local dir rec
  dir=$(recover_case age-ceiling "kind=secondmate" "harness=codex" "spawn_gen=g1")
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "unread steer")
  age_by "$rec" 310
  RECOVER_AGE_SECS='' recover_check "$dir"
  grep -q 'reported without another interrupt' "$dir/state/.wake-queue" \
    || fail "an aged unread instruction was not reported without another interrupt:"$'\n'"$(cat "$dir/state/.wake-queue" 2>/dev/null)"
  [ "$(recover_wakes "$dir")" = 1 ] || fail "the age ceiling did not report exactly once:"$'\n'"$(cat "$dir/state/.wake-queue" 2>/dev/null)"
  [ "$(recover_interrupts "$dir")" = 0 ] || fail "the age report interrupted the secondmate:"$'\n'"$(cat "$dir/control.log" 2>/dev/null)"
  RECOVER_AGE_SECS='' recover_check "$dir"
  [ "$(recover_interrupts "$dir")" = 1 ] || fail "automatic recovery did not run after the age report:"$'\n'"$(cat "$dir/control.log" 2>/dev/null)"
  RECOVER_AGE_SECS='' recover_check "$dir"
  [ "$(recover_interrupts "$dir")" = 2 ] || fail "the second automatic recovery did not run after the age report"
  [ "$(recover_wakes "$dir")" = 1 ] || fail "recovery after the age report alarmed early or repeated the age report"
  RECOVER_AGE_SECS='' recover_check "$dir"
  [ "$(recover_interrupts "$dir")" = 2 ] && [ "$(recover_wakes "$dir")" = 2 ] \
    || fail "spent recovery after the age report did not alarm exactly once:"$'\n'"$(cat "$dir/state/.wake-queue" 2>/dev/null)"
  pass "watcher: an unread secondmate instruction past 300s is reported once, then still recovered automatically"
}

test_watcher_busy_secondmate_is_recovered_before_alarm
test_watcher_auto_recovers_a_secondmate_twice_then_alarms_once
test_watcher_usage_limit_recover_does_not_interrupt
test_watcher_grok_usage_limit_recover_names_relaunch
test_watcher_recovers_a_record_behind_an_escalated_one
test_watcher_recovery_rings_first_only_for_a_proven_answer
test_watcher_recovery_restarts_the_ladder
test_watcher_recovery_scope_and_generation
test_watcher_recovery_waits_for_the_charter_bound
test_watcher_busy_recovery_waits_for_the_charter_bound
test_watcher_recovery_interrupt_failure_alarms_at_once
test_watcher_failed_second_recovery_is_not_reported_spent
test_watcher_recovery_doorbell_failure_alarms_at_once
test_watcher_recovery_ladder_failure_spends_no_slot
test_watcher_busy_bookkeeping_failure_never_recovers
test_due_action_age_ceiling_leaves_a_young_record_on_the_ladder
test_secondmate_unread_age_ceiling_reports_once_then_recovers

# Drive the normal watcher poll with an enrolled home and a controlled Orca
# observation boundary. The queue, inbox, locks and drain are production code.
test_droid_wake_reconciles_parent_mail() (
  local home="$TMP_ROOT/droid-parent" child="$TMP_ROOT/droid-child" state inbox rec seq gen previous test_send_log fixture_runtime_pid
  state="$home/state"
  mkdir -p "$state" "$child/state" "$child/data"
  printf '%s\n' mate > "$child/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$home" > "$child/.fm-secondmate-parent"
  # shellcheck disable=SC2030,SC2031 # Each subshell test owns its home.
  export FM_HOME="$home" FM_STATE_OVERRIDE="$state"
  unset FM_WAKE_QUEUE FM_WAKE_QUEUE_LOCK
  # shellcheck source=/dev/null
  . "$WATCH"
  fm_write_meta "$state/mate.meta" 'kind=secondmate' 'harness=droid' 'backend=orca' \
    "home=$child" "worktree=$child" "project=$child" 'window=fm-mate' 'terminal=term-1' \
    "orca_worktree_id=wt-1::$child" 'endpoint_task_id=mate' 'spawn_gen=g1' 'orca_wake_incarnation=i1'
  previous=$(bash "$ROOT/bin/fm-busy-event.sh" arm "$state" mate --state busy --source droid-hook --event user-prompt-submit)
  printf 'busy_gen=%s\n' "$previous" >> "$state/mate.meta"
  mkdir "$home/fakebin"
  cat > "$home/fakebin/orca" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_DROID_TEST_CLI_LOG"
exit 1
SH
  chmod +x "$home/fakebin/orca"
  touch "$state/.last-watcher-beat"
  PATH="$home/fakebin:$PATH" FM_DROID_TEST_CLI_LOG="$home/orca-cli.log" \
    bash "$ROOT/bin/fm-send.sh" mate --fire-and-forget 123456789012abcd 'original parent instruction' ||
    fail "ordinary parent send did not record the instruction"
  [ ! -e "$home/orca-cli.log" ] || fail "ordinary parent send bypassed watcher ownership"
  inbox="$state/mate.inbox"
  rec="$inbox/001.msg"
  grep -Fq 'original parent instruction' "$rec" || fail "original parent record was not preserved"
  mkdir "$state/.watch.lock"
  printf '%s\n' "$BASHPID" > "$state/.watch.lock/pid"
  printf '%s\n' "$FM_HOME" > "$state/.watch.lock/fm-home"
  printf '%s\n' "$WATCH_PATH" > "$state/.watch.lock/watcher-path"
  fm_pid_identity "$BASHPID" > "$state/.watch.lock/pid-identity"
  test_send_log="$home/sends"
  : > "$test_send_log"
  # shellcheck disable=SC2329 # Fixture override called by the sourced watcher.
  fm_backend_source() { [ "$1" = orca ]; }
  # shellcheck disable=SC2329 # Fixture override called by the sourced watcher.
  fm_backend_orca_terminal_facts() {
    printf 'ok\037true\037\037local\037pty\037%s\037true\037%s' "$child" "$OBSERVED_INCAR"
  }
  fixture_runtime_pid=$BASHPID
  printf 'orca_wake_process=%s\n' "$(fm_pid_identity "$fixture_runtime_pid")" >> "$state/mate.meta"
  # shellcheck disable=SC2329 # Fixture override called by the sourced watcher.
  fm_backend_orca_session_pid() {
    [ "$1" = pty ] && printf '%s' "$fixture_runtime_pid"
  }
  # shellcheck disable=SC2329 # Fixture override called by the sourced watcher.
  fm_backend_orca_process_tree() {
    [ "$OBSERVED_AGENT" != unreadable ] || return 1
    printf '%s\t%s\n' "$fixture_runtime_pid" "$OBSERVED_AGENT"
  }
  # shellcheck disable=SC2329 # Fixture override called by the sourced watcher.
  fm_backend_composer_state() { printf empty; }
  # The child-home watcher start is the one process launch in this tick; record
  # it instead of starting a background watcher inside the fixture.
  # The tick has its own local home, so record through a fixed path.
  CHILD_WATCH_LOG="$home/child-watch"
  # shellcheck disable=SC2329 # Fixture override called by the sourced watcher.
  droid_secondmate_child_watch_ensure() { printf '%s\n' "$1" >> "$CHILD_WATCH_LOG"; }
  # shellcheck disable=SC2329 # Fixture override called by the sourced watcher.
  fm_backend_send_text_submit() {
    if [ "$TRANSPORT_AVAILABLE" = no ]; then
      printf send-failed
      return
    fi
    printf '%s\n' "$2" >> "$test_send_log"
    printf empty
  }
  OBSERVED_INCAR=i1 OBSERVED_AGENT=droid TRANSPORT_AVAILABLE=yes
  mv "$child/.fm-secondmate-parent" "$child/parent.saved"
  secondmate_wake_stall_tick || true
  [ ! -e "$child/state/.wake-queue" ] && [ ! -s "$home/sends" ] || fail "wrong-home route admitted"
  mv "$child/parent.saved" "$child/.fm-secondmate-parent"
  secondmate_wake_stall_tick || fail "Droid parent ingress failed"
  grep -Fq "parent-mail:${rec##*/}" "$child/state/.wake-queue" || fail "parent record did not produce a referenced wake"
  printf '%s\n' "$(<"$child/state/.wake-queue")" > "$home/expected-row"
  [ ! -s "$home/sends" ] || fail "busy Droid received a wake"
  mkdir "$state/.control-mate.lock"
  secondmate_wake_stall_tick || true
  [ ! -s "$home/sends" ] || fail "lifecycle contender received a wake"
  rmdir "$state/.control-mate.lock"
  gen=$(bash "$ROOT/bin/fm-busy-event.sh" arm "$state" mate --state idle --source droid-hook --event stop)
  secondmate_wake_stall_tick || true
  [ ! -s "$home/sends" ] || fail "unregistered hook generation delivered"
  sed -i "s/spawn_gen=g1/spawn_gen=g2/;s/terminal=term-1/terminal=term-2/;s/incarnation=i1/incarnation=i2/;s/busy_gen=$previous/busy_gen=$gen/" "$state/mate.meta"
  secondmate_wake_stall_tick || true
  [ ! -s "$home/sends" ] || fail "old terminal incarnation accepted"
  OBSERVED_INCAR=i2 OBSERVED_AGENT=unreadable
  secondmate_wake_stall_tick || fail "unknown runtime did not defer"
  [ ! -s "$home/sends" ] || fail "unknown runtime received a wake"
  OBSERVED_AGENT=droid
  secondmate_wake_stall_tick || fail "seed-only handshake did not defer"
  [ ! -s "$home/sends" ] || fail "arm seed was mistaken for a hook acknowledgement"
  mv "$state/mate.busy-state" "$home/arm-seed"
  secondmate_wake_stall_tick || fail "absent hook acknowledgement did not defer"
  [ ! -s "$home/sends" ] || fail "absent hook acknowledgement rang the target"
  cmp -s "$home/expected-row" "$child/state/.wake-queue" || fail "missing acknowledgement changed pending work"
  [ "$(cat "$child/.fm-secondmate-home")" = mate ] || fail "missing acknowledgement damaged child registration"
  mv "$home/arm-seed" "$state/mate.busy-state"
  bash "$ROOT/bin/fm-busy-event.sh" apply "$state" mate idle --gen "$gen" --source droid-hook --event stop >/dev/null ||
    fail "fixture hook event did not advance the armed sequence"
  sed -i 's/^orca_wake_process=/orca_wake_process=stale-/' "$state/mate.meta"
  # An undeliverable wake must not hold the lifecycle lock across its checks.
  LOCK_LOG="$home/locks"
  : > "$LOCK_LOG"
  eval "$(declare -f fm_lock_try_acquire | sed '1s/^fm_lock_try_acquire/fm_lock_try_acquire_unlogged/')"
  # shellcheck disable=SC2329 # Fixture override called by the sourced watcher.
  fm_lock_try_acquire() { printf '%s\n' "$1" >> "$LOCK_LOG"; fm_lock_try_acquire_unlogged "$@"; }
  secondmate_wake_stall_tick || fail "stale process did not defer"
  [ ! -s "$home/sends" ] || fail "a different process received a wake"
  if grep -q 'control-mate' "$LOCK_LOG"; then fail "an undeliverable wake took the lifecycle lock"; fi
  sed -i 's/^orca_wake_process=stale-/orca_wake_process=/' "$state/mate.meta"
  TRANSPORT_AVAILABLE=no
  secondmate_wake_stall_tick || fail "transport failure did not leave the wake pending"
  [ ! -s "$home/sends" ] || fail "suppressed delivery reached the endpoint"
  cmp -s "$home/expected-row" "$child/state/.wake-queue" || fail "suppressed delivery changed the pending wake"
  TRANSPORT_AVAILABLE=yes
  printf '%s\n' 0 > "$state/.watch.lock/pid"
  secondmate_wake_stall_tick || fail "wrong watcher owner did not defer"
  [ ! -s "$home/sends" ] || fail "wrong watcher owner sent a wake"
  printf '%s\n' "$BASHPID" > "$state/.watch.lock/pid"
  secondmate_wake_stall_tick || fail "replacement did not reconcile the wake"
  secondmate_wake_stall_tick || fail "duplicate poll failed"
  [ "$(cat "$home/sends")" = term-2 ] || fail "wake did not ring exactly the replacement terminal"
  grep -Fqx "$child" "$home/child-watch" || fail "parent watcher did not keep the enrolled home watcher owned"
  cmp -s "$home/expected-row" "$child/state/.wake-queue" || fail "replacement changed the pending wake"
  FM_HOME="$child" FM_STATE_OVERRIDE="$child/state" bash "$ROOT/bin/fm-wake-drain.sh" > "$home/drain" 2> "$home/drain.err" || fail "replacement drain failed"
  seq=$(cut -f2 "$home/expected-row")
  gen=$(sed -n "s/^WAKE_ACK_REQUIRED:.*--ack-through $seq --recovery-generation \\([A-Za-z0-9._-]*\\)$/\\1/p" "$home/drain.err")
  [ -n "$gen" ] || fail "replacement drain did not name the pending wake"
  mkdir -p "$inbox/handled"
  mv "$rec" "$inbox/handled/"
  FM_HOME="$child" FM_STATE_OVERRIDE="$child/state" bash "$ROOT/bin/fm-wake-drain.sh" --ack-through "$seq" --recovery-generation "$gen" >/dev/null 2>&1 || fail "replacement ack failed"
  secondmate_wake_stall_tick || fail "post-ack poll failed"
  [ ! -s "$child/state/.wake-queue" ] && [ "$(cat "$home/sends")" = term-2 ] || fail "acknowledged wake was recreated"
  STATE="$child/state" FM_WAKE_QUEUE="$child/state/.wake-queue" FM_WAKE_QUEUE_LOCK="$child/state/.wake-queue.lock" \
    fm_wake_append check fixture-event 'check: independent child event' ||
    fail "could not queue a child event after acknowledgement"
  secondmate_wake_stall_tick || fail "watcher did not re-arm"
  secondmate_wake_stall_tick || fail "re-armed watcher could not poll twice"
  [ "$(cat "$home/sends")" = $'term-2\nterm-2' ] || fail "new wake did not ring once after acknowledgement"
  cp "$child/state/.wake-queue" "$home/expected-row"
  gen=$(bash "$ROOT/bin/fm-busy-event.sh" arm "$state" mate --state idle --source droid-hook --event stop)
  sed -i "s/spawn_gen=g2/spawn_gen=g3/;s/terminal=term-2/terminal=term-3/;s/incarnation=i2/incarnation=i3/;s/^busy_gen=.*/busy_gen=$gen/" "$state/mate.meta"
  OBSERVED_INCAR=i3
  bash "$ROOT/bin/fm-busy-event.sh" apply "$state" mate idle --gen "$gen" --source droid-hook --event stop >/dev/null ||
    fail "replacement hook event did not advance the armed sequence"
  secondmate_wake_stall_tick || fail "confirmed ring from old generation blocked its replacement"
  cmp -s "$home/expected-row" "$child/state/.wake-queue" || fail "replacement changed the already-rung wake"
  [ "$(cat "$home/sends")" = $'term-2\nterm-2\nterm-3' ] || fail "already-rung wake did not reach the replacement once"
  FM_HOME="$child" FM_STATE_OVERRIDE="$child/state" bash "$ROOT/bin/fm-wake-drain.sh" > "$home/drain" 2> "$home/drain.err" ||
    fail "replacement could not drain the already-rung wake"
  seq=$(cut -f2 "$home/expected-row")
  gen=$(sed -n "s/^WAKE_ACK_REQUIRED:.*--ack-through $seq --recovery-generation \([A-Za-z0-9._-]*\)$/\1/p" "$home/drain.err")
  [ -n "$gen" ] || fail "drain did not identify the already-rung wake"
  FM_HOME="$child" FM_STATE_OVERRIDE="$child/state" bash "$ROOT/bin/fm-wake-drain.sh" --ack-through "$seq" --recovery-generation "$gen" >/dev/null 2>&1 ||
    fail "replacement could not acknowledge the already-rung wake"
  [ ! -s "$child/state/.wake-queue" ] || fail "acknowledged wake persisted"
  pass "Droid watcher binds parent ingress, leaves a busy or stale target alone and reconciles the same wake through replacement acknowledgement"
)
test_droid_wake_reconciles_parent_mail

# A Droid mate keeps the parent's bounded stall notification: a frozen child
# queue alarms the parent once past the stall interval without the generic
# idle ring, and a failing Droid tick for one mate neither stops the loop nor
# hides that alarm.
test_droid_frozen_queue_still_alarms_the_parent() (
  local home="$TMP_ROOT/droid-stall-parent" child="$TMP_ROOT/droid-stall-child" state out
  state="$home/state"
  mkdir -p "$state" "$child/state"
  printf '%s\n' mate > "$child/.fm-secondmate-home"
  printf '100\t7\tcheck\trouted\tcheck: routed row\n' > "$child/state/.wake-queue"
  # shellcheck disable=SC2030,SC2031 # Each subshell test owns its home.
  export FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_SECONDMATE_WAKE_STALL_SECS=5
  unset FM_WAKE_QUEUE FM_WAKE_QUEUE_LOCK
  # shellcheck source=/dev/null
  . "$WATCH"
  fm_write_meta "$state/mate.meta" 'kind=secondmate' 'harness=droid' 'backend=orca' \
    "home=$child" "worktree=$child" 'window=fm-mate' 'terminal=term-1'
  RING_LOG="$home/rings"; WAKE_LOG="$home/wakes"; TICK_LOG="$home/ticks"
  : > "$RING_LOG"; : > "$WAKE_LOG"; : > "$TICK_LOG"
  # shellcheck disable=SC2329 # Fixture overrides called by the sourced watcher.
  secondmate_in_active_turn() { return 1; }
  # shellcheck disable=SC2329
  secondmate_idle_ring_safe() { return 0; }
  # shellcheck disable=SC2329
  secondmate_ring_to_drain() { printf '%s\n' "$1" >> "$RING_LOG"; }
  # shellcheck disable=SC2329
  wake() { printf '%s\n' "$1" >> "$WAKE_LOG"; }
  # shellcheck disable=SC2329
  droid_secondmate_wake_tick() { printf '%s\n' "$1" >> "$TICK_LOG"; return 1; }
  FM_WATCH_NOW=1000
  out=$(secondmate_wake_stall_tick 2>&1) || fail "a failing Droid tick stopped the watcher loop: $out"
  assert_contains "$out" "Droid secondmate mate wake tick failed" "a failing Droid tick should be logged"
  [ ! -s "$WAKE_LOG" ] || fail "a fresh row alarmed before the stall interval"
  FM_WATCH_NOW=1005
  secondmate_wake_stall_tick 2>/dev/null || fail "the second poll stopped the watcher loop"
  [ "$(grep -c '^mate$' "$TICK_LOG")" = 2 ] || fail "the Droid tick did not run on every poll"
  [ ! -s "$RING_LOG" ] || fail "a Droid mate received the generic idle ring"
  grep -Fq 'check: secondmate wake-loop stalled: mate=mate row=7 idle=5s' "$WAKE_LOG" ||
    fail "a frozen Droid queue did not alarm the parent: $(cat "$WAKE_LOG")"
  grep -Fq 'secondmate-wake-loop-mate-100-7' "$state/.wake-queue" ||
    fail "the Droid stall alarm was not queued durably"
  # shellcheck disable=SC2034 # Read by the sourced watcher's clock.
  FM_WATCH_NOW=1010
  secondmate_wake_stall_tick 2>/dev/null || fail "the third poll stopped the watcher loop"
  [ "$(wc -l < "$WAKE_LOG")" -eq 1 ] || fail "the same frozen Droid row alarmed twice"
  pass "a frozen Droid queue alarms the parent once and a failing Droid tick does not stop the loop"
)
test_droid_frozen_queue_still_alarms_the_parent
