#!/usr/bin/env bash
# tests/fm-daemon.test.sh - supervise-daemon classifiers, the captain-relevant
# status-phrase matrix (a product contract), escalation batching/dedupe,
# decision-owned queued-row suppression, afk presence-gating, and the
# injection-hardening units that an e2e cannot deterministically reach
# (persistent-Enter-swallow, max-defer wedge alarms, fm-send typed-plane swallow
# reporting, composer-pending ANSI parsing). The operator-visible inject flow
# lives in fm-afk-inject-e2e and fm-wake-daemon-lifecycle-e2e.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

DAEMON="$ROOT/bin/fm-supervise-daemon.sh"
AFK_START="$ROOT/bin/fm-afk-start.sh"
# Source the daemon's pure functions once. Its main loop is skipped under sourcing
# via a BASH_SOURCE guard, so only classify_*/housekeeping/escalate_*/afk_* and the
# pane/submit helpers become defined.
if [ -z "${FM_TEST_DAEMON_SOURCED:-}" ]; then
  export FM_TEST_DAEMON_SOURCED=1
  # shellcheck source=bin/fm-supervise-daemon.sh
  . "$DAEMON"
fi

TMP_ROOT=$(fm_test_tmproot fm-daemon-tests)
FM_DAEMON_PRIMARY_HARNESS=claude
export FM_DAEMON_PRIMARY_HARNESS

# What the pinned claude primary received: each typed line, with every
# record-backed doorbell followed by the envelope its record holds.
delivered_digest() {  # <sent-log>
  local line record
  while IFS= read -r line; do
    printf '%s\n' "$line"
    fm_operational_doorbell_path "$line" record || continue
    cat "$record" 2>/dev/null
    printf '\n'
  done <"$1"
}

test_afk_start_refuses_when_flag_cannot_be_written() {
  local dir state out status
  dir=$(make_supercase afk-start-flag-unwritable)
  state="$dir/state"
  mkdir -p "$state/.afk"

  out=$(FM_STATE_OVERRIDE="$state" FM_SUPERVISOR_BACKEND=unsupported "$AFK_START" 2>&1)
  status=$?

  [ "$status" -ne 0 ] || fail "fm-afk-start.sh should fail when state/.afk cannot be written"
  assert_not_contains "$out" "starting supervise daemon" "fm-afk-start.sh continued into daemon startup after .afk write failure"
  assert_absent "$state/.supervise-daemon.log" "fm-afk-start.sh started the daemon after .afk write failure"
  pass "fm-afk-start.sh fails before daemon startup when the afk flag cannot be written"
}

test_afk_start_ignores_stale_pidfile_without_lock() {
  local dir state out status
  dir=$(make_supercase afk-start-stale-pidfile)
  state="$dir/state"
  printf '%s\n' "$$" > "$state/.supervise-daemon.pid"

  out=$(FM_STATE_OVERRIDE="$state" FM_SUPERVISOR_BACKEND=unsupported "$AFK_START" 2>&1)
  status=$?

  [ "$status" -ne 0 ] || fail "fm-afk-start.sh should attempt daemon startup instead of trusting a pidfile-only live pid"
  assert_contains "$out" "starting supervise daemon" "fm-afk-start.sh did not attempt daemon startup"
  assert_contains "$out" "does not support supervisor backend 'unsupported'" "daemon startup did not reach backend validation"
  assert_not_contains "$out" "daemon already running" "fm-afk-start.sh trusted a stale pidfile-only live pid"
  pass "fm-afk-start.sh ignores stale pidfile-only live pids"
}

test_afk_start_refuses_tern_supervisor_backend() {
  local dir state out status
  dir=$(make_supercase afk-start-tern-unsupported)
  state="$dir/state"

  out=$(FM_STATE_OVERRIDE="$state" FM_SUPERVISOR_BACKEND=tern "$AFK_START" 2>&1)
  status=$?

  [ "$status" -ne 0 ] || fail "fm-afk-start.sh should refuse a tern supervisor backend (away mode supports only tmux, herdr, and rex)"
  case "$out" in
    *"does not support supervisor backend 'tern'"*|*"no non-visible daemon-launch primitive for backend 'tern'"*) : ;;
    *) fail "away mode did not name tern as an unsupported supervisor backend: $out" ;;
  esac
  pass "fm-afk-start.sh refuses tern as an away-mode supervisor backend (unsupported; documented in docs/tern-backend.md)"
}

# On an Orca home the daemon must refuse at startup with a named reason rather
# than fall back to tmux firstmate:0, which there names an unrelated tmux window
# or nothing. The bound turns a daemon that starts anyway into a failure rather
# than a hung suite.
test_afk_start_refuses_orca_home_without_terminal() {
  local dir state out status
  dir=$(make_supercase afk-start-orca-no-terminal)
  state="$dir/state"

  # An empty sweep keeps this refusal off whatever live Orca terminal the suite itself is in.
  cat > "$dir/fakebin/orca" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-} ${2:-}" in
  'terminal list')
    printf '%s\n' '{"ok":true,"result":{"truncated":false,"totalCount":0,"terminals":[]}}'
    ;;
  'diagnostics memory')
    printf '%s\n' '{"ok":true,"result":{"worktrees":[]}}'
    ;;
  *) exit 91 ;;
esac
SH
  chmod +x "$dir/fakebin/orca"
  out=$(fm_run_timed 30 env PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_PANE_ALIVE=0 FM_STATE_OVERRIDE="$state" FM_BACKEND=orca \
    FM_SUPERVISOR_BACKEND='' FM_SUPERVISOR_TARGET='' TMUX_PANE='' HERDR_ENV='' HERDR_PANE_ID='' TERM_PROGRAM='' \
    "$AFK_START" 2>&1)
  status=$?

  [ "$status" -ne 124 ] || fail "daemon startup on an Orca home with no Orca terminal kept running instead of refusing"
  [ "$status" -ne 0 ] || fail "an Orca home with no Orca terminal must refuse daemon startup"
  assert_contains "$out" "found no supervisor endpoint on this Orca home: backend orca is selected but this process runs in no Orca terminal" "daemon startup did not name the Orca refusal: $out"
  assert_not_contains "$out" "firstmate:0" "an Orca home must not fall back to the tmux default target"
  assert_not_contains "$(cat "$state/.supervise-daemon.log" 2>/dev/null)" "daemon starting" "the daemon must not start on a refused Orca home"
  pass "fm-afk-start.sh refuses an Orca home with no Orca terminal instead of falling back to firstmate:0"
}

test_afk_start_refuses_inherited_orca_terminal_marker() {
  local dir state out status
  dir=$(make_supercase afk-start-orca-nested)
  state="$dir/state"
  mkdir -p "$dir/config"

  out=$(fm_run_timed 30 env PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_PANE_ALIVE=0 FM_STATE_OVERRIDE="$state" FM_BACKEND='' FM_BACKEND_CONFIG_DIR="$dir/config" \
    FM_SUPERVISOR_BACKEND='' FM_SUPERVISOR_TARGET='' TMUX_PANE='' HERDR_ENV='' HERDR_PANE_ID='' \
    TERM_PROGRAM=Orca ORCA_TERMINAL_HANDLE=term_captain ZELLIJ=0 \
    "$AFK_START" 2>&1)
  status=$?

  [ "$status" -ne 124 ] || fail "daemon startup with an inherited Orca marker kept running instead of refusing"
  [ "$status" -ne 0 ] || fail "an inherited Orca marker with no direct Orca terminal must refuse daemon startup"
  assert_contains "$out" "this process carries Orca terminal term_captain but does not run directly in it (TERM_PROGRAM=Orca, inside Zellij)" "daemon startup did not name the nested-terminal refusal: $out"
  assert_not_contains "$out" "firstmate:0" "an inherited Orca marker must not fall back to the tmux default target"
  pass "fm-afk-start.sh refuses an inherited Orca terminal marker instead of falling back to firstmate:0"
}

test_afk_start_reclaims_stale_daemon_lock_reused_pid() {
  local dir state out status lock
  dir=$(make_supercase afk-start-stale-lock-reused-pid)
  state="$dir/state"
  lock="$state/.supervise-daemon.lock"
  mkdir -p "$lock"
  printf '%s\n' "$$" > "$state/.supervise-daemon.pid"
  printf '%s\n' "$$" > "$lock/pid"
  printf '%s\n' "stale daemon identity" > "$lock/pid-identity"

  out=$(FM_STATE_OVERRIDE="$state" FM_SUPERVISOR_BACKEND=unsupported "$AFK_START" 2>&1)
  status=$?

  [ "$status" -ne 0 ] || fail "fm-afk-start.sh should attempt daemon startup after rejecting a reused-pid lock"
  assert_contains "$out" "starting supervise daemon" "fm-afk-start.sh did not attempt daemon startup after rejecting the stale lock"
  assert_contains "$out" "does not support supervisor backend 'unsupported'" "daemon startup did not reach backend validation after stale lock cleanup"
  assert_not_contains "$out" "daemon already running" "fm-afk-start.sh trusted a stale daemon lock with a reused pid"
  assert_not_contains "$out" "another fm-supervise-daemon is already running" "daemon singleton lock still trusted the reused pid"
  pass "fm-afk-start.sh reclaims stale daemon locks whose live pid identity no longer matches"
}

test_daemon_state_root_uses_fm_home() {
  local dir home override out
  dir=$(make_supercase daemon-fm-home)
  home="$dir/firstmate-home"
  override="$dir/override-state"
  mkdir -p "$home" "$override"

  out=$(FM_HOME="$home" FM_STATE_OVERRIDE='' _state_root)
  [ "$out" = "$home/state" ] || fail "daemon state root ignored FM_HOME: $out"

  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$override" _state_root)
  [ "$out" = "$override" ] || fail "daemon state root ignored FM_STATE_OVERRIDE: $out"

  pass "supervise daemon state root is scoped by FM_HOME"
}

# Byte size of a status log: the daemon records escalation progress as a
# position in the append-only stream, so a fixture that means "already escalated
# through here" writes that position.
log_size() { LC_ALL=C wc -c < "$1" | tr -d '[:space:]'; }

seen_through() {  # <state> <task>
  local state=$1 task=$2 key ident
  key=$(printf '%s' "$task" | tr ':/.' '___')
  ident=$(_fm_open_decisions_file_ident "$state/$task.status")
  printf '%s@%s' "$(log_size "$state/$task.status")" "$ident" > "$state/.subsuper-seen-status-$key"
}

# The reported bug in away mode: the captain is away, a worker reports something
# the captain must hear, then keeps appending routine progress. Classifying only
# the last line self-handles the wake and the work stalls silently until the
# captain returns.
test_classify_signal_skips_turn_end_markers() {
  local dir state reader turn status out
  dir=$(make_supercase signal-turn-end); state="$dir/state"
  reader="$dir/identity-reader"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$reader"; chmod +x "$reader"
  turn="$state/task.turn-ended"; : > "$turn"
  out=$(FM_STATUS_IDENTITY_READER="$reader" classify_signal "$turn" "$state")
  case "$out" in self\|routine\ signal:*) ;;
    *) fail "an empty turn-end marker was not routine under unavailable identity: $out" ;;
  esac
  status="$state/task.status"
  printf 'blocked: release approval required\nworking: preparing notes\n' > "$status"
  out=$(classify_signal "$turn $status" "$state")
  case "$out" in escalate\|*"blocked: release approval required"*) ;;
    *) fail "a mixed turn-end and actionable status batch did not name the status event: $out" ;;
  esac
  pass "turn-end markers stay routine while mixed actionable status batches escalate"
}

test_classify_signal_survives_a_later_routine_append() {
  local dir state out
  dir=$(make_supercase classify-masked)
  state="$dir/state"

  printf 'working: setup\nblocked [key=release]: cannot reach the release host\nfailed: release verification broke\nworking: retrying the upload\n' \
    > "$state/mask-b1.status"
  out=$(FM_STATE_OVERRIDE="$state" classify_signal "$state/mask-b1.status" "$state")
  case "$out" in
    escalate\|*) ;;
    *) fail "a blocker hidden behind a later working: line was self-handled: $out" ;;
  esac
  case "$out" in
    *"blocked [key=release]: cannot reach the release host"*"failed: release verification broke"*) ;;
    *) fail "the escalation did not report every actionable event before its endpoint: $out" ;;
  esac

  # The captain-reported shape: a finished release/install followed by routine
  # cleanup chatter must still reach an away captain.
  printf 'working: publishing\ndone: release 1.4.0 published and installed\nworking: cleaning the build dir\n' \
    > "$state/mask-r1.status"
  out=$(FM_STATE_OVERRIDE="$state" classify_signal "$state/mask-r1.status" "$state")
  case "$out" in
    escalate\|*) ;;
    *) fail "a release/install completion hidden behind later routine appends was self-handled: $out" ;;
  esac
  case "$out" in
    *"done: release 1.4.0 published and installed"*) ;;
    *) fail "the escalation named the routine line instead of the completion: $out" ;;
  esac

  # Once escalated through the end of the log, a further routine append is
  # routine again: the fix must not turn every later signal into a re-escalation.
  seen_through "$state" "mask-b1"
  printf 'working: still retrying\n' >> "$state/mask-b1.status"
  out=$(FM_STATE_OVERRIDE="$state" classify_signal "$state/mask-b1.status" "$state")
  case "$out" in
    self\|*) ;;
    *) fail "a routine append after the blocker was escalated re-escalated it: $out" ;;
  esac
  pass "an actionable event is escalated to an away captain despite later routine appends"
}

# The away-mode backstop must reach the same event when the per-wake path never
# ran, which is exactly what it exists for.
test_classification_commits_its_captured_endpoint() {
  local dir state capture out captured
  dir=$(make_supercase captured-endpoint); state="$dir/state"
  capture="$dir/endpoints"
  printf 'done: first release complete\n' > "$state/race-r1.status"
  out=$(FM_STATUS_SPAN_ENDPOINT_FILE="$capture" \
    classify_signal "$state/race-r1.status" "$state")
  case "$out" in escalate\|*) ;; *) fail "the first event did not classify actionable: $out" ;; esac
  captured=$(log_size "$state/race-r1.status")
  printf 'failed: second release verification failed\n' >> "$state/race-r1.status"
  mark_escalated_seen "$state" "$capture"
  [ "$(status_seen_offset "$state" race-r1)" = "$captured" ] \
    || fail "the daemon advanced past bytes appended after classification"
  out=$(classify_signal "$state/race-r1.status" "$state")
  case "$out" in
    escalate\|*"failed: second release verification failed"*) ;;
    *) fail "an event appended between classification and commit was lost: $out" ;;
  esac
  pass "the daemon commits exactly the endpoint captured by classification"
}

test_stale_masked_event_escalates_at_captured_endpoint() {
  local dir state key out
  dir=$(make_supercase stale-masked); state="$dir/state"
  printf 'blocked: release host unavailable\nworking: retrying upload\n' > "$state/stale-r2.status"
  FM_ESCALATE_BATCH_SECS=999 handle_wake "stale: sess:fm-stale-r2" "$state"
  out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
  case "$out" in *"blocked: release host unavailable"*) ;; *) fail "a stale wake hid the blocker behind routine progress: $out" ;; esac
  key=$(printf '%s' stale-r2 | tr ':/.' '___')
  [ "$(status_seen_offset "$state" stale-r2)" = "$(log_size "$state/stale-r2.status")" ] \
    || fail "the stale escalation did not commit its captured endpoint"
  pass "a stale wake escalates a blocker hidden by later progress"
}

test_stale_read_failure_surfaces_without_advancing_seen() {
  local dir state key out
  dir=$(make_supercase stale-unreadable); state="$dir/state"
  printf 'working: retrying upload\n' > "$state/stale-r3.status"
  key=$(printf '%s' stale-r3 | tr ':/.' '___')
  printf '3@%s' "$(_fm_open_decisions_file_ident "$state/stale-r3.status")" \
    > "$state/.subsuper-seen-status-$key"
  (
    # shellcheck disable=SC2329 # Invoked indirectly by the function under test.
    _fm_status_read_span() { return 1; }
    FM_ESCALATE_BATCH_SECS=999 handle_wake "stale: sess:fm-stale-r3" "$state"
  )
  out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
  case "$out" in *"unreadable status span"*) ;; *) fail "a stale span read failure was silently absorbed" ;; esac
  [ "$(status_seen_offset "$state" stale-r3)" = 3 ] \
    || fail "a stale span read failure advanced the daemon seen marker"
  pass "a stale span read failure surfaces without advancing its marker"
}

test_recreated_status_rejects_captured_identity() {
  local dir state reader record rest endpoint ident out
  dir=$(make_supercase recreated-identity); state="$dir/state"
  reader="$dir/identity-reader"
  cat > "$reader" <<EOF
#!/usr/bin/env bash
cat "$dir/identity-value"
EOF
  chmod +x "$reader"
  printf '1:2:old-birth' > "$dir/identity-value"
  printf 'done: old task complete\n' > "$state/reused-r4.status"
  record=$(FM_STATUS_IDENTITY_READER="$reader" \
    status_span_first_actionable_record "$state/reused-r4.status" 0)
  endpoint=${record%%$'\t'*}; rest=${record#*$'\t'}; ident=${rest%%$'\t'*}
  rm -f "$state/reused-r4.status"
  printf 'blocked: replacement task needs captain\nworking: routine padding after replacement\n' \
    > "$state/reused-r4.status"
  printf '1:2:new-birth' > "$dir/identity-value"
  FM_STATUS_IDENTITY_READER="$reader" mark_status_seen "$state" reused-r4 "$endpoint" "$ident"
  [ ! -e "$state/.subsuper-seen-status-reused-r4" ] \
    || fail "a stale captured identity advanced the replacement task marker"
  out=$(FM_STATUS_IDENTITY_READER="$reader" classify_signal "$state/reused-r4.status" "$state")
  case "$out" in escalate\|*"blocked: replacement task needs captain"*) ;;
    *) fail "the replacement task blocker did not surface after identity rejection: $out" ;;
  esac
  pass "a recreated status rejects the old captured identity"
}

test_unverifiable_identity_surfaces_without_marker() {
  local dir state reader key out
  dir=$(make_supercase unverifiable-identity); state="$dir/state"
  reader="$dir/identity-reader"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$reader"; chmod +x "$reader"
  printf 'working: routine progress\n' > "$state/unknown-r5.status"
  key=$(printf '%s' unknown-r5 | tr ':/.' '___')
  (
    FM_STATUS_IDENTITY_READER="$reader" FM_ESCALATE_BATCH_SECS=999 \
      handle_wake "signal: $state/unknown-r5.status" "$state"
  )
  out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
  case "$out" in *"unreadable status span"*) ;; *) fail "an unverifiable identity was silently absorbed" ;; esac
  [ "$(status_seen_offset "$state" unknown-r5)" = 0 ] \
    || fail "an unverifiable identity advanced the daemon classification position"
  pass "an unverifiable status identity surfaces without advancing markers"
}

test_status_read_failure_surfaces_without_advancing_seen() {
  local dir state key out
  dir=$(make_supercase unreadable-span); state="$dir/state"
  printf 'done: release complete\n' > "$state/read-r1.status"
  key=$(printf '%s' read-r1 | tr ':/.' '___')
  printf '3@%s' "$(_fm_open_decisions_file_ident "$state/read-r1.status")" \
    > "$state/.subsuper-seen-status-$key"
  (
    # shellcheck disable=SC2329 # Invoked indirectly by the function under test.
    last_status_line() { return 0; }
    # shellcheck disable=SC2329 # Invoked indirectly by the function under test.
    _fm_status_read_span() { return 1; }
    FM_ESCALATE_BATCH_SECS=999 handle_wake "signal: $state/read-r1.status" "$state"
  )
  out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
  case "$out" in *"unreadable status span"*) ;; *) fail "a status span read failure was silently absorbed" ;; esac
  [ "$(status_seen_offset "$state" read-r1)" = 3 ] \
    || fail "a status span read failure advanced the daemon seen marker"
  pass "a status read failure surfaces without advancing the daemon suppressor"
}

test_catchall_advances_routine_then_surfaces_append() {
  local dir state out
  dir=$(make_supercase catchall-routine); state="$dir/state"
  printf 'working: routine history\nworking: still routine\n' > "$state/routine-r6.status"
  rm -f "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  [ "$(status_seen_offset "$state" routine-r6)" = "$(log_size "$state/routine-r6.status")" ] \
    || fail "routine catch-all classification did not advance its captured endpoint"
  printf 'blocked: appended after routine endpoint\n' >> "$state/routine-r6.status"
  rm -f "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
  case "$out" in *"blocked: appended after routine endpoint"*) ;;
    *) fail "an actionable append after the routine endpoint did not surface: $out" ;;
  esac
  pass "catch-all routine scans advance before later actionable appends"
}

test_escalation_buffer_failure_retains_wake_and_position() {
  local dir state fakebin buffer out
  dir=$(make_supercase escalation-write-failure); state="$dir/state"; fakebin="$dir/daemon-bin"
  buffer="$state/.subsuper-escalations"
  printf 'blocked: release approval required\nworking: preparing notes\n' > "$state/write-r1.status"
  mkdir -p "$fakebin" "$buffer"
  cat > "$fakebin/fm-wake-drain.sh" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = --ack-through ]; then printf '%s\n' ack >> "$dir/acked"; exit 0; fi
printf '1\t1\tsignal\twrite-r1.status\tsignal: $state/write-r1.status\n'
printf 'WAKE_ACK_REQUIRED: retry --ack-through 1 --recovery-generation gen\n' >&2
EOF
  chmod +x "$fakebin/fm-wake-drain.sh"

  ! FM_DAEMON_DIR="$fakebin" handle_durable_wakes fallback "$state" 2>/dev/null \
    || fail "an unwritable escalation buffer acknowledged the wake"
  [ ! -e "$dir/acked" ] || fail "a wake was acknowledged before its escalation was buffered"
  [ "$(status_seen_offset "$state" write-r1)" = 0 ] \
    || fail "a failed escalation append advanced the classification position"

  rmdir "$buffer"
  FM_DAEMON_DIR="$fakebin" handle_durable_wakes fallback "$state" \
    || fail "the wake did not recover after the escalation buffer became writable"
  out=$(cat "$buffer" 2>/dev/null || true)
  case "$out" in *"blocked: release approval required"*) ;;
    *) fail "the recovered wake did not buffer its actionable event: $out" ;;
  esac
  [ "$(status_seen_offset "$state" write-r1)" = "$(log_size "$state/write-r1.status")" ] \
    || fail "successful buffering did not advance the classification position"
  [ "$(wc -l < "$dir/acked" | tr -d ' ')" = 1 ] \
    || fail "the recovered durable wake was not acknowledged exactly once"
  pass "failed escalation writes retain durable wakes and classification positions"
}

test_busy_inbox_escalation_reaches_supervision() {
  local variant=$1 mode=$2 dir state task=busy-inbox win gen pane reason detail buffer sent drain
  dir=$(make_supercase "busy-inbox-$variant-$mode"); state="$dir/state"
  win="sess:fm-$task"; pane="$dir/pane.txt"; sent="$dir/sent.log"
  buffer="$state/.subsuper-escalations"; drain="$dir/daemon-bin"
  printf '%s\n' "$mode" > "$state/.afk"
  printf 'working: processing instructions\n' > "$state/$task.status"
  fm_write_meta "$state/$task.meta" "window=$win" "backend=tmux" "harness=claude"
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" "$task")
  "$ROOT/bin/fm-busy-event.sh" apply "$state" "$task" busy --gen "$gen" \
    --source claude-hook --event UserPromptSubmit
  printf 'Question awaiting an answer\n' > "$pane"
  PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$pane" \
    stale_window_is_busy "$win" "$state" || fail "inbox consumer fixture is not busy"
  case "$variant" in
    stuck)
      detail="unread firstmate instruction: stuck-busy after 2 consecutive busy-deferred due doorbells; $state/$task.inbox/001.msg stays unhandled and no doorbell was typed; inspect the worker"
      ;;
    write)
      detail="steering-inbox busy bookkeeping unwritable: $state/$task.inbox/.busy-state cannot be written while $state/$task.inbox/001.msg stays unhandled; inspect the inbox directory"
      ;;
    reset)
      detail="steering-inbox busy bookkeeping unwritable: $state/$task.inbox/.busy-state cannot be reset after a non-busy check; inspect the inbox directory"
      ;;
  esac
  reason="stale: $win ($detail)"
  mkdir "$drain"
  cat > "$drain/fm-wake-drain.sh" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = --ack-through ]; then printf '%s\n' ack >> "$dir/acked"; exit 0; fi
if [ "\${FM_TEST_WAKE_FALLBACK:-0}" != 1 ]; then
  printf '1\t1\tstale\t$win\t%s\n' "$reason"
fi
printf 'WAKE_ACK_REQUIRED: inbox --ack-through 1 --recovery-generation gen\n' >&2
EOF
  chmod +x "$drain/fm-wake-drain.sh"
  FM_DAEMON_DIR="$drain" FM_ESCALATE_BATCH_SECS=999999 handle_durable_wakes "$reason" "$state" \
    || fail "$variant $mode inbox wake was not handled"
  [ "$(cat "$buffer" 2>/dev/null)" = "${reason#stale: }" ] \
    || fail "$variant $mode inbox escalation was absorbed before supervision"
  [ "$(cat "$dir/acked")" = ack ] || fail "buffered inbox wake was not acknowledged once"
  [ "$(status_seen_offset "$state" "$task")" = 0 ] || fail "inbox escalation consumed worker status"
  [ ! -e "$state/.subsuper-stale-$task" ] || fail "inbox escalation entered transient stale recovery"
  PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=0 FM_ESCALATE_BATCH_SECS=999999 housekeeping "$state"
  [ "$(cat "$buffer")" = "${reason#stale: }" ] || fail "busy housekeeping lost the inbox escalation"
  printf '❯ \n' > "$pane"
  PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_SENT="$sent" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_SUPERVISOR_BACKEND=tmux FM_SUPERVISOR_TARGET=sess:supervisor escalate_flush "$state" \
    || fail "$variant $mode inbox escalation flush failed"
  if [ "$mode" = quiet ]; then
    [ ! -s "$sent" ] || fail "quiet inbox escalation reached the composer"
    [ "$(cat "$buffer")" = "${reason#stale: }" ] || fail "quiet flush lost the inbox escalation"
  else
    assert_contains "$(delivered_digest "$sent")" "${reason#stale: }" "supervisor digest lost the inbox reason"
    [ ! -s "$buffer" ] || fail "delivered inbox escalation stayed buffered"
  fi

  rm "$buffer" "$dir/acked"
  mkdir "$buffer"
  ! FM_DAEMON_DIR="$drain" FM_ESCALATE_BATCH_SECS=999999 handle_durable_wakes "$reason" "$state" 2>/dev/null \
    || fail "unwritable inbox escalation buffer acknowledged its wake"
  [ ! -e "$dir/acked" ] || fail "failed inbox buffering acknowledged the wake"
  rmdir "$buffer"
  FM_DAEMON_DIR="$drain" FM_ESCALATE_BATCH_SECS=999999 FM_TEST_WAKE_FALLBACK=1 \
    handle_durable_wakes "$reason" "$state" || fail "inbox fallback reason did not recover"
  [ "$(cat "$buffer")" = "${reason#stale: }" ] || fail "fallback lost the inbox escalation"
  [ "$(cat "$dir/acked")" = ack ] || fail "recovered inbox buffering did not acknowledge the wake"
  pass "$variant inbox escalation follows $mode delivery policy and survives buffering failure"
}

test_busy_inbox_dispatch_preserves_other_stale_reasons() {
  local dir state detail
  dir=$(make_supercase inbox-dispatch-scope); state="$dir/state"
  printf 'working: processing instructions\n' > "$state/ordinary.status"
  for detail in \
    '' \
    'busy for 4000s without a turn boundary' \
    "unread firstmate instruction: $state/ordinary.inbox/001.msg still unhandled after 3 doorbell delivery attempts with an idle pane; inspect the worker" \
    'steering-inbox ladder bookkeeping unwritable: .ring-state cannot be written' \
    'steering-inbox retry mark unremovable: .retry-ring cannot be removed'; do
    FM_ESCALATE_BATCH_SECS=999999 handle_wake "stale: sess:fm-ordinary${detail:+ ($detail)}" "$state" \
      || fail "ordinary stale handling failed"
    [ ! -s "$state/.subsuper-escalations" ] || fail "inbox dispatch changed another stale reason: $detail"
    [ -e "$state/.subsuper-stale-ordinary" ] || fail "inbox dispatch bypassed ordinary stale recovery"
  done
  pass "inbox dispatch preserves ordinary stale, busy-turn, and other doorbell routing"
}

# The watcher's parked-run reason is its own current-state verdict: the lane's
# status log still declares a pause, and the status log is all this daemon reads
# for a stale pane. So the reason must reach supervision as it stands rather
# than be classified a second time into the pause it contradicts.
test_parked_run_wake_reaches_supervision_despite_the_declared_pause() {
  local dir state task=parked-run win key reason buffer
  dir=$(make_supercase parked-run-escalation); state="$dir/state"
  win="sess:fm-$task"; buffer="$state/.subsuper-escalations"
  key=$(printf '%s' "$task" | tr ':/.' '___')
  printf 'away\n' > "$state/.afk"
  printf 'paused: waiting for no-mistakes run 01RUNPARK; next status check no sooner than 10 minutes\n' \
    > "$state/$task.status"
  fm_write_meta "$state/$task.meta" "window=$win" "backend=tmux" "harness=codex"
  # The control: this lane's plain stale wake IS a declared pause to the daemon,
  # so the escalation below is the reason's doing and not the fixture's. A live
  # agent holds the endpoint, so the pause is not a dead worker (Refs #149).
  PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CURRENT_COMMAND=codex \
    FM_ESCALATE_BATCH_SECS=999999 handle_wake "stale: $win" "$state" || fail "plain stale handling failed"
  [ ! -s "$buffer" ] && [ -e "$state/.subsuper-paused-$key" ] \
    || fail "the fixture's plain stale wake was not classified as a declared pause, so it proves nothing"
  # Taken from the watcher that mints it, so a rewording there that this daemon
  # no longer recognizes fails here instead of silently absorbing the wake.
  reason=$(PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$state" bash -c '
    . "$1" && parked_gate_notice "$2" "$3" "$4" && printf "%s\n" "$PARKED_GATE_REASON"
  ' _ "$ROOT/bin/fm-watch.sh" "$win" "$task" \
    'state: parked · source: run-step · parked at fix_review: 1 finding(s) · ask-user: authority decision · run: 01RUNPARK' \
    2>/dev/null)
  [ -n "$reason" ] || fail "the watcher minted no parked-run reason for an ask-user gate"
  FM_ESCALATE_BATCH_SECS=999999 handle_wake "$reason" "$state" || fail "the parked-run wake was not handled"
  [ "$(cat "$buffer" 2>/dev/null)" = "${reason#stale: }" ] \
    || fail "the parked-run wake was absorbed as a declared pause instead of reaching supervision: $(cat "$buffer" 2>/dev/null)"
  pass "a declared pause on a parked run reaches supervision instead of being classified as the pause it contradicts"
}

test_p0_alarm_reaches_supervision_after_blocker_signal() {
  local dir state mode task=p0-alarm win reason buffer declaration
  for mode in away quiet; do
    dir=$(make_supercase "p0-alarm-$mode"); state="$dir/state"
    win="sess:fm-$task"; buffer="$state/.subsuper-escalations"
    printf '%s\n' "$mode" > "$state/.afk"
    fm_write_meta "$state/$task.meta" "window=$win" "backend=tmux" "harness=codex" "priority=0" "kind=ship"
    printf 'blocked [at=1000]: need deployment key\n' > "$state/$task.status"
    FM_ESCALATE_BATCH_SECS=999999 handle_wake "signal: $state/$task.status" "$state" \
      || fail "$mode blocker signal failed"
    [ -s "$buffer" ] || fail "$mode control blocker signal never reached supervision"
    : > "$buffer"
    reason=$(PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"; FM_WATCH_NOW=1600 p0_blocker_alarm "$2" "$3"; printf "%s\n" "$P0_BLOCKER_ALARMS"
    ' _ "$ROOT/bin/fm-watch.sh" "$win" "$task") || fail "$mode alarm mint failed"
    [ -n "$reason" ] || fail "$mode watcher did not mint the due alarm"
    FM_ESCALATE_BATCH_SECS=999999 handle_wake "$reason" "$state" || fail "$mode alarm routing failed"
    [ "$(cat "$buffer")" = "${reason#stale: }" ] \
      || fail "$mode silently absorbed the P0 alarm after seeing its blocker signal"
    [ ! -e "$state/.subsuper-stale-$task" ] || fail "$mode alarm entered ordinary stale recovery"
    # Invalid-time alarms use the same P0 delivery path, without a fake age.
    declaration='blocked [key=bad] [at=<epoch>]: need signing key'
    printf '%s\n' "$declaration" >> "$state/$task.status"
    : > "$buffer"
    reason=$(PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"; FM_WATCH_NOW=1601 p0_blocker_alarm "$2" "$3"; printf "%s\n" "$P0_BLOCKER_ALARMS"
    ' _ "$ROOT/bin/fm-watch.sh" "$win" "$task") || fail "$mode invalid-time alarm mint failed"
    case "$reason" in *"P0 blocker opening timestamp missing or malformed: $declaration"*) ;;
      *) fail "$mode did not mint the explicit invalid-time alarm" ;;
    esac
    FM_ESCALATE_BATCH_SECS=999999 handle_wake "$reason" "$state" || fail "$mode invalid-time routing failed"
    [ "$(cat "$buffer")" = "${reason#stale: }" ] || fail "$mode lost the invalid-time alarm"
  done
  pass "away and quiet preserve real P0 alarm verdicts after the blocker signal"
}

test_catchall_buffer_failure_preserves_position() {
  local dir state buffer out
  dir=$(make_supercase catchall-write-failure); state="$dir/state"
  buffer="$state/.subsuper-escalations"
  printf 'failed: release verification broke\nworking: collecting logs\n' > "$state/catch-write-r2.status"
  mkdir "$buffer"
  rm -f "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" housekeeping "$state" 2>/dev/null || true
  [ "$(status_seen_offset "$state" catch-write-r2)" = 0 ] \
    || fail "a failed catch-all append advanced the classification position"

  rmdir "$buffer"
  rm -f "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  out=$(cat "$buffer" 2>/dev/null || true)
  case "$out" in *"failed: release verification broke"*) ;;
    *) fail "the catch-all did not retry its actionable event after recovery: $out" ;;
  esac
  [ "$(status_seen_offset "$state" catch-write-r2)" = "$(log_size "$state/catch-write-r2.status")" ] \
    || fail "the recovered catch-all did not advance its classification position"
  pass "catch-all markers advance only after escalation buffering succeeds"
}

test_durable_wake_failure_retains_entire_batch() {
  local dir state fakebin attempts
  dir=$(make_supercase durable-failure); state="$dir/state"; fakebin="$dir/daemon-bin"; attempts="$dir/attempts"
  mkdir -p "$fakebin"
  cat > "$fakebin/fm-wake-drain.sh" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = --ack-through ]; then printf ack > "$dir/acked"; exit 0; fi
printf '1\t1\tsignal\ttask.status\tsignal: first\n1\t2\theartbeat\theartbeat\theartbeat\n'
printf 'WAKE_ACK_REQUIRED: retry --ack-through 2 --recovery-generation gen\n' >&2
EOF
  chmod +x "$fakebin/fm-wake-drain.sh"
  (
    FM_DAEMON_DIR="$fakebin"
    handle_wake() { printf '%s\n' "$1" >> "$attempts"; [ "$1" != 'signal: first' ]; }
    ! handle_durable_wakes fallback "$state"
  ) || fail "a failed wake classification was acknowledged"
  [ "$(wc -l < "$attempts" | tr -d ' ')" = 2 ] \
    || fail "a failed wake prevented later batch entries from being accounted"
  [ ! -e "$dir/acked" ] || fail "a partially handled durable batch was acknowledged"
  pass "classification failure retains the complete durable wake batch"
}

test_missing_status_stale_is_acknowledged_without_diagnostic() {
  local dir state fakebin
  dir=$(make_supercase durable-no-status); state="$dir/state"; fakebin="$dir/daemon-bin"
  mkdir -p "$fakebin"
  cat > "$fakebin/fm-wake-drain.sh" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = --ack-through ]; then printf '%s\n' ack >> "$dir/acked"; exit 0; fi
printf '1\t1\tstale\tmissing-r8\tstale: sess:fm-missing-r8\n'
printf 'WAKE_ACK_REQUIRED: ordinary --ack-through 1 --recovery-generation gen\n' >&2
EOF
  chmod +x "$fakebin/fm-wake-drain.sh"
  FM_DAEMON_DIR="$fakebin" handle_durable_wakes fallback "$state" \
    || fail "a stale wake without a status file was retained for retry"
  FM_DAEMON_DIR="$fakebin" handle_durable_wakes fallback "$state" \
    || fail "repeated missing-status handling became a classification failure"
  [ "$(wc -l < "$dir/acked" | tr -d ' ')" = 2 ] \
    || fail "a missing-status stale wake was not acknowledged"
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "a missing status file produced an unreadable-span escalation"
  pass "missing-status stale wakes remain ordinary and acknowledgeable"
}

test_daemon_names_its_own_acknowledgements() {
  local dir state fakebin
  dir=$(make_supercase durable-ack-names); state="$dir/state"; fakebin="$dir/daemon-bin"
  mkdir -p "$fakebin"
  cat > "$fakebin/fm-wake-drain.sh" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = --ack-through ]; then
  [ ! -e "$dir/ack-fails" ] || exit 1
  if [ -e "$dir/ack-commits-then-fails" ]; then printf '1700000000\tack\t%s\t%s\n' "\$4" "\$2" >> "$state/wake-ledger.tsv"; exit 1; fi
  printf '%s\n' "\$2" >> "$dir/acked"; exit 0
fi
printf '1\t1\tstale\tmissing-r9\tstale: sess:fm-missing-r9\n'
printf 'WAKE_ACK_REQUIRED: ordinary --ack-through %s --recovery-generation gen7\n' "\$(cat "$dir/through")" >&2
EOF
  chmod +x "$fakebin/fm-wake-drain.sh"
  printf '3\n' > "$dir/through"
  FM_DAEMON_DIR="$fakebin" handle_durable_wakes fallback "$state" || fail "the wake was not acknowledged"
  [ "$(cat "$state/.supervise-daemon.acks")" = "gen7	3" ] \
    || fail "the daemon did not name its acknowledgement: $(cat "$state/.supervise-daemon.acks" 2>&1)"
  : > "$dir/ack-fails"
  printf '4\n' > "$dir/through"
  ! FM_DAEMON_DIR="$fakebin" handle_durable_wakes fallback "$state" 2>/dev/null \
    || fail "a failed acknowledgement reported success"
  [ "$(cat "$state/.supervise-daemon.acks")" = "gen7	3" ] \
    || fail "a failed acknowledgement stayed named: $(cat "$state/.supervise-daemon.acks" 2>&1)"
  # A drain that commits its ack row and then fails keeps the daemon's name on it.
  rm -f "$dir/ack-fails"
  : > "$dir/ack-commits-then-fails"
  printf '6\n' > "$dir/through"
  ! FM_DAEMON_DIR="$fakebin" handle_durable_wakes fallback "$state" 2>/dev/null \
    || fail "a drain that failed after its ack row reported success"
  [ "$(cat "$state/.supervise-daemon.acks")" = "gen7	3
gen7	6" ] || fail "a committed acknowledgement lost its daemon name: $(cat "$state/.supervise-daemon.acks" 2>&1)"
  rm -f "$dir/ack-commits-then-fails"
  # A directory where the record goes makes the append fail.
  rm -f "$dir/ack-fails" "$state/.supervise-daemon.acks"
  mkdir "$state/.supervise-daemon.acks"
  printf '5\n' > "$dir/through"
  ! FM_DAEMON_DIR="$fakebin" handle_durable_wakes fallback "$state" 2>/dev/null \
    || fail "an acknowledgement the daemon could not name reported success"
  [ "$(cat "$dir/acked")" = 3 ] || fail "an acknowledgement the daemon could not name was made: $(cat "$dir/acked")"
  rmdir "$state/.supervise-daemon.acks"
  pass "the daemon names each acknowledgement it makes, drops a failed one, and makes none it cannot name"
}
test_transient_unreadable_signal_recovers_without_advancing() {
  local dir state fakebin out key
  dir=$(make_supercase durable-unreadable); state="$dir/state"; fakebin="$dir/daemon-bin"
  printf 'blocked: status cannot be classified\n' > "$state/unreadable-r7.status"
  mkdir -p "$fakebin"
  cat > "$fakebin/fm-wake-drain.sh" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = --ack-through ]; then printf '%s\n' ack >> "$dir/acked"; exit 0; fi
printf '1\t1\tsignal\tunreadable-r7.status\tsignal: $state/unreadable-r7.status\n'
printf 'WAKE_ACK_REQUIRED: retry --ack-through 1 --recovery-generation gen\n' >&2
EOF
  chmod +x "$fakebin/fm-wake-drain.sh"
  (
    FM_DAEMON_DIR="$fakebin"
    # shellcheck disable=SC2329 # Invoked indirectly by the function under test.
    _fm_status_read_span() { return 1; }
    handle_durable_wakes fallback "$state"
  ) || fail "an unreadable signal did not acknowledge its wake after reporting"
  out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
  case "$out" in *"unreadable status span"*) ;;
    *) fail "an unreadable durable signal did not surface its diagnostic: $out" ;;
  esac
  key=$(printf '%s' unreadable-r7 | tr ':/.' '___')
  [ "$(status_seen_offset "$state" unreadable-r7)" = 0 ] \
    || fail "an unreadable signal advanced its classification position"
  FM_DAEMON_DIR="$fakebin" handle_durable_wakes fallback "$state" \
    || fail "a readable status did not recover after a transient failure"
  out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
  case "$out" in *"blocked: status cannot be classified"*) ;;
    *) fail "the recovered status was not classified from its original position: $out" ;;
  esac
  pass "transient unreadable signals recover without advancing their position"
}

test_permission_recovery_reclassifies_catchall_status() {
  local dir state status before_ident after_ident out
  dir=$(make_supercase catchall-permission-recovery); state="$dir/state"
  status="$state/permission-r8.status"
  printf 'blocked: release approval required\nworking: preserving context\n' > "$status"
  before_ident=$(_fm_open_decisions_file_ident "$status")
  chmod 000 "$status"
  if [ -r "$status" ]; then
    chmod 600 "$status"
    pass "daemon permission recovery skipped because permissions cannot deny reads"
    return
  fi

  rm -f "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  [ "$(status_seen_offset "$state" permission-r8)" = 0 ] \
    || { chmod 600 "$status"; fail "an unreadable catch-all status advanced its classification position"; }
  rm -f "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  [ "$(grep -c 'unreadable status span' "$state/.subsuper-escalations")" = 1 ] \
    || { chmod 600 "$status"; fail "an unchanged unreadable catch-all status reported repeatedly"; }

  chmod 600 "$status"
  after_ident=$(_fm_open_decisions_file_ident "$status")
  [ "$after_ident" = "$before_ident" ] || fail "permission recovery changed the catch-all file identity"
  rm -f "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
  case "$out" in *"blocked: release approval required"*) ;;
    *) fail "the catch-all did not surface preserved content after readability recovery: $out" ;;
  esac
  [ "$(status_seen_offset "$state" permission-r8)" = "$(log_size "$status")" ] \
    || fail "the catch-all did not classify from the unadvanced position"
  pass "daemon catch-all reclassifies permission-recovered status content"
}

# A permanently unclassifiable status must not wedge supervision. The accepted
# contract is deliberately simple: report it, acknowledge the wake so an unchanged
# permanent failure cannot re-alarm on every pass, and never advance the
# classification position, so the log is classified from where it stopped once it
# becomes readable. The residual risk - no guaranteed automatic retry inside a
# crash-mid-read window - is accepted and covered by the locked startup replay.
test_permanent_classification_failure_is_reported_and_acknowledged() {
  local dir state fakebin out
  dir=$(make_supercase durable-symlink); state="$dir/state"; fakebin="$dir/daemon-bin"
  printf 'blocked: first target\n' > "$dir/target-one"
  ln -s "$dir/target-one" "$state/symlink-r9.status"
  mkdir -p "$fakebin"
  cat > "$fakebin/fm-wake-drain.sh" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = --ack-through ]; then printf '%s\n' ack >> "$dir/acked"; exit 0; fi
printf '1\t1\tsignal\tsymlink-r9.status\tsignal: $state/symlink-r9.status\n'
printf 'WAKE_ACK_REQUIRED: bounded --ack-through 1 --recovery-generation gen\n' >&2
EOF
  chmod +x "$fakebin/fm-wake-drain.sh"

  FM_DAEMON_DIR="$fakebin" handle_durable_wakes fallback "$state" \
    || fail "a permanent classification failure left its wake unacknowledged"
  out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
  case "$out" in *"unreadable status span"*) ;;
    *) fail "a permanent classification failure did not surface its diagnostic: $out" ;;
  esac
  [ "$(status_seen_offset "$state" symlink-r9)" = 0 ] \
    || fail "a classification failure advanced its position"

  rm -f "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  FM_DAEMON_DIR="$fakebin" handle_durable_wakes fallback "$state" \
    || fail "a repeated permanent failure retained its wake"
  [ "$(grep -c 'unreadable status span' "$state/.subsuper-escalations")" = 1 ] \
    || fail "an unchanged failure was reported more than once across daemon paths"
  [ "$(status_seen_offset "$state" symlink-r9)" = 0 ] \
    || fail "a repeated classification failure advanced its position"

  printf 'blocked: changed target state with a longer path\n' > "$dir/target-two-longer"
  ln -snf "$dir/target-two-longer" "$state/symlink-r9.status"
  FM_DAEMON_DIR="$fakebin" handle_durable_wakes fallback "$state" \
    || fail "a changed permanent failure retained its wake"
  [ "$(grep -c 'unreadable status span' "$state/.subsuper-escalations")" = 2 ] \
    || fail "a changed failure state did not report again exactly once"
  [ "$(status_seen_offset "$state" symlink-r9)" = 0 ] \
    || fail "a changed classification failure advanced its position"

  # Once the log is readable, its content is classified from the position that
  # was never advanced, so nothing written before the failure is lost.
  rm -f "$state/symlink-r9.status"
  printf 'blocked: readable replacement\nworking: cleanup\n' > "$state/symlink-r9.status"
  : > "$state/.subsuper-escalations"
  FM_DAEMON_DIR="$fakebin" handle_durable_wakes fallback "$state" \
    || fail "a readable replacement did not classify normally"
  out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
  case "$out" in *"blocked: readable replacement"*) ;;
    *) fail "the readable replacement was not classified from the unadvanced position: $out" ;;
  esac
  [ "$(status_seen_offset "$state" symlink-r9)" = "$(log_size "$state/symlink-r9.status")" ] \
    || fail "successful recovery did not advance through the readable replacement"
  [ "$(wc -l < "$dir/acked" | tr -d ' ')" = 4 ] \
    || fail "every durable wake should be acknowledged, including the failures"
  pass "a permanent classification failure is reported, acknowledged, and never advances its position"
}

test_catchall_scan_surfaces_a_masked_event() {
  local dir state
  dir=$(make_supercase catchall-masked)
  state="$dir/state"
  printf 'working: setup\nneeds-decision [key=release]: pick A or B\nfailed: release build broke\nworking: tidying the branch\n' \
    > "$state/catch-m1.status"
  rm -f "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  [ -s "$state/.subsuper-escalations" ] \
    || fail "the catch-all scan missed a decision hidden behind a later working: line"
  grep -F "needs-decision [key=release]: pick A or B" "$state/.subsuper-escalations" >/dev/null \
    || fail "the catch-all scan omitted the decision it found"
  grep -F "failed: release build broke" "$state/.subsuper-escalations" >/dev/null \
    || fail "the catch-all scan committed past a failure it did not report"
  # And it records progress, so the next scan does not re-fire the same event.
  : > "$state/.subsuper-escalations"
  rm -f "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "the catch-all scan re-fired an event it had already escalated"
  pass "the away-mode catch-all scan surfaces a masked event once"
}

test_classify_routine_signal_self() {
  local dir state out
  dir=$(make_supercase classify-routine)
  state="$dir/state"
  printf 'working: step 1\nworking: step 2\n' > "$state/foo-x1.status"
  out=$(FM_STATE_OVERRIDE="$state" classify_signal "$state/foo-x1.status" "$state")
  case "$out" in self\|*) pass "routine signal self-handles" ;; *) fail "routine signal did not self-handle: $out" ;; esac
}

test_classify_terminal_signal_escalates() {
  local dir state kw out
  dir=$(make_supercase classify-terminal)
  state="$dir/state"
  for kw in "done: PR https://x/y/pull/1" "needs-decision: pick A" "blocked: no perms" \
            "failed: rc 2" "PR ready https://x/y/pull/2" "checks green" \
            "ready in branch fm/t1" "merged"; do
    printf 'working\n%s\n' "$kw" > "$state/t.status"
    out=$(FM_STATE_OVERRIDE="$state" classify_signal "$state/t.status" "$state")
    case "$out" in escalate\|*) ;; *) fail "captain verb did not escalate ($kw): $out" ;; esac
  done
  pass "captain-relevant status verbs escalate"
}

test_classify_check_and_unknown_escalate() {
  local out
  out=$(classify_check "check: /s/c.check.sh: merged: https://x")
  case "$out" in escalate\|*) ;; *) fail "check did not escalate: $out" ;; esac
  out=$(classify_unknown "frobnicate: weird")
  case "$out" in escalate\|*) ;; *) fail "unknown did not fail-safe escalate: $out" ;; esac
  out=$(classify_heartbeat)
  case "$out" in self\|*) ;; *) fail "heartbeat did not self-handle: $out" ;; esac
  pass "check + unknown escalate; heartbeat self-handles"
}

test_captain_inbox_check_flushes_immediately() {
  local dir state fakebin sent capture
  dir=$(make_supercase captain-inbox-immediate)
  state="$dir/state"
  fakebin="$dir/fakebin"
  sent="$dir/sent.log"; : > "$sent"
  capture="$dir/pane.txt"; printf '\342\235\257 \n' > "$capture"
  afk_enter "$state"

  # Control: an ordinary check still waits out the batch window.
  FM_ESCALATE_BATCH_SECS=999 handle_wake "check: /s/c.check.sh: merged: https://x" "$state" \
    || fail "the ordinary check wake was not handled"
  [ -s "$state/.subsuper-escalations" ] \
    || fail "an ordinary check did not stay buffered under the batch window"
  [ ! -s "$sent" ] || fail "an ordinary check was delivered before its batch window"
  : > "$state/.subsuper-escalations"; rm -f "$state/.subsuper-escalations.since"

  # A captain inbox note bypasses the same window and is delivered at once.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_PANE_ALIVE=1 FM_FAKE_TMUX_SENT="$sent" \
    FM_FAKE_TMUX_CAPTURE="$capture" FM_ESCALATE_BATCH_SECS=999 \
    FM_SUPERVISOR_BACKEND=tmux FM_SUPERVISOR_TARGET=sess:supervisor \
    handle_wake "check: captain inbox note 123-abc - hello" "$state" \
    || fail "the captain inbox wake was not handled"
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "a captain inbox note stayed buffered behind the batch window: $(cat "$state/.subsuper-escalations")"
  delivered_digest "$sent" | grep -F 'check: captain inbox note 123-abc - hello' >/dev/null \
    || fail "the captain inbox note was not delivered immediately: $(cat "$sent")"

  # A note buffered by a deferred flush is retried on the next housekeeping
  # tick, not after the batch window.
  : > "$sent"
  escalate_add "$state" "check: captain inbox note 124-def - again" \
    || fail "the second captain inbox note was not buffered"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_PANE_ALIVE=1 FM_FAKE_TMUX_SENT="$sent" \
    FM_FAKE_TMUX_CAPTURE="$capture" FM_ESCALATE_BATCH_SECS=999 \
    FM_SUPERVISOR_BACKEND=tmux FM_SUPERVISOR_TARGET=sess:supervisor \
    housekeeping "$state"
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "housekeeping held a captain inbox note for the batch window"
  delivered_digest "$sent" | grep -F 'check: captain inbox note 124-def - again' >/dev/null \
    || fail "housekeeping did not flush the buffered captain inbox note: $(cat "$sent")"
  pass "a captain inbox note flushes immediately, bypassing the escalation batch window"
}

# An unrecognized wake escalates once per identity. Delivery acknowledges that
# exact line; a later copy does not escalate again. A different identity still
# escalates, and an identity that never flushed still escalates. Ordinary
# escalation lines are not part of that acknowledgement. A new away session
# clears the acknowledgements, so the same identity can fire again.
test_unknown_wake_ack_suppresses_handled_identity() {
  local dir state fakebin sent capture out
  dir=$(make_supercase unknown-wake-ack)
  state="$dir/state"
  fakebin="$dir/fakebin"
  sent="$dir/sent.log"; : > "$sent"
  capture="$dir/pane.txt"; printf '\342\235\257 \n' > "$capture"

  FM_ESCALATE_BATCH_SECS=999 handle_wake "frobnicate: already-handled" "$state" \
    || fail "the first unknown wake was not handled"
  [ ! -e "$state/.subsuper-unknown-acked" ] \
    || fail "an undelivered unknown wake was acknowledged"

  : > "$state/.subsuper-escalations"
  FM_ESCALATE_BATCH_SECS=999 handle_wake "frobnicate: already-handled" "$state" \
    || fail "an undelivered unknown wake did not escalate again after its buffer was lost"
  [ "$(grep -c 'unknown wake: frobnicate: already-handled' "$state/.subsuper-escalations")" = 1 ] \
    || fail "a lost undelivered unknown wake did not escalate again"

  afk_enter "$state"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_PANE_ALIVE=1 FM_FAKE_TMUX_SENT="$sent" \
    FM_FAKE_TMUX_CAPTURE="$capture" FM_ESCALATE_BATCH_SECS=0 escalate_flush "$state" \
    || fail "unknown-wake flush failed"
  grep -F 'unknown wake: frobnicate: already-handled' "$state/.subsuper-unknown-acked" >/dev/null \
    || fail "a delivered unknown wake was not acknowledged"
  [ ! -s "$state/.subsuper-escalations" ] || fail "delivered unknown wake stayed buffered"

  FM_ESCALATE_BATCH_SECS=999 handle_wake "frobnicate: already-handled" "$state" \
    || fail "an acknowledged unknown wake was not handled"
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "an acknowledged unknown wake escalated again: $(cat "$state/.subsuper-escalations")"

  FM_ESCALATE_BATCH_SECS=999 handle_wake "frobnicate: brand-new" "$state" \
    || fail "a new unknown wake was not handled"
  out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
  case "$out" in
    "unknown wake: frobnicate: brand-new") ;;
    *) fail "a new unknown wake did not escalate on its own: $out" ;;
  esac
  escalate_add "$state" "done: PR https://example.test/pull/9"
  [ "$(grep -c 'done: PR https://example.test/pull/9' "$state/.subsuper-escalations")" = 1 ] \
    || fail "an ordinary escalation was swallowed by unknown-wake acknowledgement"
  escalate_add "$state" "done: PR https://example.test/pull/9"
  [ "$(grep -c 'done: PR https://example.test/pull/9' "$state/.subsuper-escalations")" = 2 ] \
    || fail "an ordinary escalation was deduped by unknown-wake acknowledgement"

  bash -c '. "$1"; fm_afk_clear_stale_artifacts "$2"' _ "$AFK_START" "$state" \
    || fail "clearing the away-session artifacts failed"
  FM_ESCALATE_BATCH_SECS=999 handle_wake "frobnicate: already-handled" "$state" \
    || fail "an unknown wake from a prior session was not handled"
  [ "$(grep -c 'unknown wake: frobnicate: already-handled' "$state/.subsuper-escalations")" = 1 ] \
    || fail "an unknown wake acknowledged in a prior away session did not fire again"
  pass "a delivered unknown wake is acknowledged once per away session; a new one and ordinary escalations still fire"
}

# A digest that inject_msg already delivered must not be injected again just
# because the acknowledgement write failed afterwards.
test_unknown_wake_ack_failure_still_clears_delivered_digest() {
  local dir state fakebin sent capture
  dir=$(make_supercase unknown-wake-ack-failure)
  state="$dir/state"
  fakebin="$dir/fakebin"
  sent="$dir/sent.log"; : > "$sent"
  capture="$dir/pane.txt"; printf '\342\235\257 \n' > "$capture"
  mkdir -p "$state/.subsuper-unknown-acked"

  FM_ESCALATE_BATCH_SECS=999 handle_wake "frobnicate: ack-write-fails" "$state" \
    || fail "the unknown wake was not handled"
  escalate_add "$state" "done: PR https://example.test/pull/10"
  afk_enter "$state"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_PANE_ALIVE=1 FM_FAKE_TMUX_SENT="$sent" \
    FM_FAKE_TMUX_CAPTURE="$capture" FM_ESCALATE_BATCH_SECS=0 escalate_flush "$state" 2>/dev/null \
    || fail "a delivered digest was reported undelivered after its acknowledgement write failed"
  delivered_digest "$sent" | grep -F 'unknown wake: frobnicate: ack-write-fails' >/dev/null \
    || fail "the digest was not delivered: $(cat "$sent")"
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "a delivered digest stayed buffered for re-injection: $(cat "$state/.subsuper-escalations")"
  [ ! -e "$state/.subsuper-escalations.since" ] || fail "a delivered digest kept its batch timer"
  pass "a failed unknown-wake acknowledgement write does not re-inject a delivered digest"
}

test_stale_transient_self_records_marker() {
  local dir state out key
  dir=$(make_supercase stale-transient)
  state="$dir/state"
  printf 'working: building\n' > "$state/qux-w4.status"
  stale_marker_record "sess:fm-qux-w4" "$state"
  out=$(FM_STATE_OVERRIDE="$state" classify_stale "sess:fm-qux-w4" "$state")
  case "$out" in self\|*) ;; *) fail "transient stale did not self-handle: $out" ;; esac
  key=$(printf '%s' "$(window_to_task "sess:fm-qux-w4")" | tr ':/.' '___')
  [ -e "$state/.subsuper-stale-$key" ] || fail "stale marker was not recorded"
  pass "transient stale self-handles and records a persistence marker"
}

test_stale_diagnostic_wedge_survives_busy_housekeeping() {
  local case_name dir state fakebin key task win pane reason status_line action_log
  for case_name in working prior-terminal paused; do
    dir=$(make_supercase "stale-diagnostic-$case_name")
    state="$dir/state"
    fakebin="$dir/fakebin"
    task="suffix-$case_name"
    win="sess:fm-$task"
    pane="$dir/pane.txt"
    action_log="$dir/actions.log"
    reason="stale: $win (idle 500s, possible wedge, escalation 3, demand-deep-inspection: same pane has wedge-escalated 3 times in a row - do not re-absorb on the run-step/pane state alone)"
    fm_write_meta "$state/$task.meta" "window=$win" "backend=tmux"
    case "$case_name" in
      working) status_line='working: building' ;;
      prior-terminal) status_line='done: already surfaced' ;;
      paused) status_line='paused: awaiting an external dependency' ;;
    esac
    printf '%s\n' "$status_line" > "$state/$task.status"
    printf 'Working...\n' > "$pane"
    key=$(printf '%s' "$task" | tr ':/.' '___')
    echo $(( $(date +%s) - 500 )) > "$state/.subsuper-stale-$key"
    [ "$case_name" = prior-terminal ] \
      && seen_through "$state" "$task"
    [ "$case_name" = paused ] \
      && echo $(( $(date +%s) - 500 )) > "$state/.subsuper-paused-$key"

    (
      kill() { printf 'kill %s\n' "$*" >> "$action_log"; }
      fm_backend_send_text_submit() { printf 'interrupt %s\n' "$*" >> "$action_log"; }
      # A live agent holds the endpoint, so the paused case is a wait, not a dead worker.
      # shellcheck disable=SC2030 # Scoped to this subshell on purpose.
      export PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CURRENT_COMMAND=claude
      LOG="$dir/daemon.log" FM_STATE_OVERRIDE="$state" handle_wake "$reason" "$state"
      FM_FAKE_TMUX_CAPTURE="$pane" \
        FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999999 housekeeping "$state"
    )
    case "$case_name" in
      paused)
        # A current declared wait owns the cadence: the enriched wedge routes to the
        # bounded PAUSE_RESURFACE_SECS recheck instead of escalating on the wedge
        # cadence. test_enriched_wedge_under_declared_wait_uses_pause_cadence pins
        # the full cadence, including the one recheck that still re-surfaces it.
        [ ! -s "$state/.subsuper-escalations" ] \
          || fail "paused enriched wedge escalated instead of routing to the pause cadence: $(cat "$state/.subsuper-escalations")"
        [ -e "$state/.subsuper-paused-$key" ] \
          || fail "paused enriched wedge erased ordinary pause tracking" ;;
      *)
        [ "$(wc -l < "$state/.subsuper-escalations" | tr -d ' ')" = 1 ] \
          || fail "$case_name enriched wedge did not produce exactly one escalation"
        grep -F "${reason#stale: }" "$state/.subsuper-escalations" >/dev/null \
          || fail "$case_name enriched wedge lost its demand-deep-inspection detail"
        [ ! -e "$state/.subsuper-paused-$key" ] \
          || fail "$case_name enriched wedge created pause tracking" ;;
    esac
    [ ! -e "$state/.subsuper-stale-$key" ] \
      || fail "$case_name enriched wedge retained ordinary stale tracking"
    [ ! -s "$action_log" ] \
      || fail "$case_name enriched wedge interrupted or killed the busy worker"
  done
  pass "enriched stale wedges bypass status absorption except under a declared wait, without disturbing busy workers"
}

# The second half of issue #3149. The watcher's wedge timer emits an enriched
# "idle Ns, possible wedge, escalation N" reason for any pane it reads as frozen -
# including one whose crew has a CURRENT declared wait, because the watcher's own
# provably-working classification and the crew's status line can disagree (a crew
# that declares `paused:` while its no-mistakes run is still attributed to its code
# reads `working` to pause_state_class and takes the wedge timer). handle_wake's
# enriched-wedge override force-escalated every such reason, discarding the `pause`
# verdict classify_stale had already returned for the same pane, so a healthy
# declared wait was escalated once per STALE_ESCALATE_SECS for as long as it lasted.
# A declaration is categorically stronger than the run-step/pane state the enriched
# reason tells the supervisor not to re-absorb on, so it routes the pane to the long
# PAUSE_RESURFACE_SECS recheck instead. This drives repeated enriched wedges through
# the real handle_wake/housekeeping pair and asserts the cadence, not just one wake.
test_enriched_wedge_under_declared_wait_uses_pause_cadence() {
  local dir state fakebin task win pane key reason i escalations
  dir=$(make_supercase enriched-wedge-declared-wait)
  state="$dir/state"; fakebin="$dir/fakebin"
  task=paused-wedge-w1; win="sess:fm-$task"; pane="$dir/pane.txt"
  key=$(printf '%s' "$task" | tr ':/.' '___')
  fm_write_meta "$state/$task.meta" "window=$win" "backend=tmux"
  printf 'working: dispatching the long audit\npaused: the audit engine is running to completion\n' \
    > "$state/$task.status"
  printf 'idle prompt $\n' > "$pane"
  # A live agent holds the recorded endpoint for the whole case: a declared wait
  # whose agent is gone is a dead worker, not this healthy wait (Refs #149).
  # shellcheck disable=SC2031 # This function's own export, not the subshell export in the case above.
  local -x PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CURRENT_COMMAND=claude
  case "$(FM_STATE_OVERRIDE="$state" classify_stale "$win" "$state")" in
    pause\|*) ;;
    *) fail "the fixture's own classifier verdict is not a pause, so this case pins nothing about the override" ;;
  esac

  # Four consecutive wedge-cadence deliveries, exactly as the watcher emits them once
  # a pane crosses STALE_ESCALATE_SECS repeatedly.
  for i in 2 3 4 5; do
    if [ "$i" -ge 3 ]; then
      # Past FM_WEDGE_DEMAND_INSPECT_COUNT the watcher enriches the same reason with
      # its demand-deep-inspection marker; a declaration outranks both forms.
      reason="stale: $win (idle 250s, possible wedge, escalation $i, demand-deep-inspection: same pane has wedge-escalated $i times in a row - do not re-absorb on the run-step/pane state alone)"
    else
      reason="stale: $win (idle 250s, possible wedge, escalation $i)"
    fi
    LOG="$dir/daemon.log" FM_STATE_OVERRIDE="$state" handle_wake "$reason" "$state"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
      FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999999 \
      FM_STALE_ESCALATE_SECS=240 FM_PAUSE_RESURFACE_SECS=3600 housekeeping "$state"
  done

  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "a declared wait escalated inside one PAUSE_RESURFACE_SECS window: $(cat "$state/.subsuper-escalations")"
  [ -e "$state/.subsuper-paused-$key" ] \
    || fail "an enriched wedge under a declared wait did not record pause tracking"
  [ ! -e "$state/.subsuper-stale-$key" ] \
    || fail "an enriched wedge under a declared wait left wedge aging in place"

  # Past PAUSE_RESURFACE_SECS the wait must re-surface exactly once as an
  # awaiting-external recheck (never a wedge) and reset its window.
  echo $(( $(date +%s) - 5000 )) > "$state/.subsuper-paused-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999999 FM_PAUSE_RESURFACE_SECS=3600 \
    housekeeping "$state"
  escalations=0
  [ -s "$state/.subsuper-escalations" ] \
    && escalations=$(wc -l < "$state/.subsuper-escalations" | tr -d ' ')
  [ "$escalations" = 1 ] || fail "the pause window produced $escalations escalations, expected exactly one recheck"
  grep -F "awaiting external" "$state/.subsuper-escalations" >/dev/null \
    || fail "the one pause-window escalation was not an awaiting-external recheck"
  grep -F "possible wedge" "$state/.subsuper-escalations" >/dev/null \
    && fail "the pause-window recheck was mislabeled a possible wedge"

  # A later status append that stops declaring the wait ends the routing: the same
  # enriched wedge escalates again, unchanged.
  : > "$state/.subsuper-escalations"
  printf 'working: the audit finished, resuming\n' >> "$state/$task.status"
  reason="stale: $win (idle 250s, possible wedge, escalation 6)"
  LOG="$dir/daemon.log" FM_STATE_OVERRIDE="$state" handle_wake "$reason" "$state"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999999 FM_PAUSE_RESURFACE_SECS=3600 \
    housekeeping "$state"
  grep -F "${reason#stale: }" "$state/.subsuper-escalations" >/dev/null \
    || fail "wedge escalation was not restored after the crew left its declared wait"
  [ ! -e "$state/.subsuper-paused-$key" ] \
    || fail "pause tracking survived a status append that no longer declares the wait"
  pass "an enriched wedge under a declared wait uses the pause cadence and restores wedge detection on resume"
}

# Upstream kunchenguid/firstmate#6899, away-daemon half. In a home that armed
# config/wedge-defer-worker-wait, a worker's own open newest `blocked:` line is a
# declaration too, so an enriched wedge for its pane is not escalated on top of
# the blocker the daemon already escalated; unarmed, the wedge escalates as before.
test_enriched_wedge_under_worker_blocker_follows_its_flag() {
  local dir state task win reason armed
  for armed in 1 0; do
    dir=$(make_supercase "enriched-wedge-worker-blocker-$armed")
    state="$dir/state"
    task=blocked-wedge-w$armed; win="sess:fm-$task"
    fm_write_meta "$state/$task.meta" "window=$win" "backend=tmux"
    printf 'working: wiring the client\nblocked: need the API key for the staging account\n' \
      > "$state/$task.status"
    mkdir -p "$dir/config"
    [ "$armed" -eq 0 ] || : > "$dir/config/wedge-defer-worker-wait"
    # The blocker's own signal is escalated first, as it is when it lands.
    FM_CONFIG_OVERRIDE="$dir/config" LOG="$dir/daemon.log" FM_STATE_OVERRIDE="$state" \
      FM_ESCALATE_BATCH_SECS=999 handle_wake "stale: $win" "$state"
    grep -F 'need the API key' "$state/.subsuper-escalations" >/dev/null \
      || fail "the fixture's blocker was never escalated, so this case pins nothing"
    : > "$state/.subsuper-escalations"
    reason="stale: $win (idle 250s, possible wedge, escalation 2)"
    FM_CONFIG_OVERRIDE="$dir/config" LOG="$dir/daemon.log" FM_STATE_OVERRIDE="$state" \
      FM_ESCALATE_BATCH_SECS=999 handle_wake "$reason" "$state"
    if [ "$armed" -eq 1 ]; then
      [ ! -s "$state/.subsuper-escalations" ] \
        || fail "an armed home escalated a wedge on top of a worker blocker: $(cat "$state/.subsuper-escalations")"
    else
      grep -F "${reason#stale: }" "$state/.subsuper-escalations" >/dev/null \
        || fail "an unarmed home stopped escalating a wedge under a worker blocker"
    fi
  done
  pass "an enriched wedge under a worker blocker is not escalated only where config/wedge-defer-worker-wait arms it"
}

test_stale_terminal_escalates() {
  local dir state out
  dir=$(make_supercase stale-terminal)
  state="$dir/state"
  printf 'done: ready in branch fm/t1\n' > "$state/fin-t5.status"
  out=$(FM_STATE_OVERRIDE="$state" classify_stale "sess:fm-fin-t5" "$state")
  case "$out" in escalate\|*) ;; *) fail "terminal stale did not escalate: $out" ;; esac
  fm_write_meta "$state/herdr-t5.meta" "window=default:w1:p2" "backend=herdr"
  printf 'done: ready in branch fm/herdr\n' > "$state/herdr-t5.status"
  out=$(FM_STATE_OVERRIDE="$state" classify_stale "default:w1:p2" "$state")
  case "$out" in escalate\|*) ;; *) fail "terminal herdr stale did not escalate through metadata: $out" ;; esac
  pass "stale + terminal status escalates immediately"
}

test_stale_actionable_wait_escalates_and_keeps_pause_cadence() {
  local dir state win key out reason resumed_win resumed_key
  dir=$(make_supercase stale-actionable-wait); state="$dir/state"
  win="sess:fm-waiting-r10"; key=$(printf '%s' waiting-r10 | tr ':/.' '___')
  printf 'blocked [key=release]: need captain approval\npaused: waiting for release access\n' \
    > "$state/waiting-r10.status"

  out=$(FM_STATE_OVERRIDE="$state" classify_stale "$win" "$state")
  case "$out" in escalate\|*"blocked [key=release]: need captain approval"*) ;;
    *) fail "a current wait hid an unreported blocker from stale classification: $out" ;;
  esac
  reason="stale: $win (idle 250s, possible wedge, escalation 3, demand-deep-inspection: inspect the repeated wedge)"
  FM_ESCALATE_BATCH_SECS=999 handle_wake "$reason" "$state"
  out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
  case "$out" in *"blocked [key=release]: need captain approval"*) ;;
    *) fail "the stale escalation did not name the blocker behind the current wait: $out" ;;
  esac
  [ -e "$state/.subsuper-paused-$key" ] \
    || fail "an actionable current wait did not retain its pause cadence"
  [ ! -e "$state/.subsuper-stale-$key" ] \
    || fail "an actionable current wait was also aged as a wedge"

  resumed_win="sess:fm-resumed-r10"; resumed_key=$(printf '%s' resumed-r10 | tr ':/.' '___')
  printf 'paused: old wait\nworking: resumed after access arrived\n' > "$state/resumed-r10.status"
  printf '1' > "$state/.subsuper-paused-$resumed_key"
  FM_ESCALATE_BATCH_SECS=999 handle_wake "stale: $resumed_win" "$state"
  [ ! -e "$state/.subsuper-paused-$resumed_key" ] \
    || fail "an older pause declaration kept a resumed crew on pause cadence"
  [ -e "$state/.subsuper-stale-$resumed_key" ] \
    || fail "a resumed crew did not return to ordinary stale aging"
  pass "stale escalation and current wait cadence remain independent"
}

# A DECLARED external-wait pause (paused:) is neither a wedge nor a terminal
# escalation: classify_stale returns the `pause` action so handle_wake records a
# pause marker (long re-surface cadence) rather than a wedge stale marker.
test_stale_paused_classifies_pause() {
  local dir state out pause_reason
  dir=$(make_supercase stale-paused)
  state="$dir/state"
  pause_reason='paused: waiting for upstream checks green, merged, and blocked state to clear'
  status_is_captain_relevant "$pause_reason" && fail "pause reason phrases made the status captain-relevant"
  printf '%s\n' "$pause_reason" > "$state/held-w9.status"
  out=$(FM_STATE_OVERRIDE="$state" classify_stale "sess:fm-held-w9" "$state")
  case "$out" in pause\|*) ;; *) fail "declared pause did not classify as pause: $out" ;; esac
  pass "paused reasons with captain phrases remain pause-classified"
}

# A resolved line for another phase key, including the stated default key that
# `fm-send --resolve-key default` writes for a keyless decision, lands after the
# pause without ending it. The worker's own keyless resolved line does end it.
test_stale_pause_survives_a_foreign_resolved_line() {
  local dir state out
  dir=$(make_supercase stale-paused-foreign-resolved)
  state="$dir/state"
  printf 'needs-decision: which color\npaused: waiting on the vendor release\nresolved [key=default]: answered: blue\n' \
    > "$state/held-w9r.status"
  out=$(FM_STATE_OVERRIDE="$state" classify_stale "sess:fm-held-w9r" "$state" '' 1)
  case "$out" in pause\|*"paused: waiting on the vendor release") ;; *) fail "a default-key answer cleared the pause: $out" ;; esac
  printf 'paused: waiting on the vendor release\nresolved [key=legal]: counsel answered\n' > "$state/held-w9r.status"
  out=$(FM_STATE_OVERRIDE="$state" classify_stale "sess:fm-held-w9r" "$state" '' 1)
  case "$out" in pause\|*) ;; *) fail "a differently keyed resolved line cleared the pause: $out" ;; esac
  printf 'paused: waiting on the vendor release\nresolved: the vendor shipped\n' > "$state/held-w9r.status"
  out=$(FM_STATE_OVERRIDE="$state" classify_stale "sess:fm-held-w9r" "$state" '' 1)
  case "$out" in pause\|*) fail "the worker's own keyless resolved line did not retract the pause: $out" ;; esac
  printf 'captain-held [key=route]: tracked by task-decision-route\nresolved [key=default]: answered: blue\n' > "$state/held-w9r.status"
  out=$(FM_STATE_OVERRIDE="$state" classify_stale "sess:fm-held-w9r" "$state" '' 1)
  case "$out" in pause\|*) fail "a later resolved line no longer retracted a captain-held declaration: $out" ;; esac
  pass "a foreign resolved line keeps a pause, while the worker's own resolved line retracts it"
}

# A verified captain-held transfer is the other declaration that leaves an idle pane
# EXPECTED, so it earns the same pause action as paused: rather than being aged as a
# wedge. The wait itself is already durable in the captain-held backlog task.
test_stale_captain_held_classifies_pause() {
  local dir state out held_reason
  dir=$(make_supercase stale-captain-held)
  state="$dir/state"
  held_reason='captain-held [key=route]: tracked by task-decision-route'
  status_is_captain_relevant "$held_reason" && fail "a captain-held transfer line was treated as captain-relevant"
  printf '%s\n' "$held_reason" > "$state/held-w9h.status"
  out=$(FM_STATE_OVERRIDE="$state" classify_stale "sess:fm-held-w9h" "$state")
  case "$out" in pause\|*) ;; *) fail "captain-held transfer did not classify as pause: $out" ;; esac
  pass "a captain-held transfer classifies as pause, not as a wedge candidate"
}

# handle_wake on a paused stale records a pause marker, drops any pre-existing wedge
# marker (so a working->paused pane is not still wedge-aged), and does NOT escalate
# on the wake itself - the recheck is housekeeping's job on the long cadence.
test_handle_wake_paused_records_pause_marker() {
  local dir state key win
  dir=$(make_supercase handle-paused)
  state="$dir/state"
  win="sess:fm-held-w10"
  printf 'paused: awaiting the vendor rate-limit reset\n' > "$state/held-w10.status"
  key=$(printf '%s' "held-w10" | tr ':/.' '___')
  date +%s > "$state/.subsuper-stale-$key"
  FM_STATE_OVERRIDE="$state" handle_wake "stale: $win" "$state"
  [ -e "$state/.subsuper-paused-$key" ] || fail "pause marker not recorded by handle_wake"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "wedge marker not cleared when the crew declared a pause"
  [ ! -s "$state/.subsuper-escalations" ] || fail "a declared pause escalated on the wake itself (should defer to the long recheck)"
  pass "handle_wake on a paused stale records a pause marker, drops the wedge marker, and does not escalate"
}

test_handle_wake_paused_signal_records_pause_marker() {
  local dir state key win
  dir=$(make_supercase handle-paused-signal)
  state="$dir/state"
  win="sess:fm-held-w10-signal"
  printf 'window=%s\nkind=ship\n' "$win" > "$state/held-w10-signal.meta"
  printf 'paused: awaiting the vendor rate-limit reset\n' > "$state/held-w10-signal.status"
  key=$(printf '%s' "held-w10-signal" | tr ':/.' '___')
  date +%s > "$state/.subsuper-stale-$key"
  FM_STATE_OVERRIDE="$state" handle_wake "signal: $state/held-w10-signal.status" "$state"
  [ -e "$state/.subsuper-paused-$key" ] || fail "pause signal did not record a pause marker"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "pause signal did not clear the wedge marker"
  [ ! -s "$state/.subsuper-escalations" ] || fail "a declared pause signal escalated instead of self-handling"
  pass "handle_wake records a declared pause from a routine signal for long-cadence rechecks"
}

test_handle_wake_terminal_signal_clears_pause_tracking() {
  local dir state key watcher_key win
  dir=$(make_supercase handle-terminal-signal)
  state="$dir/state"
  win="sess:fm-held-w10-terminal"
  printf 'window=%s\nkind=ship\n' "$win" > "$state/held-w10-terminal.meta"
  printf 'done: upstream landed\n' > "$state/held-w10-terminal.status"
  key=$(printf '%s' "held-w10-terminal" | tr '.:/' '___')
  watcher_key=$(printf '%s' "$win" | tr '.:/' '___')
  date +%s > "$state/.subsuper-paused-$key"
  date +%s > "$state/.subsuper-stale-$key"
  : > "$state/.paused-$watcher_key"
  : > "$state/.stale-$watcher_key"
  : > "$state/.wedge-escalations-$watcher_key"
  FM_STATE_OVERRIDE="$state" handle_wake "signal: $state/held-w10-terminal.status" "$state"
  [ ! -e "$state/.subsuper-paused-$key" ] || fail "terminal signal retained the daemon pause marker"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "terminal signal retained daemon stale tracking"
  [ ! -e "$state/.paused-$watcher_key" ] || fail "terminal signal retained watcher pause tracking"
  [ ! -e "$state/.stale-$watcher_key" ] || fail "terminal signal retained watcher stale tracking"
  [ ! -e "$state/.wedge-escalations-$watcher_key" ] || fail "terminal signal retained watcher wedge tracking"
  FM_STATE_OVERRIDE="$state" handle_wake "stale: $win" "$state"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "terminal stale dedupe restored daemon stale tracking"
  pass "a terminal signal clears pause and stale tracking across both supervisors"
}

test_housekeeping_migrates_watcher_pause_marker() {
  local dir state key win
  dir=$(make_supercase migrate-watcher-pause)
  state="$dir/state"
  win="sess:fm-held-w10-migrate"
  printf 'window=%s\nkind=ship\n' "$win" > "$state/held-w10-migrate.meta"
  printf 'paused: awaiting the upstream release\n' > "$state/held-w10-migrate.status"
  key=$(printf '%s' "$win" | tr '.:/' '___')
  : > "$state/.paused-$key"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  key=$(printf '%s' "held-w10-migrate" | tr '.:/' '___')
  [ -e "$state/.subsuper-paused-$key" ] || fail "watcher pause marker was not migrated into daemon tracking"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "watcher pause migration left a wedge marker behind"
  pass "housekeeping migrates a normal-watcher's declared pause into daemon tracking"
}

test_housekeeping_migrates_watcher_unpaused_marker_to_clear() {
  local dir state key watcher_key win
  dir=$(make_supercase migrate-watcher-unpaused)
  state="$dir/state"
  win="sess:fm-held-w10-migrate-unpaused"
  printf 'window=%s\nkind=ship\n' "$win" > "$state/held-w10-migrate-unpaused.meta"
  printf 'working: upstream landed, resuming\n' > "$state/held-w10-migrate-unpaused.status"
  watcher_key=$(printf '%s' "$win" | tr '.:/' '___')
  : > "$state/.paused-$watcher_key"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  key=$(printf '%s' "held-w10-migrate-unpaused" | tr '.:/' '___')
  [ ! -e "$state/.paused-$watcher_key" ] || fail "stale watcher pause marker was not cleared after resume"
  [ ! -e "$state/.subsuper-paused-$key" ] || fail "unpaused watcher handoff created a daemon pause marker"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "unpaused watcher handoff retained daemon stale tracking"
  [ ! -e "$state/.stale-$watcher_key" ] || fail "unpaused watcher handoff retained watcher stale tracking"
  pass "housekeeping clears an already-resumed watcher pause across both supervisors"
}

test_housekeeping_seeds_pause_marker_from_status() {
  local dir state key win
  dir=$(make_supercase seed-paused-status)
  state="$dir/state"
  win="sess:fm-held-w10-seed"
  printf 'window=%s\nkind=ship\n' "$win" > "$state/held-w10-seed.meta"
  printf 'paused: awaiting the upstream release\n' > "$state/held-w10-seed.status"
  key=$(printf '%s' "held-w10-seed" | tr '.:/' '___')
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  [ -e "$state/.subsuper-paused-$key" ] || fail "paused status did not seed daemon pause tracking"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "paused status seeded wedge tracking"
  pass "housekeeping seeds pause tracking from status without a watcher marker"
}

# housekeeping re-surfaces a stale declared pause only past PAUSE_RESURFACE_SECS,
# as an awaiting-external recheck (never a wedge), and RESETS the marker so the
# window repeats rather than firing once.
test_housekeeping_paused_resurfaces_and_resets() {
  local dir state fakebin win pane key age
  dir=$(make_supercase paused-resurface)
  state="$dir/state"; fakebin="$dir/fakebin"
  win="sess:fm-held-w11"; pane="$dir/pane.txt"
  printf 'paused: holding for the upstream tool release\n' > "$state/held-w11.status"
  printf 'idle prompt $\n' > "$pane"
  key=$(printf '%s' "held-w11" | tr ':/.' '___')
  echo $(( $(date +%s) - 5000 )) > "$state/.subsuper-paused-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_PAUSE_RESURFACE_SECS=240 housekeeping "$state"
  grep -F "awaiting external" "$state/.subsuper-escalations" >/dev/null 2>&1 || fail "declared pause was not re-surfaced as an awaiting-external recheck"
  grep -F "awaiting the captain" "$state/.subsuper-escalations" >/dev/null 2>&1 && fail "declared pause named the captain instead of its external dependency"
  grep -F "possible wedge" "$state/.subsuper-escalations" >/dev/null 2>&1 && fail "declared pause was mislabeled a possible wedge"
  [ -e "$state/.subsuper-paused-$key" ] || fail "pause marker cleared instead of reset for the next window"
  age=$(( $(date +%s) - $(cat "$state/.subsuper-paused-$key" 2>/dev/null || echo 0) ))
  [ "$age" -lt 60 ] || fail "pause marker was not reset to now on re-surface (age ${age}s)"
  pass "housekeeping re-surfaces a stale declared pause on the long cadence and resets its window"
}

# The other half of quieting a captain-held task: it must NOT be silenced outright.
# fm-classify-lib.sh's cadence comment is explicit that a forgotten hold cannot rot
# invisibly, so a held task re-surfaces on the same bounded window as a pause, with
# its marker reset so the window repeats instead of firing once. The digest the
# captain reads must also name the captain rather than an external dependency: the
# hold is waiting on the one person reading the digest, so borrowing the pause verb's
# awaiting-external wording would point them away from being the blocker.
test_housekeeping_captain_held_resurfaces_and_resets() {
  local dir state fakebin win pane key age
  dir=$(make_supercase captain-held-resurface)
  state="$dir/state"; fakebin="$dir/fakebin"
  win="sess:fm-held-w11h"; pane="$dir/pane.txt"
  printf 'captain-held [key=route]: tracked by task-decision-route\n' > "$state/held-w11h.status"
  printf 'idle prompt $\n' > "$pane"
  key=$(printf '%s' "held-w11h" | tr ':/.' '___')
  echo $(( $(date +%s) - 5000 )) > "$state/.subsuper-paused-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_PAUSE_RESURFACE_SECS=240 housekeeping "$state"
  grep -F "awaiting the captain" "$state/.subsuper-escalations" >/dev/null 2>&1 || fail "a captain hold was silenced entirely instead of re-surfacing as a captain-owned recheck: $(cat "$state/.subsuper-escalations" 2>/dev/null || true)"
  grep -F "awaiting external" "$state/.subsuper-escalations" >/dev/null 2>&1 && fail "a captain hold was re-surfaced as an external wait, hiding that the captain is the blocker"
  grep -F "possible wedge" "$state/.subsuper-escalations" >/dev/null 2>&1 && fail "a captain hold was re-surfaced as a possible wedge"
  [ -e "$state/.subsuper-paused-$key" ] || fail "captain-held marker cleared instead of reset for the next window"
  age=$(( $(date +%s) - $(cat "$state/.subsuper-paused-$key" 2>/dev/null || echo 0) ))
  [ "$age" -lt 60 ] || fail "captain-held marker was not reset to now on re-surface (age ${age}s)"
  pass "housekeeping re-surfaces a forgotten captain hold on the long cadence and resets its window"
}

# The away record owns the one exception: nobody is there to answer a captain
# hold, so it is never rechecked. Quiet mode's record is a present captain
# (bin/fm-afk-contract.sh AWAY OR QUIET), so a quiet daemon rechecks the same
# hold on the same cadence.
test_housekeeping_captain_held_silenced_only_by_an_away_record() {
  local mode dir state fakebin win pane key
  for mode in away quiet; do
    dir=$(make_supercase "captain-held-$mode-record")
    state="$dir/state"; fakebin="$dir/fakebin"
    win="sess:fm-held-w11r"; pane="$dir/pane.txt"
    printf 'captain-held [key=route]: tracked by task-decision-route\n' > "$state/held-w11r.status"
    printf 'idle prompt $\n' > "$pane"
    key=$(printf '%s' "held-w11r" | tr ':/.' '___')
    echo $(( $(date +%s) - 5000 )) > "$state/.subsuper-paused-$key"
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_AFK_MODE="$mode" "$ROOT/bin/fm-afk-contract.sh" enter --words 'fixture words' >/dev/null 2>&1 \
      || fail "fixture: could not record the $mode posture"
    [ "$(FM_HOME="$dir" FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-afk-contract.sh" mode)" = "$mode" ] || fail "fixture: the record is not $mode"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
      FM_STATE_OVERRIDE="$state" FM_PAUSE_RESURFACE_SECS=240 housekeeping "$state"
    if [ "$mode" = away ]; then
      ! grep -F "awaiting the captain" "$state/.subsuper-escalations" >/dev/null 2>&1 \
        || fail "a captain hold was rechecked while the away record exists: $(cat "$state/.subsuper-escalations")"
    else
      grep -F "awaiting the captain" "$state/.subsuper-escalations" >/dev/null 2>&1 \
        || fail "quiet mode's record silenced a captain hold as if the captain were away: $(cat "$state/.subsuper-escalations" 2>/dev/null || true)"
    fi
  done
  pass "housekeeping silences a captain hold only under an away record, never under quiet mode's"
}

# A crew that RESUMED - whose latest status line no longer declares the wait - drops
# its pause tracking without escalating. The dimension pinned here is that pane busy
# state does not GATE that clear: the status append alone ends the wait, on the
# reconcile path the loop head runs before the pause recheck ever reads a pane, so a
# crew that resumed into a genuinely busy pane cannot hold a stale window open. The
# fixture asserts its own busy verdict first, so it cannot silently decay into an
# idle-pane case (already covered by test_housekeeping_paused_unpaused_cleared) and
# keep claiming that dimension. The inverse - a busy pane that is STILL declaring the
# wait - is test_housekeeping_busy_declared_wait_matures_its_window.
test_housekeeping_paused_resumed_cleared() {
  local dir state fakebin win pane key
  dir=$(make_supercase paused-resumed)
  state="$dir/state"; fakebin="$dir/fakebin"
  win="sess:fm-held-w12"; pane="$dir/pane.txt"
  printf 'paused: holding for the upstream tool release\nworking: upstream landed, resuming\n' \
    > "$state/held-w12.status"
  printf 'Working...\n' > "$pane"
  fm_write_meta "$state/held-w12.meta" "window=$win" "worktree=$dir/wt" "kind=ship" "harness=pi"
  local gen; gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" held-w12)
  "$ROOT/bin/fm-busy-event.sh" apply "$state" held-w12 busy --gen "$gen" \
    --source pi-ext --event agent-start
  key=$(printf '%s' "held-w12" | tr ':/.' '___')
  echo $(( $(date +%s) - 5000 )) > "$state/.subsuper-paused-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" stale_window_is_busy "$win" "$state" \
    || fail "the resumed-pause fixture does not actually read busy, so it pins nothing about busy state"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_PAUSE_RESURFACE_SECS=240 housekeeping "$state"
  [ -e "$state/.subsuper-paused-$key" ] && fail "resumed (busy, no longer declaring) pause marker was not cleared"
  [ ! -s "$state/.subsuper-escalations" ] || fail "a resumed pause was escalated"
  pass "a busy pane cannot gate the pause clear once its crew's status no longer declares the wait"
}

# The inverse of test_housekeeping_paused_resumed_cleared, and the first half of
# issue #3149. A declared wait can legitimately hold a pane BUSY - a worker parked on
# a long foreground call it keeps live for as long as the wait lasts - so a busy
# verdict is not evidence that the crew resumed. Reading it as one dropped the marker
# un-escalated, and migrate_watcher_pause_markers recreated it with a fresh timestamp
# on the very next tick, so the window restarted forever and the wait never matured
# into its one recheck. Away mode makes that terminal: the watcher hands a busy
# declared wait to the daemon exactly once per declaration (bin/fm-watch.sh's
# busy_turn_bound_check), so this recheck is the only thing left that can re-surface
# the pane at all. Both declaration forms take the same 2b arm, so both are pinned.
test_housekeeping_busy_declared_wait_matures_its_window() {
  local case_name dir state fakebin task win pane key gen tick age escalations digest
  for case_name in paused captain-held; do
    dir=$(make_supercase "busy-declared-wait-$case_name")
    state="$dir/state"; fakebin="$dir/fakebin"
    task="held-w12b-$case_name"; win="sess:fm-$task"; pane="$dir/pane.txt"
    case "$case_name" in
      paused) printf 'paused: the audit engine is running to completion\n' > "$state/$task.status"
              digest="awaiting external" ;;
      captain-held) printf 'captain-held [key=route]: tracked by task-decision-route\n' > "$state/$task.status"
              digest="awaiting the captain" ;;
    esac
    printf 'Working...\n' > "$pane"
    fm_write_meta "$state/$task.meta" "window=$win" "worktree=$dir/wt" "kind=ship" "harness=pi"
    gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" "$task")
    "$ROOT/bin/fm-busy-event.sh" apply "$state" "$task" busy --gen "$gen" \
      --source pi-ext --event agent-start
    key=$(printf '%s' "$task" | tr ':/.' '___')
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
      FM_STATE_OVERRIDE="$state" stale_window_is_busy "$win" "$state" \
      || fail "the $case_name fixture does not actually read busy, so it pins nothing about busy state"

    # Immature window: ticks inside PAUSE_RESURFACE_SECS neither escalate nor let the
    # marker the window ages against be recreated with a fresh timestamp.
    echo $(( $(date +%s) - 100 )) > "$state/.subsuper-paused-$key"
    for tick in 1 2 3; do
      PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
        FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999999 FM_PAUSE_RESURFACE_SECS=3600 \
        housekeeping "$state"
      [ -e "$state/.subsuper-paused-$key" ] \
        || fail "$case_name busy declared wait lost its marker on tick $tick inside the window"
      age=$(( $(date +%s) - $(cat "$state/.subsuper-paused-$key" 2>/dev/null || echo 0) ))
      [ "$age" -ge 100 ] \
        || fail "$case_name tick $tick restarted the maturing window (age fell to ${age}s)"
    done
    [ ! -s "$state/.subsuper-escalations" ] \
      || fail "$case_name busy declared wait escalated inside its PAUSE_RESURFACE_SECS window"

    # Matured window: exactly one recheck, named for the right human, never a wedge,
    # and the window reset so the next one repeats rather than firing once.
    echo $(( $(date +%s) - 5000 )) > "$state/.subsuper-paused-$key"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
      FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999999 FM_PAUSE_RESURFACE_SECS=3600 \
      housekeeping "$state"
    escalations=0
    [ -s "$state/.subsuper-escalations" ] \
      && escalations=$(wc -l < "$state/.subsuper-escalations" | tr -d ' ')
    [ "$escalations" = 1 ] \
      || fail "$case_name busy declared wait produced $escalations escalations past its window, expected exactly one"
    grep -F "$digest" "$state/.subsuper-escalations" >/dev/null \
      || fail "$case_name busy declared wait was not re-surfaced as a '$digest' recheck: $(cat "$state/.subsuper-escalations")"
    grep -F "possible wedge" "$state/.subsuper-escalations" >/dev/null \
      && fail "$case_name busy declared wait was mislabeled a possible wedge"
    [ -e "$state/.subsuper-paused-$key" ] \
      || fail "$case_name busy declared wait cleared its marker instead of resetting the window"
    age=$(( $(date +%s) - $(cat "$state/.subsuper-paused-$key" 2>/dev/null || echo 0) ))
    [ "$age" -lt 60 ] || fail "$case_name busy declared wait did not reset its window to now (age ${age}s)"

    # The next tick, still inside the fresh window, stays silent: one recheck per window.
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
      FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999999 FM_PAUSE_RESURFACE_SECS=3600 \
      housekeeping "$state"
    escalations=0
    [ -s "$state/.subsuper-escalations" ] \
      && escalations=$(wc -l < "$state/.subsuper-escalations" | tr -d ' ')
    [ "$escalations" = 1 ] \
      || fail "$case_name busy declared wait re-surfaced again inside its reset window ($escalations escalations)"
  done
  pass "housekeeping matures a busy pane's declared-wait window into exactly one recheck per window"
}

test_housekeeping_declared_time_controls_pause_recheck() {
  local dir state fakebin task win pane key now future distant past escalations
  dir=$(make_supercase pause-until-cadence)
  state="$dir/state"; fakebin="$dir/fakebin"
  task='held-until'; win="sess:fm-$task"; pane="$dir/pane.txt"
  printf 'idle prompt $\n' > "$pane"
  fm_write_meta "$state/$task.meta" "window=$win" "worktree=$dir/wt" "kind=ship" "harness=pi"
  key=$(printf '%s' "$task" | tr ':/.' '___')
  now=$(date +%s)
  if [ "$(uname)" = Darwin ]; then
    future=$(date -u -r "$((now + 120))" +%Y-%m-%dT%H:%M:%SZ)
    distant=$(date -u -r "$((now + 31536000))" +%Y-%m-%dT%H:%M:%SZ)
    past=$(date -u -r "$((now - 120))" +%Y-%m-%dT%H:%M:%SZ)
  else
    future=$(date -u -d "@$((now + 120))" +%Y-%m-%dT%H:%M:%SZ)
    distant=$(date -u -d "@$((now + 31536000))" +%Y-%m-%dT%H:%M:%SZ)
    past=$(date -u -d "@$((now - 120))" +%Y-%m-%dT%H:%M:%SZ)
  fi
  printf 'paused: waiting for release until %s\n' "$future" > "$state/$task.status"
  echo $((now - 60)) > "$state/.subsuper-paused-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_PAUSE_RESURFACE_SECS=240 housekeeping "$state"
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "a near-future declared time was rechecked before that time"

  printf 'paused: waiting for release until %s\n' "$distant" > "$state/$task.status"
  echo $((now - 300)) > "$state/.subsuper-paused-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_PAUSE_RESURFACE_SECS=240 housekeeping "$state"
  escalations=$(wc -l < "$state/.subsuper-escalations" | tr -d ' ')
  [ "$escalations" -eq 1 ] || fail "a wrong-year declared time silenced daemon housekeeping beyond the cadence"
  grep -F 'declared time is beyond the recheck cadence' "$state/.subsuper-escalations" >/dev/null \
    || fail "the bounded daemon recheck gave the wrong reason: $(cat "$state/.subsuper-escalations")"
  grep -F 'declared clearing time has passed' "$state/.subsuper-escalations" >/dev/null \
    && fail "the bounded daemon recheck falsely claimed the future declared time passed"

  printf 'paused: waiting for release until %s\n' "$past" > "$state/$task.status"
  date +%s > "$state/.subsuper-paused-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_PAUSE_RESURFACE_SECS=240 housekeeping "$state"
  escalations=$(wc -l < "$state/.subsuper-escalations" | tr -d ' ')
  [ "$escalations" -eq 2 ] || fail "a reached declared time did not trigger an immediate recheck"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_PAUSE_RESURFACE_SECS=240 housekeeping "$state"
  escalations=$(wc -l < "$state/.subsuper-escalations" | tr -d ' ')
  [ "$escalations" -eq 2 ] || fail "a reached declared time bypassed the reset pause cadence"
  pass "housekeeping bounds a distant declared time, defers to a near one, and rechecks a passed one at once"
}

# A pane still idle but whose status is no longer a pause (the crew changed state
# without becoming busy) drops the marker - the signal path owns the new state, so
# the pause recheck must not re-surface a stale pause reason.
test_housekeeping_paused_unpaused_cleared() {
  local dir state fakebin win pane key
  dir=$(make_supercase paused-unpaused)
  state="$dir/state"; fakebin="$dir/fakebin"
  win="sess:fm-held-w13"; pane="$dir/pane.txt"
  printf 'paused: holding for the upstream release\nworking: resumed, upstream landed\n' > "$state/held-w13.status"
  printf 'idle prompt $\n' > "$pane"
  key=$(printf '%s' "held-w13" | tr ':/.' '___')
  echo $(( $(date +%s) - 5000 )) > "$state/.subsuper-paused-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_PAUSE_RESURFACE_SECS=240 housekeeping "$state"
  [ -e "$state/.subsuper-paused-$key" ] && fail "no-longer-paused marker was not cleared"
  [ ! -s "$state/.subsuper-escalations" ] || fail "a crew that left its pause was re-surfaced as a pause"
  pass "housekeeping clears a paused marker once the crew is no longer declaring the pause"
}

# Once the captain answers, the hold is no longer a declared wait: the resolved line
# takes over the last-line read, so the pause cadence must stop claiming the task
# rather than keep re-surfacing a settled decision.
test_housekeeping_captain_held_resolved_cleared() {
  local dir state fakebin win pane key
  dir=$(make_supercase captain-held-resolved)
  state="$dir/state"; fakebin="$dir/fakebin"
  win="sess:fm-held-w13h"; pane="$dir/pane.txt"
  printf 'captain-held [key=route]: tracked by task-decision-route\nresolved [key=route]: captain chose the direct path\n' > "$state/held-w13h.status"
  printf 'idle prompt $\n' > "$pane"
  key=$(printf '%s' "held-w13h" | tr ':/.' '___')
  echo $(( $(date +%s) - 5000 )) > "$state/.subsuper-paused-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_PAUSE_RESURFACE_SECS=240 housekeeping "$state"
  [ -e "$state/.subsuper-paused-$key" ] && fail "an answered captain hold kept its pause marker"
  [ ! -s "$state/.subsuper-escalations" ] || fail "an answered captain hold was re-surfaced as a declared wait"
  pass "housekeeping clears the pause marker once a captain hold is answered"
}

test_housekeeping_stale_marker_transitions_to_pause() {
  local dir state fakebin win pane key
  dir=$(make_supercase stale-to-paused)
  state="$dir/state"; fakebin="$dir/fakebin"; win="sess:fm-held-w14"; pane="$dir/pane.txt"
  printf 'paused: awaiting the upstream tool release\n' > "$state/held-w14.status"
  printf 'idle prompt $\n' > "$pane"
  key=$(printf '%s' "held-w14" | tr ':/.' '___')
  echo $(( $(date +%s) - 5000 )) > "$state/.subsuper-stale-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=240 housekeeping "$state"
  [ -e "$state/.subsuper-paused-$key" ] || fail "existing stale marker did not move to paused state"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "existing stale marker remained wedge-aged after pause"
  [ ! -s "$state/.subsuper-escalations" ] || fail "a newly declared pause was escalated as a possible wedge"
  pass "housekeeping moves an existing stale marker to pause before wedge escalation"
}

# The quieting half for a captain hold. A finished task marked captain-held is idle by
# design, so an already-aged wedge marker converts to pause tracking on the next sweep
# instead of firing the possible-wedge escalation.
test_housekeeping_captain_held_stale_marker_transitions_to_pause() {
  local dir state fakebin win pane key
  dir=$(make_supercase stale-to-captain-held)
  state="$dir/state"; fakebin="$dir/fakebin"; win="sess:fm-held-w14h"; pane="$dir/pane.txt"
  printf 'captain-held [key=route]: tracked by task-decision-route\n' > "$state/held-w14h.status"
  printf 'idle prompt $\n' > "$pane"
  key=$(printf '%s' "held-w14h" | tr ':/.' '___')
  echo $(( $(date +%s) - 5000 )) > "$state/.subsuper-stale-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=240 housekeeping "$state"
  [ -e "$state/.subsuper-paused-$key" ] || fail "a captain hold did not move its stale marker to pause tracking"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "a captain hold remained wedge-aged"
  [ ! -s "$state/.subsuper-escalations" ] || fail "a captain hold was escalated as a possible wedge"
  pass "housekeeping moves a captain hold's existing stale marker to pause before wedge escalation"
}

test_housekeeping_pause_marker_transitions_to_clear() {
  local dir state fakebin win pane key
  dir=$(make_supercase paused-to-stale)
  state="$dir/state"; fakebin="$dir/fakebin"; win="sess:fm-held-w15"; pane="$dir/pane.txt"
  printf 'working: upstream landed, resuming\n' > "$state/held-w15.status"
  printf 'idle prompt $\n' > "$pane"
  key=$(printf '%s' "held-w15" | tr ':/.' '___')
  date +%s > "$state/.subsuper-paused-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_PAUSE_RESURFACE_SECS=999999 housekeeping "$state"
  [ ! -e "$state/.subsuper-paused-$key" ] || fail "pause marker remained after the crew resumed"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "resume retained normal stale tracking"
  [ ! -s "$state/.subsuper-escalations" ] || fail "resuming from pause escalated immediately"
  pass "housekeeping clears tracking when a crew leaves pause"
}

# Refs #149: a `paused:` line never proves the worker is still there. These three
# drive the same stale wake and pause recheck through a fake tmux whose recorded
# endpoint holds a live agent, a bare shell, or nothing at all.
paused_liveness_case() {  # <name> <task> -> dir; writes meta, status, and pane
  local dir state task=$2
  dir=$(make_supercase "$1")
  state="$dir/state"
  fm_write_meta "$state/$task.meta" "window=sess:fm-$task" "backend=tmux" "kind=ship"
  printf 'working: opened the PR\npaused: waiting for the vendor rate-limit reset\n' > "$state/$task.status"
  printf 'idle prompt $\n' > "$dir/pane.txt"
  printf '%s\n' "$dir"
}

# (a) A live agent behind `paused:` is a healthy wait: the wake is absorbed as a
# pause and the long-cadence recheck still names the external dependency.
test_paused_live_agent_stays_a_healthy_wait() {
  local dir state task=paused-live win key out
  dir=$(paused_liveness_case paused-live-agent "$task"); state="$dir/state"
  win="sess:fm-$task"; key=$(_stale_key "$task")
  out=$(PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CURRENT_COMMAND=claude \
    FM_STATE_OVERRIDE="$state" classify_stale "$win" "$state")
  case "$out" in pause\|paused\ \(awaiting\ external\)*) ;; *) fail "a live paused worker did not classify as a healthy wait: $out" ;; esac
  PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CURRENT_COMMAND=claude \
    LOG="$dir/daemon.log" FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999999 \
    handle_wake "stale: $win (idle 250s, possible wedge, escalation 2)" "$state"
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "a live paused worker escalated on its stale wake: $(cat "$state/.subsuper-escalations")"
  [ -e "$state/.subsuper-paused-$key" ] || fail "a live paused worker did not record pause tracking"
  echo $(( $(date +%s) - 5000 )) > "$state/.subsuper-paused-$key"
  PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999999 \
    FM_PAUSE_RESURFACE_SECS=240 housekeeping "$state"
  grep -F 'awaiting external' "$state/.subsuper-escalations" >/dev/null \
    || fail "a live paused worker's recheck did not name its external wait: $(cat "$state/.subsuper-escalations" 2>/dev/null)"
  grep -F 'paused worker gone' "$state/.subsuper-escalations" >/dev/null \
    && fail "a live paused worker was reported gone"
  pass "a live agent behind a paused: line stays a healthy wait on the long recheck cadence"
}

# (b) A backlog-verified captain hold needs no live agent: its exited agent stays
# quiet rather than being surfaced as a dead worker.
test_paused_dead_agent_under_backlog_captain_hold_stays_quiet() {
  local dir state task=paused-held win key out
  command -v tasks-axi >/dev/null 2>&1 \
    || { echo "skip: tasks-axi not found (backlog captain-hold exemption)"; return 0; }
  dir=$(paused_liveness_case paused-held-dead "$task"); state="$dir/state"
  win="sess:fm-$task"; key=$(_stale_key "$task")
  mkdir -p "$dir/data" "$dir/config"
  fm_test_tasks_toml "$dir/.tasks.toml" || fail "could not write the backlog config"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$dir/data/backlog.md"
  (cd "$dir" && tasks-axi add "$task" 'waiting on a captain call' --file data/backlog.md) >/dev/null 2>&1 \
    || fail "could not file the backlog item"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
    "$ROOT/bin/fm-captain-hold.sh" hold "$task" --reason 'awaiting the captain on the release call' >/dev/null 2>&1 \
    || fail "could not hold the backlog item for the captain"
  out=$(FM_HOME="$dir" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
    PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
    FM_STATE_OVERRIDE="$state" classify_stale "$win" "$state")
  case "$out" in pause\|paused\ \(awaiting\ external\)*) ;; *) fail "a held worker's exited agent was not kept as a wait: $out" ;; esac
  FM_HOME="$dir" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
    PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
    LOG="$dir/daemon.log" FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999999 \
    handle_wake "stale: $win (idle 250s, agent dead - the endpoint is still there with no agent running in it)" "$state"
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "a held worker's exited agent escalated on its stale wake: $(cat "$state/.subsuper-escalations")"
  [ -e "$state/.subsuper-paused-$key" ] || fail "a held worker did not keep pause tracking"
  # Its long-cadence recheck stays quiet too: the hold already names the wait,
  # even though the exited agent's shell still renders a pane.
  echo $(( $(date +%s) - 5000 )) > "$state/.subsuper-paused-$key"
  FM_HOME="$dir" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
    PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
    FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999999 \
    FM_PAUSE_RESURFACE_SECS=240 housekeeping "$state"
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "a held worker's exited agent drew a pause recheck: $(cat "$state/.subsuper-escalations")"
  [ "$(( $(date +%s) - $(cat "$state/.subsuper-paused-$key" 2>/dev/null || echo 0) ))" -lt 600 ] \
    || fail "a held worker's quiet recheck did not restart its window"
  pass "a dead agent whose task is an open backlog captain hold stays quiet behind its paused: line"
}

# (c) A dead or vanished agent behind an ordinary `paused:` wait is surfaced as a
# dead worker - once per wake burst, and again on the pause recheck - instead of
# being absorbed as a healthy wait (dead) or silently dropped (missing).
test_paused_dead_agent_surfaces_for_recovery() {
  local dir state task=paused-dead win key out n
  dir=$(paused_liveness_case paused-dead-agent "$task"); state="$dir/state"
  win="sess:fm-$task"; key=$(_stale_key "$task")
  out=$(PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
    FM_STATE_OVERRIDE="$state" classify_stale "$win" "$state")
  case "$out" in "escalate|paused worker gone: $win (agent dead - "*"): paused: waiting for the vendor rate-limit reset") ;;
    *) fail "a dead agent behind paused: was not surfaced: $out" ;; esac
  # The watcher's own dead-record wake, then a repeat, as the watcher delivers them.
  for n in 1 2; do
    PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
      LOG="$dir/daemon.log" FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999999 \
      handle_wake "stale: $win (idle 250s, agent dead - the endpoint is still there with no agent running in it, so this is not a wedge)" "$state"
  done
  [ "$(grep -c "paused worker gone: $win (agent dead" "$state/.subsuper-escalations" 2>/dev/null)" = 1 ] \
    || fail "a dead paused worker was not escalated exactly once across repeat wakes: $(cat "$state/.subsuper-escalations" 2>/dev/null)"
  grep -F 'check for unlanded work' "$state/.subsuper-escalations" >/dev/null \
    || fail "the dead-worker escalation does not route to recovery"

  # The endpoint itself vanishes: the long recheck used to drop the marker silently
  # and re-seed it on the next tick. It must surface the gone endpoint instead.
  : > "$state/.subsuper-escalations"
  echo $(( $(date +%s) - 5000 )) > "$state/.subsuper-paused-$key"
  PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW="sess:some-other-window" \
    FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999999 FM_PAUSE_RESURFACE_SECS=240 \
    housekeeping "$state"
  grep -F "paused worker gone: $win (agent missing - the recorded endpoint is gone" "$state/.subsuper-escalations" >/dev/null \
    || fail "a vanished endpoint behind paused: was not surfaced on the recheck: $(cat "$state/.subsuper-escalations" 2>/dev/null)"
  grep -F 'awaiting external' "$state/.subsuper-escalations" >/dev/null \
    && fail "a vanished endpoint was reported as a healthy external wait"
  [ -e "$state/.subsuper-paused-$key" ] || fail "the recheck dropped the window instead of resetting it"
  pass "a dead or vanished agent behind an ordinary paused: wait is surfaced for recovery"
}

# A tmux record names the server its window lives on. A daemon addressing
# another server cannot see that window, so its absence there is not a gone
# worker; the same record on the daemon's own server still surfaces.
test_paused_worker_on_another_tmux_server_is_not_gone() {
  local dir state task=paused-other-server win out
  dir=$(paused_liveness_case paused-other-server "$task"); state="$dir/state"
  win="sess:fm-$task"
  mkdir -p "$dir/own-server" "$dir/other-server"
  printf 'tmux_socket=%s\n' "$dir/other-server/default" >> "$state/$task.meta"
  out=$(PATH="$dir/fakebin:$PATH" TMUX="$dir/own-server/default,1,0" FM_FAKE_TMUX_WINDOW="sess:some-other-window" \
    FM_STATE_OVERRIDE="$state" classify_stale "$win" "$state")
  case "$out" in pause\|paused\ \(awaiting\ external\)*) ;;
    *) fail "a paused worker recorded on another tmux server was judged from this one: $out" ;; esac
  fm_write_meta "$state/$task.meta" "window=$win" "backend=tmux" "kind=ship" "tmux_socket=$dir/own-server/default"
  out=$(PATH="$dir/fakebin:$PATH" TMUX="$dir/own-server/default,1,0" FM_FAKE_TMUX_WINDOW="sess:some-other-window" \
    FM_STATE_OVERRIDE="$state" classify_stale "$win" "$state")
  case "$out" in "escalate|paused worker gone: $win (agent missing - "*) ;;
    *) fail "a vanished worker recorded on the daemon's own tmux server was not surfaced: $out" ;; esac
  pass "a paused worker recorded on another tmux server is not reported gone from this one"
}

# A dead worker whose `paused:` line names an `until` time already past is
# surfaced once at that time, not again on every housekeeping tick after it.
test_paused_dead_agent_with_passed_until_surfaces_once() {
  local dir state task=paused-dead-until win key n
  dir=$(paused_liveness_case paused-dead-until "$task"); state="$dir/state"
  win="sess:fm-$task"; key=$(_stale_key "$task")
  printf 'paused: waiting for the vendor rate-limit reset until %s\n' \
    "$(date -u -r $(( $(date +%s) - 3600 )) +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d @$(( $(date +%s) - 3600 )) +%Y-%m-%dT%H:%M:%SZ)" \
    >> "$state/$task.status"
  _now > "$state/.subsuper-paused-$key"
  for n in 1 2 3; do
    PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
      FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999999 \
      housekeeping "$state"
  done
  [ "$(grep -c "paused worker gone: $win (agent dead" "$state/.subsuper-escalations" 2>/dev/null)" = 1 ] \
    || fail "a dead worker past its declared until was not surfaced exactly once across ticks: $(cat "$state/.subsuper-escalations" 2>/dev/null)"
  pass "a dead worker past its declared until time is surfaced once, not on every tick"
}

test_housekeeping_persistent_stale_escalates() {
  local dir state fakebin win pane key
  dir=$(make_supercase stale-persistent)
  state="$dir/state"
  fakebin="$dir/fakebin"
  win="sess:fm-pers-w5"
  pane="$dir/pane.txt"
  printf 'working\n' > "$state/pers-w5.status"
  printf 'idle prompt $\n' > "$pane"
  key=$(printf '%s' "pers-w5" | tr ':/.' '___')
  echo $(( $(date +%s) - 500 )) > "$state/.subsuper-stale-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=240 housekeeping "$state"
  [ -s "$state/.subsuper-escalations" ] || fail "persistent stale was not escalated"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "stale marker not cleared after escalation"
  pass "persistent stale escalates after threshold and clears its marker"
}

# Production default is 300s. 240s is the old default: a probe at that age must
# stay silent, or this case would still pass if the fallback were left at 240.
test_housekeeping_stale_outage_waits_300s() {
  local dir state fakebin win pane key elapsed _now_restore
  unset FM_STALE_ESCALATE_SECS
  dir=$(make_supercase stale-floor-300)
  state="$dir/state"
  fakebin="$dir/fakebin"
  win="sess:fm-floor-w1"
  pane="$dir/pane.txt"
  printf 'working\n' > "$state/floor-w1.status"
  printf 'idle prompt $\n' > "$pane"
  key=$(printf '%s' "floor-w1" | tr ':/.' '___')
  # housekeeping snapshots `_now` once. A live stamp can tick from 299 to 300
  # between those two reads, so freeze the sourced clock the way the watcher
  # case freezes FM_WATCH_NOW.
  _now_restore=$(declare -f _now)
  FM_TEST_DAEMON_NOW=$(date +%s)
  _now() { printf '%s\n' "$FM_TEST_DAEMON_NOW"; }
  trap 'eval "$_now_restore"; unset FM_TEST_DAEMON_NOW; trap - RETURN' RETURN

  for elapsed in 240 299; do
    : > "$state/.subsuper-escalations"
    echo $(( FM_TEST_DAEMON_NOW - elapsed )) > "$state/.subsuper-stale-$key"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
      FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999999 housekeeping "$state"
    [ ! -s "$state/.subsuper-escalations" ] \
      || fail "elapsed ${elapsed}s queued a stale wake under the production default: $(cat "$state/.subsuper-escalations")"
    [ -e "$state/.subsuper-stale-$key" ] \
      || fail "elapsed ${elapsed}s cleared the stale marker under the production default"
  done

  : > "$state/.subsuper-escalations"
  echo $(( FM_TEST_DAEMON_NOW - 300 )) > "$state/.subsuper-stale-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999999 housekeeping "$state"
  [ -s "$state/.subsuper-escalations" ] || fail "elapsed 300s did not queue a stale wake"
  grep -F "possible wedge" "$state/.subsuper-escalations" >/dev/null \
    || fail "elapsed 300s did not escalate as a possible wedge: $(cat "$state/.subsuper-escalations")"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "stale marker not cleared after the 300s escalation"
  pass "a persistent stale pane is silent through 299s and queued as a possible wedge at 300s"
}

test_housekeeping_resumed_stale_cleared() {
  local dir state fakebin win pane key
  dir=$(make_supercase stale-resumed)
  state="$dir/state"
  fakebin="$dir/fakebin"
  win="sess:fm-res-w6"
  pane="$dir/pane.txt"
  printf 'working\n' > "$state/res-w6.status"
  printf 'Working...\n' > "$pane"
  # A resumed crew proves it is working through its own semantic busy-state
  # record (bin/fm-busy-lib.sh), not through the pane's rendered footer.
  fm_write_meta "$state/res-w6.meta" "window=$win" "worktree=$dir/wt" "kind=ship" "harness=pi"
  local gen; gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" res-w6)
  "$ROOT/bin/fm-busy-event.sh" apply "$state" res-w6 busy --gen "$gen" \
    --source pi-ext --event agent-start
  key=$(printf '%s' "res-w6" | tr ':/.' '___')
  echo $(( $(date +%s) - 500 )) > "$state/.subsuper-stale-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=240 housekeeping "$state"
  [ -e "$state/.subsuper-stale-$key" ] && fail "resumed stale marker was not cleared"
  [ -s "$state/.subsuper-escalations" ] && fail "resumed stale was escalated"
  pass "resumed (busy) stale clears its marker without escalating"
}

test_housekeeping_herdr_persistent_stale_resolves_meta() {
  local dir state key
  dir=$(make_supercase stale-herdr-persistent)
  state="$dir/state"
  fm_write_meta "$state/herdr-w7.meta" "window=default:w1:p2" "backend=herdr"
  printf 'working\n' > "$state/herdr-w7.status"
  key=$(printf '%s' "herdr-w7" | tr ':/.' '___')
  echo $(( $(date +%s) - 500 )) > "$state/.subsuper-stale-$key"
  (
    fm_backend_capture() {
      [ "$1" = herdr ] || fail "expected herdr capture backend, got $1"
      [ "$2" = "default:w1:p2" ] || fail "expected herdr window target, got $2"
      printf 'idle prompt\n'
    }
    fm_backend_busy_state() {
      [ "$1" = herdr ] || fail "expected herdr busy backend, got $1"
      [ "$2" = "default:w1:p2" ] || fail "expected herdr busy target, got $2"
      printf 'idle'
    }
    fm_backend_capture herdr default:w1:p2 40 >/dev/null
    [ "$(fm_backend_busy_state herdr default:w1:p2)" = idle ] || fail "herdr busy stub did not report idle"
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=240 housekeeping "$state"
  ) || fail "herdr persistent stale housekeeping failed"
  [ -s "$state/.subsuper-escalations" ] || fail "persistent herdr stale was not escalated"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "herdr stale marker not cleared after escalation"
  pass "persistent herdr stale resolves the target from metadata and escalates"
}

# A herdr crew whose native agent.get reads idle (generation state) but whose
# own semantic busy-state record says busy is still working, so its stale
# marker clears without escalating. The record - not the pane's rendered
# footer - is what proves it.
test_housekeeping_herdr_idle_busy_record_clears_stale() {
  local dir state key gen
  dir=$(make_supercase stale-herdr-idle-busy-record)
  state="$dir/state"
  fm_write_meta "$state/herdr-footer.meta" "window=default:w1:p4" "backend=herdr" "harness=claude"
  printf 'working\n' > "$state/herdr-footer.status"
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" herdr-footer)
  "$ROOT/bin/fm-busy-event.sh" apply "$state" herdr-footer busy --gen "$gen" \
    --source claude-hook --event user-prompt-submit
  key=$(printf '%s' "herdr-footer" | tr ':/.' '___')
  echo $(( $(date +%s) - 500 )) > "$state/.subsuper-stale-$key"
  (
    fm_backend_capture() {
      [ "$1" = herdr ] || fail "expected herdr capture backend, got $1"
      [ "$2" = "default:w1:p4" ] || fail "expected herdr window target, got $2"
      printf 'quiet\n'
    }
    fm_backend_busy_state() {
      [ "$1" = herdr ] || fail "expected herdr busy backend, got $1"
      [ "$2" = "default:w1:p4" ] || fail "expected herdr busy target, got $2"
      printf 'idle'
    }
    fm_backend_capture herdr default:w1:p4 40 >/dev/null
    [ "$(fm_backend_busy_state herdr default:w1:p4)" = idle ] || fail "herdr busy stub did not report idle"
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=240 housekeeping "$state"
  ) || fail "herdr idle busy-footer housekeeping failed"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "idle-native busy-record herdr stale marker was not cleared"
  [ ! -s "$state/.subsuper-escalations" ] || fail "idle-native busy-record herdr stale was escalated"
  pass "herdr idle busy-footer stale clears through capture corroboration"
}

test_housekeeping_herdr_resumed_stale_cleared() {
  local dir state key
  dir=$(make_supercase stale-herdr-resumed)
  state="$dir/state"
  fm_write_meta "$state/herdr-busy.meta" "window=default:w1:p3" "backend=herdr"
  printf 'working\n' > "$state/herdr-busy.status"
  key=$(printf '%s' "herdr-busy" | tr ':/.' '___')
  echo $(( $(date +%s) - 500 )) > "$state/.subsuper-stale-$key"
  (
    fm_backend_capture() {
      [ "$1" = herdr ] || fail "expected herdr capture backend, got $1"
      [ "$2" = "default:w1:p3" ] || fail "expected herdr window target, got $2"
      printf 'unchanged pane\n'
    }
    fm_backend_busy_state() {
      [ "$1" = herdr ] || fail "expected herdr busy backend, got $1"
      [ "$2" = "default:w1:p3" ] || fail "expected herdr busy target, got $2"
      printf 'busy'
    }
    fm_backend_capture herdr default:w1:p3 40 >/dev/null
    [ "$(fm_backend_busy_state herdr default:w1:p3)" = busy ] || fail "herdr busy stub did not report busy"
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=240 housekeeping "$state"
  ) || fail "herdr resumed stale housekeeping failed"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "busy herdr stale marker was not cleared"
  [ ! -s "$state/.subsuper-escalations" ] || fail "busy herdr stale was escalated"
  pass "resumed herdr stale clears through backend-aware busy state"
}

test_housekeeping_orca_persistent_stale_resolves_terminal() {
  local dir state key
  dir=$(make_supercase stale-orca-persistent)
  state="$dir/state"
  fm_write_meta "$state/orca-w8.meta" "window=fm-orca-w8" "terminal=term-orca-w8" "backend=orca"
  printf 'working\n' > "$state/orca-w8.status"
  key=$(printf '%s' "orca-w8" | tr ':/.' '___')
  echo $(( $(date +%s) - 500 )) > "$state/.subsuper-stale-$key"
  (
    fm_backend_capture() {
      [ "$1" = orca ] || fail "expected orca capture backend, got $1"
      [ "$2" = "term-orca-w8" ] || fail "expected Orca terminal target, got $2"
      printf 'idle prompt\n'
    }
    fm_backend_busy_state() {
      [ "$1" = orca ] || fail "expected orca busy backend, got $1"
      [ "$2" = "term-orca-w8" ] || fail "expected Orca busy target, got $2"
      printf 'idle'
    }
    fm_backend_capture orca term-orca-w8 40 >/dev/null
    [ "$(fm_backend_busy_state orca term-orca-w8)" = idle ] || fail "Orca busy stub did not report idle"
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=240 housekeeping "$state"
  ) || fail "Orca persistent stale housekeeping failed"
  [ -s "$state/.subsuper-escalations" ] || fail "persistent Orca stale was not escalated"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "Orca stale marker not cleared after escalation"
  pass "persistent Orca stale resolves the terminal from metadata"
}

test_escalate_batches_into_one_digest() {
  local dir state fakebin sent capture n record
  dir=$(make_supercase batch)
  state="$dir/state"
  fakebin="$dir/fakebin"
  sent="$dir/sent.log"; : > "$sent"
  capture="$dir/pane.txt"; printf '\342\235\257 \n' > "$capture"  # a proven-empty bare claude composer: STRICT injection needs positive proof
  escalate_add "$state" "event A: done: PR 1"
  escalate_add "$state" "event B: done: PR 2"
  afk_enter "$state"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_PANE_ALIVE=1 FM_FAKE_TMUX_SENT="$sent" \
    FM_FAKE_TMUX_CAPTURE="$capture" FM_ESCALATE_BATCH_SECS=0 escalate_flush "$state" \
    || fail "escalate_flush failed"
  # A Claude Code primary strips U+2063 from submitted prompts, so the digest
  # travels as a record in this home's operational inbox behind a plain doorbell.
  record=$(sed -n "s/.*: Firstmate operational input waiting: read '\([^']*\)'.*/\1/p" "$sent" | head -1)
  [ -n "$record" ] || fail "batch digest was not typed as a record-backed doorbell for the claude primary: $(cat "$sent")"
  grep -F "$FM_OPERATIONAL_MARK" "$sent" >/dev/null \
    && fail "the claude primary was typed the invisible marker it strips"
  [ "$(cd "$(dirname "$record")" && pwd -P)" = "$(cd "$state/operational-inbox" && pwd -P)" ] \
    || fail "the doorbell names a record outside this home's operational inbox: $record"
  grep -F "${FM_OPERATIONAL_PREFIX}v1 away-supervisor: " "$record" >/dev/null \
    || fail "the digest record lacks the exact current away-supervisor envelope"
  grep -F "event A" "$record" >/dev/null || fail "batch digest missing event A"
  grep -F "event B" "$record" >/dev/null || fail "batch digest missing event B"
  grep -F 'event A: done: PR 1 | event B: done: PR 2' "$record" >/dev/null \
    || fail "batch digest did not join events with literal ' | '"
  [ -s "$state/.subsuper-escalations" ] && fail "escalation buffer not cleared after flush"
  [ -e "$state/.subsuper-escalations.since" ] && fail "first-append sidecar not cleared after flush"
  n=$(grep -c '\[ENTER\]' "$sent")
  [ "$n" -eq 1 ] || fail "expected one injected digest, got $n send-keys submits"
  pass "multiple escalations flush as a single batched digest"
}

test_escalate_marker_preserving_primary_types_envelope() {
  local dir state fakebin sent capture
  dir=$(make_supercase batch-typed-envelope)
  state="$dir/state"
  fakebin="$dir/fakebin"
  sent="$dir/sent.log"; : > "$sent"
  capture="$dir/pane.txt"; printf '\342\235\257 \n' > "$capture"
  escalate_add "$state" "event C: done: PR 3"
  afk_enter "$state"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_PANE_ALIVE=1 FM_FAKE_TMUX_SENT="$sent" \
    FM_FAKE_TMUX_CAPTURE="$capture" FM_ESCALATE_BATCH_SECS=0 FM_DAEMON_PRIMARY_HARNESS=codex \
    escalate_flush "$state" || fail "escalate_flush failed for a marker-preserving primary"
  grep -F "${FM_OPERATIONAL_PREFIX}v1 away-supervisor: " "$sent" >/dev/null \
    || fail "a marker-preserving primary lost the typed away-supervisor envelope"
  grep -F 'event C: done: PR 3' "$sent" >/dev/null || fail "typed digest missing event C"
  grep -F 'Firstmate operational input waiting' "$sent" >/dev/null \
    && fail "a marker-preserving primary was sent a record-backed doorbell"
  [ ! -e "$state/operational-inbox" ] || fail "a marker-preserving primary published an operational record"
  pass "a marker-preserving primary still receives the typed U+2063 away-supervisor envelope and no record"
}

test_record_doorbell_detection() {
  local dir state other doorbell stray missing
  dir=$(make_supercase doorbell-detect)
  state="$dir/state"
  other="$dir/other-state"
  mkdir -p "$other"
  afk_enter "$state"
  fm_operational_record_write "$state" away-supervisor "Supervisor escalate: done" doorbell \
    || fail "could not publish an away-supervisor record"
  message_is_injection "$doorbell" "$state" \
    || fail "a doorbell for this home's own record was not detected as an injection"
  should_exit_afk "$state" "$doorbell" \
    && fail "a doorbell for this home's own record exited afk"
  fm_operational_record_write "$other" away-supervisor "Supervisor escalate: done" stray \
    || fail "could not publish another home's record"
  should_exit_afk "$state" "$stray" \
    || fail "a doorbell naming another home's record kept afk"
  missing=${doorbell%.msg\'*}-gone.msg${doorbell##*.msg}
  should_exit_afk "$state" "$missing" \
    || fail "a doorbell naming no record kept afk"
  should_exit_afk "$state" "FIRSTMATE_OP: v1 away-supervisor: Supervisor escalate: done" \
    || fail "a typed ASCII FIRSTMATE_OP label kept afk"
  rm -f "$state"/operational-inbox/*.msg
  should_exit_afk "$state" "$doorbell" \
    || fail "a doorbell whose record was pruned kept afk"
  pass "record-backed doorbell: only a doorbell naming this home's own record stays afk; a bare ASCII label, a missing record, and another home's record exit"
}

test_escalate_batch_age_uses_first_append() {
  local dir state fakebin sent capture
  dir=$(make_supercase batch-age)
  state="$dir/state"
  fakebin="$dir/fakebin"
  sent="$dir/sent.log"; : > "$sent"
  capture="$dir/pane.txt"; printf '\342\235\257 \n' > "$capture"  # a proven-empty bare claude composer: STRICT injection needs positive proof
  escalate_add "$state" "event A: done: PR 1"
  escalate_add "$state" "event B: done: PR 2"
  echo $(( $(date +%s) - 100 )) > "$state/.subsuper-escalations.since"
  afk_enter "$state"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_PANE_ALIVE=1 FM_FAKE_TMUX_SENT="$sent" \
    FM_FAKE_TMUX_CAPTURE="$capture" FM_ESCALATE_BATCH_SECS=90 FM_HOUSEKEEPING_TICK=0 \
    housekeeping "$state"
  delivered_digest "$sent" | grep -F 'event A: done: PR 1 | event B: done: PR 2' >/dev/null \
    || fail "backdated batch did not flush as a joined digest (max-delay measured from last append)"
  [ -s "$state/.subsuper-escalations" ] && fail "escalation buffer not cleared after backdated flush"
  [ -e "$state/.subsuper-escalations.since" ] && fail "first-append sidecar not cleared after flush"
  pass "batch flush measures max-delay from the first append, not the last"
}

test_heartbeat_scan_dedup() {
  local dir state
  dir=$(make_supercase scan-dedup)
  state="$dir/state"
  printf 'done: ready\n' > "$state/dup-t6.status"
  rm -f "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  [ -s "$state/.subsuper-escalations" ] || fail "catch-all scan did not escalate a terminal"
  : > "$state/.subsuper-escalations"
  echo $(( $(date +%s) - 99999 )) > "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  [ -s "$state/.subsuper-escalations" ] && fail "catch-all scan re-escalated the same terminal (dedup failed)"
  pass "catch-all scan escalates a missed terminal once, not twice"
}

test_handle_wake_routes_self_and_escalate() {
  local dir state
  dir=$(make_supercase handle)
  state="$dir/state"
  printf 'working\n' > "$state/h-routine.status"
  FM_STATE_OVERRIDE="$state" handle_wake "signal: $state/h-routine.status" "$state"
  [ -s "$state/.subsuper-escalations" ] && fail "routine signal was escalated by handle_wake"
  printf 'done: PR 1\n' > "$state/h-done.status"
  FM_STATE_OVERRIDE="$state" handle_wake "signal: $state/h-done.status" "$state"
  [ -s "$state/.subsuper-escalations" ] || fail "captain signal was not buffered by handle_wake"
  pass "handle_wake routes routine->self and captain->escalate"
}

# Decision-owned queued rows are marked needs-decision:<files> by the watcher.
# The away-mode daemon must classify that payload the same way it classifies an
# ordinary signal: escalate once as the decision, suppress an unchanged repeat
# (queued-row and catch-all alike), and re-escalate when the status log grows.
# https://github.com/kunchenguid/firstmate/issues/4096
test_needs_decision_queued_row_escalates_once_as_the_decision() {
  local dir state fakebin status_file payload out
  dir=$(make_supercase needs-decision-queued-row)
  state="$dir/state"
  fakebin="$dir/daemon-bin"
  mkdir -p "$fakebin"
  status_file="$state/decision-task.status"
  printf 'working: setup\nneeds-decision [key=release]: pick A or B\n' > "$status_file"
  payload="needs-decision: $status_file"
  cat > "$fakebin/fm-wake-drain.sh" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = --ack-through ]; then printf '%s\n' ack >> "$dir/acked"; exit 0; fi
printf '1\t1\tsignal\tdecision-task.status\t%s\n' "$payload"
printf 'WAKE_ACK_REQUIRED: retry --ack-through 1 --recovery-generation gen\n' >&2
EOF
  chmod +x "$fakebin/fm-wake-drain.sh"

  FM_DAEMON_DIR="$fakebin" FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999 \
    handle_durable_wakes fallback "$state" \
    || fail "the first decision-owned queued row was not handled"
  out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
  case "$out" in
    *"unknown wake:"*) fail "a decision-owned wake was labelled unknown: $out" ;;
  esac
  case "$out" in
    *"needs-decision [key=release]: pick A or B"*) ;;
    *) fail "the first decision-owned wake was not presented as the decision: $out" ;;
  esac
  [ "$(wc -l < "$state/.subsuper-escalations" | tr -d ' ')" = 1 ] \
    || fail "the first decision-owned wake did not escalate exactly once: $out"

  : > "$state/.subsuper-escalations"
  FM_DAEMON_DIR="$fakebin" FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999 \
    handle_durable_wakes fallback "$state" \
    || fail "an unchanged decision-owned repeat was not handled"
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "an unchanged open decision re-escalated: $(cat "$state/.subsuper-escalations")"

  rm -f "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "the catch-all scan re-escalated an already-surfaced open decision: $(cat "$state/.subsuper-escalations")"

  printf 'needs-decision [key=release]: pick A, C, or D\n' >> "$status_file"
  : > "$state/.subsuper-escalations"
  FM_DAEMON_DIR="$fakebin" FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999 \
    handle_durable_wakes fallback "$state" \
    || fail "a changed decision-owned wake was not handled"
  out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
  case "$out" in
    *"unknown wake:"*) fail "a changed decision-owned wake was labelled unknown: $out" ;;
  esac
  case "$out" in
    *"needs-decision [key=release]: pick A, C, or D"*) ;;
    *) fail "a later status change did not re-escalate the decision: $out" ;;
  esac

  : > "$state/.subsuper-escalations"
  printf 'working: still going\n' > "$state/ordinary-routine.status"
  FM_STATE_OVERRIDE="$state" handle_wake "signal: $state/ordinary-routine.status" "$state"
  [ -s "$state/.subsuper-escalations" ] \
    && fail "an ordinary routine signal was escalated: $(cat "$state/.subsuper-escalations")"
  printf 'done: PR https://example.test/pull/1\n' > "$state/ordinary-done.status"
  FM_STATE_OVERRIDE="$state" handle_wake "signal: $state/ordinary-done.status" "$state"
  out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
  case "$out" in
    *"done: PR https://example.test/pull/1"*) ;;
    *) fail "an ordinary captain-relevant signal lost its escalate behaviour: $out" ;;
  esac
  case "$out" in
    *"unknown wake:"*) fail "an ordinary signal was labelled unknown: $out" ;;
  esac

  pass "a decision-owned queued row escalates once as the decision, then suppresses until the status changes"
}

# The watcher also marks a row decision-owned when its only new line is a
# captain-held transfer. fm-captain-hold.sh complete writes that line through the
# self-announced append and the hold stays durable in the backlog, so the daemon
# self-handles the row like any other captain-held line, now and on repeat.
test_captain_held_decision_owned_row_is_self_handled() {
  local dir state fakebin status_file
  dir=$(make_supercase captain-held-decision-owned-row)
  state="$dir/state"
  fakebin="$dir/daemon-bin"
  mkdir -p "$fakebin"
  status_file="$state/held-task.status"
  printf 'captain-held [key=route]: tracked by task-decision-route\n' > "$status_file"
  cat > "$fakebin/fm-wake-drain.sh" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = --ack-through ]; then exit 0; fi
printf '1\t1\tsignal\theld-task.status\t%s\n' "needs-decision: $status_file"
printf 'WAKE_ACK_REQUIRED: retry --ack-through 1 --recovery-generation gen\n' >&2
EOF
  chmod +x "$fakebin/fm-wake-drain.sh"

  FM_DAEMON_DIR="$fakebin" FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999 \
    handle_durable_wakes fallback "$state" \
    || fail "the captain-held decision-owned row was not handled"
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "a captain-held decision-owned row escalated: $(cat "$state/.subsuper-escalations")"

  FM_DAEMON_DIR="$fakebin" FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999 \
    handle_durable_wakes fallback "$state" \
    || fail "an unchanged captain-held decision-owned repeat was not handled"
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "an unchanged captain-held decision-owned repeat escalated: $(cat "$state/.subsuper-escalations")"

  pass "a captain-held decision-owned row is self-handled without escalation, now and on repeat"
}

test_inject_skip_forces_self() {
  local dir state
  dir=$(make_supercase skip)
  state="$dir/state"
  printf 'done: PR 1\n' > "$state/s1.status"
  FM_STATE_OVERRIDE="$state" FM_INJECT_SKIP="signal" handle_wake "signal: $state/s1.status" "$state"
  [ -s "$state/.subsuper-escalations" ] && fail "INJECT_SKIP=signal did not force self-handle"
  pass "INJECT_SKIP forces self-handle, bypassing captain-relevant classification"
}

test_is_wake_reason_distinguishes_status_stdout() {
  # Real wake reasons are recognized; watcher status lines (singleton collision)
  # are not, so the main loop can idle them without flooding escalations.
  is_wake_reason "signal: /x/y.status" || fail "signal: not recognized as wake"
  is_wake_reason "stale: s:fm-x" || fail "stale: not recognized as wake"
  is_wake_reason "check: /s/c.sh: merged" || fail "check: not recognized as wake"
  is_wake_reason "heartbeat" || fail "heartbeat not recognized as wake"
  is_wake_reason "watcher: already running" && fail "singleton status line misclassified as wake"
  is_wake_reason "watcher: already running pid 123" && fail "singleton status (pid) misclassified as wake"
  pass "is_wake_reason distinguishes watcher wake reasons from singleton-status stdout"
}

test_terminal_stale_escalate_leaves_no_marker() {
  local dir state win key
  dir=$(make_supercase stale-terminal-nomarker)
  state="$dir/state"
  win="sess:fm-fin-n7"
  printf 'done: PR https://x/y/pull/7\n' > "$state/fin-n7.status"
  key=$(printf '%s' "fin-n7" | tr ':/.' '___')
  echo $(( $(date +%s) - 500 )) > "$state/.subsuper-stale-$key"
  FM_STATE_OVERRIDE="$state" handle_wake "stale: $win" "$state"
  [ -s "$state/.subsuper-escalations" ] || fail "terminal stale was not escalated"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "terminal stale left a persistence marker (housekeeping would re-escalate)"
  : > "$state/.subsuper-escalations"
  rm -f "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=240 housekeeping "$state"
  [ ! -s "$state/.subsuper-escalations" ] || fail "housekeeping re-escalated a terminal stale as a wedge"
  pass "terminal-stale escalate removes its marker so housekeeping does not re-escalate"
}

test_signal_escalate_marks_seen_no_catchall_refire() {
  local dir state key
  dir=$(make_supercase signal-seen)
  state="$dir/state"
  printf 'done: PR https://x/y/pull/8\n' > "$state/sig-t8.status"
  FM_STATE_OVERRIDE="$state" handle_wake "signal: $state/sig-t8.status" "$state"
  [ -s "$state/.subsuper-escalations" ] || fail "captain signal was not escalated"
  key=$(printf '%s' "sig-t8" | tr ':/.' '___')
  [ "$(status_seen_offset "$state" sig-t8)" = "$(log_size "$state/sig-t8.status")" ] \
    || fail "captain signal escalate did not record the escalated-through offset"
  : > "$state/.subsuper-escalations"
  rm -f "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  [ ! -s "$state/.subsuper-escalations" ] || fail "catch-all scan re-fired an already-escalated signal"
  pass "captain signal escalate marks seen so the catch-all scan does not re-fire"
}

test_collapse_newlines_pure() {
  local out
  out=$(_collapse_newlines $'line one\nline two\nline three')
  [ "$out" = "line one - line two - line three" ] || fail "collapse failed: '$out'"
  out=$(_collapse_newlines "no newlines here")
  [ "$out" = "no newlines here" ] || fail "collapse changed no-newline text"
  out=$(_collapse_newlines $'a\nb')
  [ "$out" = "a - b" ] || fail "collapse two lines failed: '$out'"
  pass "_collapse_newlines replaces newlines with literal separator"
}

test_afk_absent_daemon_does_not_inject() {
  local dir state fakebin sent capture
  dir=$(make_supercase afk-off)
  state="$dir/state"
  fakebin="$dir/fakebin"
  sent="$dir/sent.log"; : > "$sent"
  capture="$dir/pane.txt"; printf '\342\235\257 \n' > "$capture"  # a proven-empty bare claude composer: STRICT injection needs positive proof
  escalate_add "$state" "done: PR 1"
  # afk flag deliberately NOT set
  if PATH="$fakebin:$PATH" FM_FAKE_TMUX_PANE_ALIVE=1 FM_FAKE_TMUX_SENT="$sent" \
    FM_FAKE_TMUX_CAPTURE="$capture" FM_ESCALATE_BATCH_SECS=0 escalate_flush "$state"; then
    fail "escalate_flush succeeded while afk inactive"
  fi
  [ -s "$sent" ] && fail "daemon injected while afk inactive"
  [ -s "$state/.subsuper-escalations" ] || fail "buffer not preserved when afk inactive"
  pass "afk flag absent: daemon does not inject, buffer preserved"
}

test_busy_guard_defers_when_supervisor_busy() {
  local dir state fakebin sent capture
  dir=$(make_supercase busy-guard)
  state="$dir/state"
  fakebin="$dir/fakebin"
  sent="$dir/sent.log"; : > "$sent"
  capture="$dir/pane.txt"
  printf 'esc to interrupt\n' > "$capture"
  escalate_add "$state" "done: PR 1"
  afk_enter "$state"
  if PATH="$fakebin:$PATH" FM_FAKE_TMUX_PANE_ALIVE=1 FM_FAKE_TMUX_SENT="$sent" \
    FM_FAKE_TMUX_CAPTURE="$capture" FM_ESCALATE_BATCH_SECS=0 escalate_flush "$state"; then
    fail "escalate_flush should defer when supervisor pane busy"
  fi
  [ -s "$sent" ] && fail "daemon injected into a busy pane"
  [ -s "$state/.subsuper-escalations" ] || fail "buffer not preserved when deferred"
  pass "busy-guard defers injection when supervisor pane is busy"
}

test_marker_detection() {
  local marker_hex
  marker_hex=$(printf '%s' "$FM_INJECT_MARK" | od -An -tx1 | tr -d ' \n')
  [ "$marker_hex" = e281a3 ] \
    || fail "FM_INJECT_MARK must use terminal-safe U+2063 bytes, got $marker_hex"
  [ "$FM_OPERATIONAL_PREFIX" = "${FM_INJECT_MARK}FIRSTMATE_OP: " ] \
    || fail "away-mode operational prefix drifted from the shared captain-boundary marker"
  # message_is_injection: marker present -> injection; absent -> real message
  message_is_injection "${FM_OPERATIONAL_PREFIX}Supervisor escalate: done" \
    || fail "operationally-prefixed message not detected as injection"
  message_is_injection "${FM_INJECT_MARK}Supervisor escalate: done" \
    || fail "legacy marker-prefixed message not detected as injection"
  message_is_injection "how's it going?" \
    && fail "plain message misdetected as injection"
  message_is_injection "" && fail "empty message misdetected as injection"
  # should_exit_afk: the full afk-exit contract
  local dir state
  dir=$(make_supercase marker-detect)
  state="$dir/state"
  afk_enter "$state"
  should_exit_afk "$state" "${FM_INJECT_MARK}escalate" \
    && fail "marker message should not exit afk (internal escalation)"
  should_exit_afk "$state" "status update please" \
    || fail "plain message should exit afk (captain is back)"
  pass "marker detection: marker -> stay afk, no marker -> exit afk"
}

test_afk_turn_exemption() {
  local dir state
  dir=$(make_supercase afk-exempt)
  state="$dir/state"
  afk_enter "$state"
  # /afk while already away must NOT self-cancel (re-entering/extending)
  should_exit_afk "$state" "/afk" \
    && fail "bare /afk should not exit afk"
  should_exit_afk "$state" "/afk back in an hour" \
    && fail "/afk with args should not exit afk"
  # a non-/afk skill invocation DOES exit (the captain is actively working)
  should_exit_afk "$state" "/no-mistakes" \
    || fail "non-afk skill should exit afk"
  pass "/afk invocation is exempt from afk exit (no self-cancel)"
}

test_should_exit_afk_when_afk_inactive() {
  local dir state
  dir=$(make_supercase no-afk)
  state="$dir/state"
  # afk flag absent: should never signal exit (nothing to exit)
  should_exit_afk "$state" "hello" \
    && fail "should_exit_afk true when afk inactive"
  should_exit_afk "$state" "${FM_INJECT_MARK}test" \
    && fail "should_exit_afk true when afk inactive (marker)"
  pass "should_exit_afk returns false when afk is not active"
}

test_strip_injection_marker() {
  local encoded stripped
  fm_operational_input_encode away-supervisor "Supervisor escalate: done" encoded \
    || fail "could not encode current away fixture"
  stripped=$(strip_injection_marker "$encoded")
  [ "$stripped" = "Supervisor escalate: done" ] \
    || fail "current typed operational envelope not stripped: '$stripped'"
  stripped=$(strip_injection_marker "${FM_OPERATIONAL_PREFIX}Supervisor escalate: done")
  [ "$stripped" = "Supervisor escalate: done" ] \
    || fail "landed untyped operational prefix not stripped: '$stripped'"
  stripped=$(strip_injection_marker "${FM_INJECT_MARK}Supervisor escalate: done")
  [ "$stripped" = "Supervisor escalate: done" ] \
    || fail "legacy marker not stripped: '$stripped'"
  # No marker → unchanged.
  stripped=$(strip_injection_marker "no marker here")
  [ "$stripped" = "no marker here" ] \
    || fail "non-marker text changed: '$stripped'"
  # Empty → empty.
  stripped=$(strip_injection_marker "")
  [ "$stripped" = "" ] || fail "empty text changed: '$stripped'"
  # Only marker → empty.
  stripped=$(strip_injection_marker "$FM_INJECT_MARK")
  [ "$stripped" = "" ] || fail "bare marker not stripped: '$stripped'"
  pass "strip_injection_marker removes the sentinel marker cleanly"
}

test_pane_input_pending_detects_partial_input() {
  local dir state fakebin capture
  dir=$(make_supercase pending-input)
  state="$dir/state"
  fakebin="$dir/fakebin"
  capture="$dir/pane.txt"
  # Line 3 (cursor_y=2) has human's partial text (no Enter) → pending.
  printf 'line one\nline two\nhuman draft text\n' > "$capture"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURSOR_Y=2 \
    pane_input_pending "fakepane" \
    || fail "pane_input_pending should detect non-empty composer (human text)"
  pass "pane_input_pending detects partial input on the cursor line"
}

test_pane_input_pending_blank_defers_strict() {
  # THE STRICT BLANK-ROW RULE (captain decision blank-row-injection-posture,
  # 2026-08-09): a blank cursor row with no positive container proof is
  # `unknown` and the injector DEFERS. The permissive rule this replaced read
  # the same row as `empty` and injected - into whatever the blank row really
  # was (a modal dialog, a dead shell between stale transcript rules, a
  # mid-redraw pane). This assertion IS the posture divergence: if it ever
  # reads not-pending again, the permissive rule has silently returned.
  local dir state fakebin capture
  dir=$(make_supercase pending-blank)
  state="$dir/state"
  fakebin="$dir/fakebin"
  capture="$dir/pane.txt"
  printf 'some output\nmore output\n\n' > "$capture"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURSOR_Y=2 \
    pane_input_pending "fakepane" \
    || fail "a blank unidentified cursor row must defer under the strict rule, not read empty"
  pass "pane_input_pending: a blank unidentified cursor row defers (strict container-proof rule)"
}

test_pane_input_pending_requires_proven_empty_prompt() {
  local dir state fakebin capture prompt
  dir=$(make_supercase pending-prompt)
  state="$dir/state"
  fakebin="$dir/fakebin"
  capture="$dir/pane.txt"
  for prompt in '$' '>'; do
    printf 'output\noutput\n%s \n' "$prompt" > "$capture"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURSOR_Y=2 \
      pane_input_pending "fakepane" \
      || fail "bare shell prompt '$prompt' should defer as unknown"
  done
  for prompt in '❯' '›'; do
    printf 'output\noutput\n%s \n' "$prompt" > "$capture"
    if PATH="$fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURSOR_Y=2 \
      pane_input_pending "fakepane"; then
      fail "proven empty agent prompt '$prompt' should not defer"
    fi
  done
  pass "pane_input_pending: only proven empty agent prompts pass"
}

# The safety fix at the tmux classifier (task fm-composer-shellglyph-safety): a
# bare, unbordered shell prompt is a dead shell (the agent exited to its login
# shell), NOT an empty agent composer. It must read `unknown` (unsafe target),
# never `empty`. Before this fix a dead-shell pane read `empty` and the away-mode
# injector could type (and a shell could execute) an escalation there.
test_tmux_composer_state_bare_shell_is_unknown() {
  local dir fakebin capture g out
  dir=$(make_supercase composer-bare-shell)
  fakebin="$dir/fakebin"; capture="$dir/pane.txt"
  for g in '$' '%' '#' '>'; do
    printf 'output\noutput\n%s \n' "$g" > "$capture"
    out=$(PATH="$fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURSOR_Y=2 \
      fm_tmux_composer_state "fakepane")
    [ "$out" = unknown ] \
      || fail "bare shell prompt '$g' must classify unknown (dead shell, unsafe), got '$out'"
  done
  pass "fm_tmux_composer_state: a bare shell prompt (\$/%/#/>) reads unknown, never empty (dead-shell injection safety)"
}

# The other side of the fix: a bordered composer box (the harness draws its own
# prompt glyph inside it) and a bare AGENT prompt glyph (claude ❯, codex ›) are
# genuine empty agent composers and must still read `empty`.
test_tmux_composer_state_bordered_and_agent_rows_are_empty() {
  local dir fakebin capture out
  dir=$(make_supercase composer-empty-agent)
  fakebin="$dir/fakebin"; capture="$dir/pane.txt"
  printf '╭────────────────────────╮\n│ >                      │\n╰────────────────────────╯\n' > "$capture"
  out=$(PATH="$fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURSOR_Y=1 \
    fm_tmux_composer_state "fakepane")
  [ "$out" = empty ] || fail "a bordered '│ > │' composer should read empty, got '$out'"
  printf '%s\n' "❯ " > "$capture"
  out=$(PATH="$fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURSOR_Y=0 \
    fm_tmux_composer_state "fakepane")
  [ "$out" = empty ] || fail "a bare claude '❯' composer should read empty, got '$out'"
  printf '%s\n' "› " > "$capture"
  out=$(PATH="$fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURSOR_Y=0 \
    fm_tmux_composer_state "fakepane")
  [ "$out" = empty ] || fail "a bare codex '›' composer should read empty, got '$out'"
  pass "fm_tmux_composer_state: a bordered composer box and bare agent glyphs (❯/›) still read empty"
}

test_tmux_composer_state_requires_matching_box_borders() {
  local dir fakebin capture line out
  dir=$(make_supercase composer-decorated-shell)
  fakebin="$dir/fakebin"; capture="$dir/pane.txt"
  for line in '| $ ' '$ |' '│ % ' '# ┃'; do
    printf '%s\n' "$line" > "$capture"
    out=$(PATH="$fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURSOR_Y=0 \
      fm_tmux_composer_state "fakepane")
    [ "$out" != empty ] \
      || fail "a decorated shell prompt '$line' must not read as an empty composer"
  done
  pass "fm_tmux_composer_state: only matching edge borders form a composer box"
}

test_pane_input_pending_preserves_bright_placeholder_like_draft() {
  local dir fakebin capture
  dir=$(make_supercase pending-custom-idle)
  fakebin="$dir/fakebin"
  capture="$dir/pane.txt"
  printf '╭────────────────╮\n│ custom idle>   │\n╰────────────────╯\n' > "$capture"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURSOR_Y=1 \
    FM_COMPOSER_IDLE_RE='^custom idle>$' pane_input_pending "fakepane" \
    || fail "bright placeholder-like input must remain pending in a styled capture"
  pass "pane_input_pending preserves bright placeholder-like drafts in styled captures"
}

test_classify_signal_dedup_against_scan() {
  # If the catch-all scan already escalated a status (seen marker matches),
  # classify_signal must self-handle to avoid a duplicate in the digest.
  local dir state key out
  dir=$(make_supercase signal-dedup)
  state="$dir/state"
  printf 'done: PR https://x/y/pull/9\n' > "$state/dup-s9.status"
  # Simulate the catch-all scan having already escalated this status.
  key=$(printf '%s' "dup-s9" | tr ':/.' '___')
  seen_through "$state" "dup-s9"
  out=$(FM_STATE_OVERRIDE="$state" classify_signal "$state/dup-s9.status" "$state")
  case "$out" in self\|*) ;; *) fail "signal not deduped against scan: $out" ;; esac
  # Without the seen marker, it should escalate.
  rm -f "$state/.subsuper-seen-status-$key"
  out=$(FM_STATE_OVERRIDE="$state" classify_signal "$state/dup-s9.status" "$state")
  case "$out" in escalate\|*) ;; *) fail "signal should escalate when not seen: $out" ;; esac
  pass "classify_signal dedupes against the catch-all scan seen marker"
}

test_classify_stale_dedup_against_signal() {
  # If the signal path already escalated a status (seen marker matches),
  # classify_stale must self-handle to avoid a duplicate in the digest.
  local dir state key out
  dir=$(make_supercase stale-dedup)
  state="$dir/state"
  printf 'done: PR https://x/y/pull/10\n' > "$state/dup-s10.status"
  key=$(printf '%s' "dup-s10" | tr ':/.' '___')
  seen_through "$state" "dup-s10"
  out=$(FM_STATE_OVERRIDE="$state" classify_stale "sess:fm-dup-s10" "$state")
  case "$out" in self\|*) ;; *) fail "stale not deduped against signal: $out" ;; esac
  # Without the seen marker, it should escalate.
  rm -f "$state/.subsuper-seen-status-$key"
  out=$(FM_STATE_OVERRIDE="$state" classify_stale "sess:fm-dup-s10" "$state")
  case "$out" in escalate\|*) ;; *) fail "stale should escalate when not seen: $out" ;; esac
  pass "classify_stale dedupes against the signal path seen marker"
}

# AFK incident regression: a nonterminal working: line that was already surfaced
# (seen marker matches, including free-text "merged") must keep possible-wedge
# aging. handle_wake must record the stale marker; housekeeping re-escalates
# once at the configured bound.
test_afk_nonterminal_working_merged_keeps_wedge_aging() {
  local dir state key out win pane incident fakebin
  dir=$(make_supercase afk-working-merged-wedge)
  state="$dir/state"
  fakebin="$dir/fakebin"
  win="sess:fm-wishlist-w1"
  pane="$dir/pane.txt"
  incident='working: stage 2 setup complete on PR #74 exact source branch rebased onto merged #76; task dates preserved'
  printf '%s\n' "$incident" > "$state/wishlist-w1.status"
  printf 'idle prompt $\n' > "$pane"
  key=$(printf '%s' "wishlist-w1" | tr ':/.' '___')
  # Simulate an earlier false-positive escalate that wrote the seen marker.
  seen_through "$state" "wishlist-w1"
  out=$(FM_STATE_OVERRIDE="$state" classify_stale "$win" "$state")
  case "$out" in
    self\|*transient*) ;;
    escalate\|*) fail "nonterminal working: escalated as terminal stale: $out" ;;
    *)
      case "$out" in
        *already\ escalated*) fail "nonterminal working: treated as already-escalated terminal: $out" ;;
        *) fail "nonterminal working: unexpected classify_stale: $out" ;;
      esac
      ;;
  esac
  FM_STATE_OVERRIDE="$state" handle_wake "stale: $win" "$state"
  [ -e "$state/.subsuper-stale-$key" ] \
    || fail "wedge stale marker was not recorded for already-seen nonterminal working:"
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "nonterminal working: stale incorrectly escalated immediately"
  # Age the marker past the escalate bound (marker stores first-seen epoch).
  echo $(( $(date +%s) - 500 )) > "$state/.subsuper-stale-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=240 housekeeping "$state"
  [ -s "$state/.subsuper-escalations" ] \
    || fail "housekeeping did not re-escalate aged nonterminal working: wedge"
  grep -q 'possible wedge' "$state/.subsuper-escalations" \
    || fail "housekeeping escalate was not a possible-wedge: $(cat "$state/.subsuper-escalations")"
  pass "AFK nonterminal working:+merged keeps wedge aging and re-escalates at bound"
}

test_afk_genuine_done_still_terminal_stale() {
  local dir state out
  dir=$(make_supercase afk-genuine-done-stale)
  state="$dir/state"
  printf 'done: PR https://example.com/pull/76 checks green; stage 1 of 4 ready for firstmate merge\n' \
    > "$state/stage1-w2.status"
  out=$(FM_STATE_OVERRIDE="$state" classify_stale "sess:fm-stage1-w2" "$state")
  case "$out" in escalate\|*) ;; *) fail "genuine done: stale did not escalate: $out" ;; esac
  out=$(classify_check "check: /s/t.check.sh: merged")
  case "$out" in escalate\|*) ;; *) fail "validated merge-check did not escalate: $out" ;; esac
  pass "genuine done: and merge-check events still escalate"
}

test_pane_input_pending_bordered_idle_not_pending() {
  # THE regression: an idle claude composer is a bordered box ("│ > … │"). The
  # old idle regex only matched a BARE prompt, so every idle claude pane read as
  # pending and the away-mode daemon deferred 100% of escalations for 9.5h.
  local dir state fakebin capture line
  dir=$(make_supercase pending-bordered-idle)
  state="$dir/state"; fakebin="$dir/fakebin"; capture="$dir/pane.txt"
  for line in '>' '❯' ''; do
    case "$line" in
      '>') printf '╭────────────╮\n│ >          │\n╰────────────╯\n' > "$capture" ;;
      '❯') printf '╭────────────╮\n│ ❯          │\n╰────────────╯\n' > "$capture" ;;
      '') printf '╭────────────╮\n│            │\n╰────────────╯\n' > "$capture" ;;
    esac
    if PATH="$fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURSOR_Y=1 \
      pane_input_pending "fakepane"; then
      fail "bordered idle composer falsely detected as pending: <$line>"
    fi
  done
  pass "pane_input_pending: an idle bordered composer is NOT pending (afk-invx-i5)"
}

test_pane_input_pending_bordered_with_text_is_pending() {
  # Guard against over-broadening: real unsubmitted text inside the box must
  # still read as pending so the daemon defers (and the captain-return race is
  # still protected).
  local dir state fakebin capture
  dir=$(make_supercase pending-bordered-text)
  state="$dir/state"; fakebin="$dir/fakebin"; capture="$dir/pane.txt"
  printf '╭────────────────────────────────────────────────╮\n│ > fix findings 1 and 3, skip 2                 │\n╰────────────────────────────────────────────────╯\n' > "$capture"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURSOR_Y=1 \
    pane_input_pending "fakepane" \
    || fail "real text inside a bordered composer was not detected as pending"
  pass "pane_input_pending: text inside a bordered composer is still pending"
}

test_submit_ack_confirms_on_bordered_empty_composer() {
  # RC2: the submit acknowledgement must recognize a bordered-EMPTY composer as
  # "submitted." The old ACK reused the broken check, so on claude it could never
  # confirm and always reported a false "Enter swallowed."
  local dir fakebin sent verdict
  dir=$(make_bordered_case ack-bordered)
  fakebin="$dir/fakebin"; sent="$dir/sent.log"; : > "$sent"
  verdict=$(PATH="$fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$sent" \
    fm_tmux_submit_core "win" "the digest" 3 0.05 0.05)
  [ "$verdict" = empty ] || fail "submit-ACK did not confirm on a bordered-empty composer: $verdict"
  [ "$(grep -cv '\[ENTER\]' "$sent")" -eq 1 ] || fail "digest typed more than once (retype)"
  [ "$(grep -c '\[ENTER\]' "$sent")" -eq 1 ] || fail "expected exactly one submitted Enter"
  pass "submit-ACK confirms a submit when the composer returns to a bordered-empty box"
}

test_submit_ack_reports_pending_on_persistent_swallow() {
  # A genuinely swallowed Enter (text stays in the box across all retries) is
  # reported as "pending" — the daemon keeps the buffer, fm-send exits non-zero —
  # and the digest is typed ONCE (Enter-only retries, never a retype).
  local dir fakebin sent verdict
  dir=$(make_bordered_case ack-swallow)
  fakebin="$dir/fakebin"; sent="$dir/sent.log"; : > "$sent"
  touch "$dir/.swallow"
  verdict=$(PATH="$fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$sent" \
    FM_FAKE_SWALLOW="$dir/.swallow" FM_FAKE_PERSIST_SWALLOW=1 \
    fm_tmux_submit_core "win" "the digest" 3 0.05 0.05)
  [ "$verdict" = pending ] || fail "persistent swallow not reported as pending: $verdict"
  [ "$(grep -cv '\[ENTER\]' "$sent")" -eq 1 ] || fail "digest retyped on swallow (expected type-once)"
  pass "submit-ACK reports pending on a persistently swallowed Enter (type-once)"
}

test_max_defer_empty_swallow_types_once_and_alarms() {
  local dir state fakebin sent
  dir=$(make_bordered_case maxdefer-stuck)
  state="$dir/state"; fakebin="$dir/fakebin"
  sent="$dir/sent.log"; : > "$sent"
  printf '╭─────╮\n│ >   │\n╰─────╯\n' > "$dir/composer"
  touch "$dir/.swallow"
  escalate_add "$state" "needs-decision: pick A"
  echo $(( $(date +%s) - 600 )) > "$state/.subsuper-escalations.since"
  afk_enter "$state"
  PATH="$fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$sent" \
    FM_FAKE_SWALLOW="$dir/.swallow" FM_FAKE_PERSIST_SWALLOW=1 FM_INJECT_CONFIRM_SLEEP=0.05 \
    FM_ESCALATE_BATCH_SECS=99999 FM_MAX_DEFER_SECS=60 housekeeping "$state"
  [ "$(delivered_digest "$sent" 2>/dev/null | grep -c 'Supervisor escalate' || true)" -eq 1 ] \
    || fail "max-defer typed the digest more than once"
  [ -s "$state/.subsuper-inject-wedged" ] \
    || fail "stuck max-defer inject did not raise a wedge alarm marker"
  [ -s "$state/.subsuper-escalations" ] \
    || fail "buffer lost after a failed max-defer inject (must be preserved)"
  pass "max-defer on an empty stuck pane types once, alarms, and preserves the buffer"
}

test_max_defer_flushes_empty_idle_pane() {
  local dir state fakebin sent
  dir=$(make_bordered_case maxdefer-recover)
  state="$dir/state"; fakebin="$dir/fakebin"
  sent="$dir/sent.log"; : > "$sent"
  printf '╭─────╮\n│ >   │\n╰─────╯\n' > "$dir/composer"
  escalate_add "$state" "done: PR https://x/y/pull/1"
  echo $(( $(date +%s) - 600 )) > "$state/.subsuper-escalations.since"
  afk_enter "$state"
  PATH="$fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$sent" \
    FM_ESCALATE_BATCH_SECS=99999 FM_MAX_DEFER_SECS=60 FM_INJECT_CONFIRM_SLEEP=0.05 \
    housekeeping "$state"
  [ ! -s "$state/.subsuper-escalations" ] || fail "buffer not cleared after a recovered max-defer flush"
  [ ! -e "$state/.subsuper-inject-wedged" ] || fail "wedge alarm left behind after a successful max-defer flush"
  pass "max-defer flushes and clears the buffer on an empty bordered pane"
}

test_max_defer_pending_composer_alarms_without_typing() {
  local dir state fakebin sent
  dir=$(make_bordered_case maxdefer-pending-digest)
  state="$dir/state"; fakebin="$dir/fakebin"
  sent="$dir/sent.log"; : > "$sent"
  printf '╭─────────────────╮\n│ > human draft   │\n╰─────────────────╯\n' > "$dir/composer"
  escalate_add "$state" "needs-decision: pick B"
  echo $(( $(date +%s) - 600 )) > "$state/.subsuper-escalations.since"
  afk_enter "$state"
  PATH="$fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$sent" \
    FM_ESCALATE_BATCH_SECS=99999 FM_MAX_DEFER_SECS=60 FM_INJECT_CONFIRM_SLEEP=0.05 \
    housekeeping "$state"
  [ ! -s "$sent" ] || fail "max-defer typed into a pending composer"
  [ -s "$state/.subsuper-inject-wedged" ] || fail "pending composer did not raise a wedge alarm marker"
  [ -s "$state/.subsuper-escalations" ] || fail "buffer lost while composer was pending"
  grep -F 'human draft' "$dir/composer" >/dev/null || fail "pending composer content changed"
  pass "max-defer on a pending composer alarms without typing"
}

test_composer_deferral_names_pending_text_or_unrecognized_shape() {
  # A deferral must say WHICH refusal it was: real unsubmitted text is a
  # human's draft, while an unproven composer points at the classifier, the
  # pane, a dead shell, or a busy harness - the case a titled claude rule once
  # hid for hours.
  local dir state fakebin sent log
  dir=$(make_bordered_case composer-deferral-reason)
  state="$dir/state"; fakebin="$dir/fakebin"; log="$dir/daemon.log"
  sent="$dir/sent.log"; : > "$sent"
  afk_enter "$state"
  printf '╭─────────────────╮\n│ > human draft   │\n╰─────────────────╯\n' > "$dir/composer"
  if LOG="$log" PATH="$fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$sent" \
    inject_msg "needs-decision: pick B" "$state"; then
    fail "inject_msg typed into a pending composer"
  fi
  grep -F 'inject deferred: supervisor composer not confirmed-empty (state=pending: unsubmitted text in the composer)' "$log" >/dev/null \
    || fail "a pending composer deferral does not name the unsubmitted text: $(cat "$log")"
  : > "$log"
  printf 'build output\nplain transcript line\n' > "$dir/composer"
  if LOG="$log" PATH="$fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$sent" \
    inject_msg "needs-decision: pick B" "$state"; then
    fail "inject_msg typed into a screen with no recognized composer"
  fi
  grep -F 'inject deferred: supervisor composer not confirmed-empty (state=unknown: composer not proven empty or pending (unrecognized screen, or harness not idle))' "$log" >/dev/null \
    || fail "an unrecognized screen deferral does not say the composer was not proven empty or pending: $(cat "$log")"
  [ ! -s "$sent" ] || fail "a deferred inject typed text"
  pass "a composer deferral names pending text apart from an unproven composer"
}

test_normal_flush_clears_stale_wedge_marker() {
  local dir state fakebin sent
  dir=$(make_bordered_case normal-clears-wedge)
  state="$dir/state"; fakebin="$dir/fakebin"
  sent="$dir/sent.log"; : > "$sent"
  printf 'old wedge\n' > "$state/.subsuper-inject-wedged"
  escalate_add "$state" "done: PR https://x/y/pull/2"
  afk_enter "$state"
  PATH="$fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$sent" \
    FM_INJECT_CONFIRM_SLEEP=0.05 escalate_flush "$state" \
    || fail "normal escalate_flush failed"
  [ ! -s "$state/.subsuper-escalations" ] || fail "buffer not cleared after normal flush"
  [ ! -e "$state/.subsuper-inject-wedged" ] || fail "wedge marker survived successful normal flush"
  pass "normal flush clears a stale wedge marker"
}

# The start-up catch-all scan turns each status log's unread span into one
# buffered item, so a first digest can exceed the 131,071 bytes one transport
# argument can carry. The fake tmux refuses any literal send above that.
test_oversized_digest_is_bounded_and_kept_durable() {
  local dir state fakebin sent raw digest full i item
  dir=$(make_bordered_case digest-oversized)
  state="$dir/state"; fakebin="$dir/fakebin"
  sent="$dir/sent.log"; : > "$sent"
  for i in a b c; do
    item="secondmate-$i.status: "
    while [ "${#item}" -lt 60000 ]; do item+="done: café fix shipped, PR https://x/y/pull/1 ; "; done
    escalate_add "$state" "$item (catch-all scan)"
  done
  escalate_add "$state" "secondmate-a.status: needs-decision [key=pick]: pick A or B"
  cp "$state/.subsuper-escalations" "$dir/buffer.orig"
  raw=$(LC_ALL=C wc -c < "$dir/buffer.orig" | tr -d ' ')
  [ "$raw" -gt 131071 ] || fail "fixture buffer is only $raw bytes; it must exceed one argument's 131,071-byte ceiling"
  afk_enter "$state"
  LOG="$dir/daemon.log" PATH="$fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$sent" \
    FM_FAKE_SEND_MAX_BYTES=131071 FM_INJECT_CONFIRM_SLEEP=0.05 escalate_flush "$state" \
    || fail "oversized digest was not delivered: $(cat "$dir/daemon.log" 2>/dev/null)"
  digest=$(delivered_digest "$sent" | grep -F 'Supervisor escalate')
  [ "$(printf '%s\n' "$digest" | wc -l | tr -d ' ')" -eq 1 ] || fail "expected exactly one typed digest"
  [ "$(printf '%s' "$digest" | LC_ALL=C wc -c | tr -d ' ')" -le 16384 ] \
    || fail "delivered digest is not bounded well below the transport ceilings"
  assert_contains "$digest" 'Supervisor escalate (4 event(s)): secondmate-a.status: done:' "digest lost its header or first event"
  assert_contains "$digest" 'secondmate-a.status: needs-decision [key=pick]: pick A or B' "a short event did not survive whole"
  printf '%s' "$digest" | grep -E '\[\+[0-9]+ bytes\]' >/dev/null || fail "truncated items carry no omitted-bytes marker"
  if command -v iconv >/dev/null 2>&1; then
    printf '%s' "$digest" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1 || fail "truncation split a UTF-8 sequence"
  fi
  full=$(printf '%s' "$digest" | sed -n 's/.*full text of every event: \([^ )]*\).*/\1/p')
  [ -n "$full" ] && [ -f "$full" ] || fail "bounded digest names no readable full-text file: $digest"
  cmp -s "$full" "$dir/buffer.orig" || fail "full-text file does not hold every buffered event verbatim"
  [ ! -s "$state/.subsuper-escalations" ] || fail "buffer not cleared after the bounded digest was delivered"
  pass "an oversized buffered digest is delivered bounded, with the full text kept durable"
}

test_digest_budget_counts_omitted_events() {
  local dir state fakebin sent digest full i shown more
  dir=$(make_bordered_case digest-many)
  state="$dir/state"; fakebin="$dir/fakebin"
  sent="$dir/sent.log"; : > "$sent"
  for i in $(seq 1 20); do
    escalate_add "$state" "event $i: $(printf 'x%.0s' $(seq 1 1000))"
  done
  cp "$state/.subsuper-escalations" "$dir/buffer.orig"
  afk_enter "$state"
  LOG="$dir/daemon.log" PATH="$fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$sent" \
    FM_INJECT_CONFIRM_SLEEP=0.05 escalate_flush "$state" || fail "many-event digest was not delivered"
  digest=$(delivered_digest "$sent" | grep -F 'Supervisor escalate')
  assert_contains "$digest" 'Supervisor escalate (20 event(s)): event 1: x' "digest header must count every buffered event"
  more=$(printf '%s' "$digest" | sed -n 's/.* | +\([0-9][0-9]*\) more event(s).*/\1/p')
  [ -n "$more" ] || fail "an exhausted budget left no '+K more event(s)' tail: $digest"
  shown=$(printf '%s' "$digest" | grep -o 'event [0-9][0-9]*: x' | wc -l | tr -d ' ')
  [ "$((shown + more))" -eq 20 ] || fail "shown ($shown) plus omitted ($more) events do not account for all 20"
  full=$(printf '%s' "$digest" | sed -n 's/.*full text of every event: \([^ )]*\).*/\1/p')
  cmp -s "$full" "$dir/buffer.orig" || fail "omitted events are missing from the full-text file"
  pass "a digest past its byte budget counts the omitted events and keeps them in the full text"
}

test_inject_send_failure_logs_stage_stderr_and_bytes() {
  local dir state fakebin sent log item
  dir=$(make_bordered_case digest-send-failure)
  state="$dir/state"; fakebin="$dir/fakebin"; log="$dir/daemon.log"
  sent="$dir/sent.log"; : > "$sent"
  item="secondmate-b.status: "
  while [ "${#item}" -lt 5000 ]; do item+="blocked: waiting on review ; "; done
  escalate_add "$state" "$item"
  cp "$state/.subsuper-escalations" "$dir/buffer.orig"
  afk_enter "$state"
  if LOG="$log" PATH="$fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$sent" \
    FM_FAKE_SEND_MAX_BYTES=100 FM_INJECT_CONFIRM_SLEEP=0.05 escalate_flush "$state"; then
    fail "escalate_flush reported success although the transport refused the send"
  fi
  grep -E 'inject failed at initial send or Enter delivery \(verdict=send-failed, bytes=[0-9]+;[^)]*\): command too long' "$log" >/dev/null \
    || fail "send failure did not log its stage, byte count, and transport stderr: $(cat "$log")"
  if grep -F 'Enter confirmation' "$log" >/dev/null; then
    fail "an initial-send failure was reported as an Enter-confirmation failure: $(cat "$log")"
  fi
  [ ! -s "$sent" ] || fail "nothing may be typed when the initial send fails"
  cmp -s "$state/.subsuper-escalations" "$dir/buffer.orig" || fail "buffer changed after a failed send"
  if LOG="$log" PATH="$fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$sent" \
    FM_FAKE_SEND_MAX_BYTES=100 FM_INJECT_CONFIRM_SLEEP=0.05 escalate_flush "$state"; then
    fail "escalate_flush reported success on a retried refused send"
  fi
  [ "$(find "$state/.subsuper-digests" -type f | wc -l | tr -d ' ')" -eq 1 ] \
    || fail "retrying an unchanged buffer must reuse one full-text file: $(ls -A "$state/.subsuper-digests")"
  WEDGE_ALARM_LAST_EPOCH=0
  LOG="$log" FM_WEDGE_ALARM_CHANNEL=off FM_SUPERVISOR_BACKEND=herdr inject_wedge_alarm "$state" 600
  grep -E 'ERROR: away-mode escalation undelivered 600s; last delivery failure: initial send .*command too long' "$log" >/dev/null \
    || fail "wedge line does not carry the last failure reason: $(cat "$log")"
  grep -F 'Last delivery failure: initial send' "$state/.subsuper-inject-wedged" >/dev/null \
    || fail "wedge marker does not carry the last failure reason"
  pass "an initial-send failure logs its stage, bytes, and stderr, and the wedge alarm names it"
}

test_inject_enter_failure_logs_confirmation_stage() {
  local dir state fakebin sent log
  dir=$(make_bordered_case digest-enter-failure)
  state="$dir/state"; fakebin="$dir/fakebin"; log="$dir/daemon.log"
  sent="$dir/sent.log"; : > "$sent"
  touch "$dir/.swallow"
  escalate_add "$state" "needs-decision: pick C"
  afk_enter "$state"
  if LOG="$log" PATH="$fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$sent" \
    FM_FAKE_SWALLOW="$dir/.swallow" FM_FAKE_PERSIST_SWALLOW=1 FM_INJECT_CONFIRM_SLEEP=0.05 \
    escalate_flush "$state"; then
    fail "escalate_flush reported success on a swallowed Enter"
  fi
  grep -E 'inject failed at Enter confirmation: submit unconfirmed after 3 retries \(verdict=pending[a-z-]*, bytes=[0-9]+, text may be in composer\)' "$log" >/dev/null \
    || fail "Enter-confirmation failure did not log its stage and byte count: $(cat "$log")"
  if grep -F 'initial send' "$log" >/dev/null; then
    fail "an Enter-confirmation failure was reported as an initial-send failure"
  fi
  pass "an Enter-confirmation failure logs its own stage and byte count"
}

test_bounded_digest_full_text_kept_after_typing() {
  local dir state fakebin sent log item digest full
  dir=$(make_bordered_case digest-kept-after-typing)
  state="$dir/state"; fakebin="$dir/fakebin"; log="$dir/daemon.log"
  sent="$dir/sent.log"; : > "$sent"
  touch "$dir/.swallow"
  item="secondmate-c.status: "
  while [ "${#item}" -lt 5000 ]; do item+="blocked: waiting on review ; "; done
  escalate_add "$state" "$item"
  cp "$state/.subsuper-escalations" "$dir/buffer.orig"
  afk_enter "$state"
  if LOG="$log" PATH="$fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$sent" \
    FM_FAKE_SWALLOW="$dir/.swallow" FM_FAKE_PERSIST_SWALLOW=1 FM_INJECT_CONFIRM_SLEEP=0.05 \
    escalate_flush "$state"; then
    fail "escalate_flush reported success on a swallowed Enter"
  fi
  digest=$(delivered_digest "$sent" | grep -F 'Supervisor escalate')
  full=$(printf '%s' "$digest" | sed -n 's/.*full text of every event: \([^ )]*\).*/\1/p')
  [ -n "$full" ] && [ -f "$full" ] || fail "a typed bounded digest names a full-text file that was removed: $digest"
  cmp -s "$full" "$dir/buffer.orig" || fail "kept full-text file does not hold the buffered event verbatim"
  if LOG="$log" PATH="$fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$sent" \
    FM_INJECT_CONFIRM_SLEEP=0.05 escalate_flush "$state"; then
    fail "escalate_flush reported success while the composer still held the typed digest"
  fi
  [ -f "$full" ] || fail "a deferred retry removed the full-text file the typed digest names"
  escalate_add "$state" "needs-decision: pick D"
  if LOG="$log" PATH="$fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$sent" \
    FM_INJECT_CONFIRM_SLEEP=0.05 escalate_flush "$state"; then
    fail "escalate_flush reported success while the composer still held the typed digest"
  fi
  [ "$(ls -A "$state/.subsuper-digests")" = "$(basename "$full")" ] \
    || fail "a deferral before any send must leave no new full-text file: $(ls -A "$state/.subsuper-digests")"
  pass "a bounded digest's full-text file survives a failure after typing, and a deferral writes none"
}

test_below_max_defer_does_nothing() {
  local dir state fakebin sent capture
  dir=$(make_supercase below-maxdefer)
  state="$dir/state"; fakebin="$dir/fakebin"
  sent="$dir/sent.log"; : > "$sent"
  capture="$dir/pane.txt"; printf 'stuck junk line\n' > "$capture"
  escalate_add "$state" "needs-decision: pick A"
  date +%s > "$state/.subsuper-escalations.since"   # just now
  afk_enter "$state"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_PANE_ALIVE=1 FM_FAKE_TMUX_SENT="$sent" \
    FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURSOR_Y=0 \
    FM_ESCALATE_BATCH_SECS=99999 FM_MAX_DEFER_SECS=300 housekeeping "$state"
  [ ! -s "$sent" ] || fail "injected before MAX_DEFER elapsed"
  [ ! -e "$state/.subsuper-inject-wedged" ] || fail "wedge alarm fired before MAX_DEFER"
  [ -s "$state/.subsuper-escalations" ] || fail "buffer dropped below MAX_DEFER"
  pass "below MAX_DEFER: no inject, no alarm, buffer preserved"
}

test_max_defer_afk_inactive_does_not_flush_or_alarm() {
  local dir state fakebin sent
  dir=$(make_bordered_case maxdefer-inactive)
  state="$dir/state"; fakebin="$dir/fakebin"
  sent="$dir/sent.log"; : > "$sent"
  escalate_add "$state" "needs-decision: pick B"
  echo $(( $(date +%s) - 600 )) > "$state/.subsuper-escalations.since"
  PATH="$fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$sent" \
    FM_ESCALATE_BATCH_SECS=99999 FM_MAX_DEFER_SECS=60 FM_INJECT_CONFIRM_SLEEP=0.05 \
    housekeeping "$state"
  [ ! -s "$sent" ] || fail "injected while afk was inactive"
  [ ! -e "$state/.subsuper-inject-wedged" ] || fail "wedge alarm fired while afk was inactive"
  [ -s "$state/.subsuper-escalations" ] || fail "buffer dropped while afk was inactive"
  pass "max-defer does not flush or alarm while afk is inactive"
}

# --- backend-independent active wedge alert ---------------------------------
# These cover the 2026-07-10 overnight-incident fix: the max-defer wedge alarm's
# ACTIVE alert channel must reach the captain even when the wedged pane and its
# backend status-line are unreadable (a claude-on-herdr primary that night).
#
# NO test here EVER posts a real notification. Every notifier routes through
# the FM_WEDGE_ALARM_EXEC seam, which tests/wake-helpers.sh forces to a recorder
# ($FM_WEDGE_ALARM_LOG logs "<channel>\t<summary>"); the daemon also defaults
# that seam to "discard" whenever it is sourced. Assertions read the recorder
# log, so they verify channel SELECTION and summary propagation; the real
# osascript/herdr argv is verified once by the bounded manual evidence in
# docs/wedge-alarm.md, never from a suite.
make_wedge_case() {  # <name> -> echoes dir; creates state/, fakebin/{uname,osascript,herdr}, alert.log
  local name=$1 dir fakebin
  dir="$TMP_ROOT/$name"; fakebin="$dir/fakebin"
  mkdir -p "$dir/state" "$fakebin"
  # Fake uname so `auto` platform resolution is deterministic on any CI host.
  cat > "$fakebin/uname" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${FM_FAKE_UNAME:-Darwin}"
SH
  # Fakes keep command discovery deterministic on any CI host.
  cat > "$fakebin/osascript" <<'SH'
#!/usr/bin/env bash
printf '%s\n' osascript >> "${FM_WEDGE_ALARM_REAL_LOG:-/dev/null}"
exit 0
SH
  cat > "$fakebin/herdr" <<'SH'
#!/usr/bin/env bash
printf '%s\n' herdr >> "${FM_WEDGE_ALARM_REAL_LOG:-/dev/null}"
exit 0
SH
  chmod +x "$fakebin/uname" "$fakebin/osascript" "$fakebin/herdr"
  : > "$dir/alert.log"
  printf '%s\n' "$dir"
}

test_wedge_alarm_library_mode_defaults_to_discard() {
  # The structural guarantee: sourcing the daemon with NO seam configured defaults
  # FM_WEDGE_ALARM_EXEC to "discard", so a sourced context (every test) cannot
  # fire a real notification even if it forgets to stub. Checked in a clean
  # subshell that first unsets this harness's recorder.
  local out
  # shellcheck disable=SC2016  # $1/$FM_WEDGE_ALARM_EXEC must expand in the child, not here
  out=$(env -u FM_WEDGE_ALARM_EXEC bash -c '. "$1"; printf "%s" "${FM_WEDGE_ALARM_EXEC:-UNSET}"' _ "$DAEMON")
  [ "$out" = discard ] \
    || fail "sourcing the daemon did not default the notifier seam to discard (got: $out)"
  pass "library mode: sourcing the daemon defaults FM_WEDGE_ALARM_EXEC to discard (no test can fire a real notification)"
}

test_wake_helpers_replace_inherited_notifier_override() {
  local dir unsafe_log alert_log unsafe
  dir=$(make_wedge_case wedge-inherited-override)
  unsafe_log="$dir/unsafe.log"
  alert_log="$dir/alert.log"
  unsafe="$dir/unsafe-override"
  cat > "$unsafe" <<'SH'
#!/usr/bin/env bash
printf '%s\n' invoked >> "${FM_WEDGE_ALARM_UNSAFE_LOG:?}"
SH
  chmod +x "$unsafe"
  FM_WEDGE_ALARM_EXEC="$unsafe" FM_WEDGE_ALARM_UNSAFE_LOG="$unsafe_log" \
    FM_WEDGE_ALARM_LOG="$alert_log" FM_WEDGE_ALARM_CHANNEL=osascript \
    bash -c '. "$1"; . "$2"; wedge_alarm_notify "away-mode WEDGED 900s" "/s/.marker"' \
      _ "$ROOT/tests/wake-helpers.sh" "$DAEMON"
  [ ! -s "$unsafe_log" ] || fail "wake helpers preserved an inherited notifier override"
  grep -F 'osascript' "$alert_log" >/dev/null \
    || fail "wake helpers did not install the safe notifier recorder"
  pass "wake helpers replace inherited notifier overrides with the safe recorder"
}

test_wedge_alarm_discard_seam_fires_nothing() {
  local dir log command_output channel
  dir=$(make_wedge_case wedge-discard); log="$dir/alert.log"
  command_output="$dir/command-output"
  channel="command: printf '%s' \"\$1\" > '$command_output'"
  PATH="$dir/fakebin:$PATH" FM_WEDGE_ALARM_LOG="$log" FM_WEDGE_ALARM_EXEC=discard \
    FM_WEDGE_ALARM_CHANNEL=$'osascript\nherdr\n'"$channel" \
    wedge_alarm_notify "away-mode WEDGED 900s" "/s/.marker"
  [ ! -s "$log" ] || fail "the discard seam still fired a notifier: $(cat "$log")"
  [ ! -e "$command_output" ] || fail "the discard seam still fired a command: notifier"
  pass "the discard seam suppresses every notifier, including command: (fires nothing)"
}

test_wedge_alarm_direct_notifiers_honor_discard_seam() {
  local dir real_log command_output command
  dir=$(make_wedge_case wedge-direct-discard); real_log="$dir/real.log"
  command_output="$dir/command-output"
  command="printf '%s' \"\$1\" > '$command_output'"
  PATH="$dir/fakebin:$PATH" FM_WEDGE_ALARM_REAL_LOG="$real_log" FM_WEDGE_ALARM_EXEC=discard \
    wedge_alarm_via_osascript "away-mode WEDGED 900s"
  PATH="$dir/fakebin:$PATH" FM_WEDGE_ALARM_REAL_LOG="$real_log" FM_WEDGE_ALARM_EXEC=discard \
    wedge_alarm_via_herdr "away-mode WEDGED 900s"
  FM_WEDGE_ALARM_EXEC=discard wedge_alarm_via_command "$command" "away-mode WEDGED 900s"
  [ ! -s "$real_log" ] || fail "direct notifier helpers bypassed the discard seam: $(cat "$real_log")"
  [ ! -e "$command_output" ] || fail "direct command helper bypassed the discard seam"
  pass "direct notifier helpers honor the discard seam, including command:"
}

test_wedge_alarm_osascript_channel_selected() {
  local dir log
  dir=$(make_wedge_case wedge-osascript); log="$dir/alert.log"
  FM_WEDGE_ALARM_LOG="$log" FM_WEDGE_ALARM_CHANNEL=osascript \
    wedge_alarm_notify "away-mode escalations WEDGED 600s undelivered - see /s/.marker" "/s/.marker"
  grep -F 'osascript' "$log" >/dev/null || fail "osascript channel not routed through the notifier seam: $(cat "$log")"
  grep -F 'WEDGED 600s undelivered' "$log" >/dev/null || fail "osascript channel did not carry the summary"
  grep -F 'herdr' "$log" >/dev/null && fail "osascript-only config also selected herdr"
  pass "osascript channel routes through the notifier seam with the summary (never a real notification)"
}

test_wedge_alarm_herdr_channel_selected() {
  local dir log
  dir=$(make_wedge_case wedge-herdr); log="$dir/alert.log"
  FM_WEDGE_ALARM_LOG="$log" FM_WEDGE_ALARM_CHANNEL=herdr \
    wedge_alarm_notify "away-mode escalations WEDGED 800s undelivered - see /s/.marker" "/s/.marker"
  grep -F 'herdr' "$log" >/dev/null || fail "herdr channel not routed through the notifier seam: $(cat "$log")"
  grep -F 'WEDGED 800s undelivered' "$log" >/dev/null || fail "herdr channel did not carry the summary"
  grep -F 'osascript' "$log" >/dev/null && fail "herdr-only config also selected osascript"
  pass "herdr channel routes through the notifier seam with the summary (never a real notification)"
}

test_wedge_alarm_rex_channel_selected() {
  local dir log
  dir=$(make_wedge_case wedge-rex); log="$dir/alert.log"
  FM_WEDGE_ALARM_LOG="$log" FM_WEDGE_ALARM_CHANNEL=rex FM_SUPERVISOR_BACKEND=rex \
    wedge_alarm_notify "away-mode escalations WEDGED 700s undelivered - see /s/.marker" "/s/.marker"
  grep -F 'rex' "$log" >/dev/null || fail "rex channel not routed through the notifier seam: $(cat "$log")"
  grep -F 'WEDGED 700s undelivered' "$log" >/dev/null || fail "rex channel did not carry the summary"
  grep -F 'osascript' "$log" >/dev/null && fail "rex-only config also selected osascript"
  pass "rex channel routes through the notifier seam with the summary (never a real pane write)"
}

test_wedge_alarm_auto_never_selects_rex() {
  local dir log
  dir=$(make_wedge_case wedge-auto-rex); log="$dir/alert.log"
  PATH="$dir/fakebin:$PATH" FM_WEDGE_ALARM_LOG="$log" FM_FAKE_UNAME=Darwin FM_WEDGE_ALARM_CHANNEL=auto \
    FM_SUPERVISOR_BACKEND=rex wedge_alarm_notify "away-mode WEDGED 900s" "/s/.marker"
  grep -F 'osascript' "$log" >/dev/null || fail "auto on Darwin did not select osascript: $(cat "$log")"
  grep -E '^rex' "$log" >/dev/null && fail "auto selected the opt-in rex channel on a Rex supervisor: $(cat "$log")"
  pass "auto never adds the opt-in rex channel, even on a Rex supervisor pane"
}

test_wedge_alarm_command_channel_receives_summary() {
  local dir out_argv out_stdin chan
  dir=$(make_wedge_case wedge-command)
  out_argv="$dir/argv.txt"; out_stdin="$dir/stdin.txt"
  chan="command: printf '%s' \"\$1\" > '$out_argv'; cat > '$out_stdin'"
  FM_WEDGE_ALARM_EXEC='' FM_WEDGE_ALARM_CHANNEL="$chan" \
    wedge_alarm_notify "away-mode WEDGED 900s" "/s/.marker"
  [ "$(cat "$out_argv" 2>/dev/null)" = "away-mode WEDGED 900s" ] || fail "command channel did not receive the summary on \$1"
  grep -F 'away-mode WEDGED 900s' "$out_stdin" >/dev/null || fail "command channel did not receive the summary on stdin"
  pass "command channel runs the captain command with the summary on \$1 and on stdin"
}

test_wedge_alarm_command_failure_hides_configured_command() {
  local dir daemon_log secret rc
  dir=$(make_wedge_case wedge-command-redaction); daemon_log="$dir/daemon.log"
  secret="https://alerts.example.invalid/hook?token=private-wedge-token"
  LOG="$daemon_log" FM_WEDGE_ALARM_EXEC='' FM_WEDGE_ALARM_CHANNEL="command:exit 73 # $secret" \
    wedge_alarm_notify "away-mode WEDGED 900s" "/s/.marker"
  rc=$?
  [ "$rc" -eq 0 ] || fail "a failed command channel made wedge_alarm_notify return non-zero ($rc)"
  grep -F 'command channel exited 73 (command redacted)' "$daemon_log" >/dev/null \
    || fail "command channel failure did not log its exit status: $(cat "$daemon_log" 2>/dev/null)"
  grep -F "$secret" "$daemon_log" >/dev/null \
    && fail "command channel failure leaked its configured command: $(cat "$daemon_log")"
  pass "command channel failures redact configured commands while logging their exit status"
}

test_wedge_alarm_unknown_channel_hides_configured_directive() {
  local dir daemon_log secret rc
  dir=$(make_wedge_case wedge-unknown-redaction); daemon_log="$dir/daemon.log"
  secret="https://alerts.example.invalid/hook?token=private-wedge-token"
  LOG="$daemon_log" FM_WEDGE_ALARM_CHANNEL="webhook:$secret" \
    wedge_alarm_notify "away-mode WEDGED 900s" "/s/.marker"
  rc=$?
  [ "$rc" -eq 0 ] || fail "an unknown channel made wedge_alarm_notify return non-zero ($rc)"
  grep -F 'unrecognized active-alert channel directive (redacted); marker still written' "$daemon_log" >/dev/null \
    || fail "an unknown channel did not log the redacted directive category: $(cat "$daemon_log" 2>/dev/null)"
  grep -F "$secret" "$daemon_log" >/dev/null \
    && fail "an unknown channel leaked its configured directive: $(cat "$daemon_log")"
  pass "unknown channel directives are redacted while the alarm keeps running"
}

test_wedge_alarm_off_disables_active_alert_regardless_of_position() {
  local dir log directives
  dir=$(make_wedge_case wedge-off); log="$dir/alert.log"
  for directives in $'osascript\noff' $'off\nosascript'; do
    : > "$log"
    FM_WEDGE_ALARM_LOG="$log" FM_WEDGE_ALARM_CHANNEL="$directives" \
      wedge_alarm_notify "away-mode WEDGED 900s" "/s/.marker"
    [ ! -s "$log" ] || fail "off did not disable a preceding or following active alert: $(cat "$log")"
  done
  pass "off disables every active alert regardless of directive position (marker and tmux flash are unaffected)"
}

test_wedge_alarm_auto_darwin_selects_osascript() {
  local dir log
  dir=$(make_wedge_case wedge-auto-darwin); log="$dir/alert.log"
  PATH="$dir/fakebin:$PATH" FM_WEDGE_ALARM_LOG="$log" FM_FAKE_UNAME=Darwin FM_WEDGE_ALARM_CHANNEL=auto \
    wedge_alarm_notify "away-mode WEDGED 900s" "/s/.marker"
  grep -F 'osascript' "$log" >/dev/null || fail "auto did not resolve to osascript on Darwin: $(cat "$log")"
  pass "auto resolves to the macOS osascript notifier on Darwin (default-on)"
}

test_wedge_alarm_auto_non_darwin_has_no_os_channel() {
  local dir log
  dir=$(make_wedge_case wedge-auto-linux); log="$dir/alert.log"
  PATH="$dir/fakebin:$PATH" FM_WEDGE_ALARM_LOG="$log" FM_FAKE_UNAME=Linux FM_WEDGE_ALARM_CHANNEL=auto \
    wedge_alarm_notify "away-mode WEDGED 900s" "/s/.marker"
  [ ! -s "$log" ] || fail "auto selected a built-in OS channel on a non-macOS platform: $(cat "$log")"
  pass "auto on a non-macOS platform selects no built-in OS channel (the marker or a configured command carries it)"
}

test_wedge_alarm_config_file_multi_channel() {
  local dir cfgdir log
  dir=$(make_wedge_case wedge-config); log="$dir/alert.log"
  cfgdir="$dir/config"; mkdir -p "$cfgdir"
  printf '# active alert channels\n\nosascript\nherdr\n' > "$cfgdir/wedge-alarm"
  FM_WEDGE_ALARM_LOG="$log" FM_CONFIG_OVERRIDE="$cfgdir" \
    wedge_alarm_notify "away-mode WEDGED 700s" "/s/.marker"
  grep -F 'osascript' "$log" >/dev/null || fail "config/wedge-alarm osascript line was not selected"
  grep -F 'herdr' "$log" >/dev/null || fail "config/wedge-alarm herdr line was not selected"
  pass "config/wedge-alarm selects every configured channel and skips comment and blank lines"
}

test_wedge_alarm_failing_channel_degrades_gracefully() {
  local dir log rc
  dir=$(make_wedge_case wedge-degrade); log="$dir/alert.log"
  FM_WEDGE_ALARM_LOG="$log" FM_WEDGE_ALARM_FAIL=osascript \
    FM_WEDGE_ALARM_CHANNEL=$'osascript\nherdr' \
    wedge_alarm_notify "away-mode WEDGED 900s" "/s/.marker"
  rc=$?
  [ "$rc" -eq 0 ] || fail "a failing channel made wedge_alarm_notify return non-zero ($rc)"
  grep -F 'osascript' "$log" >/dev/null || fail "the failing osascript channel was not even attempted"
  grep -F 'herdr' "$log" >/dev/null || fail "a failing earlier channel prevented the herdr channel from firing"
  pass "a failing channel logs and falls back to the next channel, never crashing the alarm"
}

test_wedge_alarm_hung_channel_times_out_and_falls_through() {
  local dir daemon_log output channel start elapsed
  dir=$(make_wedge_case wedge-timeout); daemon_log="$dir/daemon.log"; output="$dir/fallback-output"
  channel="command: printf '%s' \"\$1\" > '$output'"
  start=$SECONDS
  LOG="$daemon_log" FM_WEDGE_ALARM_EXEC='' FM_WEDGE_ALARM_TIMEOUT_SECS=1 \
    FM_WEDGE_ALARM_CHANNEL=$'command:sleep 30\n'"$channel" \
    wedge_alarm_notify "away-mode WEDGED 900s" "/s/.marker"
  elapsed=$((SECONDS - start))
  [ "$elapsed" -lt 5 ] || fail "a hung wedge notifier blocked the alarm for ${elapsed}s"
  grep -F 'command notifier timed out' "$daemon_log" >/dev/null \
    || fail "a hung wedge notifier did not log its timeout: $(cat "$daemon_log" 2>/dev/null)"
  [ "$(cat "$output" 2>/dev/null)" = "away-mode WEDGED 900s" ] \
    || fail "a timed-out command notifier prevented the next channel"
  pass "a hung notifier is bounded, logged, and falls through to the next channel"
}

test_wedge_alarm_backgrounded_command_times_out_and_reaps_descendant() {
  local dir daemon_log child_file child command
  dir=$(make_wedge_case wedge-backgrounded-timeout)
  daemon_log="$dir/daemon.log"
  child_file="$dir/notifier-child"
  command="sleep 30 & printf '%s' \"\$!\" > '$child_file'"
  LOG="$daemon_log" FM_WEDGE_ALARM_EXEC='' FM_WEDGE_ALARM_TIMEOUT_SECS=1 \
    wedge_alarm_via_command "$command" "away-mode WEDGED 900s"
  [ -s "$child_file" ] || fail "the backgrounded notifier did not record its descendant"
  child=$(cat "$child_file")
  grep -F 'command notifier timed out' "$daemon_log" >/dev/null \
    || fail "a backgrounded command notifier bypassed its timeout: $(cat "$daemon_log" 2>/dev/null)"
  if is_live_non_zombie "$child"; then
    kill -TERM "$child" 2>/dev/null || true
    fail "a timed-out command notifier left its descendant running (pid $child)"
  fi
  pass "a backgrounded command notifier remains bounded until its process group is reaped"
}

test_wedge_alarm_hung_override_times_out_and_falls_through() {
  local dir blocker daemon_log start elapsed
  dir=$(make_wedge_case wedge-override-timeout)
  blocker="$dir/blocker"; daemon_log="$dir/daemon.log"
  cat > "$blocker" <<'SH'
#!/usr/bin/env bash
sleep 30
SH
  chmod +x "$blocker"
  start=$SECONDS
  LOG="$daemon_log" FM_WEDGE_ALARM_EXEC="$blocker" FM_WEDGE_ALARM_TIMEOUT_SECS=1 \
    FM_WEDGE_ALARM_CHANNEL=$'osascript\nherdr' \
    wedge_alarm_notify "away-mode WEDGED 900s" "/s/.marker"
  elapsed=$((SECONDS - start))
  [ "$elapsed" -lt 6 ] || fail "a hung wedge notifier override blocked the alarm for ${elapsed}s"
  grep -F 'osascript notifier timed out' "$daemon_log" >/dev/null \
    || fail "a hung notifier override did not log its timeout: $(cat "$daemon_log" 2>/dev/null)"
  grep -F 'herdr notifier timed out' "$daemon_log" >/dev/null \
    || fail "a hung notifier override prevented the next channel: $(cat "$daemon_log" 2>/dev/null)"
  pass "a hung notifier override is bounded, logged, and proceeds to the next channel"
}

test_wedge_alarm_shutdown_stops_active_notifier_group() {
  local dir child_file pid child
  dir=$(make_wedge_case wedge-shutdown)
  child_file="$dir/notifier-child"
  (
    set -m
    sh -c 'sleep 30 & printf "%s" "$!" > "$1"; wait' sh "$child_file" &
    pid=$!
    while [ ! -s "$child_file" ]; do sleep 0.05; done
    child=$(cat "$child_file")
    WEDGE_ALARM_NOTIFIER_PID=$pid
    wedge_alarm_stop_active_notifier
    if kill -0 "$child" 2>/dev/null; then
      fail "shutdown left a notifier descendant running (pid $child)"
    fi
  ) || fail "notifier shutdown cleanup helper failed"
  pass "daemon shutdown stops and reaps the active notifier process group"
}

test_inject_wedge_alarm_fires_active_alert_on_non_tmux_backend() {
  # The whole incident: a non-tmux (herdr) primary gets NO tmux status-line
  # flash, so inject_wedge_alarm must still emit the backend-independent alert
  # alongside the durable marker.
  local dir state log
  dir=$(make_wedge_case wedge-integration); state="$dir/state"; log="$dir/alert.log"
  escalate_add "$state" "needs-decision: pick A"
  WEDGE_ALARM_LAST_EPOCH=0
  FM_WEDGE_ALARM_LOG="$log" FM_STATE_OVERRIDE="$state" \
    FM_WEDGE_ALARM_CHANNEL=osascript FM_SUPERVISOR_BACKEND=herdr \
    inject_wedge_alarm "$state" 30600
  [ -s "$state/.subsuper-inject-wedged" ] || fail "inject_wedge_alarm did not write the durable marker"
  grep -F 'osascript' "$log" >/dev/null || fail "inject_wedge_alarm did not emit the active alert on a non-tmux backend: $(cat "$log")"
  grep -F 'WEDGED 30600s' "$log" >/dev/null || fail "active alert missing the age and summary"
  pass "inject_wedge_alarm writes the marker AND emits the active alert even with no tmux status-line (herdr backend)"
}

test_inject_wedge_alarm_throttles_when_marker_cannot_be_written() {
  local dir state log daemon_log alerts errors
  dir=$(make_wedge_case wedge-unwritable-marker)
  state="$dir/state"; log="$dir/alert.log"; daemon_log="$dir/daemon.log"
  escalate_add "$state" "needs-decision: pick A"
  chmod u-w "$state"
  WEDGE_ALARM_LAST_EPOCH=0
  LOG="$daemon_log" FM_WEDGE_ALARM_LOG="$log" FM_MAX_DEFER_SECS=600 \
    FM_WEDGE_ALARM_CHANNEL=osascript FM_SUPERVISOR_BACKEND=herdr \
    inject_wedge_alarm "$state" 30600
  LOG="$daemon_log" FM_WEDGE_ALARM_LOG="$log" FM_MAX_DEFER_SECS=600 \
    FM_WEDGE_ALARM_CHANNEL=osascript FM_SUPERVISOR_BACKEND=herdr \
    inject_wedge_alarm "$state" 30615
  chmod u+w "$state"
  [ ! -e "$state/.subsuper-inject-wedged" ] || fail "wedge marker unexpectedly persisted in an unwritable state directory"
  alerts=$(grep -c 'osascript' "$log" 2>/dev/null || true)
  [ "$alerts" -eq 1 ] || fail "unwritable marker emitted $alerts active alerts instead of one"
  errors=$(grep -c 'ERROR: away-mode escalation undelivered' "$daemon_log" 2>/dev/null || true)
  [ "$errors" -eq 1 ] || fail "unwritable marker logged $errors wedge errors instead of one"
  pass "in-process wedge throttle prevents alert spam when the marker cannot persist"
}

test_fm_send_reports_delivered_unconfirmed_submit() {
  # When typed-plane text was typed and Enter sent but the submit read-back
  # remains pending, fm-send must return its documented delivered-unconfirmed status and prevent
  # a duplicate resend reflex. A synchronously confirmed submit remains zero.
  local dir fakebin err rc
  dir=$(make_bordered_case send-swallow)
  fakebin="$dir/fakebin"; err="$dir/send.err"
  # Clean submit -> exit 0.
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" FM_FAKE_COMPOSER="$dir/composer" \
    FM_SEND_SLEEP=0.05 "$ROOT/bin/fm-send.sh" sess:win 'route this work' >/dev/null 2>"$err" \
    || fail "fm-send exited non-zero on a clean submit: $(cat "$err")"
  # Persistent composer text after Enter -> delivered-unconfirmed exit 3 with
  # a non-error warning that explicitly tells the operator not to resend.
  printf '╭─────╮\n│ >   │\n╰─────╯\n' > "$dir/composer"
  touch "$dir/.swallow"
  if PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" FM_FAKE_COMPOSER="$dir/composer" \
    FM_FAKE_SWALLOW="$dir/.swallow" FM_FAKE_PERSIST_SWALLOW=1 FM_SEND_SLEEP=0.05 \
    "$ROOT/bin/fm-send.sh" sess:win 'fix findings 1 and 3, skip 2' >/dev/null 2>"$err"; then
    rc=0
  else
    rc=$?
  fi
  [ "$rc" -eq 3 ] || fail "fm-send returned $rc instead of delivered-unconfirmed exit 3: $(cat "$err")"
  grep -F 'submission is unconfirmed' "$err" >/dev/null \
    || fail "fm-send did not explain the pending confirmation: $(cat "$err")"
  grep -F 'do not retype or blindly resend' "$err" >/dev/null \
    || fail "fm-send did not prevent a duplicate resend: $(cat "$err")"
  if grep -F 'error:' "$err" >/dev/null; then
    fail "fm-send mislabeled delivered-unconfirmed as an error: $(cat "$err")"
  fi
  pass "fm-send returns 3 with a non-error no-resend warning when confirmation stays pending"
}

test_fm_send_exits_nonzero_on_initial_send_failure() {
  local dir fakebin err
  dir=$(make_bordered_case send-type-failure)
  fakebin="$dir/fakebin"; err="$dir/send.err"
  if PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" FM_FAKE_COMPOSER="$dir/composer" \
    FM_FAKE_SEND_FAIL=1 FM_SEND_SLEEP=0.05 \
    "$ROOT/bin/fm-send.sh" sess:win 'route this work' >/dev/null 2>"$err"; then
    fail "fm-send exited zero despite initial tmux send-keys failure"
  fi
  grep -F 'text not sent' "$err" >/dev/null || fail "fm-send did not explain initial send failure: $(cat "$err")"
  pass "fm-send exits non-zero when initial text send fails"
}

test_fm_send_exits_nonzero_on_unproven_submit() {
  local dir fakebin err
  dir=$(make_bordered_case send-unproven)
  fakebin="$dir/fakebin"; err="$dir/send.err"
  touch "$dir/.swallow"
  if PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" FM_FAKE_COMPOSER="$dir/composer" \
    FM_FAKE_SWALLOW="$dir/.swallow" FM_FAKE_PERSIST_SWALLOW=1 FM_SEND_SLEEP=0.05 \
    "$ROOT/bin/fm-send.sh" sess:win '修复' >/dev/null 2>"$err"; then
    fail "fm-send exited zero when submit proof remained pending-unproven"
  fi
  grep -F 'verdict=pending-unproven' "$err" >/dev/null \
    || fail "fm-send did not preserve the unproven-submit verdict: $(cat "$err")"
  pass "fm-send exits non-zero unless delivery is proven empty"
}

# --- herdr backend-awareness (fm-turnend-guard-h6-adjacent transport fix) ----
# Discovery, busy/pending dispatch, and the full inject_msg guard chain must
# work through the herdr backend, not just tmux. Env-var prefix assignments
# (e.g. `TMUX_PANE= HERDR_ENV=1 ... discover_supervisor_target`) neutralize
# whatever ambient TMUX_PANE, HERDR_ENV, TERM_PROGRAM, or ORCA_TERMINAL_HANDLE
# the current shell carries for that one call, so a suite running inside Orca
# still tests the rule it names.

test_discover_supervisor_backend_precedence() {
  local out
  out=$(FM_SUPERVISOR_BACKEND=herdr TMUX_PANE='%9' HERDR_ENV=1 HERDR_PANE_ID=w1:p1 discover_supervisor_backend)
  [ "$out" = herdr ] || fail "explicit FM_SUPERVISOR_BACKEND override was not honored: $out"

  out=$(FM_SUPERVISOR_BACKEND='' TMUX_PANE='%9' HERDR_ENV=1 HERDR_PANE_ID=w1:p1 discover_supervisor_backend)
  [ "$out" = tmux ] || fail "TMUX_PANE should win over HERDR_ENV (tmux nested in herdr resolves to tmux): $out"

  out=$(FM_SUPERVISOR_BACKEND='' TMUX_PANE='' HERDR_ENV=1 HERDR_PANE_ID=w1:p1 discover_supervisor_backend)
  [ "$out" = herdr ] || fail "HERDR_ENV=1 with HERDR_PANE_ID present should resolve to herdr: $out"

  # The adapter reads its bearer from FM_BACKEND_CONFIG_DIR (pinned when
  # fm-backend.sh was sourced); pointing it at no bearer keeps the t3code rule
  # closed whatever T3 state this dev box carries.
  if out=$(FM_SUPERVISOR_BACKEND='' FM_BACKEND='' TMUX_PANE='' HERDR_ENV='' HERDR_PANE_ID='' \
    TERM_PROGRAM='' ORCA_TERMINAL_HANDLE='' FM_BACKEND_CONFIG_DIR="$TMP_ROOT/no-t3" \
    discover_supervisor_backend); then
    fail "bare fallback (no override, no TMUX_PANE, no HERDR_ENV, no T3 bearer) should return non-zero"
  fi
  [ "$out" = tmux ] || fail "bare fallback should still print tmux: $out"

  pass "discover_supervisor_backend: override > TMUX_PANE > HERDR_ENV+HERDR_PANE_ID > tmux fallback"
}

test_discover_supervisor_target_herdr() {
  local out
  out=$(FM_SUPERVISOR_TARGET=explicit:target TMUX_PANE='' HERDR_ENV=1 HERDR_PANE_ID=w1:p9 discover_supervisor_target)
  [ "$out" = "explicit:target" ] || fail "explicit FM_SUPERVISOR_TARGET override was not honored: $out"

  out=$(FM_SUPERVISOR_TARGET='' TMUX_PANE='%3' HERDR_ENV=1 HERDR_PANE_ID=w1:p9 discover_supervisor_target)
  [ "$out" = '%3' ] || fail "TMUX_PANE should win over herdr markers: $out"

  out=$(FM_SUPERVISOR_TARGET='' TMUX_PANE='' HERDR_ENV=1 HERDR_PANE_ID=w1:p9 HERDR_SESSION='' discover_supervisor_target)
  [ "$out" = "default:w1:p9" ] || fail "herdr target should default HERDR_SESSION to 'default': $out"

  out=$(FM_SUPERVISOR_TARGET='' TMUX_PANE='' HERDR_ENV=1 HERDR_PANE_ID=w1:p9 HERDR_SESSION=iso1 discover_supervisor_target)
  [ "$out" = "iso1:w1:p9" ] || fail "herdr target should use an explicit HERDR_SESSION: $out"

  if out=$(FM_SUPERVISOR_TARGET='' FM_BACKEND='' TMUX_PANE='' HERDR_ENV='' HERDR_PANE_ID='' \
    TERM_PROGRAM='' ORCA_TERMINAL_HANDLE='' FM_BACKEND_CONFIG_DIR="$TMP_ROOT/no-t3" \
    discover_supervisor_target); then
    fail "bare fallback should return non-zero"
  fi
  [ "$out" = "firstmate:0" ] || fail "bare fallback should still print firstmate:0: $out"

  pass "discover_supervisor_target: override > TMUX_PANE > herdr '<session>:<pane-id>' composition > firstmate:0 fallback"
}

# --- orca supervisor discovery ----------------------------------------------
# The captain's Orca terminal resolves from TERM_PROGRAM=Orca plus
# ORCA_TERMINAL_HANDLE after every earlier rule; an Orca home that resolves no
# endpoint returns 3 with nothing printed instead of the tmux default.
orca_discovery_cases() {  # <case-dir>; run with the neutral discovery env prefixed
  local dir=$1 out rc
  out=$(TERM_PROGRAM=Orca ORCA_TERMINAL_HANDLE=term_captain discover_supervisor_target) \
    || fail "an Orca terminal must resolve the target cleanly"
  [ "$out" = term_captain ] || fail "the target should be the Orca terminal handle, got '$out'"
  out=$(TERM_PROGRAM=Orca ORCA_TERMINAL_HANDLE=term_captain discover_supervisor_backend) \
    || fail "an Orca terminal must resolve the backend cleanly"
  [ "$out" = orca ] || fail "the backend should be orca, got '$out'"

  out=$(TERM_PROGRAM=Orca ORCA_TERMINAL_HANDLE=term_captain TMUX_PANE='%3' discover_supervisor_target)
  [ "$out" = '%3' ] || fail "TMUX_PANE must win over an Orca terminal (tmux nested in Orca): $out"
  out=$(TERM_PROGRAM=Orca ORCA_TERMINAL_HANDLE=term_captain TMUX_PANE='%3' discover_supervisor_backend)
  [ "$out" = tmux ] || fail "TMUX_PANE must resolve tmux ahead of orca: $out"
  out=$(TERM_PROGRAM=Orca ORCA_TERMINAL_HANDLE=term_captain HERDR_ENV=1 HERDR_PANE_ID=w1:p9 HERDR_SESSION='' discover_supervisor_target)
  [ "$out" = default:w1:p9 ] || fail "herdr markers must win over an Orca terminal: $out"
  out=$(TERM_PROGRAM=Orca ORCA_TERMINAL_HANDLE=term_captain FM_SUPERVISOR_TARGET=explicit:target discover_supervisor_target)
  [ "$out" = explicit:target ] || fail "an explicit FM_SUPERVISOR_TARGET must win over an Orca terminal: $out"
  out=$(TERM_PROGRAM=Orca ORCA_TERMINAL_HANDLE=term_captain FM_SUPERVISOR_BACKEND=herdr discover_supervisor_backend)
  [ "$out" = herdr ] || fail "an explicit FM_SUPERVISOR_BACKEND must win over an Orca terminal: $out"

  # An inherited marker without the Orca terminal owning the screen refuses.
  rc=0
  out=$(TERM_PROGRAM=tern ORCA_TERMINAL_HANDLE=term_captain discover_supervisor_target) || rc=$?
  [ "$rc" = 3 ] && [ -z "$out" ] || fail "an inherited Orca marker under tern must refuse with status 3 and no target, got $rc '$out'"
  rc=0
  out=$(TERM_PROGRAM=tern ORCA_TERMINAL_HANDLE=term_captain discover_supervisor_backend) || rc=$?
  [ "$rc" = 3 ] && [ -z "$out" ] || fail "an inherited Orca marker under tern must refuse the backend with status 3, got $rc '$out'"
  rc=0
  out=$(TERM_PROGRAM=Orca ORCA_TERMINAL_HANDLE=term_captain ZELLIJ=0 discover_supervisor_target) || rc=$?
  [ "$rc" = 3 ] && [ -z "$out" ] || fail "Zellij inside an Orca terminal must refuse with status 3 and no target, got $rc '$out'"
  rc=0
  out=$(TERM_PROGRAM=Orca ORCA_TERMINAL_HANDLE=term_captain ZELLIJ=0 discover_supervisor_backend) || rc=$?
  [ "$rc" = 3 ] && [ -z "$out" ] || fail "Zellij inside an Orca terminal must refuse the backend with status 3, got $rc '$out'"

  # Explicit orca selection with no Orca terminal refuses too, from env or config.
  # The stub is an empty sweep, so a live Orca terminal around the suite cannot satisfy it.
  cat > "$dir/fakebin/orca" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-} ${2:-}" in
  'terminal list')
    printf '%s\n' '{"ok":true,"result":{"truncated":false,"totalCount":0,"terminals":[]}}'
    ;;
  'diagnostics memory')
    printf '%s\n' '{"ok":true,"result":{"worktrees":[]}}'
    ;;
  *) exit 91 ;;
esac
SH
  chmod +x "$dir/fakebin/orca"
  for selection in env config; do
    rc=0
    if [ "$selection" = env ]; then
      out=$(PATH="$dir/fakebin:$PATH" FM_BACKEND=orca TERM_PROGRAM='' discover_supervisor_target) || rc=$?
    else
      printf 'orca\n' > "$dir/config/backend"
      out=$(PATH="$dir/fakebin:$PATH" TERM_PROGRAM='' discover_supervisor_target) || rc=$?
    fi
    [ "$rc" = 3 ] || fail "an explicit orca selection ($selection) without an Orca terminal must refuse with status 3, got $rc"
    [ -z "$out" ] || fail "an explicit orca selection ($selection) must print no target, got '$out'"
    rc=0
    if [ "$selection" = env ]; then
      out=$(PATH="$dir/fakebin:$PATH" FM_BACKEND=orca TERM_PROGRAM='' discover_supervisor_backend) || rc=$?
    else
      out=$(PATH="$dir/fakebin:$PATH" TERM_PROGRAM='' discover_supervisor_backend) || rc=$?
      rm -f "$dir/config/backend"
    fi
    [ "$rc" = 3 ] && [ -z "$out" ] || fail "an explicit orca selection ($selection) must refuse the backend with status 3 and no name, got $rc '$out'"
  done
  assert_contains "$(FM_BACKEND=orca TERM_PROGRAM='' fm_supervisor_orca_refusal)" "backend orca is selected but this process runs in no Orca terminal" \
    "the refusal must name the missing Orca terminal"

  # Any other home keeps the legacy tmux default with its warning status.
  rc=0
  out=$(TERM_PROGRAM='' discover_supervisor_target) || rc=$?
  [ "$rc" = 1 ] && [ "$out" = firstmate:0 ] || fail "a non-Orca home must keep the firstmate:0 fallback with status 1, got $rc '$out'"
  if fm_supervisor_orca_refusal >/dev/null; then
    fail "a non-Orca home must not report an Orca refusal"
  fi
}

test_discover_supervisor_orca_terminal() {
  local dir
  dir=$(make_supercase discover-orca)
  mkdir -p "$dir/config"
  FM_HOME="$dir" FM_BACKEND_CONFIG_DIR="$dir/config" FM_BACKEND='' ZELLIJ='' \
    FM_SUPERVISOR_TARGET='' FM_SUPERVISOR_BACKEND='' TMUX_PANE='' HERDR_ENV='' HERDR_PANE_ID='' \
    TERM_PROGRAM='' ORCA_TERMINAL_HANDLE='' \
    orca_discovery_cases "$dir"
  pass "discover_supervisor_*: an Orca terminal resolves after env, tmux, herdr, rex, and T3; an Orca home without one refuses instead of falling back to firstmate:0"
}

# --- orca supervisor injection through the real adapter ---------------------
# A fake orca CLI answers `terminal read` with a fixed screen and records sends,
# so the busy guard, composer guard, and submit all run through
# bin/fm-backend.sh and bin/backends/orca.sh unchanged.
orca_supervisor_case() {  # <name> <screen-text> -> sets ORCA_DIR ORCA_STATE
  ORCA_DIR=$(make_supercase "$1")
  ORCA_STATE="$ORCA_DIR/state"
  printf '%s' "$2" | jq -Rs '{ok:true,result:{terminal:{tail:split("\n")}}}' > "$ORCA_DIR/screen.json"
  cat > "$ORCA_DIR/fakebin/orca" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "$FM_FAKE_ORCA_DIR/calls"
[ "${4:-}" = term_captain ] || { printf '{"ok":false,"error":{"code":"terminal_not_found"}}\n'; exit 1; }
case "${1:-} ${2:-}" in
  'terminal read') cat "$FM_FAKE_ORCA_DIR/screen.json" ;;
  'terminal wait')
    [ ! -e "$FM_FAKE_ORCA_DIR/turn-running" ] || { printf '{"ok":false,"error":{"code":"timeout"}}\n'; exit 1; }
    printf '{"ok":true,"result":{"wait":{"condition":"tui-idle","satisfied":true}}}\n'
    ;;
  'terminal send')
    [ "${5:-}" != --text ] || [ -z "${6:-}" ] || printf '%s\n' "$6" >> "$FM_FAKE_ORCA_DIR/sent.log"
    printf '{"ok":true,"result":{}}\n'
    ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$ORCA_DIR/fakebin/orca"
  afk_enter "$ORCA_STATE"
}

ORCA_IDLE_SCREEN=$'some earlier output\n──────────────────────────────\n❯ \n──────────────────────────────\n  ⏵⏵ bypass permissions on (shift+tab to cycle)'

orca_inject() {  # -> status of inject_msg into the fake captain terminal
  PATH="$ORCA_DIR/fakebin:$PATH" FM_FAKE_ORCA_DIR="$ORCA_DIR" FM_DAEMON_PRIMARY_HARNESS=claude \
    FM_SUPERVISOR_BACKEND=orca FM_SUPERVISOR_TARGET=term_captain FM_INJECT_CONFIRM_SLEEP=0 \
    inject_msg "orca escalation" "$ORCA_STATE"
}

test_inject_msg_orca_submits_into_idle_captain_terminal() {
  orca_supervisor_case inject-orca-submit "$ORCA_IDLE_SCREEN"
  orca_inject || fail "inject_msg should submit into an idle, empty Orca composer: ${INJECT_LAST_FAILURE:-}"
  delivered_digest "$ORCA_DIR/sent.log" | grep -F 'orca escalation' >/dev/null \
    || fail "the digest did not reach the Orca terminal: $(cat "$ORCA_DIR/sent.log" 2>/dev/null)"
  grep -F 'terminal send --terminal term_captain --enter --json' "$ORCA_DIR/calls" >/dev/null \
    || fail "the submit did not press Enter in the captain terminal: $(cat "$ORCA_DIR/calls")"
  pass "inject_msg: an Orca supervisor terminal receives the digest through the shared composer-confirmed submit"
}

test_inject_msg_orca_busy_guard_defers() {
  orca_supervisor_case inject-orca-busy "$(printf '%s\n%s' '✢ Incubating… (2m 33s · ↓ 12.4k tokens)' "$ORCA_IDLE_SCREEN")"
  if orca_inject; then
    fail "inject_msg must defer while the Orca captain terminal renders a busy Claude turn"
  fi
  assert_contains "$INJECT_LAST_FAILURE" "supervisor pane busy" "the Orca deferral must name the busy guard"
  [ ! -e "$ORCA_DIR/sent.log" ] || fail "a busy Orca terminal must receive no text: $(cat "$ORCA_DIR/sent.log")"
  pass "inject_msg: the rendered busy guard defers an Orca supervisor terminal before any send"
}

# Real Orca keeps reporting a live Claude turn as not tui-idle during the frames
# that render no spinner row, so the idle screen here must not win.
test_inject_msg_orca_defers_mid_turn_without_spinner() {
  orca_supervisor_case inject-orca-native-busy "$ORCA_IDLE_SCREEN"
  : > "$ORCA_DIR/turn-running"
  if orca_inject; then
    fail "inject_msg must defer while Orca reports the captain's turn as running"
  fi
  assert_contains "$INJECT_LAST_FAILURE" "supervisor pane busy" "the Orca deferral must name the busy guard"
  [ ! -e "$ORCA_DIR/sent.log" ] || fail "a mid-turn Orca terminal must receive no text: $(cat "$ORCA_DIR/sent.log")"
  pass "inject_msg: Orca's native turn signal defers a captain whose frame shows no spinner"
}

# Real Orca lifts typed text out of tail into result.terminal.draft, leaving the
# rendered composer row bare, so the screen alone reads as empty.
test_inject_msg_orca_composer_guard_defers_on_draft() {
  orca_supervisor_case inject-orca-draft "$ORCA_IDLE_SCREEN"
  jq '.result.terminal.draft = "half-typed captain words"' "$ORCA_DIR/screen.json" > "$ORCA_DIR/screen.next"
  mv "$ORCA_DIR/screen.next" "$ORCA_DIR/screen.json"
  if orca_inject; then
    fail "inject_msg must defer while Orca reports a composer draft"
  fi
  assert_contains "$INJECT_LAST_FAILURE" "composer not confirmed-empty" "the Orca deferral must name the composer guard"
  [ ! -e "$ORCA_DIR/sent.log" ] || fail "a drafted Orca composer must receive no text: $(cat "$ORCA_DIR/sent.log")"
  # Draft also carries ghost suggestions, so the shared verdict other senders use stays empty.
  [ "$(PATH="$ORCA_DIR/fakebin:$PATH" FM_FAKE_ORCA_DIR="$ORCA_DIR" fm_backend_composer_state orca term_captain)" = empty ] \
    || fail "a draft must hold only the away daemon's pre-send guard, not the shared composer verdict"
  pass "inject_msg: an Orca draft holds the alert back instead of merging into the captain's text"
}

# The draft hold above cannot tell a ghost suggestion from typed text, so a home
# Claude captain must start with suggestions off or an idle captain wedges alerts.
test_home_claude_settings_disable_prompt_suggestion() {
  [ "$(jq -r '.env.CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION' "$ROOT/.claude/settings.json")" = false ] \
    || fail "the home's Claude settings must turn prompt suggestions off for the captain"
  pass "home Claude settings turn the captain's prompt suggestions off"
}

test_inject_msg_orca_composer_guard_defers() {
  local screen
  for screen in "$(printf '%s' "$ORCA_IDLE_SCREEN" | sed 's/^❯ $/❯ half-typed captain words/')" $'Last login: today\nuser@host ~ % '; do
    orca_supervisor_case inject-orca-composer "$screen"
    if orca_inject; then
      fail "inject_msg must defer when the Orca composer is not proven empty: $screen"
    fi
    assert_contains "$INJECT_LAST_FAILURE" "composer not confirmed-empty" "the Orca deferral must name the composer guard"
    [ ! -e "$ORCA_DIR/sent.log" ] || fail "an unproven Orca composer must receive no text: $(cat "$ORCA_DIR/sent.log")"
    rm -rf "$ORCA_DIR"
  done
  pass "inject_msg: the composer guard defers an Orca supervisor terminal holding typed text or a bare shell"
}

test_inject_msg_orca_missing_terminal_defers() {
  orca_supervisor_case inject-orca-gone "$ORCA_IDLE_SCREEN"
  if PATH="$ORCA_DIR/fakebin:$PATH" FM_FAKE_ORCA_DIR="$ORCA_DIR" FM_DAEMON_PRIMARY_HARNESS=claude \
    FM_SUPERVISOR_BACKEND=orca FM_SUPERVISOR_TARGET=term_gone inject_msg "orca escalation" "$ORCA_STATE"; then
    fail "inject_msg must defer when the Orca supervisor terminal is gone"
  fi
  assert_contains "$INJECT_LAST_FAILURE" "supervisor target term_gone not found on orca" "the Orca deferral must name the missing terminal"
  pass "inject_msg: a missing Orca supervisor terminal defers before any guard or send"
}

# --- t3code supervisor discovery and busy verdict --------------------------
# The real adapter is sourced once so fm_backend_source's sourced flag keeps it
# from re-sourcing over the stub; the stub records every home it is asked about
# and answers from FM_FAKE_T3_THREAD (empty: no live thread, `ambiguous`: the
# adapter's two-threads error, anything else: that thread id).
t3_discovery_stub() {
  fm_backend_source t3code || fail "could not source the t3code adapter"
  fm_backend_t3code_thread_for_home() {
    printf '%s\n' "$1" >> "${FM_FAKE_T3_CALLS:?}"
    case "${FM_FAKE_T3_THREAD:-}" in
      '') return 1 ;;
      ambiguous) echo "error: 2 live T3 threads run in $1 (t-a, t-b); set FM_SUPERVISOR_TARGET to the captain thread id" >&2; return 2 ;;
      *) printf '%s' "$FM_FAKE_T3_THREAD" ;;
    esac
  }
}

test_discover_supervisor_t3code_after_env_tmux_and_herdr() {
  local dir
  dir=$(make_supercase discover-t3code)
  mkdir -p "$dir/config"
  printf 'tok\n' > "$dir/config/t3code-token"
  (
    t3_discovery_stub
    export FM_FAKE_T3_CALLS="$dir/calls" FM_FAKE_T3_THREAD=thread-captain
    export FM_HOME="$dir" FM_BACKEND_CONFIG_DIR="$dir/config" FM_T3CODE_ORIGIN=http://127.0.0.1:9 FM_BACKEND=
    export TERM_PROGRAM='' ORCA_TERMINAL_HANDLE=''
    local out
    if out=$(FM_SUPERVISOR_TARGET='' FM_SUPERVISOR_BACKEND='' TMUX_PANE='' HERDR_ENV='' HERDR_PANE_ID='' discover_supervisor_target); then
      fail "T3 supervisor discovery must require explicit backend selection"
    fi
    [ "$out" = firstmate:0 ] || fail "without explicit T3 selection the tmux fallback must stand"
    [ ! -s "$dir/calls" ] || fail "without explicit T3 selection the adapter must not be consulted"
    printf '\n t3code \n' > "$dir/config/backend"
    [ "$(fm_backend_name)" = t3code ] || fail "spawns must read the padded config/backend as t3code"
    out=$(FM_SUPERVISOR_TARGET='' FM_SUPERVISOR_BACKEND='' TMUX_PANE='' HERDR_ENV='' HERDR_PANE_ID='' discover_supervisor_target) \
      || fail "one live T3 thread in the home must resolve the target cleanly"
    [ "$out" = thread-captain ] || fail "the target should be the live thread id, got '$out'"
    if out=$(FM_BACKEND=tmux FM_SUPERVISOR_TARGET='' FM_SUPERVISOR_BACKEND='' TMUX_PANE='' HERDR_ENV='' HERDR_PANE_ID='' discover_supervisor_target); then
      fail "FM_BACKEND=tmux must override config/backend for T3 supervisor discovery"
    fi
    [ "$out" = firstmate:0 ] || fail "FM_BACKEND=tmux must leave the tmux fallback, got '$out'"
    out=$(FM_SUPERVISOR_TARGET='' FM_SUPERVISOR_BACKEND='' TMUX_PANE='' HERDR_ENV='' HERDR_PANE_ID='' discover_supervisor_backend) \
      || fail "one live T3 thread in the home must resolve the backend cleanly"
    [ "$out" = t3code ] || fail "the backend should be t3code, got '$out'"
    [ "$(sort -u "$dir/calls")" = "$dir" ] || fail "the adapter must be asked about this home only, got '$(cat "$dir/calls")'"

    : > "$dir/calls"
    out=$(FM_SUPERVISOR_TARGET=explicit:target FM_SUPERVISOR_BACKEND=herdr TMUX_PANE='' HERDR_ENV='' HERDR_PANE_ID='' discover_supervisor_target)
    [ "$out" = explicit:target ] || fail "explicit FM_SUPERVISOR_TARGET must win over a live T3 thread: $out"
    out=$(FM_SUPERVISOR_TARGET='' FM_SUPERVISOR_BACKEND=herdr TMUX_PANE='' HERDR_ENV='' HERDR_PANE_ID='' discover_supervisor_backend)
    [ "$out" = herdr ] || fail "explicit FM_SUPERVISOR_BACKEND must win over a live T3 thread: $out"
    out=$(FM_SUPERVISOR_TARGET='' FM_SUPERVISOR_BACKEND='' TMUX_PANE='%3' HERDR_ENV='' HERDR_PANE_ID='' discover_supervisor_target)
    [ "$out" = '%3' ] || fail "TMUX_PANE must win over a live T3 thread: $out"
    out=$(FM_SUPERVISOR_TARGET='' FM_SUPERVISOR_BACKEND='' TMUX_PANE='%3' HERDR_ENV='' HERDR_PANE_ID='' discover_supervisor_backend)
    [ "$out" = tmux ] || fail "TMUX_PANE must resolve tmux ahead of t3code: $out"
    out=$(FM_SUPERVISOR_TARGET='' FM_SUPERVISOR_BACKEND='' TMUX_PANE='' HERDR_ENV=1 HERDR_PANE_ID=w1:p9 HERDR_SESSION='' discover_supervisor_target)
    [ "$out" = default:w1:p9 ] || fail "herdr markers must win over a live T3 thread: $out"
    out=$(FM_SUPERVISOR_TARGET='' FM_SUPERVISOR_BACKEND='' TMUX_PANE='' HERDR_ENV=1 HERDR_PANE_ID=w1:p9 discover_supervisor_backend)
    [ "$out" = herdr ] || fail "herdr markers must resolve herdr ahead of t3code: $out"
    [ ! -s "$dir/calls" ] || fail "the explicit env, tmux, and herdr rules must win before the adapter is consulted"

    export FM_FAKE_T3_THREAD=
    if out=$(FM_SUPERVISOR_TARGET='' FM_SUPERVISOR_BACKEND='' TMUX_PANE='' HERDR_ENV='' HERDR_PANE_ID='' discover_supervisor_target); then
      fail "no live T3 thread must fall through to the default with a non-zero status"
    fi
    [ "$out" = firstmate:0 ] || fail "no live T3 thread should still print the tmux default target: $out"
    if out=$(FM_SUPERVISOR_TARGET='' FM_SUPERVISOR_BACKEND='' TMUX_PANE='' HERDR_ENV='' HERDR_PANE_ID='' discover_supervisor_backend); then
      fail "no live T3 thread must fall through to the default backend with a non-zero status"
    fi
    [ "$out" = tmux ] || fail "no live T3 thread should still print the tmux default backend: $out"

    export FM_FAKE_T3_THREAD=ambiguous
    if out=$(FM_SUPERVISOR_TARGET='' FM_SUPERVISOR_BACKEND='' TMUX_PANE='' HERDR_ENV='' HERDR_PANE_ID='' discover_supervisor_target 2>"$dir/ambiguous.err"); then
      fail "two live T3 threads must not resolve a target"
    fi
    [ "$out" = firstmate:0 ] || fail "an ambiguous home falls through to the default target: $out"
    assert_contains "$(cat "$dir/ambiguous.err")" "error: 2 live T3 threads run in $dir (t-a, t-b)" "discovery must pass the adapter's ambiguity error through to stderr"

    : > "$dir/calls"
    export FM_FAKE_T3_THREAD=thread-captain
    rm -f "$dir/config/t3code-token"
    if out=$(FM_SUPERVISOR_TARGET='' FM_SUPERVISOR_BACKEND='' TMUX_PANE='' HERDR_ENV='' HERDR_PANE_ID='' discover_supervisor_target); then
      fail "without a bearer the t3code rule must stay closed"
    fi
    [ "$out" = firstmate:0 ] || fail "without a bearer the default target stands: $out"
    [ ! -s "$dir/calls" ] || fail "without a bearer the adapter must not be consulted"
  ) || fail "t3code discovery subshell failed"
  pass "discover_supervisor_*: t3code resolves from the home's live thread after env, TMUX_PANE, and herdr; zero, ambiguous, and no-bearer fall through"
}

test_pane_is_busy_t3code_trusts_native_verdict_without_capture() {
  local dir row
  dir=$(make_supercase primary-t3code-busy)
  (
    fm_backend_source t3code || fail "could not source the t3code adapter"
    fm_backend_capture() { : > "$dir/capture-called"; }
    fm_backend_t3code_probe() {
      [ "$1" = thread-captain ] || : > "$dir/unexpected-probe"
      printf '%s' "${FM_FAKE_T3_ROW:?}"
    }
    for row in running starting blocked error http-failure http-404 archived closing; do
      FM_FAKE_T3_ROW=$row FM_STATE_OVERRIDE="$dir/state" FM_DAEMON_PRIMARY_HARNESS=claude pane_is_busy thread-captain t3code \
        || fail "a T3 supervisor thread reading $row must defer injection"
    done
    for row in idle ready interrupted; do
      if FM_FAKE_T3_ROW=$row FM_STATE_OVERRIDE="$dir/state" FM_DAEMON_PRIMARY_HARNESS=claude pane_is_busy thread-captain t3code; then
        fail "a settled T3 supervisor thread reading $row must accept injection without a rendered-tail fallback"
      fi
    done
  ) || fail "t3code pane_is_busy subshell failed"
  [ ! -e "$dir/capture-called" ] || fail "capture must never be consulted for a t3code supervisor"
  [ ! -e "$dir/unexpected-probe" ] || fail "pane_is_busy must probe the supervisor thread it was given"
  pass "pane_is_busy: t3code accepts only a settled thread with no pending request and never reads a rendered tail"
}

test_pane_is_busy_herdr_native_busy_state() {
  local dir
  dir=$(make_supercase primary-herdr-busy)
  (
    fm_backend_busy_state() { [ "$1" = herdr ] && [ "$2" = "default:w1:p2" ] || fail "unexpected busy_state args: $1 $2"; printf 'busy'; }
    fm_backend_capture() { fail "capture should not be consulted when busy_state is conclusive"; }
    FM_STATE_OVERRIDE="$dir/state" FM_DAEMON_PRIMARY_HARNESS=claude pane_is_busy "default:w1:p2" herdr \
      || fail "pane_is_busy should report busy from herdr's native busy_state"
  ) || fail "herdr native-busy pane_is_busy subshell failed"
  pass "pane_is_busy: herdr native busy_state='busy' short-circuits without a capture fallback"
}

test_primary_busy_guard_is_harness_scoped() {
  (
    fm_backend_busy_state() { printf 'unknown'; }
    fm_backend_capture() { printf 'esc interrupt\n'; }
    if FM_DAEMON_PRIMARY_HARNESS=claude pane_is_busy "default:w1:p2" herdr; then
      fail "OpenCode's rendered signature must not classify a Claude primary busy"
    fi
    FM_DAEMON_PRIMARY_HARNESS=opencode pane_is_busy "default:w1:p2" herdr \
      || fail "OpenCode's rendered signature should classify an OpenCode primary busy"
  ) || fail "harness-scoped primary busy guard subshell failed"
  pass "primary busy guard isolates rendered signatures by detected harness"
}

test_pane_is_busy_defaults_to_tmux_when_backend_omitted() {
  local dir fakebin capture
  dir=$(make_supercase busy-default-backend)
  fakebin="$dir/fakebin"; capture="$dir/pane.txt"
  printf 'Ctrl+c:cancel\n' > "$capture"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$capture" FM_STATE_OVERRIDE="$dir/state" FM_DAEMON_PRIMARY_HARNESS=grok pane_is_busy "fakepane" \
    || fail "pane_is_busy with no backend arg should still default to tmux"
  pass "pane_is_busy: omitted backend defaults to tmux for Grok's isolated fallback"
}

test_pane_input_pending_herdr_dispatch() {
  (
    fm_backend_composer_state() { [ "$1" = herdr ] && [ "$2" = "default:w1:p2" ] || fail "unexpected composer_state args: $1 $2"; printf 'pending'; }
    pane_input_pending "default:w1:p2" herdr || fail "pane_input_pending should report pending from herdr composer_state"
  ) || fail "herdr pane_input_pending (pending case) subshell failed"
  (
    fm_backend_composer_state() { printf 'empty'; }
    if pane_input_pending "default:w1:p2" herdr; then
      fail "pane_input_pending should report not-pending for an empty herdr composer"
    fi
  ) || fail "herdr pane_input_pending (empty case) subshell failed"
  (
    fm_backend_composer_state() { printf 'future-state'; }
    pane_input_pending "default:w1:p2" herdr \
      || fail "pane_input_pending should defer on an unrecognized composer state"
  ) || fail "herdr pane_input_pending (future-state case) subshell failed"
  pass "pane_input_pending: dispatches through fm_backend_composer_state for backend=herdr"
}

test_inject_msg_herdr_busy_guard_defers() {
  local dir state
  dir=$(make_supercase inject-herdr-busy)
  state="$dir/state"
  afk_enter "$state"
  (
    fm_backend_target_exists() { [ "$1" = herdr ] && [ "$2" = "default:w1:p2" ] || fail "unexpected target_exists args: $1 $2"; return 0; }
    pane_is_busy() { return 0; }
    fm_backend_composer_state() { fail "composer_state should not be consulted once the busy-guard already deferred"; }
    fm_backend_send_text_submit() { fail "send_text_submit should not run when the busy-guard defers"; }
    if FM_SUPERVISOR_BACKEND=herdr FM_SUPERVISOR_TARGET="default:w1:p2" inject_msg "hello" "$state"; then
      fail "inject_msg should defer (return non-zero) when the herdr supervisor pane is busy"
    fi
  ) || fail "herdr busy-guard inject_msg subshell failed"
  pass "inject_msg: herdr busy-guard defers before ever attempting a submit"
}

test_inject_msg_herdr_composer_guard_defers() {
  local dir state
  dir=$(make_supercase inject-herdr-pending)
  state="$dir/state"
  afk_enter "$state"
  (
    fm_backend_target_exists() { return 0; }
    pane_is_busy() { return 1; }
    fm_backend_visible_capture() { printf '%s\n' '❯ '; }
    fm_backend_composer_state() { [ "$1" = herdr ] && [ "$2" = "default:w1:p2" ] || fail "unexpected composer_state args: $1 $2"; printf 'pending'; }
    fm_backend_send_text_submit() { fail "send_text_submit should not run when the composer-guard defers"; }
    if FM_SUPERVISOR_BACKEND=herdr FM_SUPERVISOR_TARGET="default:w1:p2" inject_msg "hello" "$state"; then
      fail "inject_msg should defer when the herdr composer has pending input"
    fi
  ) || fail "herdr composer-guard inject_msg subshell failed"
  pass "inject_msg: herdr composer-guard defers before ever attempting a submit"
}

test_inject_msg_herdr_pane_gone_defers() {
  local dir state
  dir=$(make_supercase inject-herdr-gone)
  state="$dir/state"
  afk_enter "$state"
  (
    fm_backend_target_exists() { return 1; }
    pane_is_busy() { fail "busy guard should not be consulted once the pane-exists check already failed"; }
    fm_backend_send_text_submit() { fail "send_text_submit should not run when the pane does not exist"; }
    if FM_SUPERVISOR_BACKEND=herdr FM_SUPERVISOR_TARGET="default:w1:gone" inject_msg "hello" "$state"; then
      fail "inject_msg should defer when the herdr target does not exist"
    fi
  ) || fail "herdr pane-gone inject_msg subshell failed"
  pass "inject_msg: herdr pane-gone check defers before any busy/composer/submit call"
}

test_inject_msg_herdr_submits_through_backend_dispatch() {
  local dir state
  dir=$(make_supercase inject-herdr-submit)
  state="$dir/state"
  afk_enter "$state"
  (
    fm_backend_target_exists() { return 0; }
    pane_is_busy() { return 1; }
    fm_backend_composer_state() { printf 'empty'; }
    fm_backend_visible_capture() { printf '%s\n' '❯ '; }
    fm_backend_send_text_submit() {
      [ "$1" = herdr ] && [ "$2" = "default:w1:p2" ] || fail "unexpected send_text_submit args: $1 $2"
      printf '%s\n' "$3" > "$dir/sent.log"
      printf 'empty'
    }
    FM_SUPERVISOR_BACKEND=herdr FM_SUPERVISOR_TARGET="default:w1:p2" inject_msg "hello" "$state" \
      || fail "inject_msg should succeed when send_text_submit confirms empty"
  ) || fail "herdr successful-submit inject_msg subshell failed"
  delivered_digest "$dir/sent.log" | grep -F 'hello' >/dev/null \
    || fail "digest text missing from send_text_submit: $(cat "$dir/sent.log")"
  pass "inject_msg: dispatches busy-guard/composer-guard/submit through the herdr backend and succeeds on a confirmed empty composer"
}

# A survey can open between the daemon's capture and the helper's own. With a
# marker left from an earlier dismissal, the helper reads the live pane; a
# dialog there must hold the inject even though the first capture was idle.
test_inject_msg_defers_when_dialog_opens_after_first_capture() {
  local dir state
  dir=$(make_supercase inject-dialog-race)
  state="$dir/state"
  afk_enter "$state"
  (
    : > "$state/.feedback-dismissed-$(fm_control_feedback_window_key herdr "default:w1:p2")"
    fm_backend_target_exists() { return 0; }
    pane_is_busy() { return 1; }
    fm_backend_composer_state() { printf 'empty'; }
    fm_backend_visible_capture() { printf '%s\n' 'some work' '────────────────' '❯ ' '────────────────'; }
    fm_control_capture_feedback_pane() { printf '%s\n' 'some work' '● How is Claude doing this session? (optional)' '  1: Bad    2: Fine   3: Good   0: Dismiss' '────────────────' '❯ ' '────────────────'; }
    fm_backend_send_text_submit() { fail "send_text_submit must not run while the live pane shows a feedback dialog"; }
    if FM_SUPERVISOR_BACKEND=herdr FM_SUPERVISOR_TARGET="default:w1:p2" inject_msg "hello" "$state"; then
      fail "inject_msg should defer when the live pane shows a feedback dialog"
    fi
    case "${INJECT_LAST_FAILURE:-}" in
      *"not proven clear (rc=2)"*) ;;
      *) fail "inject_msg deferred for the wrong reason: ${INJECT_LAST_FAILURE:-unset}" ;;
    esac
  ) || fail "dialog-race inject_msg subshell failed"
  pass "inject_msg: a feedback dialog that opens after the first capture defers the digest"
}

# A capture that fails after printing part of the pane is not an observation:
# a survey heading without its choices would read as no dialog, and the digest
# and Enter would land in the survey. The oracle is that nothing is submitted.
test_inject_msg_defers_when_capture_fails_with_partial_output() {
  local dir state
  dir=$(make_supercase inject-partial-capture)
  state="$dir/state"
  afk_enter "$state"
  (
    fm_backend_target_exists() { return 0; }
    pane_is_busy() { return 1; }
    fm_backend_composer_state() { printf 'empty'; }
    fm_backend_visible_capture() { printf '%s\n' 'some work' '● How is Claude doing this session? (optional)'; return 124; }
    fm_backend_send_text_submit() { fail "send_text_submit must not run after a failed pane capture"; }
    if FM_SUPERVISOR_BACKEND=herdr FM_SUPERVISOR_TARGET="default:w1:p2" inject_msg "hello" "$state"; then
      fail "inject_msg should defer when the pane capture failed"
    fi
    case "${INJECT_LAST_FAILURE:-}" in
      *"could not be observed"*) ;;
      *) fail "inject_msg deferred for the wrong reason: ${INJECT_LAST_FAILURE:-unset}" ;;
    esac
  ) || fail "partial-capture inject_msg subshell failed"
  pass "inject_msg: a failed pane capture with partial output defers the digest instead of reading it as no dialog"
}

# Safety-critical (task fm-composer-shellglyph-safety): the away-mode injector
# must NEVER type an escalation into a dead-shell pane. A bare shell prompt
# classifies `unknown` (not `pending`), and inject_msg now defers on anything
# that is not affirmatively `empty`, so a dead shell (or an unreadable pane) can
# never be mistaken for a safe empty agent composer and typed into.
test_inject_msg_defers_on_dead_shell_unknown() {
  local dir state
  dir=$(make_supercase inject-dead-shell)
  state="$dir/state"
  afk_enter "$state"
  (
    fm_backend_target_exists() { return 0; }
    pane_is_busy() { return 1; }
    fm_backend_visible_capture() { printf '%s\n' '❯ '; }
    fm_backend_composer_state() { printf 'unknown'; }
    fm_backend_send_text_submit() { fail "send_text_submit must NOT run when the composer is a dead shell (unknown)"; }
    if FM_SUPERVISOR_BACKEND=herdr FM_SUPERVISOR_TARGET="default:w1:p2" inject_msg "hello" "$state"; then
      fail "inject_msg should defer (never inject) when the composer reads unknown (dead shell / unreadable)"
    fi
  ) || fail "dead-shell inject_msg subshell failed"
  pass "inject_msg: defers on a dead-shell/unreadable composer (unknown), never typing the escalation into a shell"
}

# Away inject must not type a digest or press Enter into a feedback dialog
# whose composer is the idle prompt. The oracle is the sent log: a blocked
# dialog may receive the dismiss shortcut and nothing else; a pane with no
# dialog, or a near miss, receives the digest and Enter; a pending composer
# receives neither.
test_inject_msg_withholds_digest_when_empty_composer_shows_feedback_dialog() {
  local nb=$'\xc2\xa0' survey draft near pending empty_box
  survey=$'some work\n● How is Claude doing this session? (optional)\n  1: Bad    2: Fine   3: Good   0: Dismiss\n────────────────────────────────────────\n❯'"$nb"$'\n────────────────────────────────────────\n  [opus-4.6] workspace/firstmate · main'
  draft=$'some work\n● Bug report drafted: tool timeout on large file\n  1 to review · 2 to send · 0 to dismiss\n────────────────────────────────────────\n❯'"$nb"$'\n────────────────────────────────────────'
  near=$'some work\n● How is Claude doing this session? (optional)\n  1: Bad    2: Fine   3: Good\n────────────────────────────────────────\n❯ \n────────────────────────────────────────'
  pending=$'╭─────────────────╮\n│ > human draft   │\n╰─────────────────╯\n'
  empty_box=$'╭─────╮\n│ >   │\n╰─────╯\n'

  inject_screen() {  # <name> <screen> <cursor-row> <token> <expect: blocked|delivered|silent>
    local name=$1 screen=$2 cursor=$3 token=$4 expect=$5
    local dir state fakebin sent capture rc=0 delivered
    dir=$(make_supercase "inject-dialog-$name")
    state="$dir/state"
    fakebin="$dir/fakebin"
    sent="$dir/sent.log"
    capture="$dir/pane.txt"
    printf '%s\n' "$screen" > "$capture"
    : > "$sent"
    cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  display-message)
    for _a in "$@"; do
      case "$_a" in *cursor_y*) printf '%s\n' "${FM_FAKE_TMUX_CURSOR_Y:-0}"; exit 0 ;; esac
    done
    printf 'fakepane\n'
    exit 0 ;;
  list-windows)
    printf '@0|0|supervisor\n'
    exit 0 ;;
  capture-pane)
    cat "${FM_FAKE_TMUX_CAPTURE:?}"
    exit 0 ;;
  send-keys)
    shift
    lit=0
    while [ "$#" -gt 0 ]; do
      case "$1" in
        -t) shift ;;
        -l) lit=1 ;;
        Enter) printf '[ENTER]\n' >> "${FM_FAKE_TMUX_SENT:?}" ;;
        *) [ "$lit" = 1 ] && printf '%s\n' "$1" >> "${FM_FAKE_TMUX_SENT:?}" ;;
      esac
      shift
    done
    exit 0 ;;
esac
exit 1
SH
    chmod +x "$fakebin/tmux"
    afk_enter "$state"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURSOR_Y="$cursor" \
      FM_FAKE_TMUX_SENT="$sent" FM_SUPERVISOR_BACKEND=tmux FM_SUPERVISOR_TARGET=firstmate:0 \
      FM_INJECT_CONFIRM_SLEEP=0 FM_INJECT_CONFIRM_RETRIES=1 \
      inject_msg "needs-decision: $token" "$state" || rc=$?
    delivered=$(delivered_digest "$sent" 2>/dev/null || true)
    case "$expect" in
      blocked)
        [ "$rc" -ne 0 ] || fail "$name: inject submitted into a feedback dialog"
        [ "${INJECT_SUBMIT_ATTEMPTED:-0}" -eq 0 ] || fail "$name: inject attempted a submit into a feedback dialog"
        if printf '%s\n' "$delivered" | grep -F "$token" >/dev/null; then
          fail "$name: digest text was delivered into the dialog: $delivered"
        fi
        if grep -F '[ENTER]' "$sent" >/dev/null; then
          fail "$name: Enter was delivered into the dialog: $(cat "$sent")"
        fi
        [ "$(cat "$sent")" = "0" ] || fail "$name: expected only the dismiss shortcut, got: $(cat "$sent")"
        ;;
      delivered)
        [ "$rc" -eq 0 ] || fail "$name: inject withheld a pane with no feedback dialog (${INJECT_LAST_FAILURE:-rc=$rc})"
        printf '%s\n' "$delivered" | grep -F "$token" >/dev/null \
          || fail "$name: the digest was not delivered: $delivered"
        grep -F '[ENTER]' "$sent" >/dev/null \
          || fail "$name: Enter was not delivered: $(cat "$sent")"
        ;;
      silent)
        [ "$rc" -ne 0 ] || fail "$name: inject submitted into a pending composer"
        [ ! -s "$sent" ] || fail "$name: a pending composer received input: $(cat "$sent")"
        printf '%s\n' "$delivered" | grep -F "$token" >/dev/null \
          && fail "$name: digest text was delivered into a pending composer"
        ;;
      *) fail "unknown expect $expect" ;;
    esac
  }

  inject_screen survey "$survey" 4 'survey-stall-token' blocked
  inject_screen draft "$draft" 4 'draft-stall-token' blocked
  inject_screen pending "$pending" 1 'pending-stall-token' silent
  inject_screen nodialog "$empty_box" 1 'nodialog-stall-token' delivered
  inject_screen nearmiss "$near" 4 'nearmiss-stall-token' delivered
  pass "inject_msg: an empty-composer feedback dialog receives no digest or Enter; a pending composer, a clear pane, and a near miss keep their own outcomes"
}

test_inject_msg_defers_on_unrecognized_composer_state() {
  local dir state
  dir=$(make_supercase inject-future-composer-state)
  state="$dir/state"
  afk_enter "$state"
  (
    fm_backend_target_exists() { return 0; }
    pane_is_busy() { return 1; }
    fm_backend_visible_capture() { printf '%s\n' '❯ '; }
    fm_backend_composer_state() { printf 'future-state'; }
    fm_backend_send_text_submit() { fail "send_text_submit must not run for an unrecognized composer state"; }
    if FM_SUPERVISOR_BACKEND=herdr FM_SUPERVISOR_TARGET="default:w1:p2" inject_msg "hello" "$state"; then
      fail "inject_msg should defer on an unrecognized composer state"
    fi
  ) || fail "unrecognized composer-state inject_msg subshell failed"
  pass "inject_msg: unrecognized composer states defer by default"
}

if [ "$#" -gt 0 ]; then
  fm_test_run "$@"
  exit
fi

test_afk_start_refuses_when_flag_cannot_be_written
test_afk_start_ignores_stale_pidfile_without_lock
test_afk_start_refuses_tern_supervisor_backend
test_afk_start_refuses_orca_home_without_terminal
test_afk_start_refuses_inherited_orca_terminal_marker
test_afk_start_reclaims_stale_daemon_lock_reused_pid
test_daemon_state_root_uses_fm_home
test_classify_routine_signal_self
test_classify_terminal_signal_escalates
test_classify_check_and_unknown_escalate
test_captain_inbox_check_flushes_immediately
test_unknown_wake_ack_suppresses_handled_identity
test_unknown_wake_ack_failure_still_clears_delivered_digest
test_stale_transient_self_records_marker
test_stale_diagnostic_wedge_survives_busy_housekeeping
test_enriched_wedge_under_declared_wait_uses_pause_cadence
test_enriched_wedge_under_worker_blocker_follows_its_flag
test_stale_terminal_escalates
test_stale_actionable_wait_escalates_and_keeps_pause_cadence
test_stale_paused_classifies_pause
test_stale_pause_survives_a_foreign_resolved_line
test_stale_captain_held_classifies_pause
test_handle_wake_paused_records_pause_marker
test_handle_wake_paused_signal_records_pause_marker
test_handle_wake_terminal_signal_clears_pause_tracking
test_housekeeping_migrates_watcher_pause_marker
test_housekeeping_migrates_watcher_unpaused_marker_to_clear
test_housekeeping_seeds_pause_marker_from_status
test_housekeeping_persistent_stale_escalates
test_housekeeping_stale_outage_waits_300s
test_housekeeping_resumed_stale_cleared
test_housekeeping_paused_resurfaces_and_resets
test_housekeeping_captain_held_resurfaces_and_resets
test_housekeeping_captain_held_silenced_only_by_an_away_record
test_housekeeping_paused_resumed_cleared
test_housekeeping_busy_declared_wait_matures_its_window
test_housekeeping_declared_time_controls_pause_recheck
test_housekeeping_paused_unpaused_cleared
test_housekeeping_captain_held_resolved_cleared
test_housekeeping_stale_marker_transitions_to_pause
test_housekeeping_captain_held_stale_marker_transitions_to_pause
test_housekeeping_pause_marker_transitions_to_clear
test_paused_live_agent_stays_a_healthy_wait
test_paused_dead_agent_under_backlog_captain_hold_stays_quiet
test_paused_dead_agent_surfaces_for_recovery
test_paused_worker_on_another_tmux_server_is_not_gone
test_paused_dead_agent_with_passed_until_surfaces_once
test_housekeeping_herdr_persistent_stale_resolves_meta
test_housekeeping_herdr_idle_busy_record_clears_stale
test_housekeeping_herdr_resumed_stale_cleared
test_housekeeping_orca_persistent_stale_resolves_terminal
test_escalate_batches_into_one_digest
test_escalate_batch_age_uses_first_append
test_heartbeat_scan_dedup
test_handle_wake_routes_self_and_escalate
test_needs_decision_queued_row_escalates_once_as_the_decision
test_captain_held_decision_owned_row_is_self_handled
test_inject_skip_forces_self
test_is_wake_reason_distinguishes_status_stdout
test_terminal_stale_escalate_leaves_no_marker
test_signal_escalate_marks_seen_no_catchall_refire
test_collapse_newlines_pure
test_afk_absent_daemon_does_not_inject
test_busy_guard_defers_when_supervisor_busy
test_marker_detection
test_afk_turn_exemption
test_should_exit_afk_when_afk_inactive
test_strip_injection_marker
test_escalate_marker_preserving_primary_types_envelope
test_record_doorbell_detection
test_pane_input_pending_detects_partial_input
test_pane_input_pending_blank_defers_strict
test_pane_input_pending_requires_proven_empty_prompt
test_tmux_composer_state_bare_shell_is_unknown
test_tmux_composer_state_bordered_and_agent_rows_are_empty
test_tmux_composer_state_requires_matching_box_borders
test_pane_input_pending_preserves_bright_placeholder_like_draft
test_classify_signal_dedup_against_scan
test_classify_signal_skips_turn_end_markers
test_classify_signal_survives_a_later_routine_append
test_classification_commits_its_captured_endpoint
test_stale_masked_event_escalates_at_captured_endpoint
test_stale_read_failure_surfaces_without_advancing_seen
test_recreated_status_rejects_captured_identity
test_unverifiable_identity_surfaces_without_marker
test_status_read_failure_surfaces_without_advancing_seen
test_catchall_advances_routine_then_surfaces_append
test_escalation_buffer_failure_retains_wake_and_position
test_busy_inbox_escalation_reaches_supervision stuck away
test_busy_inbox_escalation_reaches_supervision stuck quiet
test_busy_inbox_escalation_reaches_supervision write away
test_busy_inbox_escalation_reaches_supervision write quiet
test_busy_inbox_escalation_reaches_supervision reset away
test_busy_inbox_escalation_reaches_supervision reset quiet
test_busy_inbox_dispatch_preserves_other_stale_reasons
test_parked_run_wake_reaches_supervision_despite_the_declared_pause
test_p0_alarm_reaches_supervision_after_blocker_signal
test_catchall_buffer_failure_preserves_position
test_durable_wake_failure_retains_entire_batch
test_missing_status_stale_is_acknowledged_without_diagnostic
test_daemon_names_its_own_acknowledgements
test_transient_unreadable_signal_recovers_without_advancing
test_permission_recovery_reclassifies_catchall_status
test_permanent_classification_failure_is_reported_and_acknowledged
test_catchall_scan_surfaces_a_masked_event
test_classify_stale_dedup_against_signal
test_afk_nonterminal_working_merged_keeps_wedge_aging
test_afk_genuine_done_still_terminal_stale
test_pane_input_pending_bordered_idle_not_pending
test_pane_input_pending_bordered_with_text_is_pending
test_submit_ack_confirms_on_bordered_empty_composer
test_submit_ack_reports_pending_on_persistent_swallow
test_max_defer_empty_swallow_types_once_and_alarms
test_max_defer_flushes_empty_idle_pane
test_max_defer_pending_composer_alarms_without_typing
test_composer_deferral_names_pending_text_or_unrecognized_shape
test_normal_flush_clears_stale_wedge_marker
test_oversized_digest_is_bounded_and_kept_durable
test_digest_budget_counts_omitted_events
test_inject_send_failure_logs_stage_stderr_and_bytes
test_inject_enter_failure_logs_confirmation_stage
test_bounded_digest_full_text_kept_after_typing
test_below_max_defer_does_nothing
test_max_defer_afk_inactive_does_not_flush_or_alarm
test_wedge_alarm_library_mode_defaults_to_discard
test_wake_helpers_replace_inherited_notifier_override
test_wedge_alarm_discard_seam_fires_nothing
test_wedge_alarm_direct_notifiers_honor_discard_seam
test_wedge_alarm_osascript_channel_selected
test_wedge_alarm_herdr_channel_selected
test_wedge_alarm_rex_channel_selected
test_wedge_alarm_auto_never_selects_rex
test_wedge_alarm_command_channel_receives_summary
test_wedge_alarm_command_failure_hides_configured_command
test_wedge_alarm_unknown_channel_hides_configured_directive
test_wedge_alarm_off_disables_active_alert_regardless_of_position
test_wedge_alarm_auto_darwin_selects_osascript
test_wedge_alarm_auto_non_darwin_has_no_os_channel
test_wedge_alarm_config_file_multi_channel
test_wedge_alarm_failing_channel_degrades_gracefully
test_wedge_alarm_hung_channel_times_out_and_falls_through
test_wedge_alarm_backgrounded_command_times_out_and_reaps_descendant
test_wedge_alarm_hung_override_times_out_and_falls_through
test_wedge_alarm_shutdown_stops_active_notifier_group
test_inject_wedge_alarm_fires_active_alert_on_non_tmux_backend
test_inject_wedge_alarm_throttles_when_marker_cannot_be_written
test_fm_send_reports_delivered_unconfirmed_submit
test_fm_send_exits_nonzero_on_initial_send_failure
test_fm_send_exits_nonzero_on_unproven_submit
test_discover_supervisor_backend_precedence
test_discover_supervisor_target_herdr
test_discover_supervisor_t3code_after_env_tmux_and_herdr
test_discover_supervisor_orca_terminal
test_pane_is_busy_t3code_trusts_native_verdict_without_capture
test_pane_is_busy_herdr_native_busy_state
test_primary_busy_guard_is_harness_scoped
test_pane_is_busy_defaults_to_tmux_when_backend_omitted
test_pane_input_pending_herdr_dispatch
test_inject_msg_herdr_busy_guard_defers
test_inject_msg_herdr_composer_guard_defers
test_inject_msg_herdr_pane_gone_defers
test_inject_msg_herdr_submits_through_backend_dispatch
test_inject_msg_defers_when_capture_fails_with_partial_output
test_inject_msg_defers_when_dialog_opens_after_first_capture
test_inject_msg_orca_submits_into_idle_captain_terminal
test_inject_msg_orca_busy_guard_defers
test_inject_msg_orca_defers_mid_turn_without_spinner
test_inject_msg_orca_composer_guard_defers_on_draft
test_home_claude_settings_disable_prompt_suggestion
test_inject_msg_orca_composer_guard_defers
test_inject_msg_orca_missing_terminal_defers
test_inject_msg_defers_on_dead_shell_unknown
test_inject_msg_withholds_digest_when_empty_composer_shows_feedback_dialog
test_inject_msg_defers_on_unrecognized_composer_state

# The Claude background-task exit picker names itself on the stale reason.
# Away mode self-handles the first sight, so the name has to be saved and
# then appear on the persistence line. A wedge reason that also carries
# demand-deep-inspection must still escalate, with the name after that clause,
# and a declared wait must still take the pause cadence.
test_dialog_name_survives_away_self_handle() {
  local dir state fakebin win pane key reason
  dir=$(make_supercase dialog-name-persists)
  state="$dir/state"
  fakebin="$dir/fakebin"
  win="sess:fm-picker-ship"
  pane="$dir/pane.txt"
  printf 'idle on the picker\n' > "$pane"
  fm_write_meta "$state/picker-ship.meta" "window=$win" "backend=tmux"
  printf 'working: parked between turns\n' > "$state/picker-ship.status"
  reason="stale: $win (blocked-on-prompt: Claude background-task exit picker)"
  LOG="$dir/daemon.log" FM_STATE_OVERRIDE="$state" handle_wake "$reason" "$state"
  key=$(printf '%s' picker-ship | tr ':/.' '___')
  [ "$(cat "$state/.subsuper-dialog-$key" 2>/dev/null || true)" = 'Claude background-task exit picker' ] \
    || fail "a self-handled dialog stale did not save the name: $(cat "$state/.subsuper-dialog-$key" 2>/dev/null)"
  [ -e "$state/.subsuper-stale-$key" ] || fail "a self-handled dialog stale did not record the persistence marker"
  [ ! -s "$state/.subsuper-escalations" ] || fail "a first-sight dialog stale escalated instead of waiting: $(cat "$state/.subsuper-escalations")"
  echo $(( $(date +%s) - 500 )) > "$state/.subsuper-stale-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999999 housekeeping "$state"
  grep -F 'stale persisted' "$state/.subsuper-escalations" >/dev/null \
    || fail "the persistence line was not escalated: $(cat "$state/.subsuper-escalations" 2>/dev/null)"
  grep -F 'blocked-on-prompt: Claude background-task exit picker' "$state/.subsuper-escalations" >/dev/null \
    || fail "the persistence line dropped the dialog name: $(cat "$state/.subsuper-escalations")"
  grep -F 'possible wedge' "$state/.subsuper-escalations" >/dev/null \
    || fail "the persistence line dropped the wedge wording: $(cat "$state/.subsuper-escalations")"
  [ ! -e "$state/.subsuper-dialog-$key" ] || fail "the saved dialog name outlived the persistence escalation"
  pass "a dialog name on a first-sight stale reaches the away persistence line"
}

test_dialog_name_after_demand_deep_inspection_still_escalates() {
  local dir state win reason i
  dir=$(make_supercase dialog-name-combined)
  state="$dir/state"
  win="sess:fm-picker-ship"
  fm_write_meta "$state/picker-ship.meta" "window=$win" "backend=tmux"
  printf 'working: parked between turns\n' > "$state/picker-ship.status"
  for i in 1 2; do
    reason="stale: $win (idle 250s, possible wedge, escalation $i, demand-deep-inspection: same pane has wedge-escalated $i times in a row - do not re-absorb on the run-step/pane state alone, blocked-on-prompt: Claude background-task exit picker)"
    : > "$dir/daemon.log"
    LOG="$dir/daemon.log" FM_STATE_OVERRIDE="$state" handle_wake "$reason" "$state"
    grep -F "${reason#stale: }" "$state/.subsuper-escalations" >/dev/null \
      || fail "escalation $i lost the combined dialog reason: $(cat "$state/.subsuper-escalations" 2>/dev/null)"
  done
  [ "$(grep -c 'blocked-on-prompt: Claude background-task exit picker' "$state/.subsuper-escalations")" -eq 2 ] \
    || fail "the ladder did not escalate both combined reasons: $(cat "$state/.subsuper-escalations")"
  grep -F 'demand-deep-inspection:' "$state/.subsuper-escalations" >/dev/null \
    || fail "the combined reason dropped demand-deep-inspection"
  grep -F 'demand-deep-inspection: same pane has wedge-escalated 2 times in a row - do not re-absorb on the run-step/pane state alone, blocked-on-prompt: Claude background-task exit picker)' \
    "$state/.subsuper-escalations" >/dev/null \
    || fail "the dialog name was not after demand-deep-inspection: $(cat "$state/.subsuper-escalations")"
  printf 'paused: awaiting an external dependency\n' > "$state/picker-ship.status"
  : > "$state/.subsuper-escalations"
  reason="stale: $win (idle 250s, possible wedge, escalation 3, demand-deep-inspection: same pane has wedge-escalated 3 times in a row - do not re-absorb on the run-step/pane state alone, blocked-on-prompt: Claude background-task exit picker)"
  # The agent showing the picker is alive, so the declared wait is a wait, not a dead worker.
  PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CURRENT_COMMAND=claude \
    LOG="$dir/daemon.log" FM_STATE_OVERRIDE="$state" handle_wake "$reason" "$state"
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "a declared wait with the dialog suffix escalated as a wedge: $(cat "$state/.subsuper-escalations")"
  pass "a dialog name after demand-deep-inspection still escalates, and a declared wait still pauses"
}

# /exit on a finished worker with a background shell is what opens the picker,
# so the status is already `done:` and already escalated when the stale wake
# arrives. That wake self-handles exactly as a plain stale does: no persistence
# marker, and no later wedge.
test_seen_terminal_dialog_stale_clears_like_a_plain_stale() {
  local dir state win key reason
  dir=$(make_supercase dialog-name-terminal)
  state="$dir/state"
  win="sess:fm-picker-done"
  fm_write_meta "$state/picker-done.meta" "window=$win" "backend=tmux"
  printf 'done: shipped the change\n' > "$state/picker-done.status"
  seen_through "$state" picker-done
  key=$(printf '%s' picker-done | tr ':/.' '___')
  LOG="$dir/daemon.log" FM_STATE_OVERRIDE="$state" handle_wake "stale: $win" "$state"
  [ ! -e "$state/.subsuper-stale-$key" ] \
    || fail "a seen terminal stale with no dialog recorded a wedge marker"
  reason="stale: $win (blocked-on-prompt: Claude background-task exit picker)"
  LOG="$dir/daemon.log" FM_STATE_OVERRIDE="$state" handle_wake "$reason" "$state"
  grep -F 'stale + terminal (already escalated by signal)' "$dir/daemon.log" >/dev/null \
    || fail "the fixture did not take the seen terminal self-handle path: $(cat "$dir/daemon.log")"
  [ ! -e "$state/.subsuper-dialog-$key" ] \
    || fail "a seen terminal dialog stale kept the saved name"
  [ ! -e "$state/.subsuper-stale-$key" ] \
    || fail "a seen terminal dialog stale recorded a wedge marker"
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "a seen terminal dialog stale escalated: $(cat "$state/.subsuper-escalations")"
  pass "a seen terminal status on the picker clears like a plain stale"
}

# The first stale wake after a new `done:` escalates from the status log, and
# that one line is all the captain gets, so it has to carry the name too.
test_dialog_name_joins_unseen_status_escalation() {
  local dir state win
  dir=$(make_supercase dialog-name-unseen)
  state="$dir/state"
  win="sess:fm-picker-new"
  fm_write_meta "$state/picker-new.meta" "window=$win" "backend=tmux"
  printf 'done: shipped the change\n' > "$state/picker-new.status"
  LOG="$dir/daemon.log" FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999999 \
    handle_wake "stale: $win (blocked-on-prompt: Claude background-task exit picker)" "$state"
  grep -F 'done: shipped the change' "$state/.subsuper-escalations" \
    | grep -F 'blocked-on-prompt: Claude background-task exit picker' >/dev/null \
    || fail "an unseen status escalation dropped the dialog name: $(cat "$state/.subsuper-escalations" 2>/dev/null)"
  pass "a dialog name joins the escalation of an unseen status"
}

test_dialog_name_survives_away_self_handle
test_seen_terminal_dialog_stale_clears_like_a_plain_stale
test_dialog_name_joins_unseen_status_escalation
test_dialog_name_after_demand_deep_inspection_still_escalates
