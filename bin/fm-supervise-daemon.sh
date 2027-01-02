#!/usr/bin/env bash
# fm-supervise-daemon.sh — presence-gated sub-supervisor (closes #27's P2).
#
# Wraps bin/fm-watch.sh: runs it as a child, presents and classifies every
# durable wake after an actionable close, acknowledges only after routing, and
# either SELF-HANDLES the routine majority in bash (no firstmate turn) or
# ESCALATES a batched, distilled digest to the supervisor endpoint on
# captain-relevant events plus bounded declared-wait rechecks. This is the
# token-efficient replacement for the prior always-inject daemon: routine
# signal/stale/heartbeat wakes cost zero firstmate context; routing is owned by
# .agents/skills/afk/SKILL.md (Classification policy).
# Escalated events reach the LLM as one pre-read digest per
# batch window. That digest is byte-bounded (see escalate_flush); when it cuts
# or omits anything it names a state/.subsuper-digests/ file holding every
# buffered event verbatim.
#
# PRESENCE-GATING (the /afk contract). The daemon is the away-mode engine: it
# injects ONLY when the durable away-mode flag state/.afk is present. Invoking
# the /afk skill sets that flag and starts this daemon; any real (unmarked)
# user message clears it and firstmate resumes full responsiveness.
# When afk is off, normal fm-watch.sh always-on triage is the active mechanism.
# Any buffered daemon escalations that remain while afk is off survive in
# state/.subsuper-escalations and are flushed on the next "while you were out"
# catch-up or when afk is re-entered.
#
# IN-BAND OPERATIONAL INPUT. bin/fm-operational-input.sh constructs every
# current daemon injection as the away-supervisor kind after the stable
# FM_OPERATIONAL_PREFIX. A human cannot type its leading U+2063 from a normal
# keyboard at the start of a message, and supported backends transport it as text.
# A primary harness that strips invisible characters from submitted prompts
# (fm_operational_harness_needs_record, Claude Code) instead receives the
# owner's record-backed doorbell: the envelope is written to this home's
# state/operational-inbox and only a plain doorbell line naming it is typed.
# Firstmate's contract: a message that starts with the current prefix, a
# legacy bare-marker daemon escalation, or a doorbell whose record this home
# holds (a verbatim pasted copy of a live doorbell included) is internal (stay
# afk); any other message means the captain is back
# (exit afk, flush catch-up, resume per-wake responsiveness). The prefix and busy-guard solve the same problem - the
# daemon and the human share one input channel - so they live together under
# /afk.
#
# Reliability model (see the /afk skill):
#   - Nothing is lost in away mode: while state/.afk exists, the watcher reverts
#     to daemon-owned one-shot behavior and enqueues every wake to
#     state/.wake-queue BEFORE advancing its suppression markers, so a
#     crash/restart/missed injection is recovered on the next fm-wake-drain.sh.
#     After a watcher cycle, the daemon handles every durable row through that
#     drain and acknowledges it only after routing completes.
#   - Fail-safe-to-escalate: any wake the classifier cannot confidently mark
#     routine is escalated.
#   - Bounded wedge latency: ordinary pane staleness without a declared wait escalates
#     only after it has been idle for STALE_ESCALATE_SECS
#     (configurable), rechecked once. A wedged crewmate is therefore detected
#     within STALE_ESCALATE_SECS + a tick, never lost. A declared wait - either a
#     paused: external wait or a verified captain-held transfer, per
#     fm-classify-lib.sh's combined predicate - instead gets its own longer
#     PAUSE_RESURFACE_SECS recheck, never a wedge escalation, whether its pane
#     reads idle or busy; only a status append that stops declaring the wait
#     ends that routing. A captain-held transfer is not rechecked at all while
#     an away record (state/.afk-contract, never quiet mode's) exists: nobody
#     is there to answer it, and the return brief lists it.
#     Crewmates are autonomous, so a delayed stale response does not stall a
#     healthy crewmate's own progress.
#     Buffered escalation delivery also has a max-defer alarm: if a digest stays
#     undelivered past FM_MAX_DEFER_SECS, the daemon retries a normal flush and
#     writes state/.subsuper-inject-wedged and attempts a configurable active
#     alert if submit still cannot be confirmed.
#   - Cheap heartbeat catch-all: every HEARTBEAT_SCAN_SECS the daemon greps the
#     state dir's task status logs for a captain-relevant line the per-wake
#     classifier might have missed (e.g. a status verb outside CAPTAIN_RE) and
#     escalates it.
#
# The robustness shell from the prior always-inject version is preserved:
# single-instance lock (portable helper, no flock dependency), crash-loop
# backoff, endpoint-gone guard, and a signal-trapped shutdown that flushes buffered
# escalations before exit.
#
# Usage: fm-supervise-daemon.sh
#          Long-lived background loop. Normally started by the /afk skill, which
#          sets state/.afk first.
#          --emit-alarm <summary> <marker>
#                                Post one summary through wedge_alarm_notify,
#                                titled as a primary permission prompt, and
#                                exit. Does not start the loop. bin/fm-prompt-alert.sh
#                                is the caller. The marker is only named in the
#                                no-channel log line; this mode does not write it.
#          Env knobs:
#          FM_SUPERVISOR_TARGET     supervisor endpoint target (override; otherwise
#                                   auto-discovered per backend - $TMUX_PANE
#                                   under tmux, "<session>:<pane-id>" from
#                                   $HERDR_PANE_ID under herdr,
#                                   "<session-uuid>:<block-uuid>" from
#                                   $REX_BLOCK and its resolved session under rex,
#                                   "<session>:<address>" from $HC_TERMINAL_ID
#                                   under hc, or the home's one live T3 thread -
#                                   then firstmate:0 fallback). Accepts a tmux
#                                   target, a herdr "<session>:<pane-id>", a rex
#                                   target, an hc "<session>:<address>", or a T3
#                                   thread id; which one it's read as is decided
#                                   by FM_SUPERVISOR_BACKEND (below),
#                                   independently.
#          FM_SUPERVISOR_BACKEND    supervisor endpoint BACKEND (tmux|herdr|rex|hc|t3code;
#                                   override; otherwise resolved by
#                                   bin/fm-supervisor-target-lib.sh - $TMUX_PANE
#                                   selects tmux, $HERDR_ENV=1 selects herdr,
#                                   TERM_PROGRAM=rex selects rex, the hc
#                                   terminal marker pair selects hc, then T3
#                                   discovery behind its explicit-selection gate
#                                   - falling back to tmux).
#                                   zellij, orca, cmux, paseo, and tern are not yet
#                                   supported as supervisor backends; the daemon
#                                   refuses loudly at startup rather than trying
#                                   tmux primitives against an unsupported endpoint.
#          FM_INJECT_SKIP           |-prefixes force-self-handle bypassing
#                                   classification (default "heartbeat"); empty
#                                   disables. Use sparingly: it overrides the
#                                   captain-relevant escalation for matching
#                                   kinds.
#          FM_STALE_ESCALATE_SECS   idle seconds before a stale pane escalates
#                                   as a possible wedge (default 240)
#          FM_PAUSE_RESURFACE_SECS  seconds a declared wait stays declared,
#                                   idle or busy, before it re-surfaces as a
#                                   recheck (default 14400, four hours); an
#                                   `until` time cannot extend this bound, and a
#                                   captain-held transfer is never rechecked
#                                   while an away record exists
#          FM_ESCALATE_BATCH_SECS   buffer window for batched escalation
#                                   digests; 0 = flush immediately (default 90)
#          FM_HEARTBEAT_SCAN_SECS   cadence for the catch-all status scan
#                                   (default 300)
#          FM_HOUSEKEEPING_TICK     seconds between housekeeping passes while
#                                   the watcher is mid-cycle (default 15)
#          FM_BUSY_REGEX            optional rendered busy-signature override
#                                   for delivery guards and Grok's fallback
#          FM_COMPOSER_IDLE_RE      optional shared classifier override; see
#                                   docs/configuration.md for its safety gates
#          FM_MAX_DEFER_SECS        max seconds a buffered escalation may sit
#                                   undelivered before one normal flush attempt;
#                                   if that cannot confirm a submit, a wedge
#                                   alarm fires (default 300; 0 disables)
#          FM_WEDGE_ALARM_CHANNEL   override config/wedge-alarm with a single
#                                   active-alert directive for that wedge alarm
#                                   (off|auto|osascript|herdr|rex|command:<cmd>). An
#                                   absent file/var means auto: on macOS that is
#                                   an OS-level notification, so the alarm is
#                                   never silent. See wedge_alarm_notify below
#                                   and docs/configuration.md.
#          FM_WEDGE_ALARM_EXEC      notifier seam: when set, every notifier
#                                   channel routes through this command as
#                                   `<cmd> <channel> <summary>` instead of
#                                   invoking its real notifier; "discard" fires
#                                   nothing. Unset in production. When SOURCED the
#                                   daemon defaults this to "discard" so no test
#                                   can post a real notification (wedge_alarm_emit
#                                   and the library-mode guard at the foot).
#          FM_WEDGE_ALARM_TIMEOUT_SECS seconds allowed for each notifier before
#                                   its watchdog terminates it and continues to the
#                                   next channel (default 10; invalid/zero uses the
#                                   default).
#          FM_INJECT_CONFIRM_RETRIES Enter-retry attempts on a swallowed Enter
#                                   (default 3); the digest is typed once, only
#                                   Enter is retried. Composer-empty detection is
#                                   structural and style-aware (bin/fm-tmux-lib.sh):
#                                   it drops dim/faint ghost text and strips the
#                                   harness's box borders before deciding, so a
#                                   ghost-only or bordered-but-empty composer is
#                                   not misread as pending input.
#          FM_INJECT_CONFIRM_SLEEP  seconds between daemon submit checks
#                                   (default 0.5)
#          FM_LOG_MAX_BYTES / FM_LOG_KEEP_LINES / FM_CRASH_*  log + crash guards
#          FM_STATE_OVERRIDE        alternate state dir (testing)
#          Logs each wake to state/.supervise-daemon.log (size-capped). Single
#          instance via portable lock on state/.supervise-daemon.lock. Trapped
#          SIGTERM/SIGINT shut down within ~1s, flush escalations, release the
#          lock. A crashing fm-watch.sh is logged and restarted, never killing
#          the daemon; a tight crash-restart spin is detected and backed off.
#          While handling a drained batch, identical signal payloads are classified
#          once per successful handling, not once per task-keyed queue row. Each
#          successful handling refreshes .last-watcher-beat while the child is
#          between cycles; failure or merely staying alive never refreshes it.
set -u

FM_DAEMON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$FM_DAEMON_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"

# Shared tmux pane primitives for supervisor injection (busy/composer detection
# + verify-retry submit). Sourced at top level so BOTH the executed daemon and
# the unit tests (which source this file for its pure functions) get the
# corrected composer detection. Stale task rechecks use fm-backend.sh below.
# shellcheck source=bin/fm-tmux-lib.sh
. "$FM_DAEMON_DIR/fm-tmux-lib.sh"

# shellcheck source=bin/fm-backend.sh
. "$FM_DAEMON_DIR/fm-backend.sh"
# shellcheck source=bin/fm-watch-key-lib.sh
. "$FM_DAEMON_DIR/fm-watch-key-lib.sh"

# Canonical construction and parsing for every Firstmate operational input.
# shellcheck source=bin/fm-operational-input.sh
. "$FM_DAEMON_DIR/fm-operational-input.sh"

# Shared wake classifier (last_status_line, status_is_captain_relevant,
# window_to_task, and the status-span reader). The SAME library backs the
# always-on watcher's triage, so the captain-relevant verb set and the
# classification predicates have exactly one definition.
# shellcheck source=bin/fm-classify-lib.sh
. "$FM_DAEMON_DIR/fm-classify-lib.sh"
# The away-posture record owner: while state/.afk-contract exists an item held
# for the captain is never rechecked (the watcher applies the same rule).
# shellcheck source=bin/fm-afk-contract.sh
. "$FM_DAEMON_DIR/fm-afk-contract.sh"

# Supervisor-pane discovery (FM_SUPERVISOR_TARGET_DEFAULT,
# FM_SUPERVISOR_BACKEND_DEFAULT, discover_supervisor_target,
# discover_supervisor_backend). Shared with the script-owned away launcher
# (bin/fm-afk-launch.sh) so the captain-pane resolution has exactly one owner.
# shellcheck source=bin/fm-supervisor-target-lib.sh
. "$FM_DAEMON_DIR/fm-supervisor-target-lib.sh"

# The single owner of semantic busy state for recorded tasks
# (fm_busy_classify).
# shellcheck source=bin/fm-busy-lib.sh
. "$FM_DAEMON_DIR/fm-busy-lib.sh"

# --- tunables ---------------------------------------------------------------
# Supervisor backends this daemon knows how to inject into today. rex and hc go
# through the same dispatcher primitives as herdr (bin/backends/rex.sh,
# bin/backends/hc.sh); an hc endpoint is also read only while its core socket
# accepts connections (supervisor_target_exists), because any hc call starts a
# missing core. zellij, orca, cmux, paseo, and tern are real backends elsewhere
# in firstmate (bin/fm-backend.sh) but this daemon has no verified composer/busy
# primitives wired up for them yet - see docs/herdr-backend.md and AGENTS.md
# section 4's harness-verification discipline. Selecting one refuses loudly at startup
# instead of silently running tmux primitives against a pane that is not a tmux
# pane. t3code injects through the adapter's t3_thread_send, with its
# thread status table as the busy verdict. Keep the hc transport enabled here
# alongside the backends declared by the shared supervisor capability.
fm_daemon_supports_supervisor_backend() {  # <backend>
  [ "$1" = hc ] || fm_backend_capable "$1" supervisor
}

# Use FM_BACKEND_KNOWN order for the startup refusal.
FM_SUPERVISOR_SUPPORTED_BACKENDS=
for _fm_supervisor_backend in $FM_BACKEND_KNOWN; do
  if fm_daemon_supports_supervisor_backend "$_fm_supervisor_backend"; then
    FM_SUPERVISOR_SUPPORTED_BACKENDS="${FM_SUPERVISOR_SUPPORTED_BACKENDS:+$FM_SUPERVISOR_SUPPORTED_BACKENDS }$_fm_supervisor_backend"
  fi
done
unset _fm_supervisor_backend
INJECT_SKIP_DEFAULT="heartbeat"
STALE_ESCALATE_SECS_DEFAULT=240
ESCALATE_BATCH_SECS_DEFAULT=90
HEARTBEAT_SCAN_SECS_DEFAULT=300
HOUSEKEEPING_TICK_DEFAULT=15
# Max time a buffered escalation may sit undelivered before the daemon retries
# the normal flush path and, if that cannot confirm a submit, raises a loud wedge
# alarm. The escape hatch makes a guard false-positive visible instead of silent.
MAX_DEFER_SECS_DEFAULT=300
WEDGE_ALARM_TIMEOUT_SECS_DEFAULT=10
WEDGE_ALARM_LAST_EPOCH=0
WEDGE_ALARM_NOTIFIER_PID=
# Why the latest delivery attempt did not land; the wedge alarm reports it.
INJECT_LAST_FAILURE=
# 1 once the latest delivery attempt reached the submit primitive.
INJECT_SUBMIT_ATTEMPTED=0
# The latest submit's verdict and the exact text it submitted.
INJECT_LAST_VERDICT=
INJECT_SENT_MSG=
# The captain-relevant verb set and the status classifiers (last_status_line,
# status_is_captain_relevant, window_to_task, and the status-span reader) now
# live in bin/fm-classify-lib.sh, shared with the always-on watcher.
# Composer-empty detection, submit acknowledgement, and the harness-scoped
# supervisor-pane busy guard live in bin/fm-tmux-lib.sh.
# FM_BUSY_REGEX also overrides Grok's isolated task-state fallback.
INJECT_FAIL_SLEEP_DEFAULT=30
INJECT_CONFIRM_RETRIES_DEFAULT=3
INJECT_CONFIRM_SLEEP_DEFAULT=0.5
CRASH_THRESHOLD_DEFAULT=10
CRASH_WINDOW_DEFAULT=60
CRASH_BACKOFF_DEFAULT=60
CRASH_NORMAL_SLEEP_DEFAULT=5
LOG_MAX_BYTES_DEFAULT=1048576
LOG_KEEP_LINES_DEFAULT=2000

# --- presence-gating --------------------------------------------------------
# bin/fm-operational-input.sh owns the U+2063 FIRSTMATE_OP bytes and typed
# away-supervisor construction. The away-exit predicate intentionally retains
# its landed leading-U+2063 compatibility behavior.
AFK_FLAG_NAME=".afk"

# Resolve the effective state dir. FM_STATE_OVERRIDE wins (testing); otherwise
# $FM_HOME/state. Kept as a function so the pure
# classifiers can take an explicit state arg without depending on globals.
_state_root() { printf '%s' "${FM_STATE_OVERRIDE:-$FM_HOME/state}"; }

# --- portable stat (same trap as fm-watch.sh: no `stat -f || stat -c`) -------
if [ "$(uname)" = Darwin ]; then
  _stat_file_mtime() { /usr/bin/stat -f %m "$1" 2>/dev/null; }
else
  _stat_file_mtime() { stat -c %Y "$1" 2>/dev/null; }
fi
_now() { date +%s; }
_file_age() {  # seconds since mtime; very large if missing
  local f=$1 m
  m=$(_stat_file_mtime "$f") || { echo 999999; return; }
  echo $(( $(_now) - m ))
}

_hash_text() {
  if command -v md5 >/dev/null 2>&1; then printf '%s' "$1" | md5 -q
  else printf '%s' "$1" | md5sum | cut -d ' ' -f1; fi
}

# --- presence-gating helpers (PURE-ish: side-effect-free reads of state) -----
# afk_active: 0 if the durable away-mode flag exists, 1 otherwise.
afk_active() {  # <state>
  [ -e "$1/$AFK_FLAG_NAME" ]
}

# afk_enter / afk_exit: write/clear the away-mode flag. Called by the /afk
# skill (enter) and by firstmate on user return (exit). Durable: a plain file,
# so recovery (§5) re-enters afk if it is present after a restart.
afk_enter() {  # <state>
  mkdir -p "$1"
  date '+%s' > "$1/$AFK_FLAG_NAME"
}

afk_exit() {  # <state>
  rm -f "$1/$AFK_FLAG_NAME"
}

# should_exit_afk: encodes firstmate's afk-exit contract as a testable function.
#   away posture inactive   -> 1 (nothing to exit; the posture is the record
#                              bin/fm-afk-contract.sh owns, or the legacy flag)
#   message has marker, or is a doorbell for a record in this home
#                           -> 1 (internal escalation; stay afk)
#   message is /afk command -> 1 (re-entering/extending afk; stay afk)
#   anything else           -> 0 (captain is back; exit afk)
# Bias toward exit: only the marker, a doorbell this home's record backs, and an
# explicit /afk invocation keep afk alive. A false exit is self-correcting (the
# captain re-runs /afk).
should_exit_afk() {  # <state> <message-text>
  local state=$1 msg=$2
  afk_active "$state" || fm_afk_contract_present "$state" || return 1
  message_is_injection "$msg" "$state" && return 1
  case "$msg" in
    /afk*) return 1 ;;
  esac
  return 0
}

# message_is_injection: 0 if the given message text starts with the sentinel
# marker, or is a record-backed doorbell whose record sits in <state>'s own
# operational inbox (a daemon escalation), 1 otherwise (a real user message). Firstmate's
# afk-exit contract uses this: a marker or backed doorbell stays afk; other
# messages return the captain. Bias ambiguous cases toward exit (a false exit
# is self-correcting).
message_is_injection() {  # <message-text> [state]
  # The record resolver writes its validated kind through this output variable.
  # shellcheck disable=SC2034
  local msg=$1 state=${2:-$(_state_root)} record_kind
  [ -n "$msg" ] || return 1
  case "$msg" in
    "$FM_INJECT_MARK"*) return 0 ;;
  esac
  fm_operational_doorbell_kind "$msg" "$state" record_kind
}

# strip_injection_marker: remove a current typed away envelope, the landed
# untyped FIRSTMATE_OP prefix, or the legacy bare sentinel. Current grammar is
# delegated to its owner rather than reimplemented here.
strip_injection_marker() {  # <message-text>
  local msg=$1 body
  if fm_operational_input_body "$msg" body; then
    printf '%s' "$body"
    return
  fi
  case "$msg" in
    "$FM_OPERATIONAL_PREFIX"*) msg=${msg#"$FM_OPERATIONAL_PREFIX"} ;;
    "$FM_INJECT_MARK"*) msg=${msg#"$FM_INJECT_MARK"} ;;
  esac
  printf '%s' "$msg"
}

# Collapse all newlines to a literal " - " separator so the injected digest is
# a single line. Submission via send-keys + Enter is then unambiguous regardless
# of how the target TUI handles embedded newlines in its composer.
_collapse_newlines() {  # <text>
  local s=$1
  s=${s//$'\n'/ - }
  printf '%s' "$s"
}

# discover_supervisor_target / discover_supervisor_backend are owned by
# bin/fm-supervisor-target-lib.sh (sourced above). fm_super_main below calls
# them exactly as before; the away launcher reuses the identical resolution to
# pass the captain pane in as FM_SUPERVISOR_TARGET.

# --- classification helpers (PURE: no side effects, testable) ---------------
# last_status_line, status_is_captain_relevant, window_to_task, and the
# status-span reader come from bin/fm-classify-lib.sh (sourced above),
# the single classifier shared with bin/fm-watch.sh. The decision-string wrappers
# and dedup state below layer the daemon's escalation-digest concerns on top.
#
# Decision protocol: every classifier prints exactly one line on stdout of the
# form "<action>|<distilled>" where action is "self" or "escalate". The distilled
# field for "self" is informational (logged); for "escalate" it is the pre-read
# summary firstmate would otherwise have to re-read.

classify_signal() {  # <reason-after-colon> <state>
  local reason=$1 state=$2 f last event record rest endpoint ident rc distilled="" rel="" seen_rel="" task sig marker
  for f in $reason; do
    case "$f" in *.status) ;; *) continue ;; esac
    [ -e "$f" ] || [ -L "$f" ] || continue
    task=$(basename "$f"); task="${task%.status}"
    reconcile_overdue_pause "$state" "$task" || true
    record=$(status_span_first_actionable_record "$f" \
      "$(status_seen_offset "$state" "$task")" '' '' \
      "$(overdue_delivered_key "$state" "$task")")
    rc=$?
    [ "$rc" -eq 1 ] && [ -z "$record" ] && continue
    if [ "$rc" -eq 2 ]; then
      sig=$(status_observed_signature "$f")
      marker=$(_seen_status_path "$state" "$task")
      status_presentation_marker_reported_matches "$marker" "$sig" && continue
      distilled="${distilled}$(basename "$f"): unreadable status span | "
      [ -n "${FM_STATUS_SPAN_ENDPOINT_FILE:-}" ] \
        && printf 'ERROR\t%s\t%s\n' "$task" "$sig" >> "$FM_STATUS_SPAN_ENDPOINT_FILE"
      rel=1
      continue
    fi
    endpoint=${record%%$'\t'*}
    rest=${record#*$'\t'}; ident=${rest%%$'\t'*}
    [ -n "${FM_STATUS_SPAN_ENDPOINT_FILE:-}" ] \
      && printf '%s\t%s\t%s\n' "$task" "$endpoint" "$ident" >> "$FM_STATUS_SPAN_ENDPOINT_FILE"
    if [ "$rc" -eq 0 ]; then
      event=${rest#*$'\t'}
      distilled="${distilled}$(basename "$f"): ${event} | "
      rel=1
      continue
    fi
    last=$(last_status_line "$f")
    [ -n "$last" ] || continue
    distilled="${distilled}$(basename "$f"): ${last} | "
    # Nothing captain-relevant is left ahead of the recorded offset. When the log
    # nonetheless ends on a captain-relevant line, this signal is a re-notification
    # of something already escalated, not a routine one; position is the whole
    # dedupe, so no separate seen-marker comparison is needed.
    status_is_captain_relevant "$last" && seen_rel=1
  done
  # strip a trailing " | " separator so the distilled line is clean
  distilled="${distilled% | }"
  if [ -n "$rel" ]; then
    printf 'escalate|%s' "$distilled"
  elif [ -n "$seen_rel" ]; then
    # Already escalated by the per-wake path or the catch-all scan; self-handle
    # to avoid a duplicate entry in the digest.
    printf 'self|signal already escalated (catch-all scan): %s' "$distilled"
  else
    printf 'self|routine signal: %s' "$distilled"
  fi
}

# classify_stale decides the WAKE itself (one-shot per distinct hash). On a
# first sight of a non-terminal stale it returns "self" and the caller records a
# timestamp marker; persistence is escalated by housekeeping's recheck, not here.
classify_stale() {  # <window> <state> [<span-record> <span-status>]
  local win=$1 state=$2 record=${3-} rc=${4-} task last declared event rest
  task=$(window_to_task "$win" "$state")
  if [ -z "$rc" ]; then
    reconcile_overdue_pause "$state" "$task" || true
    record=$(status_span_first_actionable_record "$state/$task.status" \
      "$(status_seen_offset "$state" "$task")" '' '' \
      "$(overdue_delivered_key "$state" "$task")")
    rc=$?
  fi
  last=$(last_status_line "$state/$task.status")
  if [ "$rc" -eq 2 ]; then
    printf 'escalate|unreadable status span for %s' "$task"
    return
  fi
  if [ "$rc" -eq 0 ]; then
    rest=${record#*$'\t'}
    event=${rest#*$'\t'}
    printf 'escalate|stale + actionable status: %s' "$event"
    return
  fi
  declared=$(status_declared_wait_line "$state/$task.status")
  if [ -n "$declared" ] && status_is_paused_or_captain_held "$declared"; then
    # A DECLARED external-wait pause or a verified captain-held transfer
    # (fm-classify-lib.sh owns which declarations qualify): an idle pane is
    # EXPECTED, so this is not a wedge. The caller records a pause marker (long
    # re-surface cadence in housekeeping) rather than a wedge stale marker. Cheap:
    # a status-file read, no fm-crew-state.sh call, mirroring the
    # daemon's existing status-log classification.
    printf 'pause|paused (awaiting external), rechecked on a long cadence: %s' "$declared"
    return
  fi
  if [ -n "$last" ] && status_is_captain_relevant "$last"; then
    # Independent of free-text captain-relevant matching: a nonterminal progress
    # verb (working:) must never take the terminal stale path. Seen-status dedupe
    # must not permanently suppress or clear possible-wedge aging merely because
    # prose once looked captain-relevant. Real terminal verbs and legacy free-text
    # captain lines without those verbs keep the terminal escalate/dedupe path.
    if ! status_is_terminal_verb "$last"; then
      case "$(status_line_verb "$last")" in
        working|resolved|captain-held)
          printf 'self|transient stale (%s): %s' "$win" "$last"
          return
          ;;
      esac
    fi
    printf 'self|stale + terminal (already escalated by signal): %s' "$last"
    return
  fi
  # Non-terminal (or no status): defer to the persistence recheck. The caller
  # records/refreshes the stale marker so housekeeping can age it.
  printf 'self|transient stale (%s): %s' "$win" "${last:-no status}"
}

classify_check() {  # <full reason>  — check scripts print only when firstmate should wake
  printf 'escalate|%s' "$1"
}

classify_heartbeat() {
  # The wake itself is routine; the catch-all scan runs separately in
  # housekeeping on the HEARTBEAT_SCAN_SECS cadence.
  printf 'self|heartbeat (catch-all scan runs in housekeeping)'
}

# Anything unrecognized is escalated (fail-safe). A delivered unknown wake is
# acknowledged by its exact distilled line in state/.subsuper-unknown-acked, so
# that same identity does not escalate again in this away session; the away
# entry and return paths clear that file. An identity still only buffered,
# or never successfully flushed, is not acknowledged and still escalates.
classify_unknown() {  # <reason>
  printf 'escalate|unknown wake: %s' "$1"
}

# Exact distilled line of an unknown-wake escalation, or nothing.
unknown_wake_line() {  # <item>
  case "$1" in
    "unknown wake: "*) printf '%s' "$1"; return 0 ;;
  esac
  return 1
}

unknown_wake_acknowledged() {  # <state> <line>
  local ack="$1/.subsuper-unknown-acked"
  [ -f "$ack" ] || return 1
  grep -Fxq -- "$2" "$ack"
}

# Record every unknown-wake line from a flush that already reached the supervisor.
# Ordinary escalation lines are left alone.
unknown_wake_acknowledge_flushed() {  # <state> <buffer>
  local state=$1 buf=$2 line
  while IFS= read -r line || [ -n "$line" ]; do
    unknown_wake_line "$line" >/dev/null || continue
    unknown_wake_acknowledged "$state" "$line" && continue
    printf '%s\n' "$line" >> "$state/.subsuper-unknown-acked" || return 1
  done < "$buf"
}

# --- stale marker + escalation buffer (stateful, but via explicit state dir) -
# Marker:   state/.subsuper-stale-<key>   contains the epoch first seen idle.
# Reported: state/.subsuper-reported-stale-<key> records an unknown-state alert.
# Dialog:   state/.subsuper-dialog-<key>   the blocking-dialog name copied off a
#           self-handled stale wake, so the persistence line can still say it.
#           A terminal status still clears the stale marker, and this file goes
#           with it. The watcher also removes it when the pane no longer shows
#           the dialog.
# Buffer:   state/.subsuper-escalations    one distilled line per escalation.
# Seen:     state/.subsuper-seen-status-<task>  last reported file signature and
#           classified byte offset, so failures and events do not re-fire while
#           unread bytes remain recoverable.

_stale_key() { printf '%s' "$1" | tr ':/.' '___'; }

stale_marker_record() {  # <window> <state>  — create if absent
  local win=$1 state=$2 key marker
  key=$(_stale_key "$(window_to_task "$win" "$state")")
  marker="$state/.subsuper-stale-$key"
  if [ ! -e "$marker" ]; then
    rm -f "$state/.subsuper-reported-stale-$key"
    _now > "$marker"
  fi
}

stale_marker_remove() {  # <window> <state>
  stale_marker_remove_key "$(_stale_key "$(window_to_task "$1" "$2")")" "$2"
}

stale_marker_remove_key() {  # <key> <state>
  rm -f "$2/.subsuper-stale-$1" "$2/.subsuper-dialog-$1" "$2/.subsuper-reported-stale-$1"
}

# The name a stale detail carried after "blocked-on-prompt: ". The trailing
# parenthesis from the reason's one parenthetical is not part of the name.
stale_dialog_name() {  # <stale-detail>
  local detail=$1 name
  case "$detail" in
    *'blocked-on-prompt: '*) ;;
    *) return 1 ;;
  esac
  name=${detail##*blocked-on-prompt: }
  name=${name%)}
  [ -n "$name" ] || return 1
  printf '%s' "$name"
}

# Pause marker: state/.subsuper-paused-<key> holds the epoch a declared wait (a
# paused: external wait or a verified captain-held transfer) was first observed
# declared, whether its pane read idle or busy. Housekeeping ages it against
# PAUSE_RESURFACE_SECS (much longer than a wedge) and re-surfaces the wait once
# per window. Recording is create-if-absent so the timestamp is stable across a
# churny pane (many distinct stale hashes map to one marker), keeping the cadence
# hash-immune.
pause_marker_record() {  # <window> <state> - create if absent
  local win=$1 state=$2 key marker
  key=$(_stale_key "$(window_to_task "$win" "$state")")
  marker="$state/.subsuper-paused-$key"
  [ -e "$marker" ] || _now > "$marker"
}

pause_marker_remove() {  # <window> <state>
  local win=$1 state=$2 key
  key=$(_stale_key "$(window_to_task "$win" "$state")")
  rm -f "$state/.subsuper-paused-$key" "$state/.subsuper-pause-until-due-$key"
}

clear_pause_tracking() {  # <window> <state>
  local win=$1 state=$2 task key watcher_key
  task=$(window_to_task "$win" "$state")
  key=$(_stale_key "$task")
  watcher_key=$(window_key "$win")
  # This list mirrors the watcher's own per-window markers, cap markers included:
  # releasing a window's wedge timer and escalation count releases them with it,
  # which is what bin/fm-watch.sh's wedge_episode_end does on the routes that
  # end an episode there. A marker missing from either list outlives a release
  # the other already made, and a cap marker that does outlives its window for
  # the whole horizon.
  rm -f "$state/.subsuper-paused-$key" "$state/.subsuper-pause-until-due-$key" "$state/.subsuper-stale-$key" \
    "$state/.subsuper-dialog-$key" \
    "$state/.subsuper-reported-stale-$key" \
    "$state/.paused-$watcher_key" "$state/.paused-rechecked-$watcher_key" "$state/.paused-resurfaced-$watcher_key" \
    "$state/.stale-$watcher_key" "$state/.stale-since-$watcher_key" "$state/.wedge-escalations-$watcher_key" \
    "$state/.wedge-permanent-$watcher_key" \
    "$state/.wedge-terminal-queued-$watcher_key" \
    "$state/.wedge-rollback-failed-$watcher_key" \
    "$state/.writing-since-$watcher_key" "$state/.writing-resurfaced-$watcher_key" \
    "$state/.validating-since-$watcher_key" "$state/.validating-resurfaced-$watcher_key" \
    "$state/.waiting-resurfaced-$watcher_key" "$state/.guard-deferrals-$watcher_key"
}

reconcile_pause_tracking() {  # <window> <state> <last-status-line>
  local win=$1 state=$2 last=$3 task key marker watcher_key
  task=$(window_to_task "$win" "$state")
  key=$(_stale_key "$task")
  marker="$state/.subsuper-paused-$key"
  watcher_key=$(window_key "$win")
  if status_is_paused_or_captain_held "$last"; then
    stale_marker_remove "$win" "$state"
    pause_marker_record "$win" "$state"
  elif [ -e "$marker" ] || [ -e "$state/.paused-$watcher_key" ]; then
    clear_pause_tracking "$win" "$state"
  fi
}

migrate_watcher_pause_markers() {  # <state>
  local state=$1 meta win task key last watcher_key
  for meta in "$state"/*.meta; do
    [ -e "$meta" ] || continue
    win=$(fm_backend_target_of_meta "$meta")
    [ -n "$win" ] || continue
    task=$(basename "$meta"); task=${task%.meta}
    key=$(_stale_key "$task")
    watcher_key=$(window_key "$win")
    last=$(status_declared_wait_line "$state/$task.status")
    if status_is_paused_or_captain_held "$last" || [ -e "$state/.subsuper-paused-$key" ] || [ -e "$state/.paused-$watcher_key" ]; then
      reconcile_pause_tracking "$win" "$state" "$last"
    fi
  done
}

sync_pause_markers_from_signal() {  # <state> <signal files>
  local state=$1 paths=$2 f last task win
  local -a files
  read -r -a files <<<"$paths"
  for f in "${files[@]}"; do
    case "$f" in *.status) ;; *) continue ;; esac
    [ -e "$f" ] || continue
    last=$(status_declared_wait_line "$f")
    task=$(basename "$f"); task=${task%.status}
    win=$(window_for_task "$task" "$state" 2>/dev/null || true)
    [ -n "$win" ] || continue
    reconcile_pause_tracking "$win" "$state" "$last"
  done
}

_seen_status_path() {  # <state> <task>
  status_daemon_seen_marker_path "$1" "$2"
}

# The byte offset in <task>'s status log through which this daemon has
# successfully classified content, or 0 when it has no usable position.
# A position rather than an event line prevents both a later routine append from
# hiding earlier events and repeated event text from suppressing a new occurrence.
# An absent, malformed, identity-mismatched, or legacy marker reads 0, so the
# whole log is classified and uncertainty prefers a duplicate over event loss.
status_seen_offset() {  # <state> <task>
  status_presentation_marker_offset "$(_seen_status_path "$1" "$2")" "$1/$2.status"
}

# Commit <task>'s successfully classified endpoint, so the heartbeat catch-all
# scan does not re-read events already handled by the per-wake or scan path.
mark_status_seen() {  # <state> <task> <captured-end-offset> <captured-identity>
  status_presentation_marker_commit "$(_seen_status_path "$1" "$2")" \
    "$1/$2.status" "$3" "$4"
}

# Advance the offset for every task a per-wake classification escalated, so the
# catch-all scan does not re-escalate the same events within HEARTBEAT_SCAN_SECS.
# An ERROR row names a task whose log could not be classified and carries the
# observed file signature.
# Recording that signature bounds the report while leaving its classification
# position unchanged, so readable recovery resumes from the last proven byte.
mark_escalated_seen() {  # <state> <captured-endpoint-file>
  local state=$1 capture=$2 task endpoint ident rc=0
  [ -f "$capture" ] || return 1
  while IFS=$(printf '\t') read -r task endpoint ident; do
    [ -n "$task" ] || continue
    if [ "$task" = ERROR ]; then
      status_presentation_marker_report "$(_seen_status_path "$state" "$endpoint")" "$ident" || rc=1
      continue
    fi
    mark_status_seen "$state" "$task" "$endpoint" "$ident" || rc=1
  done < "$capture"
  return "$rc"
}

# Busy and composer-empty detection form the injection boundary.
# These thin wrappers keep the daemon's call sites and unit tests stable.
#
# pane_input_pending returns 0 unless the composer is positively proven empty.
# This includes real unsubmitted text, ambiguous structure, unreadable state,
# blank or otherwise unidentified rows (the strict container-proof rule owned
# by bin/fm-composer-lib.sh), and future verdicts. The detector drops
# dim/faint ghost text and strips the harness's composer box borders, so an
# aligned ghost-only or idle bordered claude composer ("│ > … │") is correctly
# proven empty while a modal dialog or dead shell never is.
# pane_is_busy / pane_input_pending: BACKEND-AWARE (dispatch goes through
# bin/fm-backend.sh's generic per-backend primitives rather than a hand-rolled
# case statement here). <backend> defaults to tmux when omitted, so every
# existing caller/test that passes only <target> is unaffected.
#
# This rendered reader applies only to a supervisor pane during away-mode
# injection. It never classifies a recorded worker task. The detected primary
# harness selects exactly one signature, so output from another harness cannot
# make the primary read busy.
#
# A daemon launched in its own terminal (bin/fm-afk-launch.sh) is outside the
# captain's process tree, so the launcher names the captain's harness in
# FM_DAEMON_PRIMARY_HARNESS; detection covers a harness-native daemon.
# Resolved lazily and memoized: harness detection walks process ancestry, which
# is too heavy to pay on every source of this library (the unit tests and the
# launcher source it purely for its pure functions).
fm_daemon_primary_harness() {
  if [ -z "${FM_DAEMON_PRIMARY_HARNESS:-}" ]; then
    FM_DAEMON_PRIMARY_HARNESS=$("$FM_DAEMON_DIR/fm-harness.sh" 2>/dev/null || printf 'unknown')
    [ -n "$FM_DAEMON_PRIMARY_HARNESS" ] || FM_DAEMON_PRIMARY_HARNESS=unknown
  fi
  printf '%s' "$FM_DAEMON_PRIMARY_HARNESS"
}

# supervisor_target_exists: the supervisor endpoint still exists on <backend>.
# Every backend answers through fm_backend_target_exists; an hc target must
# first have a core accepting connections (fm_supervisor_hc_core_live), so a
# captain core that died reads as gone instead of being restarted empty by the
# `hc get` behind the existence read. Terminal addresses are per-core, so once
# startup has recorded SUPERVISOR_HC_CORE_ID, a live core with another id is
# refused and SUPERVISOR_TARGET_REFUSAL says why; it is empty for a gone target.
SUPERVISOR_HC_CORE_ID=
SUPERVISOR_TARGET_REFUSAL=
supervisor_target_exists() {  # <backend> <target>
  local core FM_BACKEND_HC_REQUIRE_CORE=
  SUPERVISOR_TARGET_REFUSAL=
  if [ "$1" = hc ]; then
    fm_supervisor_hc_core_live "$2" || return 1
    if [ -n "$SUPERVISOR_HC_CORE_ID" ]; then
      fm_backend_source hc || return 1
      core=$(fm_backend_hc_core_id "${2%%:*}")
      if [ "$core" != "$SUPERVISOR_HC_CORE_ID" ]; then
        SUPERVISOR_TARGET_REFUSAL="the hc core now serving session ${2%%:*} (${core:-no id reported}) is not the core $SUPERVISOR_HC_CORE_ID proved at startup, so $2 may be another terminal"
        return 1
      fi
      FM_BACKEND_HC_REQUIRE_CORE=$SUPERVISOR_HC_CORE_ID
    fi
  fi
  fm_backend_target_exists "$1" "$2"
}

pane_is_busy() {  # <target> [backend]
  local target=$1 backend=${2:-tmux} native tail40 harness
  # T3 has no rendered busy fallback, so require positive proof that the
  # thread is settled and not waiting on a pending request, which the busy
  # table reads as idle.
  if [ "$backend" = t3code ]; then
    fm_backend_source t3code || return 0
    case "$(fm_backend_t3code_probe "$target")" in
      idle|ready|interrupted) return 1 ;;
    esac
    return 0
  fi
  harness=$(fm_daemon_primary_harness)
  # hc's native status stays `working` while a finished Claude turn still has a
  # background shell, which includes this daemon when the primary launched it,
  # so a Claude primary on hc is judged by its rendered busy line alone.
  native=unknown
  [ "$backend" = hc ] && [ "$harness" = claude ] \
    || native=$(fm_backend_busy_state "$backend" "$target" 2>/dev/null)
  case "$native" in
    busy) return 0 ;;
  esac
  tail40=$(fm_backend_capture "$backend" "$target" 40 2>/dev/null) || return 1
  printf '%s' "$tail40" | grep -v '^[[:space:]]*$' | tail -12 \
    | fm_busy_lines_match "$harness"
}

# pane_input_pending dispatches through fm_backend_composer_state and treats
# every verdict except exact empty as unsafe. inject_msg reads the full verdict
# directly and applies the same positive-proof boundary.
pane_input_pending() {  # <target> [backend]
  local target=$1 backend=${2:-tmux}
  [ "$(fm_backend_composer_state "$backend" "$target" 2>/dev/null)" != empty ]
}

task_window_backend() {  # <window> <state>
  local win=$1 state=$2 task meta
  task=$(window_to_task "$win" "$state")
  meta="$state/$task.meta"
  fm_backend_of_meta "$meta"
}

task_window_harness() {  # <window> <state>
  local win=$1 state=$2 task meta
  task=$(window_to_task "$win" "$state")
  meta="$state/$task.meta"
  grep '^harness=' "$meta" 2>/dev/null | cut -d= -f2- || true
}

# stale_window_is_busy: 0 when the semantic busy-state contract
# (bin/fm-busy-lib.sh) reports busy, 2 when the endpoint is gone, 3 for T3
# native uncertainty, and 1 otherwise. Uncertainty cannot prove work resumed.
# A T3 thread is gone only when the adapter reads it missing (archived or 404);
# its verdict is native, so a failed transcript read is uncertainty, not removal.
# Other backends treat a failed capture as gone.
stale_window_is_busy() {  # <window> <state>
  local win=$1 state=$2 backend harness label task tail40='' verdict
  backend=$(task_window_backend "$win" "$state")
  harness=$(task_window_harness "$win" "$state")
  task=$(window_to_task "$win" "$state")
  label="fm-$task"
  if [ "$backend" = t3code ]; then
    [ "$(fm_backend_agent_state "$backend" "$win" 2>/dev/null)" != missing ] || return 2
  else
    tail40=$(fm_backend_capture "$backend" "$win" 40 "$label" 2>/dev/null) || return 2
  fi
  verdict=$(fm_busy_classify "$backend" "$win" "$harness" "$task" "$state" "$tail40")
  case "$verdict" in
    busy\ *) return 0 ;;
    unknown\ t3code-native) return 3 ;;
    *) return 1 ;;
  esac
}

escalate_add() {  # <state> <distilled-item>
  local state=$1 item=$2 buf line
  if line=$(unknown_wake_line "$item"); then
    unknown_wake_acknowledged "$state" "$line" && return 0
  fi
  buf="$state/.subsuper-escalations"
  [ -s "$buf" ] || _now > "${buf}.since"
  [ ! -f "$buf.frozen" ] || [ -e "$buf.next-since" ] || _now > "$buf.next-since"
  printf '%s\n' "$item" >> "$buf"
}

# _utf8_prefix: the longest prefix of <text> that fits in <max-bytes> bytes
# without splitting a UTF-8 sequence, stored in the named variable.
_utf8_prefix() {  # <text> <max-bytes> <out-var>
  local LC_ALL=C s=$1 max=$2 i k=0 need
  if [ "${#s}" -gt "$max" ]; then
    s=${s:0:$max}
    i=${#s}
    while [ "$k" -lt 3 ] && [ "$i" -gt 0 ]; do
      case "${s:$((i - 1)):1}" in
        [$'\x80'-$'\xbf']) i=$((i - 1)); k=$((k + 1)) ;;
        *) break ;;
      esac
    done
    if [ "$i" -gt 0 ]; then
      case "${s:$((i - 1)):1}" in
        [$'\xc0'-$'\xdf']) need=1 ;;
        [$'\xe0'-$'\xef']) need=2 ;;
        [$'\xf0'-$'\xf7']) need=3 ;;
        *) need=$k ;;
      esac
      [ "$k" -ge "$need" ] || s=${s:0:$((i - 1))}
    fi
  fi
  printf -v "$3" '%s' "$s"
}

# The injected digest is bounded so it always fits one transport argument:
# tmux refuses an oversized `send-keys -l` command, and Linux refuses to exec
# any single argument above 131,071 bytes (MAX_ARG_STRLEN), which is how the
# herdr, zellij, orca, cmux, and tern adapters pass text. Each item is cut to
# ESCALATE_ITEM_BYTES at a UTF-8 boundary with an omitted-bytes marker, the
# joined items stop at ESCALATE_DIGEST_BYTES with a "+K more event(s)" tail,
# and a bounded digest names a full-text file under ESCALATE_FULL_DIR that
# keeps every buffered item verbatim.
ESCALATE_DIGEST_BYTES=8192
ESCALATE_ITEM_BYTES=2048
ESCALATE_ITEM_MIN_BYTES=128
ESCALATE_FULL_DIR=.subsuper-digests

# escalate_digest_body: join <buf>'s items with " | " inside the byte budget.
# Sets ESCALATE_BODY, ESCALATE_EVENTS (every buffered item), and
# ESCALATE_BOUNDED (1 when any item was cut or omitted).
escalate_digest_body() {  # <buf>
  local LC_ALL=C buf=$1 item='' sep cut remaining=$ESCALATE_DIGEST_BYTES room cap shown=0 total=0
  ESCALATE_BODY=
  ESCALATE_BOUNDED=0
  while IFS= read -r item || [ -n "$item" ]; do
    total=$((total + 1))
    sep=
    [ "$shown" -eq 0 ] || sep=' | '
    room=$((remaining - ${#sep}))
    [ "$room" -ge "$ESCALATE_ITEM_MIN_BYTES" ] || { ESCALATE_BOUNDED=1; continue; }
    cap=$ESCALATE_ITEM_BYTES
    [ "$room" -ge "$cap" ] || cap=$room
    if [ "${#item}" -gt "$cap" ]; then
      _utf8_prefix "$item" "$cap" cut
      item="$cut [+$(( ${#item} - ${#cut} )) bytes]"
      ESCALATE_BOUNDED=1
    fi
    ESCALATE_BODY+="$sep$item"
    remaining=$((remaining - ${#sep} - ${#item}))
    shown=$((shown + 1))
  done < "$buf"
  ESCALATE_EVENTS=$total
  [ "$shown" -ge "$total" ] || ESCALATE_BODY+=" | +$((total - shown)) more event(s)"
}

# escalate_full_text_save: copy <buf> verbatim into a new full-text file and
# print its path.
escalate_full_text_save() {  # <state> <buf>
  local state=$1 buf=$2 dir file
  dir="$state/$ESCALATE_FULL_DIR"
  mkdir -p "$dir" 2>/dev/null || return 1
  file=$(mktemp "$dir/digest-$(date '+%Y%m%dT%H%M%S').XXXXXX" 2>/dev/null) || return 1
  if ! cp "$buf" "$file" 2>/dev/null; then
    rm -f "$file"
    return 1
  fi
  printf '%s' "$file"
}

# A digest whose delivery came back unconfirmed (only T3 Code reports it: the
# message may have landed) may already be in the supervisor's transcript. Its
# generation is frozen: <buf>.frozen-msg keeps the exact submitted text and
# <buf>.frozen records the buffer's since-stamp, the client request id the
# daemon minted for that digest, and the items it covered. Every retry sends
# the same text under that id, with no expiry, until T3 accepts it or refuses
# it, which unfreezes it for a rebuild. Items appended later form the next
# generation and are flushed only after the frozen one, so no event is lost or
# delivered twice; <buf>.next-since records when the first of them arrived,
# which becomes the buffer's since-stamp once the frozen generation is gone.
escalate_freeze() {  # <buf> <submitted-message> <request-id>
  local buf=$1
  rm -f "$buf.next-since"
  if ! printf '%s' "$2" > "$buf.frozen-msg" \
    || ! { printf 'since=%s\nid=%s\n' "$(cat "$buf.since" 2>/dev/null)" "$3"; cat "$buf"; } > "$buf.frozen.tmp" \
    || ! mv -f "$buf.frozen.tmp" "$buf.frozen"; then
    rm -f "$buf.frozen.tmp" "$buf.frozen" "$buf.frozen-msg"
    log "digest freeze could not be recorded; the next flush rebuilds it"
  fi
}

# escalate_flush_frozen: retry a frozen generation verbatim. Returns 0 once
# none is pending (confirmed, or a freeze that no longer matches the buffer,
# such as one left behind by a cleared buffer), 1 while it is still pending
# or was just refused (unfrozen, so the next flush rebuilds every item).
escalate_flush_frozen() {  # <state> <buf>
  local state=$1 buf=$2 n id items
  n=$(( $(wc -l < "$buf.frozen") - 2 ))
  id=$(sed -n '2s/^id=//p' "$buf.frozen")
  items=$(mktemp "$state/.subsuper-frozen.XXXXXX" 2>/dev/null) || return 1
  tail -n +3 "$buf.frozen" > "$items"
  if [ "$(head -n 1 "$buf.frozen")" != "since=$(cat "$buf.since" 2>/dev/null)" ] || [ -z "$id" ] \
    || [ ! -f "$buf.frozen-msg" ] || ! head -n "$n" "$buf" | cmp -s - "$items"; then
    rm -f "$items" "$buf.frozen" "$buf.frozen-msg" "$buf.next-since"
    return 0
  fi
  if inject_msg "$(cat "$buf.frozen-msg")" "$state" exact "$id"; then
    unknown_wake_acknowledge_flushed "$state" "$items" \
      || log "unknown-wake acknowledgement write failed; a delivered unknown wake may escalate again"
    tail -n +"$((n + 1))" "$buf" > "$items" && mv -f "$items" "$buf"
    if [ -s "$buf" ]; then mv -f "$buf.next-since" "$buf.since" 2>/dev/null || _now > "$buf.since"; else rm -f "$buf.since"; fi
    rm -f "$items" "$buf.frozen" "$buf.frozen-msg" "$buf.next-since" "$state/.subsuper-inject-wedged"
    ESCALATE_KEPT_FULL=
    return 0
  fi
  rm -f "$items"
  [ "$INJECT_LAST_VERDICT" != send-failed ] || rm -f "$buf.frozen" "$buf.frozen-msg" "$buf.next-since"
  return 1
}

# Flush the escalation buffer as ONE batched, single-line, bounded digest to
# the supervisor endpoint. Returns 0 on successful inject (or empty buffer),
# non-zero on inject failure (buffer preserved for retry / catch-up). A bounded
# digest's full-text file is kept once the submit ran, because the digest naming
# it may have been typed; ESCALATE_KEPT_FULL remembers it so a retry of the same
# buffer reuses it instead of writing another copy. A frozen generation
# (escalate_freeze) is retried first, verbatim.
ESCALATE_KEPT_FULL=
escalate_flush() {  # <state>
  local state=$1 buf msg full='' fresh=0 id=''
  buf="$state/.subsuper-escalations"
  [ -s "$buf" ] || return 0
  if [ ! -f "$buf" ] || [ ! -r "$buf" ]; then
    INJECT_LAST_FAILURE="escalation buffer $buf is not a readable file"
    log "inject skipped: $INJECT_LAST_FAILURE"
    return 1
  fi
  if [ -f "$buf.frozen" ]; then
    escalate_flush_frozen "$state" "$buf" || return 1
    [ -s "$buf" ] || return 0
  fi
  escalate_digest_body "$buf"
  msg=$ESCALATE_BODY
  if [ "$ESCALATE_BOUNDED" -eq 1 ]; then
    if [ -n "$ESCALATE_KEPT_FULL" ] && cmp -s "$ESCALATE_KEPT_FULL" "$buf"; then
      full=$ESCALATE_KEPT_FULL
    elif full=$(escalate_full_text_save "$state" "$buf"); then
      fresh=1
    else
      INJECT_LAST_FAILURE="digest full text could not be saved under $state/$ESCALATE_FULL_DIR"
      log "inject skipped: $INJECT_LAST_FAILURE; buffer preserved"
      return 1
    fi
    msg="$msg (digest bounded; full text of every event: $full)"
  fi
  # Single-line wrapper: no embedded newlines (inject_msg also collapses as a
  # safety net, but keeping the source single-line makes the intent explicit).
  msg=$(printf 'Supervisor escalate (%s event(s)): %s (pre-read; re-arm not needed — watcher daemon-managed)' "$ESCALATE_EVENTS" "$msg")
  [ "${FM_SUPERVISOR_BACKEND:-tmux}" != t3code ] || id="fm-digest-$(_now)-$$-$RANDOM$RANDOM"
  if inject_msg "$msg" "$state" "" "$id"; then
    unknown_wake_acknowledge_flushed "$state" "$buf" \
      || log "unknown-wake acknowledgement write failed; a delivered unknown wake may escalate again"
    : > "$buf"; rm -f "${buf}.since" "$state/.subsuper-inject-wedged"
    ESCALATE_KEPT_FULL=
    return 0
  fi
  if [ "$INJECT_SUBMIT_ATTEMPTED" = 1 ]; then
    [ -z "$full" ] || ESCALATE_KEPT_FULL=$full
    [ "$INJECT_LAST_VERDICT" != unconfirmed ] || escalate_freeze "$buf" "$INJECT_SENT_MSG" "$id"
  elif [ "$fresh" = 1 ]; then
    rm -f "$full"
  fi
  return 1
}

# --- backend-independent active wedge alert ---------------------------------
# The tmux status-line flash in inject_wedge_alarm below is a cosmetic,
# client-side OSD with no cross-backend equivalent, so a wedged non-tmux primary
# (the 2026-07-10 overnight incident: a claude-on-herdr primary) got NO active
# signal - only the passive state/.subsuper-inject-wedged marker, which nothing
# surfaces until the next fleet action (that night, 20 escalations sat buffered
# for 8.5h). These helpers add a configurable active alert that does not depend
# on any pane or its backend status-line: an OS-level macOS notification, a
# herdr notification, or a captain-supplied command (push to a phone, etc.).
# Every channel is best-effort - a missing or failing channel logs and is
# skipped, never crashing the daemon loop - and the durable marker plus the tmux
# flash stay exactly as before.
#
# Config: config/wedge-alarm (local, gitignored), one channel directive per
# non-empty, non-comment line. FM_WEDGE_ALARM_CHANNEL overrides the file with a
# single directive. Directives:
#   off              disable the active alert entirely, regardless of position
#                    (marker + flash remain)
#   auto | default   platform default: macOS -> osascript; otherwise none
#   osascript        macOS Notification Center banner (backend-independent)
#   sound:off        silence macOS banners (default sound otherwise)
#   herdr            herdr UI notification (herdr notification show)
#   command:<cmd>    run <cmd> via `sh -c`, summary on $1 and on stdin
# An absent config means auto, i.e. default-ON on macOS: the alarm's whole
# purpose is to remain visible, so the reachable OS channel fires unless
# explicitly disabled; sound:off keeps the banner without sound.

WEDGE_ALARM_TITLE="firstmate: away-mode escalations WEDGED"

# Print the configured channel directives, one per line. FM_WEDGE_ALARM_CHANNEL
# wins (a single directive); else each non-empty, non-comment line of
# config/wedge-alarm; "auto" follows when only sound:off (or nothing) was set.
wedge_alarm_configured_channels() {
  local cfg line found=
  if [ -n "${FM_WEDGE_ALARM_CHANNEL:-}" ]; then
    printf '%s\n' "$FM_WEDGE_ALARM_CHANNEL"
    [ "$FM_WEDGE_ALARM_CHANNEL" = sound:off ] && printf 'auto\n'
    return 0
  fi
  cfg="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/wedge-alarm"
  if [ -f "$cfg" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line#"${line%%[![:space:]]*}"}"
      line="${line%"${line##*[![:space:]]}"}"
      [ -n "$line" ] || continue
      case "$line" in '#'*) continue ;; esac
      printf '%s\n' "$line"
      [ "$line" = sound:off ] || found=1
    done < "$cfg"
  fi
  [ -n "$found" ] || printf 'auto\n'
}

# Resolve the platform's default OS-level channel for `auto`. macOS reaches the
# captain via an osascript Notification Center banner; other platforms have no
# built-in OS channel (the captain wires a command: directive), so this prints
# nothing and wedge_alarm_notify logs that the marker is the only signal.
wedge_alarm_platform_default() {
  case "$(uname)" in
    Darwin) command -v osascript >/dev/null 2>&1 && printf 'osascript' ;;
    *) : ;;
  esac
}

wedge_alarm_run_bounded() {
  local channel=$1 timeout monitor_was_on=0 pid start elapsed rc
  shift
  timeout=${FM_WEDGE_ALARM_TIMEOUT_SECS:-$WEDGE_ALARM_TIMEOUT_SECS_DEFAULT}
  case "$timeout" in
    ''|*[!0-9]*) timeout=$WEDGE_ALARM_TIMEOUT_SECS_DEFAULT ;;
    *) [ "$timeout" -gt 0 ] 2>/dev/null || timeout=$WEDGE_ALARM_TIMEOUT_SECS_DEFAULT ;;
  esac
  case $- in *m*) monitor_was_on=1 ;; esac
  set -m 2>/dev/null || true
  case $- in
    *m*) ;;
    *) log "wedge alarm: ${channel} notifier skipped because its watchdog could not start"; return 125 ;;
  esac
  "$@" &
  pid=$!
  WEDGE_ALARM_NOTIFIER_PID=$pid
  start=$SECONDS
  while kill -0 "-$pid" 2>/dev/null; do
    elapsed=$((SECONDS - start))
    if [ "$elapsed" -ge "$timeout" ]; then
      wedge_alarm_stop_active_notifier
      [ "$monitor_was_on" -eq 1 ] || set +m 2>/dev/null || true
      log "wedge alarm: ${channel} notifier timed out after ${elapsed}s (limit ${timeout}s)"
      return 124
    fi
    sleep 0.1
  done
  if wait "$pid"; then rc=0; else rc=$?; fi
  WEDGE_ALARM_NOTIFIER_PID=
  [ "$monitor_was_on" -eq 1 ] || set +m 2>/dev/null || true
  return "$rc"
}

wedge_alarm_stop_active_notifier() {
  local pid=${WEDGE_ALARM_NOTIFIER_PID:-}
  [ -n "$pid" ] || return 0
  WEDGE_ALARM_NOTIFIER_PID=
  kill -TERM "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
  sleep 0.2
  kill -KILL "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}

# The single execution seam for every configured notifier channel.
# FM_WEDGE_ALARM_EXEC, when set, REPLACES the real notifier: the resolved channel
# name and summary are handed to that command instead of ever invoking osascript
# or herdr or a captain-supplied command. This is the one injection point the test harness forces to a recorder
# so no test can post a real desktop notification - the library-mode guard at the
# foot of this file defaults it to "discard" whenever the daemon is SOURCED
# rather than executed, which is the only way a test reaches these functions. The
# special value "discard" fires nothing; unset means production (the executed
# daemon), so the real channels fire.
wedge_alarm_os_notifier_override() {  # <channel> <summary>
  local channel=$1 summary=$2 rc exec_override=${FM_WEDGE_ALARM_EXEC:-}
  case "$exec_override" in
    '') return 2 ;;
    discard) return 0 ;;
    *)
      wedge_alarm_run_bounded "$channel" "$exec_override" "$channel" "$summary" >/dev/null 2>&1
      rc=$?
      [ "$rc" -eq 0 ] && return 0
      log "wedge alarm: notifier override exited $rc for channel '$channel'"
      return 1 ;;
  esac
}

# Post a macOS Notification Center banner. `display notification` is OS-level,
# independent of any terminal pane or multiplexer status-line. The summary and
# title are passed as argv items (never interpolated into the AppleScript
# source) so their text can never break the script. sound:off omits the
# `sound name` clause entirely, because macOS still treats an empty
# `sound name ""` as a sounding notification; otherwise the sound name is
# also an argv item. Best-effort: logs and returns 1 on failure.
wedge_alarm_via_osascript() {  # <summary>
  local summary=$1 rc sound=${WEDGE_ALARM_SOUND:-Basso}
  local script='display notification (item 1 of argv) with title (item 2 of argv)'
  local -a args=("$summary" "$WEDGE_ALARM_TITLE")
  if [ "$sound" != off ]; then
    script="$script sound name (item 3 of argv)"
    args+=("$sound")
  fi
  wedge_alarm_os_notifier_override osascript "$summary"
  rc=$?
  case "$rc" in
    0) return 0 ;;
    1) return 1 ;;
  esac
  command -v osascript >/dev/null 2>&1 || {
    log "wedge alarm: osascript not found; cannot post a macOS notification"; return 1; }
  wedge_alarm_run_bounded osascript osascript -e 'on run argv' \
    -e "$script" \
    -e 'end run' "${args[@]}" >/dev/null 2>&1 && return 0
  log "wedge alarm: osascript notification failed"
  return 1
}

# Post a herdr UI notification - herdr's own surface, separate from the pane and
# its status-line. Best-effort: logs and returns 1 on failure.
wedge_alarm_via_herdr() {  # <summary>
  local summary=$1 rc
  wedge_alarm_os_notifier_override herdr "$summary"
  rc=$?
  case "$rc" in
    0) return 0 ;;
    1) return 1 ;;
  esac
  command -v herdr >/dev/null 2>&1 || {
    log "wedge alarm: herdr not found; cannot post a herdr notification"; return 1; }
  wedge_alarm_run_bounded herdr herdr notification show "$WEDGE_ALARM_TITLE" \
    --body "$summary" --sound request >/dev/null 2>&1 && return 0
  log "wedge alarm: herdr notification failed"
  return 1
}

# Raise Firstmate's own Rex alert on the supervisor pane: a blocked program-status
# record (id=fm-wedge) plus an OSC 777 desktop notification, which badges that tab
# and returns the captain to the pane (bin/backends/rex.sh fm_backend_rex_alert).
# Used only when config/wedge-alarm names `rex`; `auto` never adds it. Needs the
# supervisor backend to be rex. Best-effort: logs and returns 1 on failure.
WEDGE_ALARM_REX_RAISED=0
wedge_alarm_via_rex() {  # <summary>
  local summary=$1 rc backend target
  wedge_alarm_os_notifier_override rex "$summary"
  rc=$?
  case "$rc" in
    0) return 0 ;;
    1) return 1 ;;
  esac
  backend="${FM_SUPERVISOR_BACKEND:-$FM_SUPERVISOR_BACKEND_DEFAULT}"
  target="${FM_SUPERVISOR_TARGET:-$FM_SUPERVISOR_TARGET_DEFAULT}"
  [ "$backend" = rex ] || {
    log "wedge alarm: rex channel needs a Rex supervisor pane (supervisor backend is ${backend:-unset})"; return 1; }
  fm_backend_source rex >/dev/null 2>&1 || {
    log "wedge alarm: the rex adapter could not be loaded"; return 1; }
  if wedge_alarm_run_bounded rex fm_backend_rex_alert "$target" "$WEDGE_ALARM_TITLE" "$summary" >/dev/null 2>&1; then
    WEDGE_ALARM_REX_RAISED=1
    return 0
  fi
  log "wedge alarm: rex alert could not be written to the supervisor pane"
  return 1
}

# Remove a raised Rex alert once a digest is delivered. Best-effort.
wedge_alarm_rex_clear() {
  [ "$WEDGE_ALARM_REX_RAISED" = 1 ] || return 0
  WEDGE_ALARM_REX_RAISED=0
  fm_backend_source rex >/dev/null 2>&1 || return 0
  fm_backend_rex_alert_clear "${FM_SUPERVISOR_TARGET:-$FM_SUPERVISOR_TARGET_DEFAULT}" >/dev/null 2>&1 || true
}

# Run a captain-supplied command with the summary on $1 and on stdin, so an
# alert can reach a phone/pager (ntfy, Slack, SMS) even when the captain is away
# from the machine entirely. Best-effort: logs and returns 1 on failure.
wedge_alarm_via_command() {  # <cmd> <summary>
  local cmd=$1 summary=$2 rc
  if [ "${WEDGE_ALARM_EMIT_ACTIVE:-}" != 1 ]; then
    wedge_alarm_emit command "$summary" "$cmd"
    return $?
  fi
  [ -n "$cmd" ] || { log "wedge alarm: empty command: channel; nothing to run"; return 1; }
  wedge_alarm_run_bounded command sh -c "$cmd" fm-wedge-alarm "$summary" \
    <<< "$summary" >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 0 ] && return 0
  log "wedge alarm: command channel exited $rc (command redacted)"
  return 1
}

wedge_alarm_emit() {  # <channel> <summary>
  local channel=$1 summary=$2 cmd=${3:-} rc exec_override=${FM_WEDGE_ALARM_EXEC:-} WEDGE_ALARM_EMIT_ACTIVE=1
  case "$exec_override" in
    '') ;;
    discard) return 0 ;;
    *)
      wedge_alarm_run_bounded "$channel" "$exec_override" "$channel" "$summary" >/dev/null 2>&1
      rc=$?
      [ "$rc" -eq 0 ] && return 0
      log "wedge alarm: notifier override exited $rc for channel '$channel'"
      return 1 ;;
  esac
  case "$channel" in
    osascript) wedge_alarm_via_osascript "$summary" ;;
    herdr) wedge_alarm_via_herdr "$summary" ;;
    rex) wedge_alarm_via_rex "$summary" ;;
    command) wedge_alarm_via_command "$cmd" "$summary" ;;
  esac
}

# Fire every configured active-alert channel, best-effort. Always returns 0: a
# channel failure can never abort inject_wedge_alarm or the daemon loop. Any
# `off` directive disables the alert, regardless of position; an unresolvable
# `auto` (no OS channel on this platform) logs that the durable marker is the
# only signal. Every notifier routes through the test-forced recorder seam.
# Optional title overrides the default away-mode WEDGED title for this call
# (e.g. the primary permission-prompt alert) without mutating the global.
wedge_alarm_notify() {  # <summary> <marker> [title]
  local summary=$1 marker=$2 ch title=${3:-$WEDGE_ALARM_TITLE} WEDGE_ALARM_SOUND=Basso
  local WEDGE_ALARM_TITLE=$title
  local -a channels=()
  while IFS= read -r ch; do
    [ -n "$ch" ] || continue
    channels+=("$ch")
  done < <(wedge_alarm_configured_channels)
  for ch in "${channels[@]}"; do
    [ "$ch" = off ] && return 0
    [ "$ch" = sound:off ] && WEDGE_ALARM_SOUND=off
  done
  for ch in "${channels[@]}"; do
    case "$ch" in auto|default) ch=$(wedge_alarm_platform_default) ;; esac
    case "$ch" in
      sound:off) ;;
      '') log "wedge alarm: no OS-level alert channel on $(uname); durable marker $marker is the only signal - set config/wedge-alarm (e.g. a command: directive)" ;;
      osascript|herdr|rex) wedge_alarm_emit "$ch" "$summary" || true ;;
      command:*) wedge_alarm_emit command "$summary" "${ch#command:}" || true ;;
      *) log "wedge alarm: unrecognized active-alert channel directive (redacted); marker still written" ;;
    esac
  done
  return 0
}

# Raise a loud, rate-limited alarm when escalations cannot be delivered after
# max-defer (the supervisor endpoint is genuinely busy/wedged, the initial send
# fails, or the submit's Enter is swallowed). The daemon must NEVER silently
# wedge: this logs an ERROR naming the last delivery failure, drops a durable
# marker firstmate/recovery can surface, flashes the tmux supervisor client's
# status line when applicable, and attempts a
# configurable backend-independent active alert (wedge_alarm_notify). Nothing
# is lost - the buffer and the
# wake-queue both survive - but the stall stops being invisible.
inject_wedge_alarm() {  # <state> <age-seconds>
  local state=$1 age=$2 marker target backend max_defer now notify=1
  marker="$state/.subsuper-inject-wedged"
  max_defer="${FM_MAX_DEFER_SECS:-$MAX_DEFER_SECS_DEFAULT}"
  # Re-alarm at most once per max-defer window so a long wedge does not spam.
  if [ "$(_file_age "$marker")" -lt "$max_defer" ]; then
    return 0
  fi
  now=$(_now)
  if [ "$WEDGE_ALARM_LAST_EPOCH" -gt 0 ] && [ $((now - WEDGE_ALARM_LAST_EPOCH)) -lt "$max_defer" ]; then
    notify=0
  else
    WEDGE_ALARM_LAST_EPOCH=$now
    log "ERROR: away-mode escalation undelivered ${age}s; last delivery failure: ${INJECT_LAST_FAILURE:-not recorded}. Buffer + wake-queue preserved; alarm marker written."
  fi
  {
    printf 'fm away-mode inject WEDGED: %ss undelivered as of %s\n' "$age" "$(date '+%Y-%m-%dT%H:%M:%S%z')"
    printf 'Last delivery failure: %s\n' "${INJECT_LAST_FAILURE:-not recorded}"
    printf 'The supervisor pane could not accept an escalation. Buffered items:\n'
    cat "$state/.subsuper-escalations" 2>/dev/null
  } 2>/dev/null > "$marker" || true
  target="${FM_SUPERVISOR_TARGET:-$FM_SUPERVISOR_TARGET_DEFAULT}"
  backend="${FM_SUPERVISOR_BACKEND:-$FM_SUPERVISOR_BACKEND_DEFAULT}"
  # Best-effort status-line flash. tmux's display-message is a client-side OSD
  # with no herdr equivalent; the log line + durable marker above are already
  # the primary, backend-independent signal, so a non-tmux backend just skips
  # this cosmetic extra rather than attempting an unsupported call.
  if [ "$backend" = tmux ]; then
    tmux display-message -t "$target" "fm: away-mode escalations WEDGED ${age}s — see $marker" 2>/dev/null || true
  fi
  # Backend-independent active alert. Unlike the tmux flash above (skipped on
  # every non-tmux backend), this can reach the captain even when every endpoint and
  # its backend status-line is unreadable - the gap the 2026-07-10 overnight
  # incident fell through. Configurable and best-effort; the marker above stays
  # the durable record whether or not any channel fires.
  if [ "$notify" -eq 1 ]; then
    wedge_alarm_notify "away-mode escalations WEDGED ${age}s undelivered - see $marker" "$marker"
  fi
}

_oldest_line_age() {  # <buf> -> seconds since the oldest buffered item first arrived (sidecar epoch)
  local f=$1 since
  [ -s "$f" ] || { echo 999999; return; }
  since="${f}.since"
  if [ -r "$since" ]; then
    echo $(( $(_now) - $(cat "$since" 2>/dev/null || echo 0) ))
  else
    echo 999999
  fi
}

# --- housekeeping (runs every tick while the watcher is mid-cycle) ----------
# Four cheap jobs, each guarded so an empty/quiet fleet costs near zero:
#  1) batch flush: if the escalation buffer's oldest content is older than
#     ESCALATE_BATCH_SECS (or batching is disabled), inject one digest.
#  1b) max-defer escape: if the buffer is STILL undelivered past MAX_DEFER_SECS,
#     attempt one normal delivery; if it cannot confirm, raise the wedge alarm.
#     Never silently defer forever.
#  2) stale recheck: for each pending stale marker past STALE_ESCALATE_SECS,
#     re-peek the pane; still idle -> escalate (wedge); resumed -> clear marker;
#     T3 unknown -> escalate while retaining the pending recheck.
#  2b) pause re-surface: for each declared-wait marker past PAUSE_RESURFACE_SECS,
#     re-peek; gone -> clear; still declaring the wait, on an idle OR a busy pane
#     -> escalate a recheck digest naming which human the wait is on, and reset
#     the window (repeating bounded re-surface, never a wedge).
#  3) heartbeat scan: every HEARTBEAT_SCAN_SECS, run the catch-all status scan in
#     the block below and escalate what it finds; that block owns its file set.
reconcile_overdue_pause() {  # <state> <task> -> reconcile worker events after overdue decision
  local state=$1 task=$2 statusf="$1/$2.status" marker="$1/.paused-overdue-$2" identity marker_identity offset size added line verb key resume=0 rc prior_pause new_pause pause_verb=${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT} resolve_verb=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT} legacy_re="^[[:space:]]*(${FM_CAPTAIN_RE:-$FM_CLASSIFY_CAPTAIN_RE_DEFAULT})"
  fm_pause_ceiling_enabled || return 1
  [ -f "$marker" ] || return 1
  [ -f "$statusf" ] || return 2
  if [ "$(uname)" = Darwin ]; then
    identity=$(/usr/bin/stat -f '%d %i' "$statusf" 2>/dev/null) || return 2
  else
    identity=$(stat -c '%d %i' "$statusf" 2>/dev/null) || return 2
  fi
  IFS=: read -r marker_identity offset < "$marker" || [ -n "$offset" ] || { rm -f "$marker"; return 1; }
  size=$(_fm_status_file_size "$statusf") || return 2
  case "$offset:$size" in *[!0-9:]*) rm -f "$marker"; return 1 ;; esac
  if [ "$identity" != "$marker_identity" ] || [ "$size" -lt "$offset" ]; then
    rm -f "$marker"; return 1
  fi
  [ "$size" -gt "$offset" ] || return 0
  added=$(_fm_status_read_span "$statusf" "$offset" "$((size - offset))") || return 2
  pause_line=$(_fm_status_read_span "$statusf" 0 "$offset" | grep -E "^$pause_verb([[:space:]]|:)" | tail -n 1)
  _fm_status_unstamped "$pause_line" prior_pause
  while IFS= read -r line || [ -n "$line" ]; do
    verb=$(status_line_verb "$line")
    _fm_status_line_is_event "$line" "$legacy_re" || continue
    case "$verb" in
      blocked) ;;
      "$resolve_verb")
        key=$(_fm_decision_key "$line" '') || key=
        [ "$key" = "paused-overdue-$task" ] && { rm -f "$marker"; return 1; }
        ;;
      "$pause_verb")
        _fm_status_unstamped "$line" new_pause
        [ "$new_pause" = "$prior_pause" ] || resume=1
        ;;
      *) resume=1 ;;
    esac
  done <<EOF
$added
EOF
  [ "$resume" -eq 1 ] || return 0
  fm_wake_status_append_self_announced "$state" "$statusf" "$resolve_verb [key=paused-overdue-$task]: worker pause changed"
  rc=$?
  [ "$rc" -eq 0 ] || [ "$rc" -eq 1 ] || return 2
  rm -f "$marker"
  return 1
}

# The overdue marker's second line records that the daemon queued the alert. Only
# that hides the blocker from wake classification: a marker without it is the
# watcher's, or an enqueue that failed, and either way the supervisor heard nothing.
overdue_delivered_key() {  # <state> <task>
  fm_pause_ceiling_enabled || return 0
  [ -z "$(sed -n 2p "$1/.paused-overdue-$2" 2>/dev/null)" ] || printf 'paused-overdue-%s' "$2"
}

housekeeping() {  # <state>
  local state=$1 now due f key task win marker age last max_defer oldest pause_secs marker_epoch until bounded_until pause_reason dialog_name persisted append_rc size seen_identity overdue_marker overdue_task pause_identity pause_size record
  now=$(_now)
  for overdue_marker in "$state"/.paused-overdue-*; do
    [ -f "$overdue_marker" ] || continue
    overdue_task=${overdue_marker##*/}; overdue_task=${overdue_task#.paused-overdue-}
    reconcile_overdue_pause "$state" "$overdue_task" || true
  done
  migrate_watcher_pause_markers "$state"

  # (1) batch flush
  if [ "${FM_ESCALATE_BATCH_SECS:-$ESCALATE_BATCH_SECS_DEFAULT}" -le 0 ]; then
    escalate_flush "$state" || true
  else
    due=$(_oldest_line_age "$state/.subsuper-escalations")
    if [ "$due" -ge "${FM_ESCALATE_BATCH_SECS:-$ESCALATE_BATCH_SECS_DEFAULT}" ]; then
      escalate_flush "$state" || true
    fi
  fi

  # (1b) max-defer escape. If anything is still buffered past MAX_DEFER_SECS,
  # retry the normal delivery path. If that still cannot confirm, raise a loud
  # wedge alarm while preserving the buffer.
  max_defer=${FM_MAX_DEFER_SECS:-$MAX_DEFER_SECS_DEFAULT}
  if afk_active "$state" && [ "$max_defer" -gt 0 ] && [ -s "$state/.subsuper-escalations" ]; then
    oldest=$(_oldest_line_age "$state/.subsuper-escalations")
    # Throttle the alarm to once per max-defer window (the wedge marker doubles
    # as the throttle). A successful flush clears the buffer; a failed one alarms
    # and waits.
    if [ "$oldest" -ge "$max_defer" ] \
       && [ "$(_file_age "$state/.subsuper-inject-wedged")" -ge "$max_defer" ]; then
      if escalate_flush "$state"; then
        log "inject recovered: max-defer flush succeeded after ${oldest}s undelivered"
        rm -f "$state/.subsuper-inject-wedged"
      else
        inject_wedge_alarm "$state" "$oldest"
      fi
    fi
  fi

  # (2) stale persistence recheck
  for marker in "$state"/.subsuper-stale-*; do
    [ -e "$marker" ] || continue
    key="${marker##*.subsuper-stale-}"
    # Reconstruct the backend target from metadata, with the live tmux list as the
    # legacy fallback for old markers that predate meta lookup.
    win=$(window_for_task "$key" "$state" 2>/dev/null || true)
    if [ -z "$win" ]; then
      # Window gone (task torn down): drop the marker, nothing to escalate.
      stale_marker_remove_key "$key" "$state"; continue
    fi
    task=$(window_to_task "$win" "$state")
    last=$(status_declared_wait_line "$state/$task.status")
    if [ -n "$last" ] && status_is_paused_or_captain_held "$last"; then
      reconcile_pause_tracking "$win" "$state" "$last"
      continue
    fi
    age=$(( now - $(cat "$marker" 2>/dev/null || echo "$now") ))
    [ "$age" -ge "${FM_STALE_ESCALATE_SECS:-$STALE_ESCALATE_SECS_DEFAULT}" ] || continue
    stale_window_is_busy "$win" "$state"
    case "$?" in
      0|2) stale_marker_remove_key "$key" "$state" ;;
      3) if [ ! -e "$state/.subsuper-reported-stale-$key" ] \
           && escalate_add "$state" "stale persisted ${age}s (possible wedge): $win"; then
           _now > "$state/.subsuper-reported-stale-$key"
         fi ;;
      *)
        if [ -e "$state/.subsuper-reported-stale-$key" ]; then
          stale_marker_remove_key "$key" "$state"
          continue
        fi
        dialog_name=$(cat "$state/.subsuper-dialog-$key" 2>/dev/null || true)
        if [ -n "$dialog_name" ]; then
          persisted="stale persisted ${age}s (possible wedge, blocked-on-prompt: $dialog_name): $win"
        else
          persisted="stale persisted ${age}s (possible wedge): $win"
        fi
        if escalate_add "$state" "$persisted"; then
          stale_marker_remove_key "$key" "$state"
        fi
        ;;
    esac
  done

  # (2b) pause re-surface recheck. A declared wait is waiting, not wedged (fm-classify-lib.sh's
  # status_is_paused_or_captain_held owns which declarations qualify), so it is
  # rechecked on a much longer cadence than a wedge (PAUSE_RESURFACE_SECS) and never
  # escalated as one - but it MUST re-surface, so neither a forgotten pause nor a
  # forgotten captain hold can rot invisibly. Past the window: gone -> drop; still
  # declaring the wait -> escalate a recheck digest and reset the marker so the window
  # repeats. The digest names WHICH human the wait is on, because the captain is the
  # one reading it: an external dependency for a paused: declaration, and the captain
  # themself for a verified hold transfer.
  # Pane busy state does NOT end the wait. A declared wait can legitimately hold a
  # pane busy - a worker parked on a long foreground call it keeps live for as long
  # as the wait lasts - so reading busy as "the crew resumed" retires the window of
  # exactly the declaration that needs it. The crew's own latest status line is the
  # authority, and the loop head above already drops the marker the moment that line
  # stops declaring the wait.
  pause_secs=${FM_PAUSE_RESURFACE_SECS:-$FM_PAUSE_RESURFACE_SECS_DEFAULT}
  for marker in "$state"/.subsuper-paused-*; do
    [ -e "$marker" ] || continue
    key="${marker##*.subsuper-paused-}"
    win=$(window_for_task "$key" "$state" 2>/dev/null || true)
    if [ -z "$win" ]; then
      rm -f "$marker"; continue
    fi
    task=$(window_to_task "$win" "$state")
    if fm_pause_ceiling_enabled; then
      if [ "$(uname)" = Darwin ]; then
        pause_identity=$(/usr/bin/stat -f '%d %i' "$state/$task.status" 2>/dev/null) || continue
      else
        pause_identity=$(stat -c '%d %i' "$state/$task.status" 2>/dev/null) || continue
      fi
      pause_size=$(_fm_status_file_size "$state/$task.status") || continue
    fi
    last=$(status_declared_wait_line "$state/$task.status")
    if [ -z "$last" ] || ! status_is_paused_or_captain_held "$last"; then
      reconcile_pause_tracking "$win" "$state" "$last"
      continue
    fi
    marker_epoch=$(cat "$marker" 2>/dev/null || echo "$now")
    case "$marker_epoch" in ''|*[!0-9]*) marker_epoch=$now ;; esac
    age=$(( now - marker_epoch ))
    due="$state/.subsuper-pause-until-due-$key"
    until=
    bounded_until=0
    if status_is_captain_held "$last" && fm_afk_contract_away_present "$state"; then
      continue
    fi
    status_mtime=$(_stat_file_mtime "$state/$task.status" 2>/dev/null || echo "$now")
    status_age=$(status_pause_age "$last" "$(( now - status_mtime ))" "$now")
    if fm_afk_contract_present "$state" && status_is_paused "$last" && status_pause_is_overdue "$last" "$status_age" "$now"; then
      overdue_marker="$state/.paused-overdue-$task"
      if [ ! -e "$overdue_marker" ] && ! status_open_decisions "$state/$task.status" | grep -Fq "paused-overdue-$task"; then
        blocked_line="blocked [key=paused-overdue-$task]: paused ${status_age}s, wait overdue - decide or release"
        fm_wake_status_append_self_announced "$state" "$state/$task.status" "$blocked_line"; append_rc=$?
        [ "$append_rc" -eq 0 ] || [ "$append_rc" -eq 1 ] || continue
        size=$(LC_ALL=C awk -v prefix="blocked [key=paused-overdue-$task]" '
          { end = offset + length($0) + 1; if (index($0, prefix) == 1) found = end; offset = end }
          END { if (found) print found; else exit 1 }
        ' "$state/$task.status") || continue
        printf '%s:%s\n' "$pause_identity" "$pause_size" > "$overdue_marker" || continue
        reconcile_overdue_pause "$state" "$task" || continue
        # A failed enqueue leaves the decision open for the next scan to raise.
        if escalate_add "$state" "stale: $win (paused ${status_age}s, wait overdue - decide or release)"; then
          printf 'delivered\n' >> "$overdue_marker"
          record=$(status_span_first_actionable_record "$state/$task.status" \
            "$(status_seen_offset "$state" "$task")" '' '' "paused-overdue-$task")
          if [ "$?" -eq 1 ]; then
            seen_identity=$(_fm_open_decisions_file_ident "$state/$task.status") || seen_identity=
            [ -n "$seen_identity" ] && mark_status_seen "$state" "$task" "$size" "$seen_identity" || true
          fi
        fi
        _now > "$marker"
      fi
      continue
    fi
    if until=$(status_paused_until "$last"); then
      if [ "$now" -lt "$until" ] && [ "$age" -lt "$pause_secs" ]; then
        continue
      elif [ "$now" -lt "$until" ]; then
        bounded_until=1
      elif [ "$(cat "$due" 2>/dev/null || true)" = "$until" ]; then
        [ "$age" -ge "$pause_secs" ] || continue
      fi
    else
      [ "$age" -ge "$pause_secs" ] || continue
    fi
    # Removal probe only: stale_window_is_busy owns when exit code 2 means gone.
    # T3 native uncertainty keeps the recheck pending. The busy/idle verdict is
    # deliberately discarded here. Do NOT reinstate a `0)` arm dropping the marker
    # on busy: migrate_watcher_pause_markers recreates it with a fresh timestamp on
    # the very next tick while the declaration still stands, so the window would
    # restart forever and the wait would never mature into its one recheck.
    stale_window_is_busy "$win" "$state"
    case "$?" in
      2) rm -f "$marker" ;;
      *)
        last=$(status_declared_wait_line "$state/$task.status")
        if [ -n "$last" ] && status_is_captain_held "$last"; then
          if escalate_add "$state" "captain-held ${age}s (awaiting the captain, answer the held decision or release the hold): $win"; then
            _now > "$marker"
          fi
        elif [ -n "$last" ] && status_is_paused "$last"; then
          if [ "$bounded_until" -eq 1 ]; then
            pause_reason="paused ${age}s (awaiting external, the declared time is beyond the recheck cadence; confirm the wait still holds): $win"
          else
            pause_reason="paused ${age}s (awaiting external, recheck whether the wait still holds): $win"
          fi
          if escalate_add "$state" "$pause_reason"; then
            _now > "$marker"
            if [ -n "$until" ] && [ "$now" -ge "$until" ]; then
              printf '%s\n' "$until" > "$due"
            fi
          fi
        else
          rm -f "$marker"
        fi
        ;;
    esac
  done

  # (3) heartbeat scan (catch-all for a captain-relevant status the per-wake
  #     classifier may have missed). Cheap: status files only, no tmux. It walks
  #     every log rather than only those whose LAST line looks captain-relevant,
  #     because the event this backstop most needs to catch is precisely one a
  #     later routine append has already moved past; fm-classify-lib.sh's span
  #     read decides relevance, and the classified-through offset is the dedup.
  #     A remote mate's own parent channel is not a self-home task status log,
  #     so it is excluded here exactly as in the watcher's twin backstop
  #     (fm-watch.sh heartbeat_scan_finds_actionable); the home-shape-aware
  #     resolution lives in status_scan_parent_channel_exclude.
  if [ "$(_file_age "$state/.subsuper-last-scan")" -ge "${FM_HEARTBEAT_SCAN_SECS:-$HEARTBEAT_SCAN_SECS_DEFAULT}" ]; then
    _now > "$state/.subsuper-last-scan"
    local event record rest endpoint ident rc exclude
    exclude=$(status_scan_parent_channel_exclude "$state")
    for f in "$state"/*.status; do
      [ -e "$f" ] || [ -L "$f" ] || continue
      [ "$f" = "$exclude" ] && continue
      task=$(basename "$f"); task="${task%.status}"
      record=$(status_span_first_actionable_record "$f" \
        "$(status_seen_offset "$state" "$task")" '' '' \
        "$(overdue_delivered_key "$state" "$task")")
      rc=$?
      if [ "$rc" -eq 2 ]; then
        ident=$(status_observed_signature "$f")
        status_presentation_marker_reported_matches "$(_seen_status_path "$state" "$task")" "$ident" \
          && continue
        if escalate_add "$state" "$(basename "$f"): unreadable status span (catch-all scan)"; then
          status_presentation_marker_report "$(_seen_status_path "$state" "$task")" "$ident" || true
        fi
        continue
      fi
      [ "$rc" -eq 1 ] && [ -z "$record" ] && continue
      endpoint=${record%%$'\t'*}
      rest=${record#*$'\t'}; ident=${rest%%$'\t'*}
      if [ "$rc" -eq 0 ]; then
        event=${rest#*$'\t'}
        if escalate_add "$state" "$(basename "$f"): $event (catch-all scan)"; then
          mark_status_seen "$state" "$task" "$endpoint" "$ident" || true
        fi
      elif ! mark_status_seen "$state" "$task" "$endpoint" "$ident"; then
        escalate_add "$state" "$(basename "$f"): status position commit failed (catch-all scan)"
      fi
    done
  fi
}

# Find a recorded or live window target whose task id matches the marker key.
window_for_task() {  # <task-key> [state]
  local key=$1 state=${2:-$(_state_root)} meta task w t
  for meta in "$state"/*.meta; do
    [ -e "$meta" ] || continue
    task=$(basename "$meta"); task=${task%.meta}
    [ "$(_stale_key "$task")" = "$key" ] || continue
    w=$(fm_backend_target_of_meta "$meta")
    [ -n "$w" ] && { printf '%s' "$w"; return 0; }
  done
  for w in $(tmux list-windows -a -F '#{session_name}:#{window_name}' 2>/dev/null | grep ':fm-' || true); do
    t=$(window_to_task "$w" "$state")
    [ "$(_stale_key "$t")" = "$key" ] && { printf '%s' "$w"; return 0; }
  done
  return 1
}

# inject_note_hc_refusal: the hc call guard's own reason is lost in transport, so
# a failed hc delivery asks once whether the core was replaced.
inject_note_hc_refusal() {  # <backend> <target>
  [ "$1" = hc ] || return 0
  supervisor_target_exists "$1" "$2" && return 0
  [ -n "$SUPERVISOR_TARGET_REFUSAL" ] || return 0
  INJECT_LAST_FAILURE="refused: $SUPERVISOR_TARGET_REFUSAL"
  log "inject $INJECT_LAST_FAILURE"
}

# --- injection --------------------------------------------------------------
# inject_msg: send one escalation digest to the supervisor endpoint.
# Returns 0 on successful inject (or empty buffer), non-zero if the endpoint is
# gone, the supervisor is busy, afk is inactive, or the verified submit cannot
# be confirmed after bounded retries. On non-zero the caller preserves
# the buffer so the escalation survives for the next cycle or the catch-up flush.
#
# Submit model:
#   - Pane backends TYPE ONCE, then submit with Enter. Never retype the digest:
#     a swallowed Enter leaves our text in the composer, and retyping would
#     concatenate two sentinel-prefixed digests into one corrupted turn.
#     T3 Code instead starts one native turn with the complete digest.
#   - SUBMIT ACK = the backend submit primitive reports `empty` after its submit.
#     For tmux that means a cleared composer; for herdr's normal idle-baseline
#     path it means native agent-state observed a real turn start; for T3 Code
#     it means the native turn start was accepted.
#     Pending means Enter was swallowed; unknown is treated as undelivered by
#     this strict daemon path.
#   - COMPOSER GUARD before typing on pane backends: if the cursor line already
#     has real content after dim/faint ghost text and borders are ignored (a
#     human's half-typed line, or a previous injection's unsent text), defer
#     entirely - injecting would merge with the human's text. T3 Code has no
#     composer and reports the guard as empty.
inject_msg() {  # <message> [state] [exact] [request-id]
  local msg=$1 state target backend retries sleep_s verdict composer reason encoded bytes errf err='' body exact=${3:-} request_id=${4:-}
  state="${2:-$(_state_root)}"
  # (1) Presence-gate: inject ONLY when afk is active. When afk is off, the
  # daemon self-handles and stays quiet; firstmate drives the normal always-on
  # watcher triage. Escalations buffer and survive for the next catch-up flush.
  INJECT_LAST_FAILURE=
  INJECT_LAST_VERDICT=
  INJECT_SENT_MSG=
  INJECT_SUBMIT_ATTEMPTED=0
  afk_active "$state" || { INJECT_LAST_FAILURE="deferred: afk inactive"; log "inject $INJECT_LAST_FAILURE"; return 1; }
  # (2) Single-line digest: collapse any embedded newlines so submission via
  # send-keys + Enter is unambiguous regardless of how the TUI composer treats
  # them. Then use the canonical typed envelope so downstream consumers retain
  # the exact away-supervisor kind without interpreting this payload's prose.
  # An `exact` message is a frozen digest's submitted text, sent verbatim. A
  # request id is the T3 client request id the digest's delivery owns.
  if [ "$exact" != exact ]; then
    msg=$(_collapse_newlines "$msg")
    fm_operational_input_encode away-supervisor "$msg" encoded \
      || { INJECT_LAST_FAILURE="the digest could not be encoded"; log "inject failed: $INJECT_LAST_FAILURE"; return 1; }
    body=$msg
    msg=$encoded
  fi
  target="${FM_SUPERVISOR_TARGET:-$FM_SUPERVISOR_TARGET_DEFAULT}"
  # Dispatch through bin/fm-backend.sh so each supervisor pane or T3 thread is checked by
  # its backend. Falls back to tmux when unset (sourced/test contexts that never
  # ran fm_super_main's startup discovery), matching this function's default.
  backend="${FM_SUPERVISOR_BACKEND:-tmux}"
  if ! supervisor_target_exists "$backend" "$target"; then
    INJECT_LAST_FAILURE="supervisor target $target not found on $backend"
    if [ -n "$SUPERVISOR_TARGET_REFUSAL" ]; then
      INJECT_LAST_FAILURE="refused: $SUPERVISOR_TARGET_REFUSAL"
      log "inject $INJECT_LAST_FAILURE"
    fi
    return 1
  fi
  # Every hc call below, retries included, runs only while that same core
  # serves the session (fm_backend_hc_cli).
  # shellcheck disable=SC2034 # Read by fm_backend_hc_cli in bin/backends/hc.sh.
  local FM_BACKEND_HC_REQUIRE_CORE=$SUPERVISOR_HC_CORE_ID
  # (3) Busy-guard: never inject into an in-use supervisor endpoint.
  if pane_is_busy "$target" "$backend"; then
    INJECT_LAST_FAILURE="deferred: supervisor pane busy (agent mid-turn)"
    log "inject $INJECT_LAST_FAILURE"
    inject_note_hc_refusal "$backend" "$target"
    return 1
  fi
  #   b) Composer-guard: pane backends inject ONLY into a confirmed-empty
  #      GENUINE agent composer. The shared classifier (fm_backend_composer_state ->
  #      fm_composer_classify_content, bin/fm-composer-lib.sh) reports 'pending'
  #      for real unsubmitted text (a human's half-typed line, or a swallowed
  #      prior injection) and 'unknown' when it could not prove the composer
  #      empty or pending: a bare dead-shell prompt (the agent exited to its
  #      login shell), an unreadable pane, a harness screen the classifier
  #      does not know, or a recognized composer whose harness is not idle.
  #      Neither is a safe target - typing the escalation into a
  #      shell could execute it - so defer on anything that is not
  #      affirmatively 'empty', and name which of the two it was so a wedge
  #      that never clears points at the right owner. A deferred escalation
  #      stays buffered for the next cycle or the catch-up flush. T3 Code has
  #      no composer, so its adapter reports empty and the native turn path can
  #      proceed.
  composer=$(fm_backend_composer_state "$backend" "$target" 2>/dev/null)
  if [ "$composer" != empty ]; then
    case "$composer" in
      pending|pending-unproven) reason='unsubmitted text in the composer' ;;
      *) reason='composer not proven empty or pending (unrecognized screen, or harness not idle)' ;;
    esac
    INJECT_LAST_FAILURE="deferred: supervisor composer not confirmed-empty (state=${composer:-unknown}: $reason)"
    log "inject $INJECT_LAST_FAILURE"
    inject_note_hc_refusal "$backend" "$target"
    return 1
  fi
  #   c) A primary that strips invisible characters from submitted prompts gets
  #      the owner's record-backed doorbell instead of the typed envelope, so
  #      the away-mode return check can still tell this escalation from the
  #      captain. The record is written only once every guard has passed.
  if [ "$exact" != exact ] && fm_operational_harness_needs_record "$(fm_daemon_primary_harness)"; then
    if ! fm_operational_record_write "$state" away-supervisor "$body" msg; then
      INJECT_LAST_FAILURE="could not publish the away-supervisor record under $state"
      log "inject failed: $INJECT_LAST_FAILURE"
      return 1
    fi
  fi
  # (4) Submit through the shared primitive. Pane backends type once and retry
  # only Enter; T3 Code starts one native turn. An unconfirmed endpoint does
  # not count as delivered, so the buffer is preserved.
  # Dispatches through fm_backend_send_text_submit (bin/fm-backend.sh): for
  # backend=tmux this calls fm_backend_tmux_send_text_submit, a verbatim
  # re-export of fm_tmux_submit_core - byte-identical to calling it directly.
  # The transport's stderr is kept so a failure names its cause. send-failed
  # means the text was never confirmed typed, or (herdr) it was typed but no
  # Enter could be sent, so no confirmation retry ran; every other non-empty
  # verdict is an Enter-confirmation failure.
  retries=${FM_INJECT_CONFIRM_RETRIES:-$INJECT_CONFIRM_RETRIES_DEFAULT}
  sleep_s=${FM_INJECT_CONFIRM_SLEEP:-$INJECT_CONFIRM_SLEEP_DEFAULT}
  bytes=$(LC_ALL=C; printf '%s' "${#msg}")
  errf=$(mktemp "$state/.subsuper-inject-err.XXXXXX" 2>/dev/null) || errf=
  INJECT_SUBMIT_ATTEMPTED=1
  INJECT_SENT_MSG=$msg
  verdict=$(FM_T3CODE_CLIENT_REQUEST_ID=$request_id fm_backend_send_text_submit "$backend" "$target" "$msg" "$retries" "$sleep_s" "$sleep_s" 2>"${errf:-/dev/null}")
  INJECT_LAST_VERDICT=$verdict
  if [ -n "$errf" ]; then
    err=$(cat "$errf" 2>/dev/null)
    rm -f "$errf"
  fi
  if [ "$verdict" = empty ]; then
    wedge_alarm_rex_clear  # A delivered digest ends a raised Rex wedge alarm.
    return 0  # Backend confirmed the submit.
  fi
  err=$(_collapse_newlines "$err")
  _utf8_prefix "$err" 512 err
  if [ "$verdict" = send-failed ]; then
    INJECT_LAST_FAILURE="initial send or Enter delivery (verdict=send-failed, bytes=$bytes; text may be in composer on backends that typed before Enter failed): ${err:-no transport error output}"
  else
    INJECT_LAST_FAILURE="Enter confirmation: submit unconfirmed after $retries retries (verdict=${verdict:-none}, bytes=$bytes, text may be in composer)${err:+: $err}"
  fi
  log "inject failed at $INJECT_LAST_FAILURE"
  inject_note_hc_refusal "$backend" "$target"
  return 1
}

# --- INJECT_SKIP prefix match (literal prefixes, no regex) ------------------
should_force_self() {  # <reason>
  local reason=$1 skip="${FM_INJECT_SKIP:-$INJECT_SKIP_DEFAULT}" prefix
  [ -n "$skip" ] || return 1
  local -a prefixes
  IFS='|' read -ra prefixes <<<"$skip"
  for prefix in "${prefixes[@]}"; do
    [ -n "$prefix" ] || continue
    [ "$reason" != "${reason#"$prefix"}" ] && return 0
  done
  return 1
}

# A real watcher WAKE reason starts with one of these prefixes. Anything else on
# the watcher child's stdout (e.g. "watcher: already running" on a singleton-lock
# collision, reachable if the daemon was SIGKILL'd and its orphaned watcher child
# still holds the #29 singleton lock) is a STATUS line, not a wake: handling it
# as an unknown wake would flood the escalation buffer and restart the child with
# no crash backoff. The main loop treats a non-wake line as idle (log + sleep +
# continue), so a singleton collision cannot hot-loop escalations.
is_wake_reason() {  # <reason>
  local reason=$1
  case "$reason" in
    signal:*|stale:*|check:*|heartbeat|heartbeat:*) return 0 ;;
  esac
  return 1
}

# --- dispatch one wake reason to self-handle or escalate --------------------
# Side effects: logging, marker records, escalation buffer appends.
# A decision-owned queued row arrives as needs-decision:<files> rather than
# signal:<files> (bin/fm-watch.sh). Classify it as a signal so the capture file
# is populated, suppression markers commit, and the digest names the decision
# instead of "unknown wake:".
handle_wake() {  # <reason> <state>
  local reason=$1 state=$2 decision action distilled task last stale_detail dialog_name=''
  local capture="$state/.subsuper-classified-end.$$" span_record='' span_rc='' endpoint ident rest sig marker
  local kind="" arg="" classification_failed=0 span_failure_repeat=0
  : > "$capture" || return 1
  if should_force_self "$reason"; then
    log "wake force-self (FM_INJECT_SKIP): $reason"
    rm -f "$capture"
    return
  fi
  case "$reason" in
    signal:*|needs-decision:*)
              kind=signal
              case "$reason" in
                needs-decision:*) arg="${reason#needs-decision: }" ;;
                *) arg="${reason#signal: }" ;;
              esac
              decision=$(FM_STATUS_SPAN_ENDPOINT_FILE="$capture" classify_signal "$arg" "$state") ;;
    stale:*" (unread firstmate instruction: stuck-busy "*|stale:*" (steering-inbox busy bookkeeping unwritable: "*)
              decision="escalate|${reason#stale: }" ;;
    stale:*)  kind=stale; arg="${reason#stale: }"; stale_detail="${arg#"$arg"}"
              case "$arg" in *" ("*) stale_detail="${arg#*" ("}"; arg="${arg%% \(*}" ;; esac
              dialog_name=$(stale_dialog_name "$stale_detail") || dialog_name=''
              task=$(window_to_task "$arg" "$state")
              if [ -n "$task" ]; then
                reconcile_overdue_pause "$state" "$task" || true
                span_record=$(status_span_first_actionable_record "$state/$task.status" \
                  "$(status_seen_offset "$state" "$task")" '' '' \
                  "$(overdue_delivered_key "$state" "$task")")
                span_rc=$?
                case "$span_rc" in
                  0|1)
                    if [ -n "$span_record" ]; then endpoint=${span_record%%$'\t'*}; rest=${span_record#*$'\t'}; ident=${rest%%$'\t'*}; printf '%s\t%s\t%s\n' "$task" "$endpoint" "$ident" > "$capture"; fi
                    ;;
                  *)
                    sig=$(status_observed_signature "$state/$task.status")
                    marker=$(_seen_status_path "$state" "$task")
                    if status_presentation_marker_reported_matches "$marker" "$sig"; then
                      span_failure_repeat=1
                    else
                      printf 'ERROR\t%s\t%s\n' "$task" "$sig" > "$capture"
                    fi
                    ;;
                esac
              else
                span_rc=2
                printf 'ERROR\t%s\n' "$arg" > "$capture"
              fi
              if [ "$span_failure_repeat" -eq 1 ]; then
                decision="self|unreadable status span already reported for $task"
              else
                decision=$(classify_stale "$arg" "$state" "$span_record" "$span_rc")
              fi
              # An enriched wedge reason carries the watcher's own escalation count
              # and its "do not re-absorb on the run-step/pane state alone" demand,
              # so it outranks this daemon's cheaper status-log absorption - EXCEPT
              # under a current declared wait. A `pause` verdict is not run-step or
              # pane state at all: it is the crew's own declaration that this pane
              # waits by design, which is the one question the wedge timer cannot
              # answer for itself. Overriding it escalated healthy declared waits
              # once per STALE_ESCALATE_SECS for as long as the wait lasted.
              # Housekeeping (2b) then owns the re-surface, so the wait is still
              # bounded - by one recheck per PAUSE_RESURFACE_SECS instead.
              # Where config/wedge-defer-worker-wait arms it, the worker's own
              # still-open newest blocked: or needs-decision: line is the same
              # kind of declaration, and that line's own signal already escalated it.
              case "${decision%%|*}" in
                pause) : ;;
                *) case "$stale_detail" in
                     idle\ *s,\ possible\ wedge,\ escalation\ *)
                       last=$(status_declared_wait_line "$state/$task.status")
                       status_is_paused_or_captain_held "$last" \
                         || { [ -e "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/wedge-defer-worker-wait" ] \
                                && status_worker_wait_verb "$state/$task.status" >/dev/null; } \
                         || decision="escalate|${reason#stale: }"
                       ;;
                   esac ;;
              esac ;;
    check:*)  decision=$(classify_check "$reason") ;;
    heartbeat|heartbeat:*) decision=$(classify_heartbeat) ;;
    *)        decision=$(classify_unknown "$reason") ;;
  esac
  action=${decision%%|*}
  distilled=${decision#*|}
  # A status escalation is built from the status log, which does not carry
  # the parenthetical, so the name is added to that line here. A self-handled
  # stale copies the name only when it keeps the persistence marker, below.
  if [ "$kind" = stale ] && [ "$action" = escalate ] && [ -n "$dialog_name" ]; then
    case "$distilled" in
      *"blocked-on-prompt: $dialog_name"*) ;;
      *) distilled="$distilled (blocked-on-prompt: $dialog_name)" ;;
    esac
  fi
  [ "$kind" = signal ] && sync_pause_markers_from_signal "$state" "$arg"
  if [ "$kind" = stale ] && [ "$action" = escalate ]; then
    task=$(window_to_task "$arg" "$state")
    last=$(status_declared_wait_line "$state/$task.status")
    reconcile_pause_tracking "$arg" "$state" "$last"
  fi
  case "$action" in
    escalate)
      log "escalate: $reason -> $distilled"
      if escalate_add "$state" "$distilled"; then
        # A terminal-stale escalate must not leave a persistence marker behind, or
        # housekeeping re-escalates the same pane as a false wedge later.
        [ "$kind" = "stale" ] && stale_marker_remove "$arg" "$state"
        mark_escalated_seen "$state" "$capture" || classification_failed=1
        [ "${FM_ESCALATE_BATCH_SECS:-$ESCALATE_BATCH_SECS_DEFAULT}" -le 0 ] && { escalate_flush "$state" || true; }
      else
        classification_failed=1
      fi
      ;;
    pause)
      # Declared wait, an external-wait pause or a verified captain-held transfer:
      # record a pause marker (long re-surface cadence in housekeeping) and drop any
      # wedge stale marker, so a pane that transitioned working->declared-wait is not
      # still wedge-aged. Only stale produces this action.
      if [ "$kind" = "stale" ]; then
        stale_marker_remove "$arg" "$state"
        pause_marker_record "$arg" "$state"
      fi
      log "self-handle (paused): $reason -> $distilled"
      ;;
    *)
      # Transient (non-terminal) stale: record/refresh the wedge marker so
      # housekeeping can age it, and drop any pause marker (a crew that left its
      # pause reverts to normal wedge aging). The persistence recheck, not this
      # wake, escalates a wedge.
      if [ "$kind" = "stale" ]; then
        task=$(window_to_task "$arg" "$state")
        last=$(last_status_line "$state/$task.status")
        # Clear wedge aging only for terminal (or legacy free-text) captain lines.
        # Nonterminal progress verbs keep possible-wedge markers even if free text
        # once looked captain-relevant or was written into a seen marker.
        _clear_wedge=0
        if [ -n "$last" ] && status_is_captain_relevant "$last"; then
          if status_is_terminal_verb "$last"; then
            _clear_wedge=1
          else
            case "$(status_line_verb "$last")" in
              working|resolved|captain-held) _clear_wedge=0 ;;
              *) _clear_wedge=1 ;;
            esac
          fi
        fi
        if [ "$_clear_wedge" = 1 ]; then
          stale_marker_remove "$arg" "$state"
        else
          pause_marker_remove "$arg" "$state"
          stale_marker_record "$arg" "$state"
          # The distilled line drops the parenthetical. Housekeeping builds the
          # persistence line from this file, not from the wake it just absorbed.
          if [ -n "$dialog_name" ]; then
            printf '%s' "$dialog_name" > "$state/.subsuper-dialog-$(_stale_key "$task")" || return 1
          fi
        fi
      fi
      log "self-handle: $reason -> $distilled"
      ;;
  esac
  if [ "$action" = self ] && { [ "$kind" = signal ] || [ "$kind" = stale ]; }; then
    mark_escalated_seen "$state" "$capture" || classification_failed=1
  fi
  rm -f "$capture"
  [ "$classification_failed" -eq 0 ]
}

handle_durable_wakes() {  # <watcher-reason> <state>
  local fallback_reason=$1 state=$2 out err tab epoch sequence kind key payload rest
  local handled=0 failed=0 ack_through ack_generation prior cache_signal
  local handled_signals=()
  out=$(mktemp "$state/.subsuper-wake-drain.XXXXXX") || return 1
  err=$(mktemp "$state/.subsuper-wake-drain.XXXXXX") || { rm -f "$out"; return 1; }
  if ! "$FM_DAEMON_DIR/fm-wake-drain.sh" > "$out" 2> "$err"; then
    cat "$err" >&2
    rm -f "$out" "$err"
    return 1
  fi

  tab=$(printf '\t')
  while IFS="$tab" read -r epoch sequence kind key payload rest; do
    case "$epoch" in ''|*[!0-9]*) continue ;; esac
    case "$sequence" in ''|*[!0-9]*) continue ;; esac
    case "$kind" in signal|stale|check|heartbeat) ;; *) continue ;; esac
    handled=$((handled + 1))
    cache_signal=0
    case "$kind:$payload" in
      signal:signal:*|signal:needs-decision:*)
        # The watcher queues one row per changed file, but each row carries
        # the WHOLE coalesced file list. Reclassifying that list for every key
        # makes a restart catch-up quadratic and strands the next child (and
        # its beacon) while the daemon repeatedly handles the same batch.
        # Cache only successful identical signal payloads in THIS drain. A
        # different payload, decision-owned prefix, or subsequent drain still
        # classifies normally; failed handling never earns suppression.
        for prior in "${handled_signals[@]:-}"; do
          [ "$prior" != "$payload" ] || continue 2
        done
        cache_signal=1
        ;;
    esac
    if handle_wake "$payload" "$state"; then
      [ "$cache_signal" -eq 0 ] || handled_signals+=("$payload")
      touch "$state/.last-watcher-beat" || failed=1
    else
      failed=1
    fi
  done < "$out"
  if [ "$handled" -eq 0 ]; then
    if handle_wake "$fallback_reason" "$state"; then
      touch "$state/.last-watcher-beat" || failed=1
    else
      failed=1
    fi
  fi

  ack_through=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err" | tail -1)
  ack_generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err" | tail -1)
  grep -v '^WAKE_ACK_REQUIRED:' "$err" >&2 || true
  rm -f "$out" "$err"
  if [ "$failed" -ne 0 ]; then
    log "wake classification failed; retaining durable wakes"
    return 1
  fi
  if [ -z "$ack_through" ] || [ -z "$ack_generation" ]; then
    log "wake drain omitted its generation-bound acknowledgement; retaining durable wakes"
    return 1
  fi
  "$FM_DAEMON_DIR/fm-wake-drain.sh" --ack-through "$ack_through" \
    --recovery-generation "$ack_generation"
}

# --- log --------------------------------------------------------------------
# Uses LOG set by fm_super_main; harmless no-op-ish if unset (tests source fns
# directly and pass state explicitly, so they do not call log).
log() { [ -n "${LOG:-}" ] && printf '[%s] %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$*" >> "$LOG"; }

trim_log() {
  local sz tmp
  [ -n "${LOG:-}" ] || return 0
  sz=$(wc -c < "$LOG" 2>/dev/null) || return 0
  [ "$sz" -ge "${FM_LOG_MAX_BYTES:-$LOG_MAX_BYTES_DEFAULT}" ] || return 0
  tmp=$(mktemp "${TMPDIR:-/tmp}/fm-daemon-log.XXXXXX") || return 0
  tail -n "${FM_LOG_KEEP_LINES:-$LOG_KEEP_LINES_DEFAULT}" "$LOG" >"$tmp" 2>/dev/null && mv -f "$tmp" "$LOG"
}

# ============================================================================
# Everything below runs only when the script is EXECUTED, not sourced. The pure
# classifiers above are sourceable for unit tests (tests/fm-daemon.test.sh).
# ============================================================================

fm_super_main() {
  local STATE
  STATE="$(_state_root)"
  mkdir -p "$STATE"

  # Source the portable lock helpers (works on macOS where flock is absent).
  # Export FM_STATE_OVERRIDE so the lib resolves the same state dir.
  # shellcheck source=bin/fm-wake-lib.sh
  FM_STATE_OVERRIDE="$STATE" . "$FM_DAEMON_DIR/fm-wake-lib.sh"

  local WATCH="$FM_DAEMON_DIR/fm-watch.sh"
  local LOG="$STATE/.supervise-daemon.log"
  local WATCH_ERR="$STATE/.supervise-daemon.watcher.err"
  local LOCK="$STATE/.supervise-daemon.lock"
  local PIDFILE="$STATE/.supervise-daemon.pid"
  local INJECT_FAIL_SLEEP=${FM_INJECT_FAIL_SLEEP:-$INJECT_FAIL_SLEEP_DEFAULT}
  local CRASH_THRESHOLD=${FM_CRASH_THRESHOLD:-$CRASH_THRESHOLD_DEFAULT}
  local CRASH_WINDOW=${FM_CRASH_WINDOW:-$CRASH_WINDOW_DEFAULT}
  local CRASH_BACKOFF=${FM_CRASH_BACKOFF:-$CRASH_BACKOFF_DEFAULT}
  local CRASH_NORMAL_SLEEP=${FM_CRASH_NORMAL_SLEEP:-$CRASH_NORMAL_SLEEP_DEFAULT}

  [ -x "$WATCH" ] || { echo "error: watcher not found or not executable: $WATCH" >&2; exit 1; }

  # --- single instance (portable lock, no flock dependency) ------------------
  if ! fm_lock_try_acquire "$LOCK"; then
    if [ -n "${FM_LOCK_HELD_PID:-}" ]; then
      echo "error: another fm-supervise-daemon is already running (pid $FM_LOCK_HELD_PID, lock $LOCK held)" >&2
    else
      echo "error: another fm-supervise-daemon is already running (lock $LOCK held)" >&2
    fi
    exit 1
  fi
  echo "$$" > "$PIDFILE"
  # The recorded identity is what proves this daemon still owns supervision after
  # its watcher child exits (fm_afk_daemon_owns_supervision, read by the turn-end
  # guard). Startup continues without it - a supervising daemon must not refuse to
  # run because ps was unreadable - but say so, because the guard then keeps
  # treating away-mode turn boundaries as unsupervised.
  if ! fm_pid_identity "${BASHPID:-$$}" > "$LOCK/pid-identity" 2>/dev/null; then
    rm -f "$LOCK/pid-identity" 2>/dev/null || true
    log "warn: could not record this daemon's process identity; the turn-end guard cannot recognize away-mode supervision"
  fi

  # --- auto-discover the supervisor BACKEND (tmux, herdr, rex, hc, or t3code)
  # first. Priority: FM_SUPERVISOR_BACKEND override > $TMUX_PANE (tmux) >
  # $HERDR_ENV=1 (herdr) > TERM_PROGRAM=rex (rex) > the hc terminal marker pair
  # (hc) > a live T3 thread in this home (t3code) > tmux fallback. Resolved
  # before the target below, since target discovery composes a herdr
  # "<session>:<pane-id>" string using the same
  # $HERDR_PANE_ID/$HERDR_SESSION markers this checks. Exporting the result
  # into FM_SUPERVISOR_BACKEND makes inject_msg/pane_is_busy/pane_input_pending
  # (which read that env var) dispatch through the right backend without an
  # extra global thread-through.
  local discovered_backend backend_source
  discovered_backend=$(discover_supervisor_backend) || true
  backend_source="FM_SUPERVISOR_BACKEND"
  if [ -z "${FM_SUPERVISOR_BACKEND:-}" ]; then
    if [ -n "${TMUX_PANE:-}" ]; then
      backend_source="TMUX_PANE"
    elif [ "${HERDR_ENV:-}" = "1" ] && [ -n "${HERDR_PANE_ID:-}" ]; then
      backend_source="HERDR_ENV"
    elif fm_supervisor_in_rex; then
      backend_source="TERM_PROGRAM"
    elif fm_supervisor_in_hc; then
      backend_source="HC_TERMINAL_ID"
    elif [ "$discovered_backend" = t3code ]; then
      backend_source="T3_THREAD"
    else
      backend_source="FALLBACK($FM_SUPERVISOR_BACKEND_DEFAULT)"
    fi
  fi
  FM_SUPERVISOR_BACKEND="$discovered_backend"
  local BACKEND="$FM_SUPERVISOR_BACKEND"

  # --- refuse an unsupported supervisor backend loudly, before ever trying a
  # tmux/herdr-specific call against it (zellij, orca, cmux, paseo, and tern
  # have no verified composer/busy primitives wired up for this daemon yet -
  # AGENTS.md section 4 harness-verification discipline). This is the clear
  # refusal the task calls for, instead of a confusing "does not resolve to a
  # tmux pane" error.
  if ! fm_daemon_supports_supervisor_backend "$BACKEND"; then
    echo "error: away-mode daemon does not support supervisor backend '$BACKEND' yet (supported: $FM_SUPERVISOR_SUPPORTED_BACKENDS); set FM_SUPERVISOR_BACKEND=${FM_SUPERVISOR_SUPPORTED_BACKENDS// /|} and FM_SUPERVISOR_TARGET to run firstmate's own pane under a supported backend" >&2
    log "startup failed: unsupported supervisor backend '$BACKEND' (source=$backend_source)"
    fm_lock_release "$LOCK" 2>/dev/null || true
    rm -f "$PIDFILE" 2>/dev/null || true
    exit 1
  fi

  # --- auto-discover the supervisor target (the endpoint running firstmate) ---
  # Priority: FM_SUPERVISOR_TARGET override > $TMUX_PANE (tmux; inherited from
  # the pane that launched the daemon, normally firstmate's own) >
  # $HERDR_PANE_ID (herdr, composed into "<session>:<pane-id>") >
  # $REX_BLOCK (rex, with its server-resolved session, composed into "<session-uuid>:<block-uuid>") >
  # $HC_TERMINAL_ID (hc, composed into "<session>:<address>") > the live T3
  # thread in this home (t3code) > firstmate:0 fallback. Exporting
  # the result into FM_SUPERVISOR_TARGET makes inject_msg (which reads that env
  # var) use the discovered endpoint without an extra global.
  local discovered target_source resolved=1
  discovered=$(discover_supervisor_target) || resolved=0
  target_source="FM_SUPERVISOR_TARGET"
  if [ -z "${FM_SUPERVISOR_TARGET:-}" ]; then
    if [ -n "${TMUX_PANE:-}" ]; then
      target_source="TMUX_PANE"
    elif [ "${HERDR_ENV:-}" = "1" ] && [ -n "${HERDR_PANE_ID:-}" ]; then
      target_source="HERDR_ENV(HERDR_PANE_ID)"
    elif fm_supervisor_in_rex; then
      target_source="TERM_PROGRAM(REX_BLOCK)"
    elif fm_supervisor_in_hc; then
      target_source="HC_TERMINAL_ID"
    elif [ "$resolved" = 1 ]; then
      target_source="T3_THREAD"
    else
      target_source="FALLBACK(firstmate:0)"
    fi
  fi
  if [ "$resolved" != 1 ]; then
    echo "warn: could not auto-discover supervisor pane (no FM_SUPERVISOR_TARGET, TMUX_PANE, HERDR_ENV/HERDR_PANE_ID, Rex block, hc terminal, or single live T3 thread in this home); falling back to '$discovered' - verify this is firstmate's pane" >&2
  fi
  FM_SUPERVISOR_TARGET="$discovered"
  local TARGET="$FM_SUPERVISOR_TARGET" hc_identity_err

  # --- an hc target composed from this terminal's markers must name its own
  # core (fm_supervisor_hc_identity_check): the address alone is per-core, so a
  # session mismatch would steer escalations into another terminal.
  if [ "$BACKEND" = hc ] && [ "$target_source" = HC_TERMINAL_ID ] \
    && ! hc_identity_err=$(fm_supervisor_hc_identity_check "$TARGET"); then
    echo "error: supervisor target '$TARGET' is not provably this hc terminal: $hc_identity_err" >&2
    log "startup failed: hc supervisor identity: $hc_identity_err"
    fm_lock_release "$LOCK" 2>/dev/null || true
    rm -f "$PIDFILE" 2>/dev/null || true
    exit 1
  fi

  # Record the core's own id, so a replacement core that later serves the same
  # session is refused (supervisor_target_exists). No hc target is accepted
  # without that id.
  if [ "$BACKEND" = hc ]; then
    fm_backend_source hc && SUPERVISOR_HC_CORE_ID=$(fm_backend_hc_core_id "${TARGET%%:*}")
    if [ -z "$SUPERVISOR_HC_CORE_ID" ] && fm_supervisor_hc_core_live "$TARGET"; then
      echo "error: the hc core serving supervisor target '$TARGET' did not report its identity" >&2
      log "startup failed: the hc core serving '$TARGET' did not report its identity"
      fm_lock_release "$LOCK" 2>/dev/null || true
      rm -f "$PIDFILE" 2>/dev/null || true
      exit 1
    fi
  fi

  # --- validate supervisor target at startup (a missing target is a typo) ---
  # Dispatch through bin/fm-backend.sh so each supervisor pane or T3 thread is checked by
  # its backend.
  if { [ "$BACKEND" = hc ] && [ -z "$SUPERVISOR_HC_CORE_ID" ]; } \
    || ! supervisor_target_exists "$BACKEND" "$TARGET"; then
    echo "error: supervisor target '$TARGET' does not resolve to a $BACKEND pane; set FM_SUPERVISOR_TARGET" >&2
    log "startup failed: target '$TARGET' not found (backend=$BACKEND)"
    fm_lock_release "$LOCK" 2>/dev/null || true
    rm -f "$PIDFILE" 2>/dev/null || true
    exit 1
  fi

  local afk_status="off"
  afk_active "$STATE" && afk_status="on"
  log "daemon starting (pid $$); target=$TARGET; target_source=$target_source; backend=$BACKEND; backend_source=$backend_source; afk=$afk_status; inject_skip='${FM_INJECT_SKIP:-$INJECT_SKIP_DEFAULT}'; stale_escalate=${FM_STALE_ESCALATE_SECS:-$STALE_ESCALATE_SECS_DEFAULT}s; batch=${FM_ESCALATE_BATCH_SECS:-$ESCALATE_BATCH_SECS_DEFAULT}s"
  migrate_watcher_pause_markers "$STATE"

  # --- shutdown: flush buffered escalations, reap child, release lock -------
  local WATCHER_PID="" CUR_TMP=""
  cleanup() {
    trap - TERM INT
    wedge_alarm_stop_active_notifier
    escalate_flush "$STATE" 2>/dev/null || true
    if [ -n "${WATCHER_PID:-}" ]; then
      kill "$WATCHER_PID" 2>/dev/null || true
      wait "$WATCHER_PID" 2>/dev/null || true
    fi
    if [ -n "${CUR_TMP:-}" ]; then
      rm -f "$CUR_TMP" 2>/dev/null || true
    fi
    fm_lock_release "$LOCK" 2>/dev/null || true
    rm -f "$PIDFILE" 2>/dev/null || true
    log "daemon shutting down"
    exit 0
  }
  trap cleanup TERM INT

  # --- crash-loop guard -----------------------------------------------------
  local crash_times=() backoff_secs=$CRASH_NORMAL_SLEEP
  record_crash() {
    local now t
    now=$(_now)
    local -a keep=()
    for t in "${crash_times[@]:-}"; do
      [ -n "$t" ] && [ $((now - t)) -lt "$CRASH_WINDOW" ] && keep+=("$t")
    done
    keep+=("$now")
    crash_times=("${keep[@]}")
    if [ "${#crash_times[@]}" -gt "$CRASH_THRESHOLD" ]; then
      log "ERROR: watcher crashed ${#crash_times[@]} times within ${CRASH_WINDOW}s; backing off ${CRASH_BACKOFF}s"
      crash_times=()
      backoff_secs=$CRASH_BACKOFF
    else
      backoff_secs=$CRASH_NORMAL_SLEEP
    fi
  }

  start_watcher() {
    CUR_TMP=$(mktemp "${TMPDIR:-/tmp}/fm-watch.XXXXXX") || { log "error: mktemp failed; retrying in 5s"; sleep 5; return 1; }
    "$WATCH" >"$CUR_TMP" 2>>"$WATCH_ERR" &
    WATCHER_PID=$!
  }

  local rc reason refusal
  while true; do
    # --- pane-gone guard (preserved) ---------------------------------------
    # With the #29 watcher's enqueue-before-suppress, a wake is no longer
    # swallowed by running the watcher with no injection target. We still back
    # off while the pane is gone: self-handling needs no pane, but escalation
    # has nowhere to go, and firstmate itself is the consumer of escalations.
    # Catch-up signals persist in state/*.status and flow on the next run, so
    # this delays rather than loses work.
    if ! supervisor_target_exists "$BACKEND" "$TARGET"; then
      refusal=${SUPERVISOR_TARGET_REFUSAL:+refused: $SUPERVISOR_TARGET_REFUSAL}
      log "warn: supervisor target '$TARGET' ${refusal:-gone}; backing off ${INJECT_FAIL_SLEEP}s, will retry"
      # Flush is pointless with no pane; preserve any buffered escalations.
      sleep "$INJECT_FAIL_SLEEP"
      continue
    fi

    # --- (re)start watcher if it has exited --------------------------------
    if [ -z "${WATCHER_PID:-}" ] || ! kill -0 "${WATCHER_PID:-}" 2>/dev/null; then
      if [ -n "${WATCHER_PID:-}" ]; then
        # child exited: reap + classify its wake reason
        if wait "${WATCHER_PID}"; then rc=0; else rc=$?; fi
        reason=""
        if [ -n "${CUR_TMP:-}" ] && [ -e "${CUR_TMP:-}" ]; then
          reason=$(<"${CUR_TMP}")
        fi
        if [ -n "${CUR_TMP:-}" ]; then
          rm -f "${CUR_TMP}" 2>/dev/null || true
        fi
        CUR_TMP=""
        if [ "$rc" -ne 0 ] || [ -z "$reason" ]; then
          record_crash
          log "watcher exited rc=$rc reason='$reason'; restarting after ${backoff_secs}s"
          WATCHER_PID=""
          sleep "$backoff_secs"
          continue
        fi
        # Non-wake stdout (e.g. a watcher singleton-collision "already running"
        # status line) is NOT a wake: idling here prevents an escalation flood
        # and a backoff-less child restart. record_crash is intentionally
        # skipped (rc=0, this is normal idle, not a crash).
        if ! is_wake_reason "$reason"; then
          log "watcher non-wake stdout, idling: $reason"
          WATCHER_PID=""
          sleep "${HOUSEKEEPING_TICK:-$HOUSEKEEPING_TICK_DEFAULT}"
          continue
        fi
        log "wake: $reason"
        if ! handle_durable_wakes "$reason" "$STATE"; then
          log "durable wake handling was not acknowledged; restarting for recovery"
        fi
        trim_log
      fi
      start_watcher || continue
    fi

    # --- one housekeeping tick (gated to HOUSEKEEPING_TICK), then poll -------
    # The watcher child runs on its own FM_POLL cadence internally; we only need
    # to detect its exit (the kill -0 above) promptly and run housekeeping often
    # enough that batch flushes, stale rechecks, and the catch-all scan fire on
    # cadence. Gating keeps a large fleet cheap between ticks.
    sleep 1
    if [ "$(_file_age "$STATE/.subsuper-last-housekeep")" -ge "${FM_HOUSEKEEPING_TICK:-$HOUSEKEEPING_TICK_DEFAULT}" ]; then
      _now > "$STATE/.subsuper-last-housekeep"
      housekeeping "$STATE"
    fi
  done
}

# Run only when executed, not when sourced (tests source the classifiers).
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  if [ "${1:-}" = --emit-alarm ]; then
    summary=${2:-}
    marker=${3:-}
    [ -n "$summary" ] || { echo "usage: fm-supervise-daemon.sh --emit-alarm <summary> <marker>" >&2; exit 2; }
    STATE="$(_state_root)"
    mkdir -p "$STATE"
    LOG="$STATE/.supervise-daemon.log"
    FM_SUPERVISOR_BACKEND=$(discover_supervisor_backend) || true
    FM_SUPERVISOR_TARGET=$(discover_supervisor_target) || true
    wedge_alarm_notify "$summary" "$marker" "firstmate: primary permission prompt"
    exit 0
  fi
  fm_super_main "$@"
else
  # Library mode: these functions were SOURCED (only tests do this - production
  # execs the daemon, see bin/fm-afk-start.sh). Make it structurally impossible
  # for a sourced context to fire a real desktop notification from the wedge
  # alarm: default the FM_WEDGE_ALARM_EXEC notifier seam to "discard" unless the
  # embedder already wired one (e.g. a recorder in tests/wake-helpers.sh). It is
  # exported so a real daemon a test later spawns inherits the safe default too.
  # The executed branch above never runs this, so production is untouched.
  : "${FM_WEDGE_ALARM_EXEC:=discard}"
  export FM_WEDGE_ALARM_EXEC
fi
