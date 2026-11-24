#!/usr/bin/env bash
# Firstmate watcher.
# Classifies supervision wakes in bash. In normal mode it absorbs benign wakes
# and keeps blocking; it queues and exits only for actionable wakes.
# The no-verb signal and stale path is absorb-only-on-positive-evidence: a wake
# is absorbed only when the crew shows it is still working through an actively
# running no-mistakes step or a backend busy signal. A home that opts in with
# config/turnend-churn-absorb lets a bare turn-end also use bounded pane churn
# since the previous poll. Every other no-verb wake surfaces, so a crew
# that finishes (or stops and waits) is never silently swallowed. A declared wait,
# either a paused: external wait or a verified captain-held transfer, is the
# separate idle absorb case and re-surfaces only on its long bounded cadence,
# although its initial no-verb status signal still surfaces in normal mode.
# That cadence is hours long and condition-aware: a paused: line naming
# `until <UTC ISO 8601>` is rechecked when that time passes, but a declared time
# beyond FM_PAUSE_RESURFACE_SECS cannot extend the ordinary recheck cadence, and
# while the away-posture record (state/.afk-contract) exists an
# item held for the captain is never rechecked at all, in either posture.
# While state/.afk exists, the daemon owns triage and this watcher queues and exits
# on every wake. Printed reason lines:
#   signal: <file>...      status/turn-end signals, surfaced when a listed status
#                          span has a captain-relevant event OR a no-verb signal lacks
#                          positive execution evidence, unless afk is active
#   stale: <window>        a provably-working stale is ALWAYS absorbed (with a wedge
#                          timer) regardless of what the status log says - an active
#                          run-step or busy pane outranks even a captain-relevant log
#                          line, since the crew's own log gets no new entry once
#                          firstmate hands it to a no-mistakes validation. A declared
#                          external-wait pause or verified captain-held transfer is
#                          absorbed instead with its own long re-surface cadence,
#                          never as a wedge, and that recheck reason names which
#                          human the wait is on. Only when neither absorb class
#                          applies does the log's latest recognized status event decide:
#                          terminal (captain-relevant) or non-terminal (no verb),
#                          both surfaced at once. A provably-working stale past the
#                          wedge threshold also surfaces, with an "escalation N"
#                          count in the reason; at FM_WEDGE_DEMAND_INSPECT_COUNT
#                          consecutive escalations on the SAME pane, the reason
#                          also carries a "demand-deep-inspection" marker so the
#                          wake payload itself, not just repetition, forces a
#                          closer look instead of another routine supervision
#                          resume. Unless afk is active. A pane about to escalate
#                          whose worker declared why it is quiet - a `paused:`
#                          external wait or a verified `captain-held` transfer -
#                          is deferred to that same long recheck cadence instead
#                          (wedge_wait_evidence), and a pane whose own task
#                          worktree was written during the quiet window is
#                          deferred rather than escalated (wedge_defer_writing),
#                          because files appearing there are liveness the pane and
#                          the run step cannot show; that deferral still
#                          re-surfaces once per PAUSE_RESURFACE_SECS, and a pane
#                          that writes nothing keeps the unchanged schedule.
#                          A genuinely busy pane
#                          (window_is_busy true) is exempt from the above, but
#                          only up to BUSY_TURN_MAX_SECS with no completed turn
#                          (state/<id>.turn-ended, or the spawn record before any
#                          turn completes). Past that bound, a declared external
#                          wait or verified captain-held transfer uses the long
#                          pause recheck cadence; under daemon-backed afk an
#                          external wait is instead handed to the daemon as this
#                          plain reason once per declaration, while captain-held
#                          work stays silent until return
#                          (busy_turn_bound_check owns that split);
#                          every other pane goes through the same wedge timer and
#                          surfaces with the identical "stale: ..." reason,
#                          escalation count, and demand-deep-inspection marker,
#                          for human inspection only - never an automatic
#                          interrupt, signal, or restart of the worker or its
#                          tool process.
#   stale: <window> (unread firstmate instruction: ...)
#                          the steering-inbox ladder spent its delivery-attempt
#                          budget on an idle pane without an acknowledgement
#   stale: <window> (steering-inbox ladder bookkeeping unwritable: ...)
#                          an unhandled record's ladder cannot advance; quiet
#                          successful attempts never wake firstmate
#                          (bin/fm-task-inbox-lib.sh owns the ladder policy)
#   check: <script>: <out> authenticated check output, always actionable
#   check: process-event result captured: <keys>
#                          a durably captured process-to-event result is queued
#                          and has not been surfaced yet; reported once per
#                          captured generation, never again while that record
#                          stays queued and never once it is acknowledged
#   check: process-event source stranded: <keys>
#                          a registered process-to-event source has a claim
#                          reconcile will not displace and nothing collecting
#                          for it (bin/fm-procevent.sh reconcile queues it
#                          once per stranded claim generation); the queued
#                          payload names what clears it
#   check: process-event source failed to start: <keys>
#                          a registered process-to-event source was launched by
#                          reconcile and did not prove it took the claim within
#                          the confirm window, so nothing is confirmed to be
#                          collecting for it and every cycle will relaunch it
#                          (bin/fm-procevent.sh reconcile queues it once per
#                          failure episode, and a later cycle that finds the
#                          source owned closes that episode); the queued
#                          payload names what to check. These three kinds are
#                          joined with `;` when more than one surfaces in a cycle
#   check: rejected unauthenticated state checks: <paths>
#                          unsafe state checks were refused without execution
#   check: rejected unauthenticated PR poll retirement receipts: <paths>
#                          invalid pending retirements were preserved without
#                          running a check or removing poll artifacts
#   heartbeat              fleet-scan backstop found an unsurfaced captain-relevant
#                          status, unless afk is active
#   check: inactive-outcome bounded poll-loop reconciliation found a suspicious
#                          inactive terminal outcome that still lacks its durable
#                          upstream receipt
#   check: secondmate provider error: mate=<id> <summary>
#                          a local secondmate pane tail contains a provider or
#                          upstream failure; one wake is emitted per error
#                          episode, the episode is keyed by the matched failure
#                          context, and the marker clears when the pane recovers
#   check: secondmate wake-loop stalled: mate=<id> row=<seq> idle=<seconds>s
#                          an actionable row in an endpoint-recorded local
#                          secondmate home's durable wake queue did not advance
#                          between observations for FM_SECONDMATE_WAKE_STALL_SECS
#                          while the mate was not in an active turn (a busy mate
#                          is exempt only until the queue has been frozen for
#                          BUSY_TURN_MAX_SECS); declared external-wait pause
#                          rows do not feed this escalation, observation is
#                          read-only, and one parent notification covers each
#                          no-progress episode
#   stale: <window> (turn hang suspect: turn <minutes>m with zero progress and
#                          zero output growth; consider interrupt+relaunch)
#                          a local secondmate stayed provably busy past its
#                          turn_hang_secs / FM_SECONDMATE_TURN_HANG_SECS bound
#                          (the semantic verdict when one exists, else the
#                          harness-scoped rendered busy footer) while
#                          state/<id>.progress and its durable output roots both
#                          showed no growth over that same window across
#                          consecutive confirming polls; a fresh write moves the
#                          window forward and must then show its own silence;
#                          ordinary crews already reach the busy-turn bound
#                          through the pane-stale path that secondmates skip
#   check: secondmate backlog neglected: mate=<id> inflight=<n> queued=<n> idle=<seconds>s
#                          a local secondmate that says it is not working, whose
#                          pane is not busy, and whose own backlog still carries
#                          unfinished items (in_flight plus queued) has not seen
#                          that unfinished-id set change for
#                          FM_SECONDMATE_NEGLECTED_BACKLOG_SECS; the fingerprint is
#                          the order-independent sha256 of those ids, so a parent
#                          editing its ledger cannot refresh it - only completing
#                          or adding an item can; one check wake per episode
#   check: secondmate backlog neglect undecidable: mate=<id> cause=<cause>
#                          this detector could not CHECK one mate - its backlog
#                          read failed or no sha256 tool is installed - so "it
#                          found nothing" is not claimed; one wake per cause, the
#                          neglect window is left untouched, and the alarm stays
#                          armed rather than quietly retiring
# For normal supervision, resume the session-start primary-harness protocol
# after each printed reason. Direct duplicate invocations of this script still
# no-op through the watcher singleton lock.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
mkdir -p "$STATE"

# The native event fast-path and only its true dependencies have one narrow
# production owner. The Herdr event-wait smoke test consumes this same owner
# without sourcing the entire watcher graph.
# The shared transition owner is a canonical lint root itself. Stop duplicate
# source-graph expansion here: following its backend graph from this large
# runtime can exceed the bounded CI lint worker while adding no uncovered file.
# shellcheck source=/dev/null
. "$SCRIPT_DIR/fm-push-transition-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# Only for the arm-time check on FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS below;
# the per-cycle reconcile itself runs as a separate process.
# shellcheck source=bin/fm-procevent-lib.sh
. "$SCRIPT_DIR/fm-procevent-lib.sh"
# Single owner of durable merge-outcome publication, shared with
# bin/fm-pr-merge.sh so self and poll origins use the same role-routed outcome.
# The watcher still owns immediate delivery of its actionable poll result and
# poll retirement.
# This library is a canonical lint root in its own right, and it reaches the
# wake queue, PR identity, and secondmate parent libraries. Keep it an analysis
# boundary here for the same reason as the transition and inbox owners above and
# below: following its graph from this large runtime exceeds the bounded CI lint
# worker while adding no uncovered file.
# shellcheck source=/dev/null
. "$SCRIPT_DIR/fm-merge-outcome-lib.sh"
# The durable merge-authority owner is shared with bin/fm-pr-merge.sh. The
# watcher consumes only its identity-bound record after a poll observes landing.
# shellcheck source=/dev/null
. "$SCRIPT_DIR/fm-merge-authority-lib.sh"
# shellcheck source=bin/fm-x-lib.sh
. "$SCRIPT_DIR/fm-x-lib.sh"
# shellcheck source=bin/fm-check-lib.sh
. "$SCRIPT_DIR/fm-check-lib.sh"
# Parent-owned secondmate missed-report guards: durable pending-reply
# expectations created by fm-send on marked secondmate requests. The tick is
# cheap when no records exist and never scrapes secondmate conversation.
# shellcheck source=bin/fm-pending-reply-lib.sh
. "$SCRIPT_DIR/fm-pending-reply-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# Steering-inbox loss detection: bin/fm-task-inbox-lib.sh owns the record,
# doorbell, re-ring ladder, and unavailable-endpoint contracts; this watcher
# supplies their live endpoint and busy checks plus wake emission
# (inbox_steer_check below).
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$SCRIPT_DIR/fm-task-inbox-lib.sh"
# The away-posture record (state/.afk-contract) is the posture in both the
# attended and the afk session; bin/fm-afk-contract.sh owns its schema and this
# watcher reads only its presence (afk_record_present below).
# shellcheck source=bin/fm-afk-contract.sh
. "$SCRIPT_DIR/fm-afk-contract.sh"

WATCH_LOCK="$STATE/.watch.lock"
WATCH_PATH="$SCRIPT_DIR/fm-watch.sh"
WATCHER_DOWNTIME_MARKER="$STATE/.watcher-down"
# The singleton-lock acquisition, EXIT trap, and the blocking supervision loop
# all live below the source guard at the very bottom of this file (see "Main
# entry"). Sourcing this file for unit tests therefore loads the functions -
# including the event-wait splice below - and returns before acquiring the lock
# or starting the loop. Running it as a script executes the runtime exactly as
# before, byte-for-byte.

# Portable stat. macOS (BSD) stat uses `-f <fmt>`; Linux (GNU) stat uses `-c <fmt>`.
# Do NOT use the `stat -f <fmt> ... || stat -c <fmt> ...` fallback form: on Linux
# `stat -f` is *filesystem* stat and writes a partial filesystem dump ("File: ...",
# "Blocks: ...") to stdout before failing, so the fallback's correct output gets
# appended to that garbage. Arithmetic under `set -u` then aborts on the stray
# token (e.g. the word "File" read as an unset variable), which silently kills the
# watcher mid-cycle. Detect the platform once and pick the right form.
# On Darwin, call /usr/bin/stat rather than PATH-resolved stat so GNU coreutils
# cannot shadow the BSD `-f` syntax.
if [ "$(uname)" = Darwin ]; then
  stat_mtime() { /usr/bin/stat -f %m "$1" 2>/dev/null; }        # epoch seconds of mtime
else
  stat_mtime() { stat -c %Y "$1" 2>/dev/null; }
fi
# bin/fm-classify-lib.sh owns status reported-state signatures and presentation
# markers, while bin/fm-wake-lib.sh owns their wake-facing routing, the legacy
# turn-ended signature, annotation staleness checks, and guarded bookkeeping writes.

POLL=${FM_POLL:-15}                   # seconds between cycles
# The liveness beacon is touched once per cycle, immediately before the
# terminal wait below (event_wait_or_sleep) as well as at the top of the next
# one, so a healthy cycle's beacon can legitimately age up to POLL seconds
# between touches. fm_poll_derived_grace (bin/fm-wake-lib.sh, already sourced
# transitively above) is the single owner of the max(300, poll+60)
# derivation - see docs/turnend-guard.md "Guard grace and the poll cadence".
# This recomputes the library default above now that the real configured
# POLL is known.
WATCHER_STALE_GRACE=${FM_WATCHER_STALE_GRACE:-${FM_GUARD_GRACE:-$(fm_poll_derived_grace "$POLL")}}
HEARTBEAT=${FM_HEARTBEAT:-600}        # base seconds between heartbeat scans
HEARTBEAT_MAX=${FM_HEARTBEAT_MAX:-7200}  # heartbeat backoff cap
CHECK_INTERVAL=${FM_CHECK_INTERVAL:-300}  # seconds between *.check.sh sweeps
CHECK_TIMEOUT=${FM_CHECK_TIMEOUT:-30}     # seconds allowed per *.check.sh
HOME_SUMMARY_INTERVAL=${FM_HOME_SUMMARY_INTERVAL:-300}
case "$HOME_SUMMARY_INTERVAL" in
  ''|*[!0-9]*|0) HOME_SUMMARY_INTERVAL=300 ;;
esac
SIGNAL_GRACE=${FM_SIGNAL_GRACE:-30}   # seconds to linger after a signal so trailing
                                      # signals (a status write, then the same turn's
                                      # turn-end hook) coalesce into one wake
TURNEND_CHURN_ABSORB_SECS=${FM_TURNEND_CHURN_ABSORB_SECS:-900}  # longest a task's
                                      # bare turn-ends may be deferred on pane-churn
                                      # evidence alone (signal_turnend_panes_churned)
# Busy state is decided by the semantic contract in bin/fm-busy-lib.sh, which
# is the single owner of per-harness sources, source attribution, and the one
# remaining rendered-text fallback (Grok only).
# Always-on wake triage: most wakes during a long crew validation are benign (a
# working: note or turn-end while a pipeline runs, a no-change heartbeat). Rather
# than wake firstmate's LLM for each, this watcher classifies every wake in bash
# and ABSORBS the benign majority - it advances the suppression marker, logs to a
# debug log, and keeps blocking WITHOUT enqueuing or exiting. The no-verb signal
# / stale path is absorb-only-on-positive-evidence. The shared proof is an actively
# running no-mistakes step or a busy pane via crew_is_provably_working over
# fm-crew-state.sh; where config/turnend-churn-absorb opts in, a bare turn-end alone
# may also use bounded pane churn since the previous poll.
# Every other crew that stopped its turn is SURFACED, so a finish reported
# only through interactive pane menus (no done: status) is never swallowed. An
# ACTIONABLE wake (a captain-relevant signal, a no-verb signal without either
# eligible proof, any check, a stale pane whose crew is not provably working, a
# provably-working stale past the threshold, or anything unknown) is written to
# the durable queue and exits. That wakes the LLM through the background-task
# completion. The same classifier
# (fm-classify-lib.sh) backs the away-mode daemon; while state/.afk exists the
# daemon owns triage, so this watcher reverts to one-shot (enqueue + exit on every
# wake) and never double-triages - and never runs the costly provably-working read.
STALE_ESCALATE_SECS=${FM_STALE_ESCALATE_SECS:-240}  # idle secs before a provably-working stale escalates as a possible wedge
# A busy pane is unconditional proof of liveness with no built-in duration bound,
# so a hung foreground call can remain hidden even while its rendered busy
# footer changes every poll. BUSY_TURN_MAX_SECS bounds how long any busy pane
# may go without a completed turn or explicit native-harness progress (the
# marker-selection contract is in busy_turn_over_age below). Once this bound
# is crossed, busy_turn_over_age routes the pane through
# busy_turn_bound_check, which hands a crossed bound to the same
# STALE_ESCALATE_SECS-paced wedge_timer_check used for a provably-working
# non-busy stale - so it escalates via the existing stale reason, escalation
# counter, and demand-deep-inspection marker for human inspection only, never an
# automatic interrupt, signal, or restart - unless the crew declared the wait
# itself, which takes the long pause cadence instead. Set generously above
# any legitimate interval without observable progress, including silent long
# tool calls, builds, or test runs.
BUSY_TURN_MAX_SECS=${FM_BUSY_TURN_MAX_SECS:-3600}
# A local secondmate's foreign queue is checked on every poll, but only after this
# bounded interval with no drain progress can it produce a parent notification.
# A healthy mate drains its queue between turns, not inside one, so this default
# sits above a real turn; it is only the backstop behind the active-turn gate in
# secondmate_wake_stall_tick, never a substitute for it.
SECONDMATE_WAKE_STALL_SECS=${FM_SECONDMATE_WAKE_STALL_SECS:-}
case "$SECONDMATE_WAKE_STALL_SECS" in ''|*[!0-9]*|0) SECONDMATE_WAKE_STALL_SECS=180 ;; esac
# A local secondmate skips the ordinary pane-stale path while working, so the
# busy-turn age bound that catches a hung ordinary crew never runs for it. This
# default (30 minutes) is the parent-side turn-in-progress hang bound for mates
# only: past it, with no native progress marker growth AND no durable output
# growth, the watcher surfaces one stale wake after consecutive confirming polls.
# Per-task meta turn_hang_secs= overrides the home default for long backtests.
SECONDMATE_TURN_HANG_SECS=${FM_SECONDMATE_TURN_HANG_SECS:-}
case "$SECONDMATE_TURN_HANG_SECS" in ''|*[!0-9]*|0) SECONDMATE_TURN_HANG_SECS=1800 ;; esac
# Consecutive zero-growth polls required before a secondmate turn hang surfaces.
# One extra confirmation keeps a single slow-but-healthy poll from alarming.
SECONDMATE_TURN_HANG_CONFIRM=${FM_SECONDMATE_TURN_HANG_CONFIRM:-}
case "$SECONDMATE_TURN_HANG_CONFIRM" in ''|*[!0-9]*|0) SECONDMATE_TURN_HANG_CONFIRM=2 ;; esac
# A self-continuing secondmate (meta self_continue=1) that ends a turn with a
# terminal done line is expected to start its next experiment without waiting
# for a wake. Past FM_SECONDMATE_IDLE_LAPSE_SECS with no new status line and no
# product output, one stale wake surfaces for inspection only. Generic secondmate
# idle stays healthy; this arms only on the explicit opt-in.
SECONDMATE_IDLE_LAPSE_SECS=${FM_SECONDMATE_IDLE_LAPSE_SECS:-}
case "$SECONDMATE_IDLE_LAPSE_SECS" in ''|*[!0-9]*|0) SECONDMATE_IDLE_LAPSE_SECS=7200 ;; esac
# A local secondmate's own backlog can hold unfinished items that nobody advances
# while the mate reports itself idle and its pane is calm - the healthy-looking
# "done, waiting" shape a 30-day unnoticed stall took. Idle with nothing to do is
# healthy; idle with an untouched queue is the gap. Past this bound with an
# unchanged SET OF UNFINISHED IDS one check wake surfaces. A fingerprint of those
# ids is the whole criterion because the two weaker signals both proved useless:
# the backlog file's mtime moves when a supervisor edits its ledger, and a
# whole-file hash moves when any line is reworded, while only completing or
# adding an item changes the id set - which is exactly "someone advanced the
# queue". Six hours is the default because a legitimate research turn is long.
# Per-task meta neglected_backlog_secs= overrides the home default.
SECONDMATE_NEGLECTED_BACKLOG_SECS=${FM_SECONDMATE_NEGLECTED_BACKLOG_SECS:-}
case "$SECONDMATE_NEGLECTED_BACKLOG_SECS" in ''|*[!0-9]*|0) SECONDMATE_NEGLECTED_BACKLOG_SECS=21600 ;; esac
# FM_SECONDMATE_NEGLECT_READ_SECS bounds one mate-backlog read. It becomes
# FM_TASKS_AXI_TIMEOUT, whose runner refuses a non-positive or non-numeric bound
# (bin/fm-timeout-lib.sh, exit 125), so an unusable value would fail EVERY read
# and quietly retire this detector - the very failure mode it exists to catch.
# Validate it once here, fall back to the default, and remember that we did so
# the tick can say it fell back rather than going mute about it.
SECONDMATE_NEGLECT_READ_SECS=${FM_SECONDMATE_NEGLECT_READ_SECS:-}
SECONDMATE_NEGLECT_READ_SECS_DEFAULTED=0
case "$SECONDMATE_NEGLECT_READ_SECS" in
  '') SECONDMATE_NEGLECT_READ_SECS=10 ;;
  0*|*[!0-9]*) SECONDMATE_NEGLECT_READ_SECS=10; SECONDMATE_NEGLECT_READ_SECS_DEFAULTED=1 ;;
esac
# A crew that declared a pause is idling on a known external wait, so its stale
# pane is absorbed rather than wedge-escalated.
# A captain-held or paused crew whose agent has confidently exited uses the same
# bounded cadence, while a live or ambiguously read agent surfaces on first sight
# and is then held to that same cadence; a secondmate earns the cadence on its
# declaration alone, because its endpoint liveness is deliberately never read
# (pause_state_class owns that split).
# These cases re-surface once for a recheck every PAUSE_RESURFACE_SECS - far
# longer than the wedge threshold, but finite so a forgotten wait cannot rot
# invisibly - except an item held for the captain while the away-posture record
# exists, which is never rechecked (afk_record_present below).
PAUSE_RESURFACE_SECS=${FM_PAUSE_RESURFACE_SECS:-$FM_PAUSE_RESURFACE_SECS_DEFAULT}
# A declared wait that names WHEN it clears (`paused: ... until <UTC ISO 8601>`,
# status_paused_until in fm-classify-lib.sh) is condition-aware: it is not
# rechecked before that time, and it is rechecked once as soon as that time
# passes even when the flat cadence has not elapsed, then held to the cadence.
# Consecutive event-path failures (fm_backend_wait_transition returning 2 -
# connect/subscribe failure) before the push fast-path is disabled for the rest
# of this watcher process and the loop reverts to pure polling (report section
# 5c trigger 3: proven-unreliable-at-runtime). A watcher restart re-probes
# capability, so a transient herdr hiccup self-heals on the next cycle chain.
EVENT_CAP_FAIL_MAX=${FM_EVENT_CAP_FAIL_MAX:-3}
# Per-process memo for the push-capability probe (fm_backend_events_capable runs
# a ~220KB `herdr api schema` read, too heavy to repeat every poll). Keyed by
# "<backend>:<session>"; re-probed only when that key changes.
_event_cap_key=""
_event_cap_ok=0
_event_cap_fails=0

# afk_present: 0 while the away-mode flag exists. When set, the daemon wraps this
# watcher and owns triage, so the watcher must behave one-shot (enqueue + exit on
# every wake) and let the daemon classify - never absorb here, or the daemon's
# digest/injection layer would never see the wake.
afk_present() { [ -e "$STATE/.afk" ]; }

# afk_record_present: 0 while the away-posture record exists (the captain is
# away, in either supervision shape). While it exists an item held for the
# captain is never rechecked: there is nobody to answer it, the return brief
# lists it, and a recheck would only churn (the 2026-09-07 away-window audit
# counted hourly rechecks of captain-held items as pure noise). Declared
# external waits keep their condition-aware cadence in both postures.
afk_record_present() { fm_afk_contract_present "$STATE"; }

# captain_held_silenced <status-line>: 0 when the line declares a captain-held
# transfer and the away-posture record exists, so every stale path absorbs the
# pane silently instead of rechecking it.
captain_held_silenced() {  # <status-line>
  status_is_captain_held "$1" && afk_record_present
}

hash_pane() {
  if command -v md5 >/dev/null 2>&1; then md5 -q; else md5sum | cut -d' ' -f1; fi
}

# window_is_busy: 0 (busy) iff the task's harness is PROVABLY working, through
# the semantic busy-state contract (bin/fm-busy-lib.sh). Only an exact busy
# verdict returns 0: idle, unknown, and dead all return 1, so a converted
# adapter whose semantic state is missing, malformed, stale, or unverified is
# treated as not-provably-working and surfaces rather than being absorbed.
# <tail40> is the same bounded capture already read for hashing and is
# consumed only by the Grok-scoped fallback inside the contract.
window_is_busy() {  # <window> <tail40>
  local w=$1 tail40=$2 task meta verdict
  task=$(window_to_task "$w" "$STATE")
  meta="$STATE/$task.meta"
  if [ -n "$task" ] && [ -f "$meta" ]; then
    verdict=$(fm_busy_classify_meta "$meta" "$task" "$STATE" "$tail40")
  else
    verdict=$(fm_busy_classify "$(window_backend "$w")" "$w" "$(window_harness "$w")" \
      "${task:-unknown}" "$STATE" "$tail40")
  fi
  [ "${verdict%% *}" = busy ]
}

window_kind() {
  local w=$1 meta kind
  meta=$(fm_backend_meta_for_window "$w" "$STATE" 2>/dev/null || true)
  if [ -n "$meta" ]; then
    kind=$(grep '^kind=' "$meta" | cut -d= -f2- || true)
    [ -n "$kind" ] || kind=ship
    echo "$kind"
    return 0
  fi
  echo unknown
}

# window_backend: the backend recorded in the meta whose window= matches <w>,
# defaulting to tmux (absent backend= means tmux; the P1 compatibility
# contract) when no matching meta carries the field, or none matches at all.
window_backend() {
  local w=$1 meta backend
  meta=$(fm_backend_meta_for_window "$w" "$STATE" 2>/dev/null || true)
  if [ -n "$meta" ]; then
    backend=$(grep '^backend=' "$meta" | cut -d= -f2- || true)
    [ -n "$backend" ] || backend=tmux
    echo "$backend"
    return 0
  fi
  echo tmux
}

window_harness() {
  local w=$1 meta
  meta=$(fm_backend_meta_for_window "$w" "$STATE" 2>/dev/null || true)
  [ -n "$meta" ] || return 0
  grep '^harness=' "$meta" | cut -d= -f2- || true
}

window_label() {
  local w=$1 task
  task=$(window_to_task "$w" "$STATE")
  [ -n "$task" ] && printf 'fm-%s' "$task"
}

# The ONE derivation of a window's per-window marker key: `:`, `/` and `.` become
# `_` so a window name is usable as a filename suffix. Every per-window file the
# watcher keeps is named by it (.hash-, .count-, .stale-, .stale-since-,
# .wedge-escalations-, .paused-*, .writing-*, .waiting-*), and live homes hold those markers on
# disk under the current format, so the format lives here alone: a second copy is
# how a future change to it silently orphans a window's markers instead of clearing
# them. The helpers below take the derived key rather than re-deriving it, so one
# poll of one window derives it once.
window_key() {  # <window>
  local key=${1//:/_}
  key=${key//\//_}
  printf '%s' "${key//./_}"
}

inbox_steer_escalate_unavailable() {  # <window> <task> <record>
  local w=$1 task=$2 rec=$3 reason
  reason="stale: $w (unread firstmate instruction: $rec is unhandled and the worker's agent has exited or its endpoint is missing, so the doorbell was not typed; recover the worker)"
  if [ ! -d "${rec%/*}" ] || [ ! -f "$rec" ]; then
    fm_task_inbox_due_action "$STATE" "$task" >/dev/null || true
    return 0
  fi
  fm_wake_append stale "$w" "$reason" || exit 1
  if ! fm_task_inbox_record_escalated "$STATE" "$task" "$rec"; then
    echo "error: stale wake was queued for $task but its inbox escalation marker could not be written" >&2
    exit 1
  fi
  wake "$reason"
}

# Steering-inbox loss detection, one cheap check per recorded window per poll.
# Quiet when healthy: an absent, empty, or handled inbox costs one directory
# glob and produces nothing. When the ladder (fm_task_inbox_due_action, the
# policy owner) reports a due action, a busy pane just waits - the record is
# durable and the worker will reach a turn boundary - an idle pane gets one
# delivery attempt, and a spent attempt budget surfaces as an ordinary stale
# wake for stuck-crewmate-recovery, and a pane whose agent is positively dead
# or missing skips the ladder altogether: it is never typed into and surfaces
# as that same stale wake exactly once. If the attempt's ladder write fails while
# its record remains unhandled, that unwritable state surfaces through the same
# stale path instead of silently re-ringing forever; acknowledgement or teardown
# still makes the race quiet. The attempt is data-plane typing or a
# composer-protected skip, never a wake, so normal retries keep the watcher
# blocking. Runs for secondmates
# too: their pane-staleness exemption is about quiet panes being healthy,
# while an unacknowledged instruction past the ladder is a stuck steer.
inbox_steer_check() {  # <window> <task>
  local w=$1 task=$2 action verb rec count tail40 reason ring_rc backend agent_state
  action=$(fm_task_inbox_due_action "$STATE" "$task") || return 0
  verb=${action%% *}
  [ "$verb" != quiet ] || return 0
  rec=${action#* }
  count=
  case "$verb" in
    escalate)
      count=${rec##* }
      rec=${rec% *}
      ;;
  esac
  backend=$(window_backend "$w")
  agent_state=$(fm_backend_agent_state "$backend" "$w" 2>/dev/null || true)
  case "$agent_state" in
    dead|missing)
      inbox_steer_escalate_unavailable "$w" "$task" "$rec"
      return 0
      ;;
  esac
  tail40=$(fm_backend_capture "$backend" "$w" 40 "$(window_label "$w")" 2>/dev/null) || tail40=
  if window_is_busy "$w" "$tail40"; then
    return 0
  fi
  case "$verb" in
    ring)
      ring_rc=0
      fm_task_inbox_ring "$backend" "$w" "$rec" "$(window_label "$w")" || ring_rc=$?
      if [ "$ring_rc" -eq 3 ]; then
        inbox_steer_escalate_unavailable "$w" "$task" "$rec"
        return 0
      fi
      if ! fm_task_inbox_record_ring "$STATE" "$task" "$rec"; then
        if [ ! -f "$rec" ]; then
          fm_task_inbox_due_action "$STATE" "$task" >/dev/null || true
          return 0
        fi
        if [ -d "${rec%/*}" ]; then
          reason="stale: $w (steering-inbox ladder bookkeeping unwritable: ${rec%/*}/.ring-state cannot be written while $rec stays unhandled; the doorbell cannot advance toward escalation - inspect the inbox directory)"
          fm_wake_append stale "$w" "$reason" || exit 1
          wake "$reason"
        fi
      fi
      triage_log "steer-inbox delivery attempt: $task ${rec##*/} result=$ring_rc"
      ;;
    escalate)
      reason="stale: $w (unread firstmate instruction: $rec still unhandled after $count doorbell delivery attempts with an idle pane; inspect the worker)"
      if [ ! -d "${rec%/*}" ] || [ ! -f "$rec" ]; then
        fm_task_inbox_due_action "$STATE" "$task" >/dev/null || true
        return 0
      fi
      fm_wake_append stale "$w" "$reason" || exit 1
      if ! fm_task_inbox_record_escalated "$STATE" "$task" "$rec"; then
        echo "error: stale wake was queued for $task but its inbox escalation marker could not be written" >&2
        exit 1
      fi
      wake "$reason"
      ;;
  esac
}

# 0 (benign/absorb) if EVERY task in a no-verb "signal:" wake has positive work
# evidence; 1 otherwise. Each task may satisfy the authoritative working proof,
# or an eligible bare turn-end may use the opt-in pane-churn proof below.
#
# OFF unless the home creates config/turnend-churn-absorb. The first two proofs
# read a verdict the harness itself vouches for; this one infers execution from
# rendered bytes, which is weaker, so widening the absorb is a home's choice to
# make rather than a default every fleet inherits. With the flag absent this
# delegates to the unchanged all-tasks authoritative proof.
#
# It exists because the first two are unreachable for a harness whose semantic
# busy state has no verified source: bin/fm-crew-state.sh can only answer unknown
# for such an adapter, crew_is_provably_working is therefore never satisfiable,
# and every worker turn boundary surfaced a wake with nothing to act on - the cost
# scaling with the number of workers in flight. Pane churn needs no harness
# cooperation, so it restores the absorb branch for those adapters without
# fabricating a busy verdict any adapter has not earned.
#
# The evidence is the one the pane-staleness backbone below already trusts for
# liveness: this compares a fresh capture against the .hash- marker that backbone
# recorded on the previous poll, which is why the derivation lives here with the
# marker format rather than in the shared classifier. Absorbing here DEFERS a wake
# rather than swallowing it, and the deferral is BOUNDED: a task's turn-ends may
# ride churn evidence for at most FM_TURNEND_CHURN_ABSORB_SECS, tracked per window
# in .churn-since-, after which the wake surfaces and the window restarts. The
# bound is what keeps churn from muting supervision outright. A pane that renders
# continuously - a clock, a spinner, a shell heartbeat, a harness that leaves a
# background renderer alive after its agent yields - never presents the two
# identical consecutive hashes the staleness backbone needs either, so without the
# bound a worker that had genuinely stopped behind such a renderer would be
# deferred here forever with no fallback path left to surface it. Churn and
# staleness read the same pane, so neither can be the other's only backstop.
# Within the bound, an ordinary crew that stops renders nothing more, its pane
# hash stops moving, and the staleness backbone surfaces it within a couple of
# polls; any captain-relevant status verb still surfaces immediately through
# signal_files_actionable. That is why this widens the proof instead of
# bounding the wake rate, which would have suppressed genuinely stopped workers.
#
# Every negative outcome returns 1, so absence of evidence surfaces exactly as
# before: any batch that references a secondmate, an unresolvable task, a task
# with no uniquely attributable recorded endpoint, no previous hash to compare
# against (nothing has been polled yet), a capture that fails or comes back empty,
# an exhausted deferral bound, and of course an unchanged pane. Any .status file
# also returns 1: an authored append is content the
# supervisor may need to read, so only the mechanical turn-end marker gets the
# fallback.
#
# NOT a pure read: one bounded pane capture per referenced task that lacks
# authoritative proof. Once EVERY task passes, each churn-proven pane's prior
# .stale- classification and wedge-escalation count are cleared because churn
# begins a new quiet interval; retaining either would make the new interval
# inherit the prior one. Reached only for a non-afk, no-captain-verb signal, so
# it never runs on the ordinary per-wake path.
signal_turnend_panes_churned() {  # <file> ...
  [ -e "$CONFIG/turnend-churn-absorb" ] || return 1
  local f base task meta kind w key backend label terminal prev now since now_s absorb_secs marker age
  local rec_task task_index i j count hash_file hash_bytes created
  local max_absorb_secs=9223372036854775807
  local -a signal_tasks=() signal_statuses=() snapshot_tasks=() snapshot_kinds=()
  local -a snapshot_windows=() snapshot_keys=() snapshot_backends=() snapshot_labels=()
  local -a signal_indexes=() churn_indexes=() churned_keys=() missing_keys=() created_keys=()
  [ "$#" -gt 0 ] || return 1
  for f in "$@"; do
    base=${f##*/}
    case "$base" in
      *.status)     return 1 ;;
      *.turn-ended) task=${base%.turn-ended}; kind=turn-ended ;;
      *)            return 1 ;;
    esac
    [ -n "$task" ] || return 1
    task_index=-1
    for ((i = 0; i < ${#signal_tasks[@]}; i++)); do
      [ "${signal_tasks[$i]}" = "$task" ] && { task_index=$i; break; }
    done
    if [ "$task_index" -lt 0 ]; then
      signal_tasks+=("$task")
      [ "$kind" = status ] && signal_statuses+=(1) || signal_statuses+=(0)
    elif [ "$kind" = status ]; then
      signal_statuses[task_index]=1
    fi
  done
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    rec_task=${meta##*/}
    rec_task=${rec_task%.meta}
    kind=$(fm_meta_get "$meta" kind)
    backend=$(fm_backend_of_meta "$meta")
    if [ "$backend" = orca ]; then
      terminal=$(fm_meta_get "$meta" terminal)
      w=${terminal:-$(fm_meta_get "$meta" window)}
    else
      w=$(fm_meta_get "$meta" window)
    fi
    key=
    [ -n "$w" ] && key=$(window_key "$w")
    label="fm-$rec_task"
    snapshot_tasks+=("$rec_task")
    snapshot_kinds+=("$kind")
    snapshot_windows+=("$w")
    snapshot_keys+=("$key")
    snapshot_backends+=("$backend")
    snapshot_labels+=("$label")
  done
  # These linear lookups deliberately support stock macOS Bash 3.2.57, enforced
  # by macos-stock-bash, and this repository uses no associative arrays in bin/
  # or tests/. A batch is normally one to three tasks and captures dominate its
  # cost; indexed lookup is the upgrade path if coalesced batches grow large.
  for task in "${signal_tasks[@]}"; do
    task_index=-1
    for ((i = 0; i < ${#snapshot_tasks[@]}; i++)); do
      [ "${snapshot_tasks[$i]}" = "$task" ] && { task_index=$i; break; }
    done
    [ "$task_index" -ge 0 ] || return 1
    w=${snapshot_windows[$task_index]}
    key=${snapshot_keys[$task_index]}
    [ -n "$w" ] && [ -n "$key" ] || return 1
    count=0
    for ((j = 0; j < ${#snapshot_keys[@]}; j++)); do
      [ "${snapshot_keys[$j]}" = "$key" ] && count=$((count + 1))
    done
    [ "$count" -eq 1 ] || return 1
    signal_indexes+=("$task_index")
  done
  for task_index in "${signal_indexes[@]}"; do
    [ "${snapshot_kinds[$task_index]}" != secondmate ] || return 1
  done
  for ((i = 0; i < ${#signal_tasks[@]}; i++)); do
    task=${signal_tasks[$i]}
    crew_is_provably_working "$task" && continue
    task_index=${signal_indexes[$i]}
    churn_indexes+=("$task_index")
  done
  [ "${#churn_indexes[@]}" -gt 0 ] || return 0
  [[ $TURNEND_CHURN_ABSORB_SECS =~ ^[1-9][0-9]*$ ]] || return 1
  if [ "${#TURNEND_CHURN_ABSORB_SECS}" -gt "${#max_absorb_secs}" ] \
    || { [ "${#TURNEND_CHURN_ABSORB_SECS}" -eq "${#max_absorb_secs}" ] \
      && [[ $TURNEND_CHURN_ABSORB_SECS -gt $max_absorb_secs ]]; }; then
    return 1
  fi
  absorb_secs=$((10#$TURNEND_CHURN_ABSORB_SECS))
  for task_index in "${churn_indexes[@]}"; do
    w=${snapshot_windows[$task_index]}
    key=${snapshot_keys[$task_index]}
    backend=${snapshot_backends[$task_index]}
    label=${snapshot_labels[$task_index]}
    hash_file="$STATE/.hash-$key"
    hash_bytes=$(LC_ALL=C wc -c 2>/dev/null < "$hash_file") || return 1
    hash_bytes=${hash_bytes//[[:space:]]/}
    [ "$hash_bytes" = 32 ] || return 1
    prev=$(cat "$hash_file" 2>/dev/null) || return 1
    [[ $prev =~ ^[0-9a-f]{32}$ ]] || return 1
    now=$(fm_backend_capture "$backend" "$w" 40 "$label" 2>/dev/null) || return 1
    [ -n "$now" ] || return 1
    [ "$(printf '%s' "$now" | hash_pane)" != "$prev" ] || return 1
    churned_keys+=("$key")
  done
  # Enforce the deferral bound BEFORE any .stale- state is touched, so a wake that
  # surfaces here leaves the staleness backbone's own classification alone.
  now_s=$(date +%s)
  for key in "${churned_keys[@]}"; do
    marker="$STATE/.churn-since-$key"
    if [ ! -e "$marker" ]; then
      [ ! -L "$marker" ] || return 1
      missing_keys+=("$key")
      continue
    fi
    since=$(cat "$marker" 2>/dev/null) || return 1
    [[ $since =~ ^(0|[1-9][0-9]*)$ ]] || return 1
    if [ "${#since}" -gt "${#now_s}" ] \
      || { [ "${#since}" -eq "${#now_s}" ] && [[ $since > $now_s ]]; }; then
      return 1
    fi
    age=$((10#$now_s - 10#$since))
    if [ "$age" -ge "$absorb_secs" ]; then
      rm -f "$marker"
      return 1
    fi
  done
  for key in "${missing_keys[@]+"${missing_keys[@]}"}"; do
    marker="$STATE/.churn-since-$key"
    if (set -C; printf '%s' "$now_s" > "$marker") 2>/dev/null; then
      created_keys+=("$key")
      continue
    fi
    for created in "${created_keys[@]+"${created_keys[@]}"}"; do
      rm -f "$STATE/.churn-since-$created"
    done
    return 1
  done
  for key in "${churned_keys[@]}"; do
    if ! rm -f "$STATE/.stale-$key" "$STATE/.wedge-escalations-$key"; then
      for created in "${created_keys[@]+"${created_keys[@]}"}"; do
        rm -f "$STATE/.churn-since-$created"
      done
      return 1
    fi
  done
  return 0
}

recorded_windows() {
  local meta w seen=
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    w=$(fm_backend_target_of_meta "$meta")
    [ -n "$w" ] || continue
    case "$seen" in
      *"|$w|"*) continue ;;
    esac
    seen="$seen|$w|"
    printf '%s\n' "$w"
  done
}

# Print the oldest structurally valid ACTIONABLE row in a local secondmate's
# foreign queue. A stale recheck that explicitly identifies itself as a declared
# external-wait pause is not evidence that the mate's wake loop is stuck: the
# pause cadence already owns that bounded visibility, and blocked waits remain
# actionable because they do not carry this declaration. This is a read-only
# observation: the receiving home owns acknowledgement and this parent never
# changes the row or the foreign queue.
# Tri-state read of a mate's own newest status line, so a log that cannot be read
# is never mistaken for a declared pause: 0 = that line declares directed idleness,
# 1 = it does not, 3 = the line could not be read. Silence alone suppresses nothing.
# A status object reached through a symlink is not this mate's own declaration, so it
# reads as undecidable rather than as proof either way.
secondmate_self_declared_idle() {  # <secondmate-home> <task-id> -> 0|1|3
  local home=$1 task=$2 status child_status lines last verb note
  child_status="$home/state/$task.status"
  if [ -e "$child_status" ] || [ -L "$child_status" ]; then
    [ -f "$child_status" ] && [ ! -L "$child_status" ] && [ -r "$child_status" ] || return 3
    status=$child_status
  else
    status="$STATE/$task.status"
    [ -f "$status" ] && [ ! -L "$status" ] && [ -r "$status" ] || return 3
  fi
  lines=$(awk 'NF { print }' "$status" 2>/dev/null) || return 3
  [ -n "$lines" ] || return 3
  last=${lines##*$'\n'}
  verb=$(status_line_verb "$last")
  case "$verb" in paused|idle|working) ;; *) return 1 ;; esac
  note=$(status_line_note "$last")
  printf '%s\n' "$note" | grep -Eiq '^(按指令[[:space:]]+idle|idle[[:space:]]+as[[:space:]]+directed|idle[[:space:]]+by[[:space:]]+instruction)' 2>/dev/null
}

secondmate_oldest_queue_row() {  # <queue-path>
  local queue=$1
  if [ -L "$queue" ] || { [ -e "$queue" ] && { [ ! -f "$queue" ] || [ ! -r "$queue" ]; }; }; then
    return 2
  fi
  [ -e "$queue" ] || return 1
  awk -F '\t' '
    function declared_external_pause(kind, payload) {
      return kind == "stale" \
        && payload ~ /^stale: .*\(paused [0-9]+s, awaiting external - declared (pause,|paused\))/
    }
    NF == 0 { next }
    NF != 5 || $1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/ || $3 !~ /^(signal|stale|check|heartbeat)$/ || $4 == "" {
      invalid = 1
      next
    }
    !declared_external_pause($3, $5) {
      if (!found || $2 < seq) {
        found = 1
        seq = $2
        row = $0
      }
    }
    END {
      if (invalid) exit 2
      if (found) print row
      else exit 1
    }
  ' "$queue" 2>/dev/null
}

# Was any self-driven work expected of this mate? 0 = demonstrably not: the queue
# holds no actionable row, or the mate's own (or, failing that, the parent-channel)
# newest status line declares directed idleness, so the queue-loop and idle-lapse
# alarms have nothing to time. 1 = an actionable row is waiting and nothing
# declares the mate idle. 2 = the queue itself could not be trusted, which the
# caller reports through the invalid-queue notice rather than as an alert. Never
# treat an unreadable queue as proof that nothing was expected.
# Was any self-driven work expected of this mate at all? This is a question about whether
# anything was ever handed over, NOT a way to excuse an alarm once something was:
# 0 = demonstrably nothing expected (no actionable row, or the mate's own newest status line
# declares directed idleness), 1 = work was expected, 2 = that cannot be established, which
# no caller may read as "nothing expected". It exists for the idle-lapse tick, whose alarm is
# raised on silence alone and therefore has to know whether silence meant "idle by order" or
# "still has work". A stall path that already holds an actionable row can never get a useful
# answer from it, so no such path calls it.
secondmate_expectation_absent() {  # <secondmate-home> <task-id> -> 0|1|2
  local home=$1 task=$2 row queue queue_rc
  queue="$home/state/.wake-queue"
  row=$(secondmate_oldest_queue_row "$queue")
  queue_rc=$?
  case "$queue_rc" in
    2) return 2 ;;
    0) secondmate_self_declared_idle "$home" "$task" || return 1 ;;
    1) return 0 ;;
    *) return 1 ;;
  esac
}

secondmate_invalid_queue_tick() {  # <task>
  local task=$1 marker key reason queued
  marker="$STATE/.secondmate-wake-queue-invalid-$task"
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
    return 0
  fi
  key="secondmate-wake-queue-invalid-$task"
  reason="check: secondmate wake queue invalid: mate=$task; queue supervision is continuing without treating it as empty"
  queued=$(fm_wake_queued_keys check) || return 1
  if ! printf '%s\n' "$queued" | grep -Fx "$key" >/dev/null 2>&1; then
    fm_wake_append check "$key" "$reason" || return 1
  fi
  fm_wake_secondmate_queue_invalid_marker_write "$task" || return 1
  wake "$reason"
}

# 0 iff <task> is demonstrably inside an active turn, through the watcher's own
# busy-state knowledge: an exact busy verdict from the semantic contract, bounded by
# the same BUSY_TURN_MAX_SECS that stops a busy pane from proving liveness forever. A
# mate mid-turn has not stopped draining its queue - it simply drains between turns -
# so this gate, not the elapsed interval alone, is what separates a healthy mate from a
# frozen wake loop, and BOTH bounds stay required: the foreign queue's own no-progress
# interval and the mate's turn evidence each answer for a different half of the claim.
#
# Liveness is proved positively and never inferred from an absent clock. Only the live-turn
# progress record says "this task is working right now"; the completed-turn marker says the
# opposite, and a rendered busy footer survives verbatim into an idle pane's scrollback, so
# neither can carry an exemption. That ordering is exactly why ending a turn ends the
# deferral: fm-busy-event.sh removes the progress record when the owner publishes its stop, so
# the next poll sees no positive evidence and reports the still-frozen queue. And a mate whose
# progress record is itself older than the turn bound this fleet already treats as stale gets
# no exemption either, which is what keeps a turn that never ends from hiding anything.
secondmate_in_active_turn() {  # <window> <idle>
  local w=$1 idle=$2 tail40 task progress
  [ -n "$w" ] || return 1
  [ "$idle" -lt "$BUSY_TURN_MAX_SECS" ] || return 1
  task=$(window_to_task "$w" "$STATE")
  if [ -n "$task" ]; then
    progress="$STATE/$task.progress"
    [ -f "$progress" ] && [ ! -L "$progress" ] || return 1
    [ "$(age_of "$progress")" -lt "$BUSY_TURN_MAX_SECS" ] || return 1
  fi
  tail40=$(fm_backend_capture "$(window_backend "$w")" "$w" 40 "$(window_label "$w")" 2>/dev/null) || return 1
  window_is_busy "$w" "$tail40"
}




# Surface one durable parent check when the foreign queue's drain position has
# not moved for the bounded interval. The progress marker records that position
# as the same epoch-sequence row identity the stall receipts use, so the timer
# restarts whenever a different row becomes the oldest actionable one - as the
# mate drains, and as a queue reprovisioned under the same task id starts its
# own generation of rows at whatever sequence it restarts, and neither is a
# continued no-progress episode; row creation time belongs to that identity but
# never to the interval. A moved position ends an alerted episode and starts a
# new observation interval, so a newly-oldest row cannot alert immediately while
# a later genuine freeze remains visible. A mate demonstrably inside an active
# turn defers its escalation, but only while this same interval is under
# BUSY_TURN_MAX_SECS, so a turn that never ends cannot hide a frozen queue.
# Receipts close the append-before-marker crash window without changing the
# foreign queue.
secondmate_wake_stall_tick() {
  local now=$(( $(date +%s) )) threshold=$SECONDMATE_WAKE_STALL_SECS
  local meta task kind remote_host home queue row queue_rc epoch seq row_key marker progress_marker progress observed_at observed_key
  local receipt receipt_dir notify_key queued idle reason episode_alerted
  # Endpoint metadata admits this queue-loop check; secondmate-liveness owns registered mates whose endpoint is missing or dead.
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    kind=$(fm_meta_get "$meta" kind)
    [ "$kind" = secondmate ] || continue
    remote_host=$(fm_meta_get "$meta" remote_host)
    [ -z "$remote_host" ] || continue
    task=${meta##*/}
    task=${task%.meta}
    case "$task" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
    home=$(fm_meta_get "$meta" home)
    [ -n "$home" ] || continue
    [ -f "$home/.fm-secondmate-home" ] && [ ! -L "$home/.fm-secondmate-home" ] || continue
    [ "$(cat "$home/.fm-secondmate-home" 2>/dev/null || true)" = "$task" ] || continue
    queue="$home/state/.wake-queue"
    row=$(secondmate_oldest_queue_row "$queue")
    queue_rc=$?
    case "$queue_rc" in
      0|1)
        fm_wake_secondmate_queue_invalid_marker_clear "$task" || return 1
        ;;
      2)
        secondmate_invalid_queue_tick "$task" || triage_log "secondmate wake queue remains invalid for $task"
        continue
        ;;
      *)
        triage_log "secondmate wake queue observation returned an unexpected result for $task"
        continue
        ;;
    esac
    marker="$STATE/.secondmate-wake-stall-$task"
    progress_marker="$STATE/.secondmate-wake-progress-$task"
    receipt_dir="$STATE/.secondmate-wake-stall-receipts/$task"
    # Holding no actionable row is the only thing that may retire a stall episode here, and
    # it is proven by the reader itself rather than by a declaration: an idle mate drains its
    # own rows, so "nothing expected" already means "no row". A directed-idle declaration
    # cannot excuse a frozen queue, because the parent demonstrably handed work over, so
    # declarations belong to the silence-based idle-lapse tick and never to this path.
    if [ -z "$row" ]; then
      rm -f "$marker" "$progress_marker"
      if [ -e "$receipt_dir" ] || [ -L "$receipt_dir" ]; then
        [ -d "$receipt_dir" ] && [ ! -L "$receipt_dir" ] || return 1
        rm -rf -- "$receipt_dir" || return 1
      fi
      continue
    fi
    IFS=$(printf '\t') read -r epoch seq _row_kind _row_key _row_payload <<EOF
$row
EOF
    case "$epoch" in ''|*[!0-9]*) continue ;; esac
    case "$seq" in ''|*[!0-9]*) continue ;; esac
    row_key="$epoch-$seq"
    episode_alerted=0
    if [ -e "$marker" ] || [ -L "$marker" ]; then
      [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
      episode_alerted=1
    fi
    progress=$(cat "$progress_marker" 2>/dev/null || true)
    observed_at=${progress%%[[:space:]]*}
    observed_key=${progress#*[[:space:]]}
    if [ "$observed_at" = "$progress" ]; then
      observed_key=
    else
      observed_key=${observed_key%%[[:space:]]*}
    fi
    case "$observed_at" in ''|*[!0-9]*) observed_at= ;; esac
    case "$observed_key" in ''|*[!0-9-]*) observed_key= ;; esac
    if [ -z "$observed_at" ] || [ -z "$observed_key" ] \
      || [ "$now" -lt "$observed_at" ] || [ "$row_key" != "$observed_key" ]; then
      fm_wake_secondmate_progress_marker_write "$task" "$now" "$row_key" || return 1
      [ "$episode_alerted" -eq 0 ] || rm -f "$marker" || return 1
      continue
    fi
    [ "$episode_alerted" -eq 0 ] || continue
    idle=$((now - observed_at))
    [ "$idle" -ge "$threshold" ] || continue
    ! secondmate_in_active_turn "$(fm_backend_target_of_meta "$meta")" "$idle" || continue
    receipt="$receipt_dir/$row_key"
    if [ "$(cat "$receipt" 2>/dev/null || true)" = "$row_key" ]; then
      fm_wake_secondmate_stall_marker_write "$task" "$row_key" || return 1
      continue
    fi
    notify_key="secondmate-wake-loop-$task-$row_key"
    reason="check: secondmate wake-loop stalled: mate=$task row=$seq idle=${idle}s"
    queued=$(fm_wake_queued_keys check)
    if ! printf '%s\n' "$queued" | grep -Fx "$notify_key" >/dev/null 2>&1; then
      fm_wake_append check "$notify_key" "$reason" || return 1
    fi
    fm_wake_secondmate_stall_receipt_write "$task" "$row_key" || return 1
    fm_wake_secondmate_stall_marker_write "$task" "$row_key" || return 1
    wake "$reason"
  done
  return 0
}

# Surface one provider-error check for a local secondmate pane. The pane tail is
# bounded and is the only source used here: status logs remain owned by the
# secondmate status contract, while this catches a provider failure that stops
# the agent before it can append blocked: or failed:. The episode marker is keyed
# by the identity of the matched failure context, so a different failure in the
# same pane opens a new episode instead of being masked by the earlier one, while
# a repeated failure whose line churns stays one episode and a healthy capture
# clears the marker.
secondmate_provider_error_tick() {
  local meta task kind remote_host win tail error_line error_context error_key marker key queued reason code_end error_re
  # A bare 5xx number is ordinary agent output (row counts, commit hashes, test
  # tallies), so a code only counts next to a failure word or phrase and only when
  # the code closes its clause or names an HTTP reason phrase: `server 503 on port
  # 8080`, `status 502 entries fetched`, `error budget 500 ns`, `error rate 500
  # per million`, `timeout 500 ms`, `failed to parse 500 rows`, and `aborted 502
  # stale sessions` all stay quiet. Hex-adjacent codes stay quiet inside hashes.
  code_end='([[:space:]]+(Bad[[:space:]]+Gateway|Gateway[[:space:]]+Timeout|Service[[:space:]]+Unavailable|Internal[[:space:]]+Server[[:space:]]+Error|HTTP[[:space:]]+Version[[:space:]]+Not[[:space:]]+Supported|Network[[:space:]]+Authentication[[:space:]]+Required)|[[:space:]]*[^A-Za-z0-9[:space:]]|[[:space:]]*$)'
  error_re='upstream[[:space:]]+access[[:space:]]+forbidden|upstream[[:space:]]+(error|fail(ure|ed|s)?|unavailable)|bad[[:space:]]+gateway|gateway[[:space:]]+timeout|service[[:space:]]+unavailable|internal[[:space:]]+server[[:space:]]+error|overloaded'
  error_re="$error_re|(^|[^A-Za-z0-9])(http(/[0-9.]+)?|status([_[:space:]]?code)?|error([[:space:]]+code)?|err|exception|fail(ed|ing|s|ure)?|fatal|upstream|denied|forbidden|timeout|timed[[:space:]]+out|refused|unavailable|unreachable|overloaded|abort(ed)?)[^0-9A-Fa-f]{0,16}5[0-9][0-9]$code_end"
  # `returned 502` is a failure only when the code closes the clause; the same
  # shape in `returned 500 items` or `returned 502 requests` is ordinary output.
  error_re="$error_re|(^|[^A-Za-z0-9])(returned|received|got)[^0-9A-Fa-f]{0,12}5[0-9][0-9]$code_end"
  error_re="$error_re|((429[[:space:]]+too[[:space:]]+many[[:space:]]+requests)|(rate[ -]?limit|quota|concurren(cy|t))[^.!?]{0,40}(exceeded|reached|hit|exceed|busy))"
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    kind=$(fm_meta_get "$meta" kind)
    [ "$kind" = secondmate ] || continue
    remote_host=$(fm_meta_get "$meta" remote_host)
    [ -z "$remote_host" ] || continue
    task=${meta##*/}
    task=${task%.meta}
    case "$task" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
    win=$(fm_backend_target_of_meta "$meta")
    [ -n "$win" ] || continue
    tail=$(fm_backend_capture "$(window_backend "$win")" "$win" 80 "$(window_label "$win")" 2>/dev/null) || {
      # An unreadable pane is not evidence that a provider episode ended.
      # Preserve the marker and let the next successful capture classify it.
      continue
    }
    marker="$STATE/.secondmate-provider-error-$task"
    if ! printf '%s\n' "$tail" | grep -Eiq "$error_re"; then
      if [ -e "$marker" ] || [ -L "$marker" ]; then
        [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
        rm -f "$marker" || return 1
      fi
      continue
    fi
    error_line=$(printf '%s\n' "$tail" | grep -Ei "$error_re" | tail -1 | tr '\t\r\n' ' ' | cut -c1-240)
    [ -n "$error_line" ] || error_line="provider or upstream error detected in pane tail"
    # Episode identity is the matched failure context, not the whole line:
    # a repeated error whose timestamp or request id churns stays one episode,
    # while a different failure context re-alerts.
    error_context=$(printf '%s\n' "$tail" | grep -Eio "$error_re" | tail -1 | tr '\t\r\n' ' ' | tr -s ' ' | cut -c1-240)
    [ -n "$error_context" ] || error_context="$error_line"
    error_key=$(printf '%s' "$error_context" | tr '[:upper:]' '[:lower:]' | cksum | awk '{ print $1 ":" $2 }') || return 1
    if [ -e "$marker" ] || [ -L "$marker" ]; then
      [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
      if [ "$(cat "$marker" 2>/dev/null || true)" = "$error_key" ]; then
        continue
      fi
    fi
    key="secondmate-provider-error-$task"
    reason="check: secondmate provider error: mate=$task $error_line"
    queued=$(fm_wake_queued_keys check)
    if ! printf '%s\n' "$queued" | grep -Fx "$key" >/dev/null 2>&1; then
      fm_wake_append check "$key" "$reason" || return 1
    fi
    printf '%s\n' "$error_key" > "$marker" || return 1
    wake "$reason"
  done
  return 0
}

# Reachable busy verdict for a local secondmate turn-hang observation. The
# shared semantic contract is consulted first and its verdict is final whenever
# it is not unknown: an exact idle or dead outranks a stale rendered footer. A
# secondmate has no semantic busy wiring by design (an idle mate pane is
# healthy), so an unknown verdict falls back to the harness-scoped rendered busy
# footer that the secondmate pending-reply delivery observation also trusts.
# Only an exact busy from either source counts; unknown and idle stay out.
secondmate_pane_busy() {  # <window> [tail40]
  local w=$1 tail40=${2-} task meta verdict
  task=$(window_to_task "$w" "$STATE")
  meta="$STATE/$task.meta"
  if [ -n "$task" ] && [ -f "$meta" ]; then
    verdict=$(fm_busy_classify_meta "$meta" "$task" "$STATE" "$tail40")
  else
    verdict=$(fm_busy_classify "$(window_backend "$w")" "$w" "$(window_harness "$w")" \
      "${task:-unknown}" "$STATE" "$tail40")
  fi
  case "${verdict%% *}" in
    busy) return 0 ;;
    idle|dead) return 1 ;;
  esac
  [ -n "$tail40" ] || tail40=$(fm_backend_capture "$(window_backend "$w")" "$w" 40 "$(window_label "$w")" 2>/dev/null) || return 1
  printf '%s' "$tail40" | grep -v '^[[:space:]]*$' | tail -6 \
    | fm_busy_lines_match "$(window_harness "$w")"
}

# Per-task turn hang bound for a secondmate: meta turn_hang_secs= wins when it is a
# positive integer, otherwise the home default SECONDMATE_TURN_HANG_SECS applies.
secondmate_turn_hang_bound_secs() {  # <meta-file>
  local meta=$1 raw
  raw=$(fm_meta_get "$meta" turn_hang_secs)
  case "$raw" in
    ''|*[!0-9]*|0) printf '%s\n' "$SECONDMATE_TURN_HANG_SECS" ;;
    *) printf '%s\n' "$raw" ;;
  esac
}

# Clear a secondmate turn-hang observation when the mate is no longer a hang
# candidate (idle, declared wait, fresh progress, or output growth). The alerted
# marker is separate so one episode still surfaces only once until the hang ends.
secondmate_turn_hang_clear_observation() {  # <task>
  local task=$1
  rm -f "$STATE/.secondmate-turn-hang-$task" \
    "$STATE/.secondmate-turn-hang-anchor-$task" \
    "$STATE/.secondmate-turn-hang-progress-$task"
}

# Idle-lapse bound for a self-continuing secondmate: meta idle_lapse_secs= wins
# when it is a positive integer, otherwise FM_SECONDMATE_IDLE_LAPSE_SECS
# (default 7200) applies.
secondmate_idle_lapse_bound_secs() {  # <meta-file>
  local meta_file=$1 raw
  raw=$(fm_meta_get "$meta_file" idle_lapse_secs)
  case "$raw" in
    ''|*[!0-9]*|0) printf '%s\n' "$SECONDMATE_IDLE_LAPSE_SECS" ;;
    *) printf '%s\n' "$raw" ;;
  esac
}

# Parent-side idle-lapse detector for self-continuing secondmates. A mate whose
# charter says "turn ends by starting the next experiment" can stop silently
# right after a terminal done: line - the pane is not busy, so the turn-hang
# tick skips it, and the ordinary pane-stale path skips secondmates by design,
# leaving the "done but not continuing" form in a supervision gap (observed
# live 2026-09-13). Generic idle is healthy, so this tick arms only on the
# explicit meta self_continue=1 opt-in, and it fires only when ALL of:
#   - the newest status line's verb is a terminal done
#   - the mate is not busy (turn-hang tick owns the busy form)
#   - the status file's age exceeds the idle-lapse bound
#   - no durable output growth under the mate's product roots since the
#     observation anchor (writing a report counts as continuing, but the
#     refreshed anchor means one write can only suppress one window)
# One stale wake per lapse episode; the marker clears only when the mate works
# or reports again, so a later genuine lapse alarms afresh.
secondmate_self_continue_effective() {  # <meta-file> <home>
  local meta=$1 home=$2 v brief
  v=$(fm_meta_get "$meta" self_continue)
  case "$v" in 0|1) printf '%s\n' "$v"; return 0 ;; esac
  if [ -f "$home/data/charter.md" ]; then
    brief="$home/data/charter.md"
  else
    brief="$FM_HOME/data/${meta##*/}"
    brief="${brief%.meta}/brief.md"
  fi
  grep '^Self-continuation: enabled$' "$brief" >/dev/null 2>&1 && { printf '1\n'; return 0; }
  printf '0\n'
}

secondmate_idle_lapse_tick() {
  local meta task kind remote_host home win bound age last verb anchor reason queued
  local expect_rc notify_key
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    kind=$(fm_meta_get "$meta" kind)
    [ "$kind" = secondmate ] || continue
    remote_host=$(fm_meta_get "$meta" remote_host)
    [ -z "$remote_host" ] || continue
    task=${meta##*/}
    task=${task%.meta}
    case "$task" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
    home=$(fm_meta_get "$meta" home)
    [ -n "$home" ] || continue
    [ "$(secondmate_self_continue_effective "$meta" "$home")" = 1 ] || continue
    [ -f "$home/.fm-secondmate-home" ] && [ ! -L "$home/.fm-secondmate-home" ] || continue
    [ "$(cat "$home/.fm-secondmate-home" 2>/dev/null || true)" = "$task" ] || continue
    # Silence is the whole evidence here, so only a PROVEN absence of expectation may
    # suppress this alarm. Undecidable falls through to the ordinary checks below, which
    # keeps a mate whose queue cannot be read still visible instead of quietly retiring a
    # real silent-mate alert - the same "cannot tell is not proof" rule the classifier fold
    # applies to pending-reply records.
    secondmate_expectation_absent "$home" "$task"
    expect_rc=$?
    if [ "$expect_rc" -eq 0 ]; then
      rm -f "$STATE/.secondmate-idle-alerted-$task"
      continue
    fi
    if [ "$expect_rc" -eq 2 ]; then
      # Report the inability to decide once per episode, then keep evaluating this mate
      # normally so an unreadable queue never looks like a mate with nothing to do.
      notify_key="secondmate-idle-lapse-undecidable-$task"
      queued=$(fm_wake_queued_keys check)
      if ! printf '%s\n' "$queued" | grep -Fx "$notify_key" >/dev/null 2>&1; then
        fm_wake_append check "$notify_key" \
          "check: secondmate idle lapse undecidable: mate=$task cause=expectation-unreadable; the lapse alarm stays armed" || return 1
      fi
    fi
    win=$(fm_backend_target_of_meta "$meta")
    [ -n "$win" ] || continue
    anchor="$STATE/.secondmate-idle-anchor-$task"
    last=$(last_status_line "$STATE/$task.status")
    verb=$(status_line_verb "$last")
    [ "$verb" = 'done' ] || { rm -f "$STATE/.secondmate-idle-alerted-$task" "$anchor"; continue; }
    # A reachable busy verdict means the mate is working the next turn already,
    # whatever its last status line says; the turn-hang tick owns that form.
    if secondmate_pane_busy "$win"; then
      rm -f "$STATE/.secondmate-idle-alerted-$task" "$anchor"
      continue
    fi
    bound=$(secondmate_idle_lapse_bound_secs "$meta")
    age=$(age_of "$STATE/$task.status")
    [ "$age" -ge "$bound" ] || { rm -f "$STATE/.secondmate-idle-alerted-$task" "$anchor"; continue; }
    # Seed the observation window from the done line so the first alarm still
    # fires on the normal bound, then move it forward only when a NEW product
    # write appears. An earlier write can therefore not mask a later silence.
    [ -f "$anchor" ] || touch -r "$STATE/$task.status" "$anchor" || return 1
    if secondmate_output_written_since "$task" "$STATE" "$anchor"; then
      touch "$anchor" || return 1
      rm -f "$STATE/.secondmate-idle-alerted-$task"
      continue
    fi
    [ "$(age_of "$anchor")" -ge "$bound" ] || { rm -f "$STATE/.secondmate-idle-alerted-$task"; continue; }
    [ -f "$STATE/.secondmate-idle-alerted-$task" ] && continue
    reason="stale: $win (idle lapse: done $(( age / 3600 ))h ago with self-continue charter but no next action; consider relaunch with charter reminder)"
    queued=$(fm_wake_queued_keys stale)
    if ! printf '%s\n' "$queued" | grep -Fx "$win" >/dev/null 2>&1; then
      fm_wake_append stale "$win" "$reason" || return 1
    fi
    : > "$STATE/.secondmate-idle-alerted-$task" || return 1
    wake "$reason"
  done
  return 0
}

# Per-task neglect bound for a local secondmate's own backlog: meta
# neglected_backlog_secs= wins when it is a positive integer, otherwise
# FM_SECONDMATE_NEGLECTED_BACKLOG_SECS (default 21600) applies.
secondmate_neglected_backlog_bound_secs() {  # <meta-file>
  local meta_file=$1 raw
  raw=$(fm_meta_get "$meta_file" neglected_backlog_secs)
  case "$raw" in
    ''|*[!0-9]*|0) printf '%s\n' "$SECONDMATE_NEGLECTED_BACKLOG_SECS" ;;
    *) printf '%s\n' "$raw" ;;
  esac
}

# The unfinished half of one secondmate home's own backlog, read through the same
# reader the parent's own backlog readers use (bin/fm-backlog-transition-lib.sh
# over the mate home's own .tasks.toml) rather than a second parser here. That
# reader arrives with bin/fm-x-lib.sh, which this runtime sources above, so no
# second source graph is opened for it. Sets FM_NEGLECT_INFLIGHT /
# FM_NEGLECT_QUEUED to the ordinal counts, and FM_NEGLECT_IDS to the
# newline-separated sorted id set; returns non-zero, leaving them empty, when the
# backlog cannot be read at all - a home whose queue cannot be read is not a home
# with nothing to do.
secondmate_unfinished_ids() {  # <secondmate-home>
  local home=$1 out rows
  FM_NEGLECT_INFLIGHT=
  FM_NEGLECT_QUEUED=
  FM_NEGLECT_IDS=
  [ -d "$home/data" ] || return 1
  command -v fm_backlog_row_list >/dev/null 2>&1 || return 1
  out=$(FM_TASKS_AXI_TIMEOUT=$SECONDMATE_NEGLECT_READ_SECS \
    fm_backlog_row_list "$home/data" --limit 1000000 2>/dev/null) || return 1
  # Only the first two comma-separated listing fields are read: both are slugs
  # that precede any quoted title, so a title carrying commas cannot shift them.
  rows=$(printf '%s\n' "$out" | awk -F, '
    /^  [A-Za-z0-9._-]+,/ {
      id = $1; sub(/^ +/, "", id); state = $2
      if (state == "in_flight" || state == "queued") printf "%s\t%s\n", state, id
    }')
  FM_NEGLECT_INFLIGHT=$(printf '%s\n' "$rows" | awk -F '\t' '$1 == "in_flight"' \
    | sed '/^$/d' | wc -l | tr -d ' ')
  FM_NEGLECT_QUEUED=$(printf '%s\n' "$rows" | awk -F '\t' '$1 == "queued"' \
    | sed '/^$/d' | wc -l | tr -d ' ')
  FM_NEGLECT_IDS=$(printf '%s\n' "$rows" | awk -F '\t' 'NF == 2 { print $2 }' \
    | LC_ALL=C sort -u)
  return 0
}

# The order-independent sha256 of one sorted unfinished-id set, printed on stdout.
# Returns non-zero when no usable digest tool is on this host or every available
# one fails, so its caller can tell "this queue has not moved" from "this detector
# cannot compute" - the distinction the whole tick exists to preserve. Each
# candidate is tried in turn, so a present-but-broken shasum still falls through
# to sha256sum rather than disabling the detector.
secondmate_neglect_fingerprint() {  # <sorted-ids>
  local ids=$1 digest tool
  for tool in shasum sha256sum; do
    command -v "$tool" >/dev/null 2>&1 || continue
    if [ "$tool" = shasum ]; then
      digest=$(printf '%s\n' "$ids" | shasum -a 256 | awk '{print $1}') || continue
    else
      digest=$(printf '%s\n' "$ids" | sha256sum | awk '{print $1}') || continue
    fi
    case "$digest" in ''|*[!0-9A-Fa-f]*) continue ;; esac
    printf '%s\n' "$digest"
    return 0
  done
  return 1
}

# The observation record for one mate's neglect window: "<fingerprint> <observed-at>",
# the same shape .secondmate-wake-progress-<task> uses. Written atomically so a
# torn write cannot read as a changed fingerprint and silently restart the window.
secondmate_neglect_fingerprint_write() {  # <task> <fingerprint> <observed-at>
  local task=$1 fingerprint=$2 observed_at=$3 marker tmp
  case "$task" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  case "$fingerprint" in ''|*[!A-Fa-f0-9]*) return 1 ;; esac
  case "$observed_at" in ''|*[!0-9]*) return 1 ;; esac
  marker="$STATE/.secondmate-neglect-fingerprint-$task"
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  fi
  tmp=$(mktemp "$STATE/.secondmate-neglect-fingerprint.XXXXXX") || return 1
  if ! printf '%s\t%s\n' "$fingerprint" "$observed_at" > "$tmp" || ! chmod 0600 "$tmp" \
    || ! mv -f -- "$tmp" "$marker"; then
    rm -f -- "$tmp"
    return 1
  fi
}

# Parent-side neglected-backlog detector for local secondmates. A mate that
# reports itself not working, whose pane is calm, and whose own backlog still
# carries unfinished items is idling on work nobody is advancing - the shape a
# 30-day unnoticed stall took (observed 2026-11-22). Idling with an EMPTY queue
# stays healthy; this tick exists only for the other half, which the idle-lapse
# tick cannot see because that tick judges a status file's age and product-output
# growth, and both are refreshed by a supervisor editing the mate's records.
# It fires only when ALL of:
#   - kind=secondmate and local (a remote mate's backlog lives on its own host)
#   - the mate's own backlog has at least one in_flight or queued item
#   - the newest status line is readable and its verb is the done form the idle-lapse
#     tick above already treats as "finished this turn, waiting" - the shared
#     status_line_verb vocabulary, never a second verb table here
#   - the pane is not busy (the turn-hang tick owns the busy form)
#   - the sorted unfinished-id sha256 has not changed for the bound
# The fingerprint is deliberately not an mtime and not a whole-file hash: only
# completing or adding an item changes it, which is precisely "someone advanced
# the queue". One check wake per episode; the marker clears as soon as the id set
# moves or the mate starts working, so a later genuine stall alarms afresh.
secondmate_neglect_wake_key() {  # <task> <fingerprint>
  printf 'secondmate-backlog-neglected-%s-%s' "$1" "$(printf '%s' "$2" | cut -c1-16)"
}

# Report one mate's inability to CHECK - a backlog read this runtime cannot bound
# or a digest this host cannot compute - as its own check wake, keyed by the
# cause so a persistent cause surfaces once and a NEW cause surfaces again. The
# neglect window is deliberately left untouched: an undecidable poll must neither
# start nor restart nor spend a legitimate six-hour window. This is the same
# "cannot tell is not proof" split bin/fm-watch.sh's idle-lapse tick already makes
# for an unreadable expectation queue - one report per cause, the alarm stays
# armed - rather than a second escalation ladder of its own.
secondmate_neglect_undecidable() {  # <task> <cause>
  local task=$1 cause=$2 marker reason queued
  marker="$STATE/.secondmate-neglect-undecidable-$task"
  reason="check: secondmate backlog neglect undecidable: mate=$task cause=$cause; the neglect alarm stays armed"
  # Log once per (mate, cause) episode, then keep the queued wake present until
  # someone handles it: the queue dedupe makes a drained wake return on the next
  # poll, so a persistent misconfiguration keeps asking instead of going quiet
  # after a single sighting.
  if [ "$(cat "$marker" 2>/dev/null || true)" != "$cause" ]; then
    triage_log "secondmate backlog neglect undecidable ($cause) for $task"
    printf '%s\n' "$cause" > "$marker" || return 1
  fi
  queued=$(fm_wake_queued_keys check)
  if ! printf '%s\n' "$queued" \
    | grep -Fx "secondmate-backlog-neglect-undecidable-$task-$cause" >/dev/null 2>&1; then
    fm_wake_append check "secondmate-backlog-neglect-undecidable-$task-$cause" "$reason" || return 1
  fi
  return 0
}

# An unusable FM_SECONDMATE_NEGLECT_READ_SECS falls back to the default bound (see
# the validation where it is read), which keeps the detector running - but a
# silent recovery would still hide an operator hand-editing this home into a
# shape nobody noticed. Say so durably, without opening a second alarm shape: one
# triage line per process and one deduped check wake that returns after a drain
# for as long as the value stays unusable.
secondmate_neglect_report_read_bound() {
  local reason queued
  [ "$SECONDMATE_NEGLECT_READ_SECS_DEFAULTED" = 1 ] || return 0
  if [ -z "${FM_SECONDMATE_NEGLECT_READ_REPORTED:-}" ]; then
    triage_log "secondmate backlog neglect read bound invalid; fell back to ${SECONDMATE_NEGLECT_READ_SECS}s"
    # shellcheck disable=SC2034 # Session-scoped: keeps the line above to one per process.
    FM_SECONDMATE_NEGLECT_READ_REPORTED=1
  fi
  reason="check: secondmate backlog neglect read bound invalid: FM_SECONDMATE_NEGLECT_READ_SECS is not a positive integer; using ${SECONDMATE_NEGLECT_READ_SECS}s"
  queued=$(fm_wake_queued_keys check)
  if ! printf '%s\n' "$queued" \
    | grep -Fx 'secondmate-backlog-neglect-read-bound-invalid' >/dev/null 2>&1; then
    fm_wake_append check 'secondmate-backlog-neglect-read-bound-invalid' "$reason" || return 1
  fi
  return 0
}

secondmate_neglected_backlog_tick() {
  local meta task kind remote_host home win last verb bound marker anchor
  local fingerprint observed_at idle reason queued notify_key
  secondmate_neglect_report_read_bound || return 1
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    kind=$(fm_meta_get "$meta" kind)
    [ "$kind" = secondmate ] || continue
    remote_host=$(fm_meta_get "$meta" remote_host)
    [ -z "$remote_host" ] || continue
    task=${meta##*/}
    task=${task%.meta}
    case "$task" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
    home=$(fm_meta_get "$meta" home)
    [ -n "$home" ] || continue
    [ -f "$home/.fm-secondmate-home" ] && [ ! -L "$home/.fm-secondmate-home" ] || continue
    [ "$(cat "$home/.fm-secondmate-home" 2>/dev/null || true)" = "$task" ] || continue
    marker="$STATE/.secondmate-neglect-alerted-$task"
    last=$(last_status_line "$STATE/$task.status")
    verb=$(status_line_verb "$last")
    # "Not working" is read through the shared verb vocabulary, never a second
    # table here: this tick owns exactly the done form the idle-lapse tick above
    # already calls finished-and-waiting, so it takes over no other tick's shape,
    # and a status log that cannot be read is undecidable rather than proof of
    # idleness - the same "cannot tell is not proof" rule the pending-reply fold
    # applies. A mate that is mid-turn, blocked, or parked on a declaration owes
    # its quiet to something a supervisor can already see.
    [ -n "$last" ] || continue
    if status_is_paused_or_captain_held "$last"; then
      rm -f "$STATE/.secondmate-neglect-fingerprint-$task" "$marker" \
        "$STATE/.secondmate-neglect-undecidable-$task"
      continue
    fi
    [ "$verb" = 'done' ] || {
      rm -f "$STATE/.secondmate-neglect-fingerprint-$task" "$marker" \
        "$STATE/.secondmate-neglect-undecidable-$task"
      continue
    }
    # Ordered after the cheap gates on purpose: a mate that is working, parked, or
    # busy costs no backlog read at all, so the queue probe runs only on the idle
    # form this tick is about.
    win=$(fm_backend_target_of_meta "$meta")
    [ -n "$win" ] || continue
    if secondmate_pane_busy "$win"; then
      rm -f "$STATE/.secondmate-neglect-fingerprint-$task" "$marker" \
        "$STATE/.secondmate-neglect-undecidable-$task"
      continue
    fi
    # Neither an unreadable queue nor an unusable digest tool is evidence that this
    # mate has nothing to do, so neither alarms nor clears the window. Going quiet
    # about it is exactly the failure this detector exists to catch, though: a
    # detector that cannot check must be distinguishable from one that checked and
    # found nothing, so both leave one check wake naming the cause and stand down
    # until the cause clears.
    if ! secondmate_unfinished_ids "$home"; then
      secondmate_neglect_undecidable "$task" backlog-unreadable || return 1
      continue
    fi
    if [ -z "$FM_NEGLECT_IDS" ]; then
      rm -f "$STATE/.secondmate-neglect-fingerprint-$task" "$marker" \
        "$STATE/.secondmate-neglect-undecidable-$task"
      continue
    fi
    if ! fingerprint=$(secondmate_neglect_fingerprint "$FM_NEGLECT_IDS"); then
      secondmate_neglect_undecidable "$task" digest-unavailable || return 1
      continue
    fi
    rm -f "$STATE/.secondmate-neglect-undecidable-$task"
    anchor="$STATE/.secondmate-neglect-fingerprint-$task"
    observed_at=
    if [ -f "$anchor" ]; then
      observed_at=$(sed -n '1s/^[^[:space:]]*[[:space:]]*\([0-9][0-9]*\).*$/\1/p' "$anchor")
    fi
    case "$observed_at" in ''|*[!0-9]*) observed_at= ;; esac
    if [ -z "$observed_at" ] || [ "$(sed -n '1s/\([^[:space:]]*\).*/\1/p' "$anchor")" != "$fingerprint" ]; then
      secondmate_neglect_fingerprint_write "$task" "$fingerprint" "$(( $(date +%s) ))" || return 1
      rm -f "$marker" || return 1
      continue
    fi
    bound=$(secondmate_neglected_backlog_bound_secs "$meta")
    idle=$(( $(date +%s) - observed_at ))
    [ "$idle" -ge "$bound" ] || continue
    [ -f "$marker" ] && continue
    notify_key=$(secondmate_neglect_wake_key "$task" "$fingerprint")
    reason="check: secondmate backlog neglected: mate=$task inflight=$FM_NEGLECT_INFLIGHT queued=$FM_NEGLECT_QUEUED idle=${idle}s"
    queued=$(fm_wake_queued_keys check)
    if ! printf '%s\n' "$queued" | grep -Fx "$notify_key" >/dev/null 2>&1; then
      fm_wake_append check "$notify_key" "$reason" || return 1
    fi
    : > "$marker" || return 1
    wake "$reason"
  done
  return 0
}

# Parent-side turn-in-progress hang detector for local secondmates. Ordinary crews
# already reach busy_turn_over_age through the pane-stale path; secondmates skip
# that path while working, so a hung mid-turn mate never produced a turn-ended
# marker and never entered the busy-turn bound. This tick closes that gap without
# inventing a parallel escalation ladder:
#   - only kind=secondmate local mates with a reachable busy verdict (the
#     semantic contract when it has one, else the harness-scoped rendered footer)
#   - age from the same completed-turn / native-progress / spawn-record markers
#     busy_turn_over_age already trusts, measured against the per-task hang bound
#   - dual zero-growth: native progress mtime AND durable output roots both quiet
#     over that same age window (the anchor is seeded from the age source and
#     moves forward only when growth is seen, so a fresh write defers the alarm
#     until its own silence reaches the bound)
#   - SECONDMATE_TURN_HANG_CONFIRM consecutive confirming polls before one stale wake
#   - inspection-only wording; never an automatic interrupt or relaunch
# A declared pause or captain-held transfer keeps the ordinary pause cadence and
# never feeds this path. One episode surfaces once; clearing requires the hang
# conditions to end so a later genuine hang can alarm again.
secondmate_turn_hang_tick() {
  local meta task kind remote_host home win bound age minutes confirm_need confirm_have
  local last progress_file progress_snap prev_progress age_src anchor obs reason queued
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    kind=$(fm_meta_get "$meta" kind)
    [ "$kind" = secondmate ] || continue
    remote_host=$(fm_meta_get "$meta" remote_host)
    [ -z "$remote_host" ] || continue
    task=${meta##*/}
    task=${task%.meta}
    case "$task" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
    home=$(fm_meta_get "$meta" home)
    [ -n "$home" ] || continue
    [ -f "$home/.fm-secondmate-home" ] && [ ! -L "$home/.fm-secondmate-home" ] || continue
    [ "$(cat "$home/.fm-secondmate-home" 2>/dev/null || true)" = "$task" ] || continue
    win=$(fm_backend_target_of_meta "$meta")
    [ -n "$win" ] || continue
    last=$(last_status_line "$STATE/$task.status")
    if status_is_paused_or_captain_held "$last"; then
      secondmate_turn_hang_clear_observation "$task"
      rm -f "$STATE/.secondmate-turn-hang-alerted-$task"
      continue
    fi
    # Reachable busy only. Idle/unknown/dead leave ordinary secondmate supervision alone.
    if ! secondmate_pane_busy "$win"; then
      secondmate_turn_hang_clear_observation "$task"
      rm -f "$STATE/.secondmate-turn-hang-alerted-$task"
      continue
    fi
    bound=$(secondmate_turn_hang_bound_secs "$meta")
    # busy_turn_over_age is hard-wired to BUSY_TURN_MAX_SECS; compute the same
    # marker age against the (possibly tighter) secondmate hang bound here.
    progress_file="$STATE/$task.progress"
    age_src="$STATE/$task.turn-ended"
    [ -e "$age_src" ] || age_src="$meta"
    if [ -f "$progress_file" ] && [ "$progress_file" -nt "$age_src" ]; then
      age_src="$progress_file"
    fi
    age=$(age_of "$age_src")
    if [ "$age" -lt "$bound" ]; then
      secondmate_turn_hang_clear_observation "$task"
      rm -f "$STATE/.secondmate-turn-hang-alerted-$task"
      continue
    fi
    progress_snap=
    if [ -f "$progress_file" ]; then
      progress_snap=$(stat_mtime "$progress_file" 2>/dev/null || true)
    fi
    case "$progress_snap" in ''|*[!0-9]*) progress_snap=0 ;; esac
    obs="$STATE/.secondmate-turn-hang-$task"
    anchor="$STATE/.secondmate-turn-hang-anchor-$task"
    # The growth anchor starts where the age source does, so the zero-output
    # half covers the same interval as the bound; a later write moves it forward
    # and must then show its own silence at the bound before the alarm can fire.
    [ -f "$anchor" ] || touch -r "$age_src" "$anchor" || return 1
    if secondmate_output_written_since "$task" "$STATE" "$anchor"; then
      touch "$anchor" || return 1
      rm -f "$obs" "$STATE/.secondmate-turn-hang-alerted-$task" || return 1
      continue
    fi
    if [ "$(age_of "$anchor")" -lt "$bound" ]; then
      rm -f "$obs" "$STATE/.secondmate-turn-hang-alerted-$task" || return 1
      continue
    fi
    if [ ! -f "$obs" ]; then
      # First sight past the bound opens the confirmation window; this poll
      # itself is confirmation 1 of SECONDMATE_TURN_HANG_CONFIRM.
      printf '1\n' > "$obs" || return 1
      printf '%s\n' "$progress_snap" > "$STATE/.secondmate-turn-hang-progress-$task" || return 1
      [ "$SECONDMATE_TURN_HANG_CONFIRM" -le 1 ] || continue
      confirm_have=1
    else
      # Progress mtime advanced since observation opened -> real activity.
      prev_progress=$(cat "$STATE/.secondmate-turn-hang-progress-$task" 2>/dev/null || true)
      case "$prev_progress" in ''|*[!0-9]*) prev_progress=0 ;; esac
      if [ "$progress_snap" -gt "$prev_progress" ]; then
        secondmate_turn_hang_clear_observation "$task"
        rm -f "$STATE/.secondmate-turn-hang-alerted-$task"
        continue
      fi
      confirm_have=$(( $(cat "$obs" 2>/dev/null || echo 0) + 1 ))
      echo "$confirm_have" > "$obs" || return 1
    fi
    confirm_need=$SECONDMATE_TURN_HANG_CONFIRM
    [ "$confirm_have" -ge "$confirm_need" ] || continue
    # One surface per hang episode until the hang conditions clear.
    if [ -f "$STATE/.secondmate-turn-hang-alerted-$task" ]; then
      continue
    fi
    minutes=$(( age / 60 ))
    reason="stale: $win (turn hang suspect: turn ${minutes}m with zero progress and zero output growth; consider interrupt+relaunch)"
    queued=$(fm_wake_queued_keys stale)
    if ! printf '%s\n' "$queued" | grep -Fx "$win" >/dev/null 2>&1; then
      fm_wake_append stale "$win" "$reason" || return 1
    fi
    : > "$STATE/.secondmate-turn-hang-alerted-$task" || return 1
    # Keep observation markers so a still-hung mate does not re-open a fresh
    # confirmation ladder every poll; clearing happens only when hang ends.
    wake "$reason"
  done
  return 0
}

# Consecutive wedge-escalation count for a window past FM_WEDGE_DEMAND_INSPECT_COUNT
# (default 3): a pane that keeps re-wedging on the SAME stale hash - each
# escalation gets absorbed again as "still validating" one poll later, since the
# hash never changes - can otherwise repeat forever with no signal that this is
# no longer a one-off. At the threshold, wedge_timer_check appends a
# "demand-deep-inspection" marker to the wake payload so the wake reason itself
# (not just repetition the supervisor has to notice on its own) forces a closer
# look instead of another routine supervision resume. Reset wherever a window's
# pane/hash state resets to genuinely active (see the two rm-on-reset call sites
# below).
FM_WEDGE_DEMAND_INSPECT_COUNT=${FM_WEDGE_DEMAND_INSPECT_COUNT:-3}

# One bounded re-surface for a pane the watcher is deliberately absorbing, so no
# absorb can rot invisibly. <age> is how long the current absorb has held and
# <throttle> is the per-window marker whose mtime records the last re-surface, so
# once past PAUSE_RESURFACE_SECS the pane wakes once per window rather than every
# poll. An optional <scope> binds that cadence to its current declaration; callers
# without a scoped declaration keep the timestamp body. Shared by the
# declared-pause absorb and the worktree-write deferral so the two cadences cannot
# drift apart; each caller owns its own marker and reason.
# Returns without waking while either the absorb or the throttle is inside the
# window; wake() itself exits the cycle, exactly as it does inline. An optional
# <min-age> replaces the cadence as the absorb-age gate for one call (0 lets a
# declared `until` time that has just passed re-surface at once), while the
# throttle keeps the cadence between repeats.
resurface_absorbed() {  # <window> <throttle-marker> <age> <reason> [scope] [min-age]
  local win=$1 throttle=$2 age=$3 reason=$4 scope=${5-} min_age=${6:-$PAUSE_RESURFACE_SECS}
  if [ -z "$scope" ] || [ ! -e "$throttle" ] \
    || [ "$(cat "$throttle" 2>/dev/null || true)" = "$scope" ]; then
    [ "$age" -ge "$min_age" ] || return 0
    [ "$(age_of "$throttle")" -ge "$PAUSE_RESURFACE_SECS" ] || return 0   # 999999 when no prior re-surface
  fi
  fm_wake_append stale "$win" "$reason" || exit 1
  if [ -n "$scope" ]; then printf '%s' "$scope" > "$throttle"; else date +%s > "$throttle"; fi
  wake "$reason"
}

# Defer ONE wedge escalation for a pane that went quiet while its own task
# worktree is demonstrably still being written (crew_worktree_written_since in
# fm-classify-lib.sh). The pane and the run step both say nothing is happening;
# the worktree says otherwise, and files appearing in it is the harder signal to
# fake, so the escalation is deferred rather than fired. Deliberately a DEFERRAL,
# not a cancellation: the idle timer restarts, so the next window probes again,
# and a .writing-since-<key> marker ages the whole deferral chain so the pane
# still re-surfaces once every PAUSE_RESURFACE_SECS through the shared
# resurface_absorbed above - literally the same bounded cadence a declared pause
# uses, throttled by its own .writing-resurfaced-<key> marker - and a crew whose
# worktree churns without real progress cannot stay invisible. The escalation
# counter is left alone: it is neither advanced (this is not an escalation) nor
# reset (a later genuine escalation must still carry the demand-deep-inspection
# history it had already earned).
wedge_defer_writing() {  # <window> <since-file> <triage-label> <idle-age>
  local win=$1 since_file=$2 label=$3 age=$4 key wsf wage
  key=$(window_key "$win")
  wsf="$STATE/.writing-since-$key"
  [ -e "$wsf" ] || date +%s > "$wsf"
  wage=$(age_of "$wsf")
  date +%s > "$since_file"
  resurface_absorbed "$win" "$STATE/.writing-resurfaced-$key" "$wage" \
    "stale: $win (idle ${age}s, writing its worktree for ${wage}s, rechecked on a long cadence not a wedge; confirm the writes are real progress)"
  triage_log "absorbed $label (worktree written since the idle window opened, idle ${age}s): $win"
}

# The evidence that a quiet pane is a BOUNDED WAIT rather than a wedge suspect,
# read at the one moment it decides anything: when an escalation is about to
# fire. The worker's own status line is that evidence - a declared `paused:`
# external wait, or a verified `captain-held` transfer.
#
# The generated brief promises that declaring one buys the long recheck cadence
# instead of a wedge, and the wedge timer is reachable while that declaration
# stands: a crew that declares a wait and then has an active run or busy pane
# attributed to it is handed to the timer as provably-working, and the timer then
# escalates on elapsed idle time alone. The declaration is what the worker said
# about its OWN silence, so it outranks a liveness verdict that only says
# something is running.
#
# A declared clearing time that has ALREADY passed (`paused: ... until <t>`) is
# not evidence: the wait the worker described is over, so it no longer explains
# the silence, and the pane keeps the unchanged schedule.
# Nothing here weakens detection for a pane with no declaration - it never runs
# for them beyond one status-line read, and their escalation schedule, reason and
# wording are untouched.
# WHICH verb declared it is printed, not just that one did, because the caller
# must not re-derive it: the two block on DIFFERENT humans - `paused:` on an
# external dependency the worker named, `captain-held:` on the captain themself -
# so a recheck that named the wrong one would point the reader away from the
# person who can clear it.
wedge_wait_evidence() {  # <task> -> `declared` or `held` on stdout
  local task=$1 last until
  [ -n "$task" ] || return 1
  last=$(last_status_line "$STATE/$task.status")
  if status_is_captain_held "$last"; then
    printf 'held'
    return 0
  fi
  status_is_paused "$last" || return 1
  if until=$(status_paused_until "$last"); then
    [ "$(date +%s)" -lt "$until" ] || return 1
  fi
  printf 'declared'
}

# Defer ONE wedge escalation for a pane whose own declaration explains the quiet
# (wedge_wait_evidence above). Deliberately the same shape as
# wedge_defer_writing: a DEFERRAL, not a cancellation, so the idle timer restarts
# and the next window probes the evidence again - a wait that ends is escalating
# again within one STALE_ESCALATE_SECS, which is why the worst-case detection
# time for a pane that stops waiting does not move.
# How long the wait has held is read from the status file, which is when the
# worker wrote the line - anchored there rather than on a per-window marker for
# the same reason handle_paused_stale is: an idle pane churns its display (a
# clock, a token counter), and a marker this deferral kept touching would let
# that churn reset the cadence.
# The recheck names WHICH human the wait is on, for the same reason
# handle_paused_stale does: a hold is owed by the captain reading the recheck, so
# wording it as an external dependency points them away from the one action that
# clears it.
# A HOLD is not rechecked at all while the away-posture record exists: the one
# human who can answer it is away, the return brief already lists it, and every
# other captain-held path in this file absorbs it silently for that reason
# (handle_paused_stale, surface_nonterminal_stale, captain_call_stale_bound).
# That absorb arms no throttle, so the recheck is owed in full the moment the
# record is archived rather than starting a cadence nobody could act on.
# The escalation counter is left alone, exactly as the write deferral leaves it:
# this is not an escalation, and a later genuine one must keep the
# demand-inspection history it had already earned.
wedge_defer_wait() {  # <window> <task> <since-file> <triage-label> <idle-age> <declared|held>
  local win=$1 task=$2 since_file=$3 label=$4 age=$5 evidence=$6 key mtime wage min_age kind action waited
  if [ "$evidence" = held ]; then
    if afk_record_present; then
      triage_log "absorbed $label (captain-held, never rechecked while the away-posture record exists): $win"
      return 0
    fi
    kind='captain-held, awaiting the captain - verified hold transfer'
    action='answer the held decision or release the hold'
  else
    kind='declared wait, awaiting external'
    action='confirm the wait still holds'
  fi
  key=$(window_key "$win")
  mtime=$(stat_mtime "$STATE/$task.status")
  case "$mtime" in
    ''|*[!0-9]*)
      # An unreadable status file ages from the quiet window already in hand.
      # Anchoring on the current time instead would recompute the wait age as 0
      # at every threshold, and the bounded re-surface could then never fire at
      # all - the one outcome this deferral must not produce.
      wage=$age; min_age=0; waited=''
      ;;
    *)
      wage=$(( $(date +%s) - mtime ))
      [ "$wage" -ge 0 ] || wage=0
      min_age=$PAUSE_RESURFACE_SECS; waited=", waiting ${wage}s"
      ;;
  esac
  clear_write_tracking "$key"
  date +%s > "$since_file"
  resurface_absorbed "$win" "$STATE/.waiting-resurfaced-$key" "$wage" \
    "stale: $win (idle ${age}s${waited} - $kind, rechecked on a long cadence not a wedge; $action)" \
    '' "$min_age"
  triage_log "absorbed $label (the pane's own wait explains the quiet, idle ${age}s): $win"
}

# Drop a window's write-deferral chain wherever its stale bookkeeping resets, so
# the bounded re-surface cadence is measured from the CURRENT quiet stretch and a
# long-finished one cannot make the next deferral resurface immediately.
clear_write_tracking() {  # <window-key>
  local key=$1
  rm -f "$STATE/.writing-since-$key" "$STATE/.writing-resurfaced-$key"
}

# Repeat-poll wedge-timer bookkeeping for an already-classified stale hash
# absorbed as provably-working - repairs a missing/corrupt timer (self-heals a
# watcher restart between recording the hash and recording the timer), or
# escalates once STALE_ESCALATE_SECS have elapsed. Never re-reads the crew
# state (the costly check already ran once, at classification time). Shared by
# both places a hash can be absorbed this way: the plain non-terminal path,
# and the stale_is_terminal-overridden path (a captain-relevant status-log
# line that an active run/busy pane outranked).
# The wait-evidence consult (wedge_wait_evidence, one status-line read) and the
# worktree write probe run ONLY here, inside the at-threshold branch that is
# about to escalate: at most one each per window per STALE_ESCALATE_SECS, never
# per poll. The wait consult runs first, because a pane whose worker already said
# why it is quiet has nothing to prove through its worktree.
wedge_timer_check() {  # <window> <since-file> <triage-label> <escalation-count-file> <task>
  local win=$1 since_file=$2 label=$3 escalation_file=$4 task=$5 since age n reason evidence
  since=$(cat "$since_file" 2>/dev/null || true)
  case "$since" in
    ''|*[!0-9]*)
      # Publish the repaired timer only after its old write-deferral chain is
      # gone, so observers cannot mistake a new idle window for the old chain.
      clear_write_tracking "$(window_key "$win")"
      date +%s > "$since_file"
      triage_log "absorbed $label timer reset: $win"
      ;;
    *)
      age=$(( $(date +%s) - since ))
      if [ "$age" -ge "$STALE_ESCALATE_SECS" ]; then
        if evidence=$(wedge_wait_evidence "$task"); then
          wedge_defer_wait "$win" "$task" "$since_file" "$label" "$age" "$evidence"
          return 0
        fi
        if crew_worktree_written_since "$task" "$STATE" "$since_file"; then
          wedge_defer_writing "$win" "$since_file" "$label" "$age"
          return 0
        fi
        n=$(( $(cat "$escalation_file" 2>/dev/null || echo 0) + 1 ))
        echo "$n" > "$escalation_file"
        reason="stale: $win (idle ${age}s, possible wedge, escalation $n)"
        if [ "$n" -ge "$FM_WEDGE_DEMAND_INSPECT_COUNT" ]; then
          reason="stale: $win (idle ${age}s, possible wedge, escalation $n, demand-deep-inspection: same pane has wedge-escalated $n times in a row - do not re-absorb on the run-step/pane state alone)"
        fi
        fm_wake_append stale "$win" "$reason" || exit 1
        rm -f "$since_file"
        clear_write_tracking "$(window_key "$win")"
        wake "$reason"
      fi
      ;;
  esac
}

# busy_turn_over_age: 0 iff the last completed turn or explicit native-harness
# progress is at least BUSY_TURN_MAX_SECS old. Progress is actual observed model
# or tool activity, never a timer or a busy footer. It does not emit a wake or
# change semantic busy state. Before either marker exists, age the spawn record.
# The caller checks busy state and routes a crossed bound through inspection.
busy_turn_over_age() {  # <task>
  local task=$1 f progress
  f="$STATE/$task.turn-ended"
  [ -e "$f" ] || f="$STATE/$task.meta"
  progress="$STATE/$task.progress"
  if [ -f "$progress" ] && [ "$progress" -nt "$f" ]; then f="$progress"; fi
  [ "$(age_of "$f")" -ge "$BUSY_TURN_MAX_SECS" ]
}

# Absorb a stale pane under a declared external-wait pause (paused:) or a
# dead-agent captain-held transfer, and re-surface it once every
# PAUSE_RESURFACE_SECS for a recheck so it cannot rot invisibly. Called on any
# stale poll once pause_state_class permits the bounded cadence, so it must be
# cheap: it NEVER re-reads crew state. The re-surface age is anchored on the
# status file mtime, not a per-hash marker, so a churny idle pane (a ticking
# clock, a token counter) cannot keep resetting the cadence the way a hash-tied
# timer would. The bounded re-surface itself is the shared resurface_absorbed
# above, throttled by this window's own .paused-resurfaced-<key> marker. Advances
# the stale suppressor to <hash> and flags the key paused.
#
# The recheck names WHICH human the declared wait is on, because that is the whole
# point of a recheck the captain reads: an external dependency for paused:, and the
# captain themself for a verified hold. Only the captain-held verb takes the second
# wording; a caller that reached the bounded cadence off pause tracking alone, with
# no declaring verb left on the log, keeps the external-wait wording it always had.
handle_paused_stale() {  # <window> <task> <hash>
  local win=$1 task=$2 h=$3 key statusf mtime age detail reason declaration last until now min_age
  key=$(window_key "$win")
  printf '%s' "$h" > "$STATE/.stale-$key"
  : > "$STATE/.paused-$key"
  rm -f "$STATE/.stale-since-$key" "$STATE/.wedge-escalations-$key"
  clear_write_tracking "$key"
  statusf="$STATE/$task.status"
  mtime=$(stat_mtime "$statusf")
  case "$mtime" in ''|*[!0-9]*) mtime=$(date +%s) ;; esac
  now=$(date +%s)
  age=$(( now - mtime ))
  last=$(last_status_line "$statusf")
  min_age=$PAUSE_RESURFACE_SECS
  declaration="declared:$(fm_wake_signal_sig "$statusf" || true)"
  if status_is_captain_held "$last"; then
    if afk_record_present; then
      triage_log "absorbed stale (captain-held, never rechecked while the away-posture record exists): $win"
      return 0
    fi
    detail="captain-held, awaiting the captain"
    reason="captain-held ${age}s, awaiting the captain - verified hold transfer, rechecked on a long cadence not a wedge; answer the held decision or release the hold"
  elif until=$(status_paused_until "$last"); then
    if [ "$now" -lt "$until" ] && [ "$age" -lt "$PAUSE_RESURFACE_SECS" ]; then
      triage_log "absorbed stale (paused until $(( until - now ))s from now, declared time not reached): $win"
      return 0
    elif [ "$now" -lt "$until" ]; then
      detail="paused, declared time beyond recheck cadence"
      reason="paused ${age}s, awaiting external - the declared time is beyond the recheck cadence; confirm the wait still holds"
    else
      # The declared time has passed: recheck now, once per declaration, then
      # hold the cadence.
      detail="paused, declared time reached"
      reason="paused ${age}s, awaiting external - the declared clearing time has passed, rechecked on a long cadence not a wedge; confirm the wait cleared"
      declaration="$declaration:due"
      min_age=0
    fi
  else
    detail="paused, awaiting external"
    reason="paused ${age}s, awaiting external - declared pause, rechecked on a long cadence not a wedge; confirm the wait still holds"
  fi
  resurface_absorbed "$win" "$STATE/.paused-resurfaced-$key" "$age" "stale: $win ($reason)" "$declaration" "$min_age"
  triage_log "absorbed stale ($detail, age ${age}s): $win"
}

# Apply the busy-pane completed-turn bound to a window whose bound has already
# crossed, honoring the worker's OWN declared external wait. Prints/queues
# nothing itself; it only chooses which absorber owns the crossed bound.
# 0 when the declared-pause cadence took the pane, 1 when the wedge timer did.
#
# A busy pane past BUSY_TURN_MAX_SECS is normally a wedge suspect because a hung
# foreground call can hide behind a busy signature. A `paused:` declaration or
# verified captain-held transfer instead identifies that live foreground call as
# the expected external wait. The caller has already confirmed liveness through
# the busy verdict, so this exception does not suppress undeclared wedges or
# alter the separate non-busy classification. handle_paused_stale keeps the
# exception bounded by re-surfacing it once per PAUSE_RESURFACE_SECS. Away mode
# remains daemon-owned and receives the undecorated wake identity for its own
# classification, which is why the declaration is read before the afk branch
# rather than after it.
busy_turn_bound_check() {  # <window> <task> <hash> <since-file> <escalation-file>
  local win=$1 task=$2 h=$3 since_file=$4 escalation_file=$5 key statusf declared
  statusf="$STATE/$task.status"
  if status_is_paused_or_captain_held "$(last_status_line "$statusf")"; then
    if afk_present; then
      # Away mode is daemon-owned, so this bound hands off the PLAIN wake identity
      # and lets the daemon classify the declaration itself - the undecorated
      # identity the rest of this function's contract promises. Running the wedge
      # timer here instead would decorate the wake as a possible wedge, and that
      # decoration overrides the daemon's own pause verdict for the pane: the
      # ladder then climbs on every re-arm, escalating a crew that declared the
      # wait itself once per FM_STALE_ESCALATE_SECS for as long as the wait lasts.
      # The one-shot is keyed on the DECLARATION (the status log's signature),
      # never on the pane hash: a busy pane's harness footer ticks on every
      # capture, so a hash-keyed one-shot would re-fire on every poll and the
      # daemon, which relaunches the watcher after each handled wake, would be
      # woken in a loop for the whole declared wait. The suppressor therefore
      # advances to the declaration rather than the hash, and the daemon is woken
      # once per distinct declaration. The wedge timer, escalation count and
      # write-deferral chain are cleared exactly as handle_paused_stale clears
      # them, so an undeclared busy phase that had already started the timer does
      # not resume its count the moment the declaration is lifted. Normal-mode
      # pause tracking stays unwritten here, exactly as the idle away-mode handoff
      # leaves it, because the daemon owns that bookkeeping.
      key=$(window_key "$win")
      rm -f "$since_file" "$escalation_file"
      clear_write_tracking "$key"
      declared="declared:$(fm_wake_signal_sig "$statusf" || true)"
      if captain_held_silenced "$(last_status_line "$statusf")"; then
        printf '%s' "$declared" > "$STATE/.stale-$key"
        triage_log "absorbed busy over-age pane (captain-held, never rechecked while the away-posture record exists): $win"
        return 0
      fi
      if [ "$(cat "$STATE/.stale-$key" 2>/dev/null || true)" != "$declared" ]; then
        fm_wake_append stale "$win" "stale: $win" || exit 1
        printf '%s' "$declared" > "$STATE/.stale-$key"
        wake "stale: $win"
      fi
      return 0
    fi
    handle_paused_stale "$win" "$task" "$h"
    return 0
  fi
  wedge_timer_check "$win" "$since_file" "busy (no completed turn)" "$escalation_file" "$task"
  return 1
}

clear_pause_state() {  # <window-key>
  local key=$1
  rm -f "$STATE/.paused-$key" "$STATE/.paused-rechecked-$key" "$STATE/.paused-resurfaced-$key"
}

# The hash-scoped half of clear_pause_tracking: the stale suppressor, its wedge
# timer and escalation count, and both deferral chains the timer can take - the
# write-deferral chain and the wait-deferral throttle. Split out so a caller
# that must keep a window's DECLARATION-scoped pause state - its .paused-* flag,
# recheck, and re-surface throttle - can still reset the per-hash half alone.
clear_stale_hash_tracking() {  # <window-key>
  local key=$1
  clear_write_tracking "$key"
  rm -f "$STATE/.stale-$key" "$STATE/.stale-since-$key" "$STATE/.wedge-escalations-$key" \
    "$STATE/.waiting-resurfaced-$key"
}

clear_pause_tracking() {  # <window-key>
  local key=$1
  clear_pause_state "$key"
  clear_stale_hash_tracking "$key"
}

# Reconcile a declared pause or captain-held status with authoritative crew state.
# After fm-crew-state has fallen back to stopped or unknown, paused classification is
# recovered only for a confidently dead ordinary crew, or for a secondmate, whose
# endpoint liveness this function deliberately never reads.
pause_state_class() {  # <window> <task>
  local win=$1 task=$2 key last recheck_file class agent_alive kind
  key=$(window_key "$win")
  last=$(last_status_line "$STATE/$task.status")
  recheck_file="$STATE/.paused-rechecked-$key"
  if ! status_is_paused_or_captain_held "$last"; then
    rm -f "$recheck_file"
    crew_absorb_class "$task"
    return
  fi
  # Read once past the declared-wait gate and reused by both liveness gates below,
  # so a mate's stale poll costs one metadata scan rather than one per gate, and the
  # far more common no-declaration path above still costs none.
  kind=$(window_kind "$win")
  if [ -e "$STATE/.paused-$key" ] && [ "$(age_of "$recheck_file")" -lt "$STALE_ESCALATE_SECS" ]; then
    if [ "$kind" != secondmate ]; then
      agent_alive=$(fm_backend_agent_alive "$(window_backend "$win")" "$win" 2>/dev/null) || agent_alive=unknown
      if [ "$agent_alive" != dead ]; then
        rm -f "$recheck_file"
        printf 'none'
        return
      fi
    fi
    printf 'paused'
    return
  fi
  class=$(crew_absorb_class "$task")
  if [ "$class" = working ]; then
    rm -f "$recheck_file"
    printf 'working'
    return
  fi
  if [ "$kind" != secondmate ]; then
    agent_alive=$(fm_backend_agent_alive "$(window_backend "$win")" "$win" 2>/dev/null) || agent_alive=unknown
    if [ "$agent_alive" != dead ]; then
      rm -f "$recheck_file"
      printf 'none'
      return
    fi
  fi
  # Recover paused classification for a declared wait that authoritative crew state
  # could not name. Reaching here already proves the only two admissible cases: an
  # ordinary crew whose agent the gate above confirmed dead, so no live decision gate
  # is being silenced, or a secondmate, whose endpoint liveness is deliberately never
  # read and so cannot supply that confirmation. Without the mate case a mate's
  # status-declared `captain-held` transfer - which has no current-state mapping
  # and so arrives as `none` - would be silenced by every caller rather than taking
  # the bounded re-surface cadence, and a forgotten declaration would rot invisibly.
  [ "$class" = none ] && class=paused
  case "$class" in
    paused) date +%s > "$recheck_file" ;;
    *) rm -f "$recheck_file" ;;
  esac
  printf '%s' "$class"
}

# The two records of one ordinary crew wait, and why its stale alarm reads both.
#
# status_is_paused_or_captain_held reads the status LINE a worker wrote, which is
# the only record when the worker itself is waiting. It is not the only record
# there is: once firstmate hands work to the captain, the wait is written into the
# BACKLOG by bin/fm-captain-hold.sh, and the worker's last line stays whatever it
# was - routinely `done: PR ...` after a delivery, which no line predicate can
# read as a wait. An alarm bounded only by the line therefore re-fires for the
# captain's whole thinking time, on exactly the work they already have in hand.
#
# `open` is that record's own read-only predicate and owns its semantics: exit 0
# still an open captain call, 1 not, 2 could not be established. Only a 0 bounds
# an alarm here, so an unreadable backlog, an incompatible or absent tasks-axi,
# and a row this home does not carry all keep alarming exactly as they do today -
# a wait this watcher cannot prove is not a wait.
#
# The read costs one subprocess and runs only where the watcher is about to
# alarm, so at most once per distinct stale hash per window, beside the crew-state
# read the same paths already pay. The secondmate stale gate deliberately runs
# before this bound and admits only status-declared waits: a backlog-only hold
# whose mate still says `working:` or `done:` does not reach this read. Reaching
# it would put backlog reads into windows deliberately skipped on ordinary polls.
STALE_WAIT_DECLARATION=

CAPTAIN_CALL_IDENTITY=

task_captain_call_open() {  # <task>
  local task=$1
  CAPTAIN_CALL_IDENTITY=
  [ -n "$task" ] || return 1
  CAPTAIN_CALL_IDENTITY=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-captain-hold.sh" \
    open "$task" --identity 2>/dev/null) || return 1
  return 0
}

# The identity a re-surface throttle is bound to: the task's whole status-log
# signature. Any new status event - a replacement wait, a fresh delivery, a
# blocker - changes it and so starts its own window instead of inheriting the
# silence of the one before it.
stale_wait_declaration() {  # <task>
  printf 'declared:%s' "$(fm_wake_signal_sig "$STATE/$1.status" || true)"
}

# The same scope for a captain call, carrying the CALL's own lifecycle identity
# beside the status signature. The status log is not enough on its own: a task
# can be answered with `--release` and held again as a genuinely different call
# without any status append, and binding the throttle to the signature alone let
# the second call inherit the first one's silence and absorbed its first sight.
# That first sight is the one alarm this bound must never swallow - a decision
# waiting on the captain that is never surfaced is invisible, where a delivery
# announced twice is merely noise.
captain_call_declaration() {  # <task> <call-identity>
  printf 'captain-hold:%s:%s' "$2" "$(fm_wake_signal_sig "$STATE/$1.status" || true)"
}

# 0 when <declaration> has already been alarmed for this window inside the
# current PAUSE_RESURFACE_SECS. A pure read: recording an alarm is the caller's,
# so the throttle is never advanced by a sighting it just absorbed.
stale_wait_throttled() {  # <window-key> <declaration>
  local throttle="$STATE/.paused-resurfaced-$1"
  [ "$(cat "$throttle" 2>/dev/null || true)" = "$2" ] \
    && [ "$(age_of "$throttle")" -lt "$PAUSE_RESURFACE_SECS" ]
}

# The same bound, for a stale window whose last line IS captain-relevant. That
# line is real and its first sight must still reach the captain, but a delivery
# they are already holding has nothing new to say on the next pane tick.
# Sets STALE_WAIT_DECLARATION to the scope this sighting is bound to, and leaves
# it EMPTY when no open captain call bounds it, so an unheld delivery, a blocker,
# and a failure alarm exactly as they do today.
# Returns 0 to absorb this sighting; 1 to alarm, after which the caller records
# the throttle through stale_wait_record once its own wake append has succeeded.
# Record a fired wake against the bounded cadence, and ONLY after that wake was
# durably appended. A marker written ahead of the append outlives a failed one:
# the watcher exits with no wake queued, and the next sighting reads the fresh
# marker and absorbs the retry, which is the single way this bound could swallow
# an alarm outright rather than delay it.
stale_wait_record() {  # <window-key>
  [ -n "$STALE_WAIT_DECLARATION" ] || return 0
  printf '%s' "$STALE_WAIT_DECLARATION" > "$STATE/.paused-resurfaced-$1"
}

# Bound a due stale alarm for an ordinary crew task held for the captain.
# Backlog-only secondmate holds are outside this guard because the earlier gate
# preserves their no-backlog-read hot path.
# While the away-posture record exists the bound is absolute: an open captain
# call is never rechecked, whatever the throttle says, because nobody is there
# to answer it and the return brief lists it.
captain_call_stale_bound() {  # <window-key> <task>
  local key=$1 task=$2
  STALE_WAIT_DECLARATION=
  task_captain_call_open "$task" || return 1
  STALE_WAIT_DECLARATION=$(captain_call_declaration "$task" "$CAPTAIN_CALL_IDENTITY")
  afk_record_present && return 0
  stale_wait_throttled "$key" "$STALE_WAIT_DECLARATION"
}

# Surface a stale pane no classifier could resolve, so firstmate inspects it: it
# may have finished through an interactive menu that wrote no status, be waiting on
# a decision, or be wedged. pause_state_class deliberately answers `none` for a
# still-LIVE agent even under a declared wait, so a worker genuinely waiting on a
# decision is never silenced - which routes every parked-but-live worker here, on
# first sight of each distinct stale hash.
#
# So a legitimate wait bounds this path to the same once-per-PAUSE_RESURFACE_SECS
# cadence resurface_absorbed owns for the absorbed paths, throttled by this
# window's own .paused-resurfaced-<key> marker: an idle parked pane still churns
# its hash (a clock, a token counter), and each new hash re-enters this path, so
# without that bound one wait re-alarms firstmate for its whole duration.
# The FIRST sight still wakes, keeping the inspect-an-inconclusive-state intent,
# and the throttle is read BEFORE anything is queued and advanced only by a wake
# that really fires - a throttle written by the wake it should have prevented, or
# read after that wake was already appended, bounds nothing.
# Both records of an ordinary crew wait bound it (see task_captain_call_open
# above): the status line the worker declared, and the backlog hold firstmate
# recorded once the captain took the work in hand.
surface_nonterminal_stale() {  # <window> <hash>
  local win=$1 h=$2 key task last declared=1 bounded=1 throttled=1 until now
  key=$(window_key "$win")
  task=$(window_to_task "$win" "$STATE")
  last=$(last_status_line "$STATE/$task.status")
  STALE_WAIT_DECLARATION=
  if status_is_paused "$last"; then
    declared=0
    bounded=0
    STALE_WAIT_DECLARATION=$(stale_wait_declaration "$task")
    if until=$(status_paused_until "$last"); then
      now=$(date +%s)
      if [ "$now" -lt "$until" ]; then
        throttled=0
      else
        STALE_WAIT_DECLARATION="$STALE_WAIT_DECLARATION:due"
        stale_wait_throttled "$key" "$STALE_WAIT_DECLARATION" && throttled=0
      fi
    else
      stale_wait_throttled "$key" "$STALE_WAIT_DECLARATION" && throttled=0
    fi
  elif status_is_captain_held "$last"; then
    declared=0
    bounded=0
    STALE_WAIT_DECLARATION=$(stale_wait_declaration "$task")
    if captain_held_silenced "$last"; then
      throttled=0
    else
      stale_wait_throttled "$key" "$STALE_WAIT_DECLARATION" && throttled=0
    fi
  elif captain_call_stale_bound "$key" "$task"; then
    bounded=0
    throttled=0
  elif [ -n "$STALE_WAIT_DECLARATION" ]; then
    bounded=0
  fi
  if [ "$throttled" -ne 0 ]; then
    fm_wake_append stale "$win" "stale: $win" || exit 1
    stale_wait_record "$key"
  fi
  printf '%s' "$h" > "$STATE/.stale-$key"
  rm -f "$STATE/.stale-since-$key"
  clear_write_tracking "$key"
  if [ "$declared" -eq 0 ]; then
    : > "$STATE/.paused-$key"
    date +%s > "$STATE/.paused-rechecked-$key"
  elif [ "$bounded" -eq 0 ]; then
    # A backlog hold is NOT a declared pause, and must not be dressed up as one:
    # the loop-top reconciliation and pause_state_class both read the status LINE,
    # so a .paused-* flag this line does not support would be cleared on the next
    # poll - taking the throttle with it - and would hand the mate and dead-agent
    # cadences a declaration they were never given. Only the shared re-surface
    # marker is kept, which is the whole of what this bound needs.
    rm -f "$STATE/.paused-$key" "$STATE/.paused-rechecked-$key"
  else
    clear_pause_state "$key"
  fi
  if [ "$throttled" -eq 0 ]; then
    triage_log "absorbed non-terminal stale (declared wait or open captain call already re-surfaced this window): $win"
    return 0
  fi
  wake "stale: $win"
}

# Check and heartbeat cadence must survive actionable exits and restarts: the
# watcher may be relaunched before in-memory counters reach their threshold on a
# busy fleet. Persist the schedule as file mtimes instead.
age_of() {  # seconds since file mtime; "due immediately" if missing
  local f=$1 m now
  m=$(stat_mtime "$f") || { echo 999999; return; }
  now=$(date +%s)
  [ "$m" -le "$now" ] || { echo 999999; return; }
  echo $(( now - m ))
}

# Layer 2 + 3 signal scan: status files and turn-end markers.
# Each file is compared against its persisted reported signature in .seen-* rather
# than mtime-vs-a-startup-touch, so signals that land while no watcher is running
# are caught by the next one and same-second writes cannot slip through a strict
# -nt comparison.
# Status signatures include observable file and readability state, while turn-end
# markers retain their size-and-mtime signature.
# Pure read: prints one "<seen-file>\t<sig>\t<file>" line per changed file.
# The caller records reported state only after surfacing or intentional absorption,
# and commits a status classification position only after a successful span read.
scan_signals() {
  local f sig sf
  for f in "$STATE"/*.status "$STATE"/*.turn-ended; do
    if [ ! -e "$f" ]; then
      case "$f" in *.status) [ -L "$f" ] || continue ;; *) continue ;; esac
    fi
    sig=$(fm_wake_signal_sig "$f") || continue
    [ -n "$sig" ] || continue
    sf=$(fm_wake_signal_seen_path "$STATE" "$f")
    case "$f" in
      *.status) fm_wake_signal_seen_current "$STATE" "$f" && continue ;;
      *) [ "$sig" = "$(cat "$sf" 2>/dev/null)" ] && continue ;;
    esac
    printf '%s\t%s\t%s\n' "$sf" "$sig" "$f"
  done
  return 0
}

# Deliver a durably queued process-event result to firstmate. Publication is
# owned by bin/fm-procevent.sh - by the runner at capture time and by reconcile's
# re-announcement - so this decides only whether a queued check record has been
# surfaced yet, then reports it through the same actionable exit every other wake
# uses. Without it a captured result sits on the queue until something else
# happens to wake firstmate, which is exactly the missed delivery this repairs.
# Dedup uses the same .seen-* discipline as scan_signals: the durable record is
# always written before its marker, so nothing is suppressed before it is queued,
# and re-announcement, drain-time deduplication, and the handled acknowledgement
# keep their existing owners untouched.
procevent_surfaced_marker() {  # <queue-key>
  printf '%s/.seen-procevent-%s' "$STATE" "$(printf '%s' "$1" | LC_ALL=C od -An -tx1 | tr -d ' \n')"
}

procevent_surface_after_output() {
  local output_status=$1 key marker tmp status=0
  if [ "$output_status" -eq 0 ]; then
    for key in $PROCEVENT_SURFACED; do
      marker=$(procevent_surfaced_marker "$key")
      tmp=$(umask 077; mktemp "$STATE/.seen-procevent.XXXXXX") || { status=1; continue; }
      if ! mv -f -- "$tmp" "$marker"; then
        rm -f -- "$tmp"
        status=1
      fi
    done
  fi
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  return "$status"
}

procevent_surface_queued() {
  local key reason captured="" stranded="" unstarted=""
  PROCEVENT_SURFACED=
  [ -s "$FM_WAKE_QUEUE" ] || return 0
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK"
  while IFS= read -r key; do
    case "$key" in procevent:*) ;; *) continue ;; esac
    [ -e "$(procevent_surfaced_marker "$key")" ] && continue
    PROCEVENT_SURFACED="$PROCEVENT_SURFACED $key"
    # A stranded source or one whose launch never proved itself is the opposite
    # of a captured result: nothing is collecting for it. Headlining either as
    # a capture would present it as healthy, which is the shape of defect
    # these wakes exist to surface.
    case "$key" in
      procevent:*:stranded:*) stranded="$stranded $key" ;;
      procevent:*:launch-failed:*) unstarted="$unstarted $key" ;;
      *) captured="$captured $key" ;;
    esac
  done < <(fm_wake_queued_keys_locked check)
  if [ -z "$PROCEVENT_SURFACED" ]; then
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 0
  fi
  reason="check:"
  [ -z "$captured" ] || reason="$reason process-event result captured:$captured"
  if [ -n "$stranded" ]; then
    [ "$reason" = "check:" ] || reason="$reason;"
    reason="$reason process-event source stranded:$stranded"
  fi
  if [ -n "$unstarted" ]; then
    [ "$reason" = "check:" ] || reason="$reason;"
    reason="$reason process-event source failed to start:$unstarted"
  fi
  # shellcheck disable=SC2034 # Consumed by wake() in the separately linted transition owner.
  FM_WAKE_POST_OUTPUT_ACTION=procevent_surface_after_output
  wake "$reason"
}

run_check_process() {
  local c=$1
  shift
  if [ "${FM_CHECK_FORCE_FALLBACK:-0}" != 1 ] && command -v timeout >/dev/null 2>&1; then
    exec timeout "$CHECK_TIMEOUT" bash "$c" "$@"
  elif [ "${FM_CHECK_FORCE_FALLBACK:-0}" != 1 ] && command -v gtimeout >/dev/null 2>&1; then
    exec gtimeout "$CHECK_TIMEOUT" bash "$c" "$@"
  else
    # shellcheck disable=SC2016  # single quotes are deliberate: Perl expands its own variables.
    exec perl -e 'my $t = shift; my $owned = shift; my $pid = fork; die "fork failed" unless defined $pid; if (!$pid) { setpgrp(0, 0) unless $owned; exec @ARGV } my $group = $owned ? getpgrp(0) : $pid; my $stop = sub { $SIG{HUP} = $SIG{INT} = $SIG{TERM} = "IGNORE"; kill "TERM", -$group; select undef, undef, undef, 0.2; kill "KILL", -$group; waitpid $pid, 0; exit 124 }; local $SIG{ALRM} = $stop; local $SIG{HUP} = $stop; local $SIG{INT} = $stop; local $SIG{TERM} = $stop; alarm $t; waitpid $pid, 0; exit($? >> 8)' "$CHECK_TIMEOUT" "${FM_CHECK_OWNED_GROUP:-0}" bash "$c" "$@"
  fi
}

run_check() {
  ( run_check_process "$@" ) 2>/dev/null || true
}

FM_ACTIVE_CHECK_PID=
FM_ACTIVE_CHECK_PGID=
FM_CHECK_OUTPUT=
FM_CHECK_RESULT=
FM_CHECK_SIGNAL_PENDING=

fm_check_output_cleanup() {
  [ -z "$FM_CHECK_OUTPUT" ] || rm -f -- "$FM_CHECK_OUTPUT"
  FM_CHECK_OUTPUT=
}

fm_active_check_stop() {
  local pid=${FM_ACTIVE_CHECK_PID:-} pgid=${FM_ACTIVE_CHECK_PGID:-} i
  [ -n "$pid" ] || [ -n "$pgid" ] || return 0
  [ -z "$pgid" ] || kill -TERM -- "-$pgid" 2>/dev/null || true
  [ -z "$pid" ] || kill -TERM "$pid" 2>/dev/null || true
  i=0
  while [ -n "$pgid" ] && kill -0 -- "-$pgid" 2>/dev/null && [ "$i" -lt 20 ]; do
    sleep 0.01
    i=$((i + 1))
  done
  [ -z "$pgid" ] || kill -KILL -- "-$pgid" 2>/dev/null || true
  [ -z "$pid" ] || kill -KILL "$pid" 2>/dev/null || true
  [ -z "$pid" ] || wait "$pid" 2>/dev/null || true
  i=0
  while [ -n "$pgid" ] && kill -0 -- "-$pgid" 2>/dev/null && [ "$i" -lt 100 ]; do
    sleep 0.01
    i=$((i + 1))
  done
  if [ -n "$pgid" ] && kill -0 -- "-$pgid" 2>/dev/null; then
    return 1
  fi
  FM_ACTIVE_CHECK_PID=
  FM_ACTIVE_CHECK_PGID=
}

run_check_capture() {
  local pgid
  fm_check_output_cleanup
  FM_CHECK_RESULT=
  FM_CHECK_OUTPUT=$(mktemp "$STATE/.fm-check-output.XXXXXX") || return 1
  chmod 0600 "$FM_CHECK_OUTPUT" || { fm_check_output_cleanup; return 1; }
  FM_CHECK_SIGNAL_PENDING=
  trap 'FM_CHECK_SIGNAL_PENDING=1' HUP INT TERM
  set -m
  ( FM_CHECK_OWNED_GROUP=1 run_check_process "$@" ) > "$FM_CHECK_OUTPUT" 2>/dev/null &
  FM_ACTIVE_CHECK_PID=$!
  FM_ACTIVE_CHECK_PGID=$FM_ACTIVE_CHECK_PID
  set +m
  pgid=$(ps -o pgid= -p "$FM_ACTIVE_CHECK_PID" 2>/dev/null | tr -d '[:space:]')
  trap 'exit 1' HUP INT TERM
  if [ -n "$pgid" ] && [ "$pgid" != "$FM_ACTIVE_CHECK_PGID" ]; then
    fm_active_check_stop || true
    fm_check_output_cleanup
    return 1
  fi
  [ -z "$FM_CHECK_SIGNAL_PENDING" ] || exit 1
  wait "$FM_ACTIVE_CHECK_PID" 2>/dev/null || true
  FM_ACTIVE_CHECK_PID=
  fm_active_check_stop || return 1
  FM_CHECK_RESULT=$(cat "$FM_CHECK_OUTPUT" 2>/dev/null || true)
  fm_check_output_cleanup
}

# 0 when any signaled status file carries a captain-relevant event in the bytes
# appended since this watcher last classified it. The start offset is the
# classified-position field in that file's .seen-* marker, and fm-classify-lib.sh's
# status-span contract owns both that format and what counts as actionable in
# the span. Reading the SPAN rather than the last line is what stops a later
# routine append - a `working:` note landing inside SIGNAL_GRACE below - from
# hiding the `needs-decision`, `blocked`, `failed`, or `done` event that arrived
# just before it: the .seen-* marker advances either way, so an event absorbed
# here is never re-read. Non-.status arguments (.turn-ended markers, which carry
# no verb) are skipped. A 1 here is NOT "benign" on its own: a no-verb signal,
# including a newly declared captain hold, still needs the authoritative working
# proof or the eligible opt-in bare turn-end pane-churn proof before it is benign.
# Also populates FM_SIGNAL_NEEDS_DECISION_FILES (space-separated status-file
# paths) with exactly the files whose newly classified span carries one of the
# decision-owned classes defined by the status-span contract, so the caller can
# route those - and only those - signal rows as main-only
# (docs/pi-supervision-branch.md). Stale and heartbeat rows retain their existing
# eligibility rules.
signal_files_actionable() {  # <status-file> ...
  local f task record rest endpoint ident needs_decision rc found=1
  FM_SIGNAL_SURFACE_ENDPOINTS=''
  FM_SIGNAL_NEEDS_DECISION_FILES=''
  for f in "$@"; do
    case "$f" in *.status) ;; *) continue ;; esac
    [ -e "$f" ] || [ -L "$f" ] || continue
    task=$(basename "$f"); task="${task%.status}"
    record=''; needs_decision=0
    status_span_first_actionable_record "$f" \
      "$(fm_wake_signal_seen_size "$STATE" "$f")" record needs_decision
    rc=$?
    [ "$rc" -eq 1 ] && [ -z "$record" ] && continue
    if [ "$rc" -eq 2 ]; then
      # Could not classify this log. Surface it rather than absorbing it, and
      # record NO classified endpoint for it below, so its content is classified
      # again once it is readable. The wake signature still advances, which is
      # what bounds this to one report per distinct file state.
      found=0
      continue
    fi
    endpoint=${record%%$'\t'*}; rest=${record#*$'\t'}; ident=${rest%%$'\t'*}
    FM_SIGNAL_SURFACE_ENDPOINTS="${FM_SIGNAL_SURFACE_ENDPOINTS}${f}"$'\t'"${endpoint}"$'\t'"${ident}"$'\n'
    if [ "$needs_decision" -eq 1 ]; then
      FM_SIGNAL_NEEDS_DECISION_FILES="${FM_SIGNAL_NEEDS_DECISION_FILES} ${f}"
    fi
    if [ "$rc" -eq 0 ] || [ "$needs_decision" -eq 1 ]; then
      found=0
    fi
  done
  return "$found"
}

# Surfaced-marker bookkeeping for the heartbeat backstop is owned by
# fm-push-transition-lib.sh because push and poll paths must write one format.
# Mark each actionable status log through the endpoint captured by the heartbeat
# scan. Called after the backstop enqueues its wake, so the same events are not
# re-surfaced by the next heartbeat.
mark_all_captain_relevant_surfaced() {
  local f endpoint ident rc=0
  while IFS=$(printf '\t') read -r f endpoint ident; do
    [ -n "$f" ] || continue
    if [ "$endpoint" = ERROR ]; then
      mark_surface_reported "$f" "$ident" || rc=1
    else
      mark_surfaced "$f" "$endpoint" "$ident" || rc=1
    fi
  done <<EOF
$FM_HEARTBEAT_SURFACE_ENDPOINTS
EOF
  return "$rc"
}

# Cheap heartbeat fleet-scan (the always-on twin of the daemon's catch-all). 0 if
# any status log carries a captain-relevant event past the position already
# surfaced to firstmate (.hb-surfaced-<task>). It walks every log rather than only
# those whose LAST line looks captain-relevant, because the event this backstop
# most needs to catch is precisely one a later routine append has already moved
# past. Pure detect, no side effects: the caller enqueues first, then marks
# surfaced. Because every captain-relevant signal/stale already marks itself
# surfaced when it wakes firstmate, this normally finds nothing and the heartbeat
# is absorbed; it surfaces only an event the per-wake path absorbed by mistake -
# the fail-safe backstop.
heartbeat_scan_finds_actionable() {
  local f task record rest endpoint ident rc found=1 sig marker
  FM_HEARTBEAT_SURFACE_ENDPOINTS=''
  for f in "$STATE"/*.status; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    task=$(basename "$f"); task="${task%.status}"
    record=$(status_span_first_actionable_record "$f" "$(hb_surfaced_offset "$task")")
    rc=$?
    [ "$rc" -eq 1 ] && [ -z "$record" ] && continue
    if [ "$rc" -eq 2 ]; then
      sig=$(status_observed_signature "$f")
      marker=$(_hb_surfaced_path "$task")
      status_presentation_marker_reported_matches "$marker" "$sig" && continue
      FM_HEARTBEAT_SURFACE_ENDPOINTS="${FM_HEARTBEAT_SURFACE_ENDPOINTS}${f}"$'\t'"ERROR"$'\t'"${sig}"$'\n'
      found=0
      continue
    fi
    endpoint=${record%%$'\t'*}; rest=${record#*$'\t'}; ident=${rest%%$'\t'*}
    FM_HEARTBEAT_SURFACE_ENDPOINTS="${FM_HEARTBEAT_SURFACE_ENDPOINTS}${f}"$'\t'"${endpoint}"$'\t'"${ident}"$'\n'
    [ "$rc" -eq 0 ] && found=0
  done
  return "$found"
}

# event_wait_or_sleep: the terminal wait of each supervision cycle. For a home
# with push-capable windows (herdr), it replaces the blind `sleep POLL` with a
# bounded wait on the backend's native transition stream, so a crew going
# `blocked` wakes the supervisor sub-second instead of after the stale-pane
# wedge timer. For every other home - no push-capable window, backend not
# capable, or the event path proven unreliable this process - it sleeps POLL,
# byte-for-byte today's behavior. The poll loop above still runs every cycle, so
# this only ever SHORTENS latency; it can never drop an escalation (the poll
# loop is the permanent fail-closed backstop). This preserves the single live
# supervision cycle: the reader is a short-lived subprocess of THIS watcher, not
# a second watcher, so every guard/beacon/arm/turn-end mechanism is unchanged.
event_wait_or_sleep() {
  local w b session first_backend="" first_session="" rec rc
  local windows=()
  while IFS= read -r w; do
    b=$(window_backend "$w")
    fm_backend_has_push "$b" || continue
    # Secondmate endpoints are supervised via status writes, not pane/agent
    # state (an idle or blocked secondmate agent pane is healthy by design), so
    # they are excluded from the fast escalation exactly as the stale loop skips
    # them.
    [ "$(window_kind "$w")" = secondmate ] && continue
    session=${w%%:*}
    if [ -z "$first_backend" ]; then first_backend=$b; first_session=$session; fi
    # One socket connection covers one backend+session; a home normally has a
    # single herdr session. A window in a different backend/session stays on the
    # poll path this cycle.
    if [ "$b" != "$first_backend" ] || [ "$session" != "$first_session" ]; then
      continue
    fi
    windows+=("$w")
  done < <(recorded_windows)

  if [ "${#windows[@]}" -eq 0 ]; then
    sleep "$POLL"
    return
  fi

  # Memoized capability probe (fm_backend_events_capable runs a heavy schema
  # read); re-probed only when the backend/session key changes.
  if [ "$_event_cap_key" != "$first_backend:$first_session" ]; then
    _event_cap_key="$first_backend:$first_session"
    if fm_backend_events_capable "$first_backend" "$first_session"; then
      _event_cap_ok=1
    else
      _event_cap_ok=0
    fi
    _event_cap_fails=0
  fi
  if [ "$_event_cap_ok" != 1 ]; then
    sleep "$POLL"
    return
  fi

  rec=$(FM_BACKEND_EVENTS_CAPABILITY_CONFIRMED=1 fm_backend_wait_transition "$first_backend" "$first_session" "$POLL" "$STATE" "${windows[@]}")
  rc=$?
  case "$rc" in
    0)
      _event_cap_fails=0
      handle_push_transition "$first_backend" "$first_session" "$rec"
      ;;
    2)
      # Event path unusable this cycle (connect/subscribe failure). Sleep the
      # budget and count toward the runtime-disable threshold; past it, drop to
      # pure polling for the rest of this watcher process.
      _event_cap_fails=$((_event_cap_fails + 1))
      [ "$_event_cap_fails" -ge "$EVENT_CAP_FAIL_MAX" ] && _event_cap_ok=0
      sleep "$POLL"
      ;;
    *)
      # 1: a clean full-budget wait with no actionable edge - the reader already
      # blocked ~POLL, so just continue; the next cycle re-scans.
      _event_cap_fails=0
      ;;
  esac
}

# --- Main entry: the runtime below runs only when this file is executed as a
# script. When sourced (unit tests loading the functions above), return here
# before acquiring the singleton lock or entering the blocking loop.
if [ "${BASH_SOURCE[0]}" != "$0" ]; then
  return 0
fi

# FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS is validated here, at arm time, and an
# unusable value refuses to arm. This is deliberately NOT symmetry with the
# tunables above, which this watcher only defaults and never validates. The
# reason is specific: every supervision cycle runs `fm-procevent.sh reconcile`
# with its output and exit status discarded, and reconcile refuses an unusable
# window by name before it launches anything. Under this watcher that refusal
# is invisible - every cycle would exit early, no source would ever start, and
# the whole home would sit disarmed while presenting as supervised. A watcher
# that refuses to arm is loud through an existing, independent, proven path:
# the liveness guard's WATCHER DOWN banner in firstmate's own session. The
# message shape is reconcile's own, so the operator reads one refusal in both
# places. The refusal goes to stdout because bin/fm-watch-arm.sh relays the
# child's stdout and recognises `watcher: FAILED` as the typed failure line.
if ! fm_procevent_launch_confirm_seconds >/dev/null; then
  echo "watcher: FAILED - FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS must be whole seconds from $FM_PROCEVENT_LAUNCH_CONFIRM_MIN_SECONDS to $FM_PROCEVENT_LAUNCH_CONFIRM_MAX_SECONDS"
  exit 1
fi

if ! fm_lock_try_acquire "$WATCH_LOCK"; then
  BEAT="$STATE/.last-watcher-beat"
  if [ -n "${FM_LOCK_HELD_PID:-}" ]; then
    if [ -e "$BEAT" ]; then
      beat_age=$(fm_path_age "$BEAT")
      if [ "$beat_age" -ge "$WATCHER_STALE_GRACE" ]; then
        echo "watcher: lock held by live pid $FM_LOCK_HELD_PID but heartbeat is stale for ${beat_age}s (>${WATCHER_STALE_GRACE}s); inspect or stop that watcher before re-arming." >&2
        exit 1
      fi
    elif [ "$(fm_path_age "$WATCH_LOCK")" -ge "$WATCHER_STALE_GRACE" ]; then
      echo "watcher: lock held by live pid $FM_LOCK_HELD_PID but no heartbeat exists; inspect or stop that watcher before re-arming." >&2
      exit 1
    fi
    echo "watcher: already running pid $FM_LOCK_HELD_PID"
  else
    echo "watcher: already running"
  fi
  exit 0
fi
WATCHER_RECOVERY_PENDING=0
if [ -n "${FM_LOCK_RECOVERED_PID:-}" ]; then
  WATCHER_RECOVERY_PENDING=1
fi
if [ "${FM_WATCH_HANDLING_SUCCESSOR:-0}" != 1 ]; then
  if ! fm_recovery_marker_reopen_announced "$WATCHER_DOWNTIME_MARKER"; then
    echo "watcher: recovery state could not be reopened safely; retaining stale lock evidence" >&2
    exit 1
  fi
fi
if ! fm_recovery_marker_arm_check "$WATCHER_DOWNTIME_MARKER"; then
  echo "watcher: recovery state could not be consumed safely; retaining stale lock evidence" >&2
  exit 1
fi
if [ "${FM_WATCH_HANDLING_SUCCESSOR:-0}" = 1 ]; then
  WATCHER_RECOVERY_PENDING=0
elif [ "$FM_RECOVERY_MARKER_ACTION" = recover ]; then
  WATCHER_RECOVERY_PENDING=1
fi
# Side-band ledger publication, detached from the poll loop.
#
# The poll loop owns the liveness beacon below, and fm-guard.sh reads that
# beacon's freshness as proof that supervision is alive. Publication is a
# side-band nicety bounded by FM_HOME_SUMMARY_TIMEOUT, but that bound is far
# larger than one poll and, in a home whose publication keeps failing, it is
# paid on every poll - so running it inline puts up to a full publication
# deadline between two beacon touches and can starve the guard's grace. Nothing
# in the poll depends on the ledger, so start it and move on: the beacon keeps
# advancing no matter how slow the publication is.
#
# The trade the detachment makes: a reader can briefly see a ledger that
# predates the event this poll just surfaced, where the inline call published
# first. Publication is eventually consistent by design and every reader
# re-derives current state from the owning home anyway, while beacon freshness
# is what the whole supervision chain rests on.
HOME_SUMMARY_PID=
home_summary_refresh_detached() {
  if [ -n "$HOME_SUMMARY_PID" ]; then
    if kill -0 "$HOME_SUMMARY_PID" 2>/dev/null; then
      return 0
    fi
    wait "$HOME_SUMMARY_PID" 2>/dev/null || true
    HOME_SUMMARY_PID=
  fi
  FM_HOME_SUMMARY_IF_IDLE=1 \
    "$SCRIPT_DIR/fm-home-summary-refresh.sh" --best-effort </dev/null >/dev/null 2>&1 &
  HOME_SUMMARY_PID=$!
}

RECONCILE_REQUEST_PID=
reconcile_requests_pending() {
  local request
  [ -d "$STATE/reconcile-notify" ] && [ ! -L "$STATE/reconcile-notify" ] || return 1
  for request in \
    "$STATE/reconcile-notify"/.processing-request-*.json \
    "$STATE/reconcile-notify"/request-*.json; do
    [ -f "$request" ] && [ ! -L "$request" ] && return 0
  done
  return 1
}

reconcile_requests_detached() {
  if [ -n "$RECONCILE_REQUEST_PID" ]; then
    if kill -0 "$RECONCILE_REQUEST_PID" 2>/dev/null; then
      return 0
    fi
    if ! wait "$RECONCILE_REQUEST_PID" 2>/dev/null; then
      triage_log "secondmate reconcile notify request deferred"
    fi
    RECONCILE_REQUEST_PID=
  fi
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$SCRIPT_DIR/fm-secondmate-reconcile.sh" process-requests </dev/null >/dev/null 2>&1 &
  RECONCILE_REQUEST_PID=$!
}

PR_POLL_CONTROL_LOCK=
PR_POLL_PUBLISH_LOCK=

pr_poll_control_release() {
  [ -z "$PR_POLL_CONTROL_LOCK" ] || fm_lock_release "$PR_POLL_CONTROL_LOCK" || return 1
  PR_POLL_CONTROL_LOCK=
}

pr_poll_publish_release() {
  [ -z "$PR_POLL_PUBLISH_LOCK" ] || fm_lock_release "$PR_POLL_PUBLISH_LOCK" || return 1
  PR_POLL_PUBLISH_LOCK=
}

watcher_cleanup() {
  local cleanup_status=0 owns_lock=0 transition=release-lock
  pr_poll_publish_release || cleanup_status=1
  pr_poll_control_release || cleanup_status=1
  if [ "$(cat "$WATCH_LOCK/pid" 2>/dev/null || true)" = "${WATCHER_PID:-}" ]; then
    owns_lock=1
    if [ "${WATCHER_RECOVERY_PENDING:-0}" -eq 1 ] \
      && [ "${FM_WATCH_DELIVERED_REASON:-}" = "check: rearm-resurface" ]; then
      transition=release-lock-existing
    fi
  fi
  fm_active_check_stop || cleanup_status=1
  fm_check_output_cleanup
  fm_custom_check_snapshot_cleanup
  if [ "$owns_lock" -eq 1 ] \
    && ! fm_recovery_transition "$WATCHER_DOWNTIME_MARKER" "$transition" "$WATCH_LOCK" downtime; then
    echo "watcher: recovery state could not be persisted; retaining stale lock evidence" >&2
    cleanup_status=1
  fi
  return "$cleanup_status"
}
trap watcher_cleanup EXIT
trap 'exit 1' HUP INT TERM
# This watcher's own pid, as recorded in the lock by fm_lock_claim (which writes
# ${BASHPID:-$$} from this same main shell). Read directly, never via a command
# substitution, so it matches the stored holder pid for the self-eviction check.
WATCHER_PID=${BASHPID:-$$}
printf '%s\n' "$FM_HOME" > "$WATCH_LOCK/fm-home" || true
printf '%s\n' "$WATCH_PATH" > "$WATCH_LOCK/watcher-path" || true
# shellcheck disable=SC2034 # Consumed by wake() in the separately linted transition owner.
FM_WATCH_DELIVERY_PID=$WATCHER_PID
FM_WATCH_DELIVERY_IDENTITY=$(fm_pid_identity "$WATCHER_PID" 2>/dev/null || true)
printf '%s\n' "$FM_WATCH_DELIVERY_IDENTITY" > "$WATCH_LOCK/pid-identity" 2>/dev/null || true

[ -e "$STATE/.last-heartbeat" ] || touch "$STATE/.last-heartbeat"

# A merged poll may have queued its terminal wake and then lost the process
# between receipt publication and fixed-path removal.
# Finish only identity-bound retirement receipts before any check can run.
if ! fm_pr_poll_retirement_recover_all "$STATE" "$SCRIPT_DIR/fm-pr-poll.sh"; then
  reason="check: rejected unauthenticated PR poll retirement receipts:$FM_PR_POLL_RETIREMENT_REJECTED"
  fm_wake_append check pr-poll-retirement "$reason" || exit 1
  touch "$STATE/.last-check"
  wake "$reason"
fi

# Shared by both the first-notification and already-notified paths below so
# the retirement sequence (bin/fm-pr-lib.sh) is stated once.
retire_merged_pr_poll() {  # <id>
  local id=$1
  if fm_pr_poll_retirement_publish "$STATE" "$id" "$SCRIPT_DIR/fm-pr-poll.sh" merged; then
    fm_pr_poll_retirement_recover_one "$STATE" "$id" "$SCRIPT_DIR/fm-pr-poll.sh" \
      || triage_log "merged PR poll retirement remains recoverable for $id"
  else
    triage_log "merged PR poll retirement deferred because its canonical snapshot changed for $id"
  fi
}

# A poll armed before a state volume remount can fail capture only because its
# registration names the old device number; bin/fm-pr-lib.sh
# fm_pr_poll_registration_rerecord_device owns the proof and the rewrite.
# Returns 0 when a re-record was attempted under the control lock, so the caller
# captures again whatever the outcome: a concurrent re-arm may have published a
# valid poll instead, and the strict capture decides either way.
rerecord_device_shifted_pr_poll() {  # <id>
  local id=$1
  fm_pr_poll_registration_device_shifted "$STATE" "$id" "$SCRIPT_DIR/fm-pr-poll.sh" || return 1
  PR_POLL_CONTROL_LOCK="$STATE/.control-$id.lock"
  fm_lock_acquire_wait "$PR_POLL_CONTROL_LOCK" || exit 1
  PR_POLL_PUBLISH_LOCK="$STATE/.pr-poll-publish-$id.lock"
  fm_lock_acquire_wait "$PR_POLL_PUBLISH_LOCK" || exit 1
  if fm_pr_poll_registration_rerecord_device "$STATE" "$id" "$SCRIPT_DIR/fm-pr-poll.sh"; then
    triage_log "re-recorded PR poll identity for $id after its state volume device number changed"
  else
    triage_log "PR poll identity for $id was not re-recorded; the locked proof or rewrite did not hold"
  fi
  pr_poll_publish_release || exit 1
  pr_poll_control_release || exit 1
  return 0
}

resurface_after_downtime() {
  # Handling successors already have a predecessor-delivered wake on the way.
  # Re-announcing from this cycle is what turned a lost handshake into an
  # unbounded recovery loop; stay in the poll loop and supervise instead.
  if [ "${FM_WATCH_HANDLING_SUCCESSOR:-0}" = 1 ]; then
    return 0
  fi
  if [ "$WATCHER_RECOVERY_PENDING" -ne 1 ]; then
    if ! fm_recovery_marker_arm_check "$WATCHER_DOWNTIME_MARKER"; then
      echo "watcher: recovery state could not be consumed safely" >&2
      exit 1
    fi
    [ "$FM_RECOVERY_MARKER_ACTION" = recover ] || return 0
  fi
  wake "check: rearm-resurface"
}

while :; do
  # Self-eviction: if the singleton lock no longer names this process, a second
  # watcher has taken over (e.g. a transient duplicate from a racy arm). Stand
  # down so the rightful singleton continues alone. The EXIT trap's release
  # no-ops because the lock pid is not ours, so the survivor's lock is untouched.
  # This makes any duplicate self-resolve within one poll instead of persisting
  # and doubling every wake.
  if [ "$(cat "$WATCH_LOCK/pid" 2>/dev/null || true)" != "$WATCHER_PID" ]; then
    exit 0
  fi

  # Liveness beacon for fm-guard.sh: a fresh mtime here means a watcher is
  # alive. Supervision scripts warn when this goes stale with tasks in flight.
  touch "$STATE/.last-watcher-beat"

  if [ "$(age_of "$STATE/home-summary.json")" -ge "$HOME_SUMMARY_INTERVAL" ]; then
    home_summary_refresh_detached
  fi

  # Bearings publishes reconcile asks as local one-shot request files and
  # returns before any mate delivery. Supervision owns their later delivery;
  # a skipped or failed request remains durable for another poll.
  if reconcile_requests_pending; then
    reconcile_requests_detached
  fi

  # Parent-owned secondmate pending-reply reconciliation: resolve correlated
  # parent reports, observe backend busy/idle turn completion, send one recovery
  # repost after grace, and escalate once if the recovery turn is also missed.
  # No conversation scraping; unresolved records are never silently expired.
  fm_pending_reply_tick "$STATE" || true

  # A live secondmate endpoint does not prove that its own wake loop is alive.
  # Observe the foreign queue before the rest of this cycle so an aged row wakes
  # the parent without consuming or rewriting the receiving home's record.
  secondmate_wake_stall_tick || {
    echo "watcher: secondmate wake-loop observation failed" >&2
    exit 1
  }

  # A local secondmate pane can expose a provider failure before the agent writes
  # its required blocked: or failed: status line. Scan the bounded tail before
  # slower supervision paths so a short-lived error still produces one check.
  secondmate_provider_error_tick || {
    echo "watcher: secondmate provider-error observation failed" >&2
    exit 1
  }

  # A secondmate skips the ordinary pane-stale path while working, so a hung
  # mid-turn mate never reaches busy_turn_over_age. Observe exact-busy mates
  # past the turn-hang bound with dual zero-growth confirmation before one stale.
  secondmate_turn_hang_tick || {
    echo "watcher: secondmate turn-hang observation failed" >&2
    exit 1
  }

  # A self-continuing secondmate that stops right after a terminal done line
  # is neither busy (turn-hang tick skips it) nor anomalous to the ordinary
  # stale path (secondmates are skipped by design). Observe the explicit
  # self_continue=1 opt-in for that done-but-not-continuing form.
  secondmate_idle_lapse_tick || {
    echo "watcher: secondmate idle-lapse observation failed" >&2
    exit 1
  }

  # The mirror half of the idle case above: a mate that reports itself idle and
  # whose pane is calm is healthy only when its own backlog has nothing left to
  # advance. Observe a mate whose unfinished-id set has not moved for the bound,
  # which no supervisor write to its records can disguise.
  secondmate_neglected_backlog_tick || {
    echo "watcher: secondmate neglected-backlog observation failed" >&2
    exit 1
  }

  # Process-to-event liveness repair. This never discovers a result by polling:
  # each registered source has its own child blocking on that source, and this
  # only republishes results already captured durably and restarts a source
  # whose owner is gone. It is a no-op with nothing registered.
  if [ -d "$STATE/procevent" ]; then
    FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-procevent.sh" reconcile >/dev/null 2>&1 || true
  fi
  # Then deliver any queued-but-unsurfaced result, including one a runner
  # published while this watcher was between cycles.
  procevent_surface_queued

  # A process-event result carries richer adapter-owned wake context than the
  # generic recovery reason, so give that owner first refusal.
  resurface_after_downtime

  # The existing poll loop also owns the bounded inactive-outcome cadence.
  # This is mechanical and silent unless a durable terminal-outcome obligation
  # was created, so quiet cycles never wake firstmate or consume model tokens.
  inactive_out=
  if inactive_out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$SCRIPT_DIR/fm-inactive-reconcile.sh" scan 2>/dev/null); then
    if [ -n "$inactive_out" ]; then
      wake "check: inactive-outcome"
    fi
  else
    triage_log "inactive-outcome reconciliation unavailable"
  fi

  # Slow per-task checks (firstmate writes these, e.g. a merged-PR poll).
  # Time-based via .last-check mtime so the cadence survives watcher restarts.
  # Evaluated BEFORE the signal scan: wake() exits the cycle, so a check placed
  # after the signal scan would be starved whenever a chatty sibling crewmate
  # keeps producing signals - the slow poll (e.g. merge detection) would then
  # never run until the fleet went quiet. Checks are due only every
  # CHECK_INTERVAL, so most cycles skip this block and fall straight through.
  if [ "$(age_of "$STATE/.last-check")" -ge "$CHECK_INTERVAL" ]; then
    rejected_checks=
    contribution_check_output=
    for c in "$STATE"/*.check.sh; do
      [ -e "$c" ] || continue
      is_pr_poll=0
      if [ "$(basename "$c")" = x-watch.check.sh ]; then
        if fmx_poll_shim_valid "$c" "$FM_HOME" "$FM_ROOT" \
          && [ -f "$FM_ROOT/bin/fm-x-poll.sh" ] && [ ! -L "$FM_ROOT/bin/fm-x-poll.sh" ]; then
          FM_HOME="$FM_HOME" run_check_capture "$FM_ROOT/bin/fm-x-poll.sh" || exit 1
          out=$FM_CHECK_RESULT
        else
          rejected_checks="$rejected_checks $c"
          continue
        fi
      else
        id=$(basename "$c" .check.sh)
        if fm_pr_poll_snapshot_capture "$STATE" "$id" "$SCRIPT_DIR/fm-pr-poll.sh" \
          || { rerecord_device_shifted_pr_poll "$id" \
            && fm_pr_poll_snapshot_capture "$STATE" "$id" "$SCRIPT_DIR/fm-pr-poll.sh"; }; then
          is_pr_poll=1
          provider=$FM_PR_POLL_SNAPSHOT_PROVIDER
          url=$FM_PR_POLL_SNAPSHOT_URL
          host=$FM_PR_POLL_SNAPSHOT_HOST
          path=$FM_PR_POLL_SNAPSHOT_PATH
          number=$FM_PR_POLL_SNAPSHOT_NUMBER
          PR_POLL_CONTROL_LOCK="$STATE/.control-$id.lock"
          fm_lock_acquire_wait "$PR_POLL_CONTROL_LOCK" || exit 1
          if ! fm_pr_poll_snapshot_matches "$STATE" "$id" "$SCRIPT_DIR/fm-pr-poll.sh"; then
            pr_poll_control_release || exit 1
            triage_log "PR poll for $id changed before its validated check; skipping the stale snapshot"
            continue
          fi
          run_check_capture "$SCRIPT_DIR/fm-pr-poll.sh" --validated \
            "$provider" "$url" "$host" "$path" "$number" || exit 1
          out=$FM_CHECK_RESULT
        elif fm_custom_check_snapshot_prepare "$STATE" "$id"; then
          custom_snapshot=$FM_CUSTOM_CHECK_SNAPSHOT
          run_check_capture "$custom_snapshot" || exit 1
          out=$FM_CHECK_RESULT
          fm_custom_check_snapshot_cleanup
        else
          fm_custom_check_snapshot_cleanup
          rejected_checks="$rejected_checks $c"
          continue
        fi
      fi
      if [ -n "$out" ]; then
        if [ "$(basename "$c")" = contributions.check.sh ]; then
          contribution_check_output=
          contribution_check_diagnostics=
          while IFS= read -r contribution_check_line; do
            case "$contribution_check_line" in
              'contribution-wake: check: contributions '*)
                contribution_check_output="${contribution_check_output}${contribution_check_line#contribution-wake: }"$'\n'
                ;;
              *) contribution_check_diagnostics="${contribution_check_diagnostics}${contribution_check_line}"$'\n' ;;
            esac
          done <<EOF
$out
EOF
          if [ -n "$contribution_check_diagnostics" ]; then
            out=${contribution_check_diagnostics%$'\n'}
          elif [ -n "$contribution_check_output" ]; then
            continue
          fi
        fi
        reason="check: $c: $out"
        if [ "$is_pr_poll" -eq 1 ] && [ "$out" = merged ]; then
          if ! fm_merge_authority_read "$STATE" "$id" \
              "$provider" "$host" "$path" "$number"; then
            triage_log "no matching persisted merge authority for $id; recording an external merge outcome"
          fi
          merge_authority=$FM_MERGE_AUTHORITY
          merge_authority_record_identity=$FM_MERGE_AUTHORITY_RECORD_IDENTITY
          merge_outcome_rc=0
          fm_merge_outcome_report "$FM_HOME" "$STATE" "$id" "$url" poll \
            "$merge_authority" || merge_outcome_rc=$?
          if [ "$merge_outcome_rc" -ne 0 ]; then
            triage_log "merge outcome for $id could not be recorded (rc=$merge_outcome_rc)"
            exit 1
          fi
          if [ -n "$merge_authority_record_identity" ] \
            && ! fm_merge_authority_remove_if_matches "$STATE" "$id" \
              "$provider" "$host" "$path" "$number" "$merge_authority" \
              "$merge_authority_record_identity"; then
            triage_log "published merge outcome for $id but could not retire its authority record"
            exit 1
          fi
          retire_merged_pr_poll "$id"
          pr_poll_control_release || exit 1
          touch "$STATE/.last-check"
          if [ "$FM_MERGE_OUTCOME_ALREADY_RECORDED" = true ]; then
            triage_log "absorbed duplicate merged PR poll result for $id"
            continue
          fi
          wake "$reason"
        fi
        pr_poll_control_release || exit 1
        fm_wake_append check "$c" "$reason" || exit 1
        touch "$STATE/.last-check"
        wake "$reason"
      fi
      pr_poll_control_release || exit 1
    done
    if [ -n "$rejected_checks" ]; then
      reason="check: rejected unauthenticated state checks:$rejected_checks"
      fm_wake_append check unauthenticated-state-checks "$reason" || exit 1
      touch "$STATE/.last-check"
      wake "$reason"
    fi
    touch "$STATE/.last-check"
    if [ -n "$contribution_check_output" ]; then
      wake "$contribution_check_output"
    fi
  fi

  # On the first changed signal, linger one grace period and re-scan before
  # classifying: a crewmate's final status write and the same turn's turn-end
  # hook land seconds apart, and reporting them as separate actionable wakes
  # costs a full firstmate turn each. The re-scan also picks up a newer
  # signature for an already-pending file (last write wins below).
  pending=$(scan_signals)
  if [ -n "$pending" ]; then
    sleep "$SIGNAL_GRACE"
    pending=$(printf '%s\n%s' "$pending" "$(scan_signals)")
    # The final coalesced signal set is the watcher-carried status-change
    # trigger for this home's published summary. Start it before either
    # surfacing or absorbing the signal, but never wait on it: see
    # home_summary_refresh_detached for why publication stays off the beacon's
    # path. Publication failure stays side-band.
    home_summary_refresh_detached
    files=""
    while IFS=$(printf '\t') read -r sf sig f; do
      [ -n "$sf" ] || continue
      case " $files " in *" $f "*) ;; *) files="$files $f" ;; esac
    done <<EOF
$pending
EOF
    reason="signal:$files"
    # Triage: a signal is ACTIONABLE when any of these holds (cheapest first):
    #   - the away-mode daemon owns triage (afk) and wants every wake;
    #   - any status file gained a captain-relevant event since it was last
    #     classified (its whole new span, not merely its last line);
    #   - or it is a no-verb wake (a bare turn-end, a working: note) with no
    #     positive evidence the crew is still executing - the crew stopped its turn
    #     with no actively-running pipeline and no busy pane, so it may be done
    #     (even via an interactive menu that wrote no done: status), waiting on a
    #     decision, or wedged. Absorbing such a turn-end is exactly the
    #     swallowed-finish this change guards against.
    # Positive evidence is either an authoritative provably-working verdict or, in a
    # home that opts in with config/turnend-churn-absorb and for a BARE turn-end
    # alone, a pane that rendered something since the previous poll
    # (signal_turnend_panes_churned) - the only proof available to a harness whose
    # busy state has no verified semantic source, bounded so it cannot defer that
    # task's turn-ends forever. Absorb stays evidence-driven: with neither proof the
    # wake surfaces exactly as before.
    # Actionable -> enqueue, advance .seen-* markers, exit. Benign (a no-verb wake
    # whose crew is still executing) in always-on mode -> advance the markers so it
    # will not re-fire, log, and keep blocking without enqueuing. Both evidence
    # checks are costly (a bounded no-mistakes call, then a pane capture), so the ||
    # ordering evaluates them ONLY for a non-afk signal with no captain-relevant
    # status span, and the capture only once the authoritative verdict comes up short.
    FM_SIGNAL_SURFACE_ENDPOINTS=''
    FM_SIGNAL_NEEDS_DECISION_FILES=''
    # shellcheck disable=SC2086  # $files is a space-separated status-path list (ids carry no spaces)
    signal_files_actionable $files
    signal_actionable=$?
    # A decision-owned file's queued row payload is marked "needs-decision:"
    # instead of the ordinary "signal:" below (other files in the same batch
    # keep the ordinary payload). The wake reason line itself, and every
    # harness-arm consumer that pattern-matches it, stays byte-identical -
    # only the per-row payload changes. Two readers branch on that payload:
    # docs/pi-supervision-branch.md's Pi-only branch dispatcher, to keep a
    # decision-owned row off the supervision branch (fm-branch-dispatch.ts,
    # fm-primary-pi-watch.ts), and the away daemon, whose handle_durable_wakes
    # passes it to handle_wake (see the comment above handle_wake in
    # bin/fm-supervise-daemon.sh).
    # shellcheck disable=SC2086  # same space-separated status-path list
    if afk_present || [ "$signal_actionable" -eq 0 ] \
      || { ! signal_crew_provably_working $files && ! signal_turnend_panes_churned $files; }; then
      while IFS=$(printf '\t') read -r sf sig f; do
        [ -n "$sf" ] || continue
        file_reason="$reason"
        case " $FM_SIGNAL_NEEDS_DECISION_FILES " in *" $f "*) file_reason="needs-decision:$files" ;; esac
        fm_wake_append signal "$(basename "$f")" "$file_reason" || exit 1
      done <<EOF
$pending
EOF
      # The wake signature advances for every file in this batch, including one
      # whose span could not be classified: it has now been reported, and this is
      # what bounds an unreadable log to one report per distinct file state. Only
      # a SUCCESSFULLY classified log commits a classification position below, so
      # an unreadable log's content is still classified once it becomes readable.
      while IFS=$(printf '\t') read -r sf sig f; do
        [ -n "$sf" ] || continue
        case "$f" in
          *.status)
            fm_wake_status_reported_commit "$STATE" "$f" "$sig" || true
            mark_surface_reported "$f" "$sig" || true
            ;;
          *) printf '%s' "$sig" > "$sf" ;;
        esac
      done <<EOF
$pending
EOF
      while IFS=$(printf '\t') read -r f surface_end surface_ident; do
        [ -n "$f" ] || continue
        fm_wake_status_seen_commit "$STATE" "$f" "$surface_end" "$surface_ident" || true
        mark_surfaced "$f" "$surface_end" "$surface_ident"
      done <<EOF
$FM_SIGNAL_SURFACE_ENDPOINTS
EOF
      wake "$reason"
    else
      while IFS=$(printf '\t') read -r sf sig f; do
        [ -n "$sf" ] || continue
        case "$f" in *.status) ;; *) printf '%s' "$sig" > "$sf" ;; esac
      done <<EOF
$pending
EOF
      signal_commit_error=0
      while IFS=$(printf '\t') read -r f surface_end surface_ident; do
        [ -n "$f" ] || continue
        fm_wake_status_seen_commit "$STATE" "$f" "$surface_end" "$surface_ident" \
          || signal_commit_error=1
      done <<EOF
$FM_SIGNAL_SURFACE_ENDPOINTS
EOF
      if [ "$signal_commit_error" -ne 0 ]; then
        while IFS=$(printf '\t') read -r sf sig f; do
          [ -n "$sf" ] || continue
          fm_wake_append signal "$(basename "$f")" "$reason" || exit 1
        done <<EOF
$pending
EOF
        wake "$reason"
      fi
      triage_log "absorbed benign $reason"
    fi
  fi

  # Layer 1 backbone: pane staleness. Two consecutive identical hashes with no busy
  # signature means the crewmate finished, is waiting, or is wedged. Each distinct
  # stale hash is surfaced, absorbed, or timed toward escalation once (.stale-*
  # remembers the hash already classified, or the declaration a busy pane's
  # crossed turn bound already handed to the away-mode daemon).
  while IFS= read -r w; do
    kind=$(window_kind "$w")
    task=$(window_to_task "$w" "$STATE")
    # Steering-inbox loss detection runs before the secondmate stale
    # exemption below, because a mate's steers land in an inbox too.
    [ -z "$task" ] || inbox_steer_check "$w" "$task"
    key=$(window_key "$w")
    last=$(last_status_line "$STATE/$task.status")
    if ! status_is_paused_or_captain_held "$last" && [ -e "$STATE/.paused-$key" ]; then
      clear_pause_tracking "$key"
    fi
    # An idle secondmate endpoint is healthy by design, so a mate is admitted to
    # the pane-stale path ONLY to serve a status-declared wait's bounded
    # re-surface. This gate reads the shared predicate rather than the pause verb
    # alone so it includes a declared `captain-held` status. A hold recorded only
    # in the backlog while the mate still says `working:` or `done:` is outside
    # this guard: reaching it would require backlog reads for windows this gate
    # deliberately skips, putting that read on the ordinary poll hot path.
    if [ "$kind" = secondmate ] && ! status_is_paused_or_captain_held "$last"; then
      continue
    fi
    tail40=$(fm_backend_capture "$(window_backend "$w")" "$w" 40 "$(window_label "$w")" 2>/dev/null) || continue
    h=$(printf '%s' "$tail40" | hash_pane)
    hf="$STATE/.hash-$key"
    cf="$STATE/.count-$key"
    sf="$STATE/.stale-$key"
    ssf="$STATE/.stale-since-$key"
    ewf="$STATE/.wedge-escalations-$key"
    pf="$STATE/.paused-$key"   # flag: this key's stale is using the bounded pause cadence
    prev=$(cat "$hf" 2>/dev/null || true)
    # Busy match: a backend's native semantic state when available (herdr), else
    # the last 6 non-blank lines only (the TUI footer area, where every verified
    # harness renders its busy indicator) so busy-looking strings in displayed
    # content cannot suppress stale detection. Read once per window per poll and
    # reused below so a busy verdict is consistent within one cycle.
    if window_is_busy "$w" "$tail40"; then busy_now=0; else busy_now=1; fi
    if [ "$h" = "$prev" ]; then
      n=$(( $(cat "$cf" 2>/dev/null || echo 0) + 1 ))
      echo "$n" > "$cf"
      if [ "$n" -ge 2 ] && [ "$busy_now" -ne 0 ]; then
        # The pane is idle/stale at hash $h. Triage decides whether this wakes
        # firstmate. Detection itself is unchanged from above.
        if [ "$kind" = secondmate ]; then
          case "$(pause_state_class "$w" "$task")" in
            paused) handle_paused_stale "$w" "$task" "$h" ;;
            *)      clear_pause_tracking "$key" ;;
          esac
        elif afk_present; then
          # Daemon owns triage: one-shot per distinct stale hash, as before,
          # except that a captain-held pane is never handed over while the
          # away-posture record exists (captain_held_silenced).
          if captain_held_silenced "$last"; then
            printf '%s' "$h" > "$sf"
            triage_log "absorbed stale (captain-held, never rechecked while the away-posture record exists): $w"
          elif [ "$(cat "$sf" 2>/dev/null || true)" != "$h" ]; then
            fm_wake_append stale "$w" "stale: $w" || exit 1
            printf '%s' "$h" > "$sf"
            wake "stale: $w"
          fi
        elif stale_is_terminal "$w" "$STATE"; then
          # The log's latest status event is captain-relevant - but that alone is not
          # proof the crew is actually done: a crew's own status log gets no
          # new entry once firstmate hands it to a no-mistakes validation
          # (AGENTS.md's sparse status-reporting contract), so the log can
          # keep showing a "done:"/needs-decision/blocked leftover from
          # BEFORE that validation started for the run's entire (possibly
          # many-minutes) duration, while stale_is_terminal - which has no
          # run-step awareness - keeps reporting it as still-current on every
          # poll. Root cause of the 2026-07 herdr false-surface incidents: a
          # validating crew was surfaced as stale every few minutes despite an
          # actively-running pipeline, purely because of this stale leftover
          # line. On a NEW hash, give an active run/busy pane (the same
          # authoritative source fm-crew-state.sh itself already prioritizes
          # over the log) a chance to override before trusting the log.
          if [ "$(cat "$sf" 2>/dev/null || true)" != "$h" ]; then
            if crew_is_provably_working "$(window_to_task "$w" "$STATE")"; then
              printf '%s' "$h" > "$sf"
              date +%s > "$ssf"
              clear_write_tracking "$key"
              triage_log "absorbed stale (provably working, overriding a stale captain-relevant status): $w"
            elif captain_call_stale_bound "$key" "$task"; then
              # The line is captain-relevant and stays so, but the backlog says
              # the captain already holds this work: further NEW pane hashes with
              # the same status-log state have nothing to add while they are
              # deciding. Only that new-hash repetition is bounded - the first
              # sight already alarmed, a new hash inside the window is absorbed,
              # and a new hash after it alarms again. A stable hash stays as inert
              # here as it already was after a first terminal alarm.
              printf '%s' "$h" > "$sf"
              rm -f "$ssf"
              clear_write_tracking "$key"
              triage_log "absorbed stale (open captain call already surfaced for this status): $w"
            else
              fm_wake_append stale "$w" "stale: $w" || exit 1
              stale_wait_record "$key"
              printf '%s' "$h" > "$sf"
              rm -f "$ssf"
              clear_write_tracking "$key"
              stale_status="$STATE/$(window_to_task "$w" "$STATE").status"
              stale_record=$(status_span_first_actionable_record "$stale_status" 0)
              case $? in
                0|1) stale_end=${stale_record%%$'\t'*}; stale_rest=${stale_record#*$'\t'}; stale_ident=${stale_rest%%$'\t'*} ;;
                *) stale_end=''; stale_ident='' ;;
              esac
              mark_surfaced "$stale_status" "$stale_end" "$stale_ident"
              wake "stale: $w"
            fi
          elif [ -e "$ssf" ]; then
            # This exact hash was already overridden as provably-working (a
            # wedge timer is running for it) - keep treating it that way
            # without re-reading the crew state every poll, and without
            # letting the still-captain-relevant log line re-surface it.
            wedge_timer_check "$w" "$ssf" "stale (overridden terminal status)" "$ewf" "$task"
          fi
          # else: already surfaced as genuinely terminal on a prior poll of
          # this same hash - nothing left to do (matches the original,
          # unmodified terminal-status behavior).
        else
          # Non-terminal stale: a crew gone quiet without a captain-relevant status.
          # Decided once per distinct stale hash (the costly state reads run only
          # on first sight, never every poll) via pause_state_class, which returns:
          #   - working: an actively-running pipeline legitimately sits on a static
          #     pane (e.g. waiting on CI), so absorb and start the wedge timer so a
          #     genuinely frozen run still escalates past STALE_ESCALATE_SECS;
          #   - paused: a declared wait pause_state_class admits (its header owns which
          #     liveness evidence each kind of crew must supply), so absorb on the long
          #     PAUSE_RESURFACE_SECS cadence instead of wedge-escalating;
          #   - none: no running pipeline, no exact busy verdict, no admitted declared wait.
          #     Surface immediately so firstmate inspects the inconclusive state
          #     (it may be done via an interactive menu that wrote no done: status,
          #     waiting on a decision, or wedged) instead of leaving the finish to
          #     wait out the timer.
          if [ "$(cat "$sf" 2>/dev/null || true)" != "$h" ]; then
            task=$(window_to_task "$w" "$STATE")
            case "$(pause_state_class "$w" "$task")" in
              working)
                clear_pause_tracking "$key"
                printf '%s' "$h" > "$sf"
                date +%s > "$ssf"
                triage_log "absorbed non-terminal stale (provably working): $w"
                ;;
              paused)
                handle_paused_stale "$w" "$task" "$h"
                ;;
              *)
                surface_nonterminal_stale "$w" "$h"
                ;;
            esac
          else
            task=$(window_to_task "$w" "$STATE")
            if [ -e "$pf" ] || status_is_paused_or_captain_held "$(last_status_line "$STATE/$task.status")"; then
              case "$(pause_state_class "$w" "$task")" in
                paused)  handle_paused_stale "$w" "$task" "$h" ;;
                working) clear_pause_state "$key"
                         printf '%s' "$h" > "$sf"
                         wedge_timer_check "$w" "$ssf" "non-terminal stale (provably working after a declared pause)" "$ewf" "$task"
                         triage_log "absorbed non-terminal stale (provably working): $w" ;;
                *)       handle_paused_stale "$w" "$task" "$h" ;;
              esac
            else
              wedge_timer_check "$w" "$ssf" "non-terminal stale" "$ewf" "$task"
            fi
          fi
        fi
      else
        # Pane busy or not yet stably stale: reset pending escalation bookkeeping,
        # unless a genuinely busy pane has gone too long with no completed turn -
        # then route it through busy_turn_bound_check, which hands the crossed
        # bound to the same wedge timer unless the crew declared the wait itself.
        paused_bound=1
        if [ "$busy_now" -eq 0 ] && busy_turn_over_age "$task"; then
          busy_turn_bound_check "$w" "$task" "$h" "$ssf" "$ewf" && paused_bound=0
        else
          rm -f "$ssf" "$ewf"
          clear_write_tracking "$key"
        fi
        # A busy pane normally means real work resumed, so stale pause bookkeeping
        # is cleared - but not in the same poll the declared-pause cadence just
        # recorded it, or the re-surface throttle it depends on would be erased and
        # the pause would re-surface every poll instead of once per long cadence.
        if [ "$paused_bound" -ne 0 ] && [ -e "$pf" ] && { [ "$n" -ge 2 ] || ! status_is_paused_or_captain_held "$(last_status_line "$STATE/$(window_to_task "$w" "$STATE").status")"; }; then
          clear_pause_tracking "$key"
        fi
      fi
    else
      printf '%s' "$h" > "$hf"
      echo 0 > "$cf"
      paused_bound=1
      if [ "$busy_now" -eq 0 ] && busy_turn_over_age "$task"; then
        busy_turn_bound_check "$w" "$task" "$h" "$ssf" "$ewf" && paused_bound=0
      else
        rm -f "$ssf" "$ewf"
        clear_write_tracking "$key"
      fi
      task=$(window_to_task "$w" "$STATE")
      if ! afk_present && status_is_paused_or_captain_held "$(last_status_line "$STATE/$task.status")" && [ "$busy_now" -ne 0 ]; then
        case "$(pause_state_class "$w" "$task")" in
          paused) handle_paused_stale "$w" "$task" "$h" ;;
          # Inconclusive, but the declared wait itself still stands, so only the
          # per-hash bookkeeping resets. The re-surface throttle bounds the
          # DECLARATION, not the pane hash: an idle parked pane whose display
          # ticks (a clock, a token counter) changes hash without changing what
          # is being waited on, and clearing the throttle here would hand that
          # same wait a fresh window on every tick - the first sight of each new
          # hash reaches surface_nonterminal_stale below, so the whole declared
          # wait would re-alarm far inside PAUSE_RESURFACE_SECS.
          none)   clear_stale_hash_tracking "$key" ;;
          *)      clear_pause_tracking "$key" ;;
        esac
      elif [ "$paused_bound" -ne 0 ] && [ -e "$pf" ]; then
        # Same rule as the stable-hash branch: never clear pause bookkeeping the
        # declared-pause cadence recorded on this very poll.
        clear_pause_tracking "$key"
      fi
    fi
  done < <(recorded_windows)

  # Heartbeat: the watcher runs a cheap fleet-scan at a regular cadence no matter
  # what. Time-based via .last-heartbeat mtime; interval doubles per consecutive
  # no-change heartbeat (idle fleet) up to HEARTBEAT_MAX, and resets on any
  # surfaced non-heartbeat wake.
  streak=$(cat "$STATE/.heartbeat-streak" 2>/dev/null || echo 0)
  [ "$streak" -gt 12 ] && streak=12
  hb=$(( HEARTBEAT * (1 << streak) ))
  [ "$hb" -gt "$HEARTBEAT_MAX" ] && hb=$HEARTBEAT_MAX
  if [ "$(age_of "$STATE/.last-heartbeat")" -ge "$hb" ]; then
    # Triage: in always-on mode a heartbeat is benign unless the cheap fleet-scan
    # turns up a captain-relevant status the per-wake path missed. Absorb the
    # no-change case (advance the schedule and back off exactly as wake() would,
    # without exiting); the away-mode daemon, when present, owns triage and wants
    # every heartbeat.
    if afk_present; then
      fm_wake_append heartbeat heartbeat heartbeat || exit 1
      touch "$STATE/.last-heartbeat"
      wake "heartbeat"
    elif heartbeat_scan_finds_actionable; then
      # Backstop: a captain-relevant event the per-wake path absorbed by mistake.
      # Enqueue first, then record every status log surfaced through its end so the
      # next heartbeat does not re-fire it (enqueue-before-suppress preserved);
      # this wake sends firstmate to the whole fleet, so every log is read.
      fm_wake_append heartbeat heartbeat heartbeat || exit 1
      touch "$STATE/.last-heartbeat"
      mark_all_captain_relevant_surfaced || true
      wake "heartbeat"
    else
      if ! mark_all_captain_relevant_surfaced; then
        fm_wake_append heartbeat heartbeat heartbeat || exit 1
        touch "$STATE/.last-heartbeat"
        wake "heartbeat"
      fi
      touch "$STATE/.last-heartbeat"
      echo $(( $(cat "$STATE/.heartbeat-streak" 2>/dev/null || echo 0) + 1 )) > "$STATE/.heartbeat-streak"
      triage_log "absorbed heartbeat (no captain-relevant change)"
    fi
  fi

  # Terminal wait: a bounded native-event wait for push-capable homes (herdr),
  # else the blind poll sleep. See event_wait_or_sleep.
  event_wait_or_sleep
done
