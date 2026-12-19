#!/usr/bin/env bash
# Firstmate watcher.
# Budgeted ship/scout records are checked each ordinary poll, independently of
# wake triage; bin/fm-task-budget.sh owns native usage, dry-run/enforce policy,
# deduplication, and exact-task interrupt outcomes.
# Internal hold tags require their matching environment opt-in. The watchdog's
# --managed-hold watcher remains the arm's child; --grok-hold is Grok-owned.
# --secondmate starts and verifies a detached local Codex secondmate watcher;
# --secondmate-status is its read-only identity, route and beacon proof.
# --secondmate-selected reads route eligibility, reporting a refusal reason on
# stderr when ineligible. Eligibility never proves binding readiness.
# Ownership-mode selection is
# documented in docs/turnend-guard.md, not configured by these interfaces.
# The internal --secondmate-hold mode retains this watcher across actionable
# wakes, which ring the existing parent-owned steering inbox without a model poll;
# a failed notification retries next poll, and three consecutive binding-check
# failures stop the watcher.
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
# while an away record (state/.afk-contract, never quiet mode's) exists an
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
#                          both surfaced at once. A terminal pane whose task is
#                          held for the captain in the backlog, or whose newest
#                          event is its worker's own open `blocked:` line, then
#                          re-alarms on a new pane hash at most once per
#                          FM_PAUSE_RESURFACE_SECS. A provably-working stale past the
#                          wedge threshold also surfaces, with an "escalation N"
#                          count in the reason; at FM_WEDGE_DEMAND_INSPECT_COUNT
#                          consecutive escalations on the SAME pane, the reason
#                          also carries a "demand-deep-inspection" marker so the
#                          wake payload itself, not just repetition, forces a
#                          closer look instead of another routine supervision
#                          resume. Where FM_WEDGE_MAX_ESCALATIONS is set above 0,
#                          the escalation at that count carries an extra
#                          "PERMANENTLY-WEDGED" clause and is the last wedge
#                          escalation for that WINDOW while its cap marker
#                          stands: until the next episode-ending reset,
#                          FM_CAP_HORIZON_SECS elapses, or the operator removes
#                          the marker (wedge_timer_check owns that opt-in).
#                          When the pane shows the Claude background-task
#                          exit picker, that same parenthetical ends with
#                          "blocked-on-prompt:" and the picker's name, after the
#                          demand-deep-inspection clause when that clause is
#                          present; a plain stale reason gains the parenthetical
#                          to carry the name, and no other reason carries it: the
#                          deferral, dead-record and declared-wait recheck
#                          reasons below keep their wording.
#                          Unless afk is active. A pane about to escalate
#                          that can account for its quiet - a `paused:` external
#                          wait or a verified `captain-held` transfer its worker
#                          declared, a backlog captain hold on its task, or,
#                          where config/wedge-defer-worker-wait arms it, its own
#                          still-open newest `blocked:` or `needs-decision:`
#                          line, or, where config/wedge-defer-parked-gate
#                          arms it, a validation gate of its own awaiting a
#                          supervisor decision nobody has answered yet - is
#                          deferred to that same long recheck cadence instead
#                          (wedge_wait_evidence), and a pane whose own task
#                          worktree was written during the quiet window is
#                          deferred rather than escalated (wedge_defer_writing),
#                          because files appearing there are liveness the pane and
#                          the run step cannot show; that deferral still
#                          re-surfaces once per PAUSE_RESURFACE_SECS, and a pane
#                          that writes nothing keeps the unchanged schedule.
#                          Where config/wedge-defer-validating arms it, a
#                          pane whose crew's attributed no-mistakes run is
#                          running or fixing is not a wedge candidate: the
#                          worker is idle behind its own drive call, so it is
#                          deferred to the same long recheck cadence
#                          (wedge_defer_validating), while a parked, terminal,
#                          ci-monitoring, absent or unreadable run, or a home
#                          without that flag, escalates unchanged.
#                          A pane whose recorded endpoint holds no agent at all is
#                          not a wedge: wedge_dead_record reports it once, or
#                          relaunches an eligible ship or scout (the check lines
#                          below; docs/architecture.md owns eligibility), instead
#                          of escalating on that cadence forever; only the two
#                          recovery-grade verdicts license it, and every other
#                          verdict escalates unchanged.
#                          Where config/wedge-evidence-guards lists operator
#                          guards, a live pane about to escalate whose guard
#                          answers CRITICAL defers a bounded run of windows
#                          (wedge_guard_evidence, wedge_defer_guard) and the
#                          escalation that ends the run names the guard.
#                          A genuinely busy pane
#                          (window_is_busy true) is exempt from the above, but
#                          only up to BUSY_TURN_MAX_SECS with no completed turn,
#                          explicit native-harness progress, or opted-in model
#                          progress (state/<id>.turn-ended, the native progress
#                          marker beside it, or the spawn record before either
#                          exists); an opted-in Pi model stream silent past
#                          FM_STREAM_SILENT_MAX_SECS crosses that bound early.
#                          Past that bound, a declared external
#                          wait or verified captain-held transfer uses the long
#                          pause recheck cadence; under daemon-backed afk an
#                          external wait is instead handed to the daemon as this
#                          plain reason once per declaration, while captain-held
#                          work stays silent until return
#                          (busy_turn_bound_check owns that split);
#                          every other pane goes through the same wedge timer,
#                          the dead-record probe above included. A live agent
#                          surfaces with the same "stale: ..." reason, escalation
#                          count, and demand-deep-inspection marker (the reason
#                          names model-stream silence when a silent stream
#                          crossed the bound), for human inspection only -
#                          never an automatic interrupt, signal, or restart of
#                          the worker or its tool process. A proven-gone
#                          endpoint takes the dead-record path above instead.
#                          At escalation time a T3 Code thread whose shared
#                          classification still reads running resets the timer
#                          while its latest turn boundary is under
#                          BUSY_TURN_MAX_SECS old (wedge_defer_t3code_running).
#   stale: <window> (declared pause on a parked run - ...)
#                          a worker's own `paused:` line still stands while its
#                          no-mistakes run is parked on an ask-user finding;
#                          surfaced at once, in both postures, and the worker is
#                          rung through its steering inbox (parked_gate_notice)
#   stale: <window> (P0 blocker open for <seconds>s: <exact status line>)
#                          a priority=0 worker has an open blocker aged at least
#                          ten minutes in the canonical status fold; emitted once
#                          per opening even if unrelated events or pane changes
#                          occur, and collected for every worker before other
#                          wake-producing work on each supervision cycle.
#                          Keyed blockers retain their first unresolved opening
#                          time across note updates; keyless same-note repeats
#                          retain theirs too. Missing/malformed or future opening
#                          timestamps surface immediately as explicit P0 blocker
#                          timestamp diagnostics without claiming an elapsed age.
#                          Resolving another key does not close them. Opening
#                          event identities preserve once-only delivery across
#                          note updates and distinguish identical reopens, and
#                          delivery is recorded per task, so a recovered worker
#                          on a new endpoint is not re-alarmed for an opening.
#                          The incremental fold avoids rereading unchanged logs;
#                          declaration text comes from that same fold.
#                          Independent of open-decision reminders.
#   stale: <window> (unread firstmate instruction: ...)
#   stale: <window> (steering-inbox ladder bookkeeping unwritable: ...)
#   stale: <window> (steering-inbox busy bookkeeping unwritable: ...)
#   stale: <window> (steering-inbox recovery bookkeeping unwritable: ...)
#   stale: <window> (steering-inbox recovery interrupt failed: ...)
#   stale: <window> (steering-inbox recovery doorbell failed: ...)
#                          steering-inbox recovery; bin/fm-task-inbox-lib.sh owns
#                          delivery-attempt, busy-deferral, unavailable-endpoint
#                          and automatic-recovery policy. For a local secondmate
#                          a spent ladder or busy budget is first answered by
#                          bin/fm-control.sh <task> interrupt, bounded by
#                          FM_WATCH_RECOVER_INTERRUPT_SECS (default 30), plus an
#                          ordinary doorbell ("Automatic recovery" there); an
#                          interrupt that fails or times out rings nothing and
#                          surfaces at once with its exit status, as does a
#                          redirect doorbell that fails after it
#   checkpoint-inbox: <names>
#                          only inside a secondmate's plain foreground
#                          checkpoint (bin/fm-watch-checkpoint.sh owns it): a
#                          parent inbox record not yet announced; the watcher
#                          exits 0 without queueing a wake
#   check: <script>: <out> authenticated check output, always actionable
#   check: open decision overdue: <task> key=<key> age=<seconds>s
#                          opt-in config/open-decision-reminders record-age
#                          backstop, independent of pane and branch state;
#                          open_decision_reminder_tick owns its bounded repeats
#   check: disk alarm cleared (...): <result>
#                          the disk alarm refused these fresh launches and now
#                          admits a launch; bin/fm-disk-retry.sh dispatched
#                          them again, dropped stale ones, or names a failed
#                          re-dispatch, a task to dispatch by hand, or a held
#                          or blocked item it skipped; bin/fm-disk-retry.sh's
#                          header owns the result parts
#   check: gate council ruled: <task> key=<key> outcome=<outcome> choice=<choice> record=<path>|log=<path>
#                          opt-in config/gate-council away trigger: an
#                          `ak council run` started for an ask-user gate open
#                          past after-secs finished (or stayed unfinished); the record is
#                          evidence only, and away_gate_council_tick owns it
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
#   check: pr-register: <lines>
#                          with config/pr-register-scan present, a task's done
#                          line reported a PR that the check sweep's
#                          fm-pr-check.sh scan could not record; the line
#                          names the task, the PR, and the refusal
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
#   check: secondmate wake-loop stalled: mate=<id> row=<seq> idle=<seconds>s
#                          an actionable row in an endpoint-recorded local
#                          secondmate home's durable wake queue did not advance
#                          between observations for FM_SECONDMATE_WAKE_STALL_SECS
#                          while the mate was not in an active turn (a busy mate
#                          is exempt only until the queue has been frozen for
#                          BUSY_TURN_MAX_SECS); declared external-wait pause
#                          rows do not feed this escalation; a mate whose
#                          semantic busy class is exactly idle, whose agent is
#                          alive, and whose composer is not pending is rung
#                          once so its own home can drain, and the parent
#                          notification is withheld until that same row stays
#                          frozen for another stall interval; unknown or
#                          ring-unsafe panes keep the parent alarm; empty
#                          inbox and a fresh child beacon are not idle proof;
#                          the foreign queue itself stays read-only, and one
#                          parent notification covers each no-progress episode
#   check: secondmate <id> auto-relaunched after <cause> (<where>)
#                          the liveness tick probed a registered secondmate's
#                          recorded endpoint, got the recovery-grade `dead` or
#                          `missing` verdict, and relaunched it through the
#                          same guarded fm-spawn.sh --secondmate path the
#                          session-start sweep uses; one wake per relaunch, and
#                          state/.secondmate-relaunch-<id> keeps the durable
#                          per-mate count (bin/fm-secondmate-liveness-lib.sh)
#   check: secondmate <id> auto-relaunch failed after <cause>: <detail>
#                          the same verdict authorized recovery but the
#                          relaunch itself failed; the attempt is ledgered and
#                          counts toward the bound below
#   check: secondmate <id> auto-relaunch paused after <n> attempts in <s>s; ...
#                          a mate that kept dying exceeded its bounded relaunch
#                          budget and is parked until a probe reads it live
#                          again (FM_SECONDMATE_LIVENESS_MAX_ATTEMPTS and
#                          FM_SECONDMATE_LIVENESS_WINDOW_SECS)
#   check: <id> auto-relaunched from its checkpoint after its agent died in <window> ...
#   check: <id> auto-relaunched from its checkpoint after its endpoint <window> disappeared ...
#                          the wedge threshold's dead-record probe read `dead`,
#                          or `missing` where relaunch can reclaim the endpoint,
#                          for a ship or scout with a live recorded worktree,
#                          no terminal status, no captain-held decision, and no
#                          deliberate stop, and bin/fm-control.sh relaunch
#                          replaced the agent with a
#                          note built from its status log (crew_auto_relaunch);
#                          one wake per relaunch, ledgered in
#                          state/.crew-relaunch-<id>
#   check: <id> auto-relaunch failed after <its agent died in|its endpoint ... disappeared> (exit <rc>): <detail>
#                          the same relaunch returned nonzero; the attempt still
#                          counts toward the bound, and past
#                          FM_CREW_RELAUNCH_MAX_ATTEMPTS inside
#                          FM_CREW_RELAUNCH_WINDOW_SECS the ordinary once-only
#                          dead-record stale wake is sent instead, naming the pause
#   check: <id> relaunched because its local branch <branch> (<sha>) was behind its PR head <sha> ...
#   check: <id>'s local branch <branch> (<sha>) is not at its PR head <sha> ..., so it was not relaunched ...
#                          the merge-poll sweep's bin/fm-pr-behind.sh scan
#                          (FM_PR_BEHIND=0 turns it off) found a live local
#                          ship behind its own still-open PR head: a clean,
#                          strictly behind branch got one relaunch per new head,
#                          whose resync moved it; a dirty copy, an active
#                          no-mistakes run, a divergence, a refused check, or a
#                          failed relaunch is reported once per head instead;
#                          that script's header owns the contract
# For normal supervision, resume the session-start primary-harness protocol
# after each printed reason. Direct duplicate invocations of this script still
# no-op through the watcher singleton lock. A live holder whose beacon is stale
# past the grace (FM_WATCHER_STALE_GRACE, default max(300, FM_POLL+60)) is
# refused with "lock held by live pid ... but heartbeat is stale"; one stale past
# the hard bound FM_WATCHER_STALL_BOUND (default 3x that grace) is instead
# stopped with everything it started (TERM, then KILL after 5 s) after its
# recorded identity is re-verified, and this arm starts in its place, printing
# "watcher: replaced stalled pid <N> (...)". A holder that is still alive after
# that keeps the refusal and the nonzero exit.
# Once per poll the watcher also checks that its home (when it existed at
# start), its state directory, and its own bin directory still exist; when one
# is gone it logs "watcher: exiting - <what> no longer exists: <path>" to stderr
# and exits 1, so a watcher whose temporary home or disposable checkout was
# deleted stops itself instead of running on as an orphan. That check is scoped
# to this process alone and never signals another watcher.
# Test-only FM_WATCH_NOW supplies an epoch-second clock; FM_WATCH_ONCE=1 runs
# one ordinary supervision cycle through cleanup without entering the poll wait;
# FM_CONTROL_BIN replaces bin/fm-control.sh for the automatic recovery interrupt.
# With FM_WATCH_NOW and FM_WATCH_ONCE unset, the watcher keeps its normal clock
# and continuous loop.
# When config/board has the exact line dispatch-record=on, an hourly pass runs
# bin/fm-dispatch-record.sh check, gated by the mtime of
# state/.last-dispatch-record-check. Any other value, or a missing key, skips
# that pass.
set -u
SECONDMATE_MODE=
if [ "${FM_WATCH_NOW+x}" ] && ! [[ $FM_WATCH_NOW =~ ^(0|[1-9][0-9]*)$ ]]; then
  echo 'watcher: FM_WATCH_NOW must be non-negative epoch seconds' >&2
  exit 2
fi
if [ "${BASH_SOURCE[0]}" = "$0" ] && [ "$#" -gt 0 ]; then
  case "$1" in
    --secondmate|--secondmate-status|--secondmate-selected|--secondmate-hold) [ "$#" -eq 1 ] || exit 2; SECONDMATE_MODE=$1 ;;
    --managed-hold) [ "$#" -eq 1 ] && [ "${FM_WATCH_MANAGED_HOLD:-}" = 1 ] || exit 2 ;;
    *) [ "$#" -eq 1 ] && [ "$1" = --grok-hold ] && [ "${FM_WATCH_GROK_HOLD:-}" = 1 ] || exit 2 ;;
  esac
  shift
fi

SCRIPT_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; CDPATH='' cd -- "${d:-/}" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
mkdir -p "$STATE"
# Hold this state directory open for the main loop's teardown check: a
# directory recreated at the same path is then a different directory, and the
# held descriptor keeps its inode from being reused. It is opened before the
# lock claim so a teardown during startup is not mistaken for the directory
# this watcher claimed in. A host that cannot open a directory keeps reading a
# lock with no holder as a teardown. The held directory is identified by its
# inode, read through the path, because macOS reports devfs identity for a
# stat of /dev/fd/N.
watch_state_inode() {
  # shellcheck disable=SC2012 # Only the leading inode field of one path is read.
  ls -di "$STATE" 2>/dev/null | awk '{ print $1; exit }'
}
WATCH_STATE_HELD=0
WATCH_STATE_INODE=
if { exec 6<"$STATE"; } 2>/dev/null; then
  WATCH_STATE_INODE=$(watch_state_inode)
  [ -z "$WATCH_STATE_INODE" ] || WATCH_STATE_HELD=1
fi
# A home that never existed (a state-only test fixture) is not a home that
# disappeared, so the per-poll home-gone exit below applies only when it did.
WATCH_HOME_EXISTED=0
[ ! -d "$FM_HOME" ] || WATCH_HOME_EXISTED=1

# The native event fast-path and only its true dependencies have one narrow
# production owner. The Herdr event-wait smoke test consumes this same owner
# without sourcing the entire watcher graph.
# The shared transition owner is a canonical lint root itself. Stop duplicate
# source-graph expansion here: following its backend graph from this large
# runtime needlessly spends per-root CI lint memory while adding no uncovered file.
# shellcheck source=/dev/null
. "$SCRIPT_DIR/fm-push-transition-lib.sh"
case "$SECONDMATE_MODE" in
  --secondmate-selected)
    fm_secondmate_watch_selected && exit 0
    fm_secondmate_watch_selection_report
    exit 1 ;;
  --secondmate-status)
    fm_secondmate_watch_status && { echo 'secondmate watcher: ready'; exit 0; }
    echo 'secondmate watcher: not ready'; exit 1 ;;
  --secondmate) fm_secondmate_watch_start; exit $? ;;
  --secondmate-hold)
    fm_secondmate_watch_binding_valid || exit 1
    export FM_WATCH_GROK_HOLD=1 FM_WATCH_SECONDMATE_HOLD=1 ;;
esac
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
# below: following its graph from this large runtime needlessly spends per-root
# CI lint memory while adding no uncovered file.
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
# shellcheck source=bin/fm-quota-gate-lib.sh
. "$SCRIPT_DIR/fm-quota-gate-lib.sh"
# Parent-owned secondmate missed-report guards: durable pending-reply
# expectations created by fm-send on marked secondmate requests. The tick is
# cheap when no records exist and never scrapes secondmate conversation.
# shellcheck source=bin/fm-pending-reply-lib.sh
. "$SCRIPT_DIR/fm-pending-reply-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-droid-supervision.sh
. "$SCRIPT_DIR/fm-droid-supervision.sh"
# shellcheck source=bin/fm-watchdog-lib.sh
. "$SCRIPT_DIR/fm-watchdog-lib.sh"
# shellcheck source=bin/fm-failover-lib.sh
. "$SCRIPT_DIR/fm-failover-lib.sh"
# shellcheck source=bin/fm-health-lib.sh
. "$SCRIPT_DIR/fm-health-lib.sh"
# Steering-inbox loss detection: bin/fm-task-inbox-lib.sh owns the record,
# doorbell, re-ring ladder, and unavailable-endpoint contracts; this watcher
# supplies their live endpoint and busy checks plus wake emission
# (inbox_steer_check below).
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$SCRIPT_DIR/fm-task-inbox-lib.sh"
# The away-posture record (state/.afk-contract) is the posture in both the
# attended and the afk session; bin/fm-afk-contract.sh owns its schema and its
# away-or-quiet reading, which is all this watcher reads (away_record_present
# below).
# shellcheck source=bin/fm-afk-contract.sh
. "$SCRIPT_DIR/fm-afk-contract.sh"
# Persistent-secondmate endpoint liveness: the shared probe/relaunch library is
# the same one bin/fm-bootstrap.sh's session-start sweep drives, so ordinary
# supervision recovers a positively dead or missing mate through the identical
# guarded path. The watcher contributes only the cadence, the relaunch bound,
# and wake emission (secondmate_liveness_tick below).
# shellcheck source=/dev/null # Analyzed separately as a canonical lint root.
. "$SCRIPT_DIR/fm-secondmate-liveness-lib.sh"
# The primary home's open-goal predicate is shared with watcher arming.
# shellcheck source=bin/fm-supervision-lib.sh
. "$SCRIPT_DIR/fm-supervision-lib.sh"
# Host-load throttling of the periodic monitoring collections below
# (home-summary refreshes and the heartbeat ledger ticker); the library owns
# the probe, threshold, and interval multiplier.
# shellcheck source=bin/fm-load-lib.sh
. "$SCRIPT_DIR/fm-load-lib.sh"

WATCH_LOCK="$STATE/.watch.lock"
WATCH_PATH="$SCRIPT_DIR/fm-watch.sh"
WATCHER_DOWNTIME_MARKER="$STATE/.watcher-down"
# The singleton-lock acquisition, EXIT trap, and the blocking supervision loop
# all live below the source guard at the very bottom of this file (see "Main
# entry"). Sourcing this file for unit tests therefore loads the functions -
# including the event-wait splice below - and returns before acquiring the lock
# or starting the loop. Running it as a script executes the usual runtime
# unless the test-only cycle mode is set.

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
  # The same mtime assigned to <out-var>, with the stat as the only fork.
  stat_mtime_into() { local __smi_v; __smi_v=$(/usr/bin/stat -f %m "$2" 2>/dev/null) || return 1; printf -v "$1" '%s' "$__smi_v"; }
  stat_devino() { /usr/bin/stat -f '%d %i' "$1" 2>/dev/null; }  # device + inode pair
else
  stat_mtime() { stat -c %Y "$1" 2>/dev/null; }
  stat_mtime_into() { local __smi_v; __smi_v=$(stat -c %Y "$2" 2>/dev/null) || return 1; printf -v "$1" '%s' "$__smi_v"; }
  stat_devino() { stat -c '%d %i' "$1" 2>/dev/null; }
fi
# bin/fm-classify-lib.sh owns status reported-state signatures and presentation
# markers, while bin/fm-wake-lib.sh owns their wake-facing routing, the legacy
# turn-ended signature, annotation staleness checks, and guarded bookkeeping writes.

POLL=${FM_POLL:-15}                   # seconds between cycles
POLL_CEILING=$(awk -v poll="$POLL" 'BEGIN { whole = int(poll); print whole + (poll > whole) }')
# Keep the clock choice in one place. Unset, each form keeps the clock its call
# sites read before: the output-variable form uses the portable epoch helper,
# and the stdout form runs date +%s, which PATH-faked clocks in tests rely on.
fm_watch_now() {  # [output-variable]
  if [ "${FM_WATCH_NOW+x}" ]; then
    if [ "$#" -gt 0 ]; then printf -v "$1" '%s' "$FM_WATCH_NOW"
    else printf '%s\n' "$FM_WATCH_NOW"; fi
  elif [ "$#" -gt 0 ]; then
    fm_epoch_seconds_to "$1"
  else
    date +%s
  fi
}

# watch_file_into <out-var> <file>: the text `$(cat <file> 2>/dev/null)` gives,
# read with builtins so the per-cycle marker and lock reads fork nothing.
# Trailing newlines are dropped as a command substitution drops them. Returns 1
# with an empty value where cat would fail: a missing, unreadable, or directory
# path. It reads marker and lock lines as well as multi-line pane captures and
# check output; a NUL byte ends the read, where `$(cat)` would drop the NUL and
# keep the text after it. The read itself is fm_read_file_into (fm-path-lib.sh),
# which the wake and classify libraries share.
watch_file_into() {  # <out-var> <file>
  fm_read_file_into "$1" "$2"
}

# watch_in_declared_wait <status-file>: 0 when the file's declared-wait line
# (status_declared_wait_line) is a pause or a captain-held transfer.
watch_in_declared_wait() {  # <status-file>
  local __wdw_line
  status_declared_wait_line_into __wdw_line "$1"
  status_is_paused_or_captain_held "$__wdw_line"
}

# watch_file_is <file> <text>: 0 when watch_file_into reads exactly <text>.
watch_file_is() {  # <file> <text>
  local __wfs_text
  watch_file_into __wfs_text "$1" || true
  [ "$__wfs_text" = "$2" ]
}

watch_lock_age() {  # <path>; retain fm_path_age's future-mtime semantics
  local m now
  m=$(stat_mtime "$1") || { echo 999999; return; }
  fm_watch_now now
  echo $(( now - m ))
}
# The liveness beacon is touched at the start of each cycle, when the next
# stage begins after the previous stage has returned, when an away scan's
# pre-checks and each prior status fold have returned, when a pane-staleness
# record begins after the previous record has returned, and when that scan
# returns. A stage or subordinate that has not returned does not refresh
# it, so a stuck stage, fold, page, or capture still ages past grace. After
# the scan, the beacon can still age through the rest of the cycle and the
# terminal wait, up to one in-flight stage or record plus POLL seconds.
# fm_poll_derived_grace
# (bin/fm-wake-lib.sh, already sourced transitively above) is the single owner
# of the max(300, poll+60) derivation - see docs/turnend-guard.md
# "Guard grace and the poll cadence".
# This recomputes the library default above now that the real configured
# POLL is known.
WATCHER_STALE_GRACE=${FM_WATCHER_STALE_GRACE:-${FM_GUARD_GRACE:-$(fm_poll_derived_grace "$POLL")}}
# Hard bound on a live holder's beacon age. Under it a re-arm refuses and asks
# for inspection (the grace above); at or past it the re-arm evicts the holder
# instead, because a watcher whose beacon has stalled that long is not polling
# and nothing else would ever replace it (evict_stalled_holder below).
# fm_watcher_stall_bound (bin/fm-wake-lib.sh) owns the derivation, shared with
# the arm that follows this watcher.
WATCHER_STALL_BOUND=$(fm_watcher_stall_bound "$POLL")
HEARTBEAT=${FM_HEARTBEAT:-600}        # base seconds between heartbeat scans
HEARTBEAT_MAX=${FM_HEARTBEAT_MAX:-7200}  # heartbeat backoff cap
CHECK_INTERVAL=${FM_CHECK_INTERVAL:-300}  # seconds between *.check.sh sweeps
CHECK_TIMEOUT=${FM_CHECK_TIMEOUT:-30}     # seconds allowed per *.check.sh
# Expensive idle collection (the home summary and the heartbeat ledger) runs on
# a relevant change when calm and otherwise once per idle interval. Each idle due is drawn
# from [interval - jitter, interval], so homes started together drift apart and
# no idle due exceeds the interval. Cheap liveness (the watcher beat) and
# event delivery keep the poll period. The collection scheduling sections below
# own how the load policy modifies each cadence.
watch_secs_or() {  # <output-variable> <value> <default>: a whole positive count, else the default
  case "$2" in
    ''|*[!0-9]*) printf -v "$1" '%s' "$3" ;;
    *) if [ $((10#$2)) -gt 0 ]; then printf -v "$1" '%s' $((10#$2)); else printf -v "$1" '%s' "$3"; fi ;;
  esac
}
watch_jitter_or() {  # <output-variable> <value> <default> <interval>: 0..interval-1
  case "$2" in
    ''|*[!0-9]*) printf -v "$1" '%s' "$3" ;;
    *) printf -v "$1" '%s' $((10#$2)) ;;
  esac
  [ "${!1}" -lt "$4" ] || printf -v "$1" '%s' $(($4 - 1))
}
watch_idle_due() {  # <output-variable> <from-epoch> <interval> <jitter>
  printf -v "$1" '%s' $(($2 + $3 - RANDOM % ($4 + 1)))
}
watch_secs_or HOME_SUMMARY_INTERVAL "${FM_HOME_SUMMARY_INTERVAL:-}" 300
watch_jitter_or HOME_SUMMARY_JITTER "${FM_HOME_SUMMARY_JITTER:-}" 60 "$HOME_SUMMARY_INTERVAL"
watch_secs_or HEARTBEAT_LEDGER_IDLE "${FM_HEARTBEAT_LEDGER_IDLE_SECS:-}" 300
watch_jitter_or HEARTBEAT_LEDGER_JITTER "${FM_HEARTBEAT_LEDGER_JITTER:-}" 120 "$HEARTBEAT_LEDGER_IDLE"
case "${FM_HEARTBEAT_LEDGER_MIN_GAP_SECS:-}" in
  ''|*[!0-9]*) HEARTBEAT_LEDGER_MIN_GAP=120 ;;
  *) HEARTBEAT_LEDGER_MIN_GAP=$((10#$FM_HEARTBEAT_LEDGER_MIN_GAP_SECS)) ;;
esac
[ "$HEARTBEAT_LEDGER_MIN_GAP" -le "$HEARTBEAT_LEDGER_IDLE" ] || HEARTBEAT_LEDGER_MIN_GAP=$HEARTBEAT_LEDGER_IDLE
SIGNAL_GRACE=${FM_SIGNAL_GRACE:-30}   # seconds to linger after a signal so trailing
                                      # signals (a status write, then the same turn's
                                      # turn-end hook) coalesce into one wake
CLEANUP_LOCK_BOUND=${FM_WATCHER_CLEANUP_LOCK_BOUND:-2}  # seconds EXIT cleanup may
                                      # wait on the downtime-marker lock; a live
                                      # foreign holder must not strand a TERM'd
                                      # watcher inside its own trap
case "$CLEANUP_LOCK_BOUND" in
  ''|*[!0-9]*) CLEANUP_LOCK_BOUND=2 ;;
  *) CLEANUP_LOCK_BOUND=$((10#$CLEANUP_LOCK_BOUND)) ;;
esac
[ "$CLEANUP_LOCK_BOUND" -gt 0 ] || CLEANUP_LOCK_BOUND=2
# Bound each startup recovery/queue lock wait, both during singleton steal
# and after identity publication. This is independent of the arm backstop:
# expiry of that backstop still waits for cleanup-safe interruption.
STARTUP_LOCK_BOUND=${FM_WATCHER_STARTUP_LOCK_BOUND:-60}
case "$STARTUP_LOCK_BOUND" in
  ''|*[!0-9]*) STARTUP_LOCK_BOUND=60 ;;
  *) STARTUP_LOCK_BOUND=$((10#$STARTUP_LOCK_BOUND)) ;;
esac
[ "$STARTUP_LOCK_BOUND" -gt 0 ] || STARTUP_LOCK_BOUND=60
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
# wake) and never double-triages - and never runs the costly provably-working read,
# except the bounded one parked_gate_away_read spends on an idle `paused:` pane.
STALE_ESCALATE_SECS=${FM_STALE_ESCALATE_SECS:-300}  # idle secs before a provably-working stale escalates as a possible wedge
# P0 work has an additional wall-clock blocker guarantee independent of ordinary
# quiet-pane timing. This is intentionally fixed at ten minutes: ordinary work
# keeps the existing STALE_ESCALATE_SECS ladder and gains no second timer.
P0_BLOCKER_SECS=600
# Hard wall-clock bound on that away-posture parked-gate read, so a no-mistakes
# that stops answering costs a poll at most this long (parked_gate_away_read).
PARKED_GATE_READ_TIMEOUT=${FM_PARKED_GATE_READ_TIMEOUT:-}
case "$PARKED_GATE_READ_TIMEOUT" in ''|*[!0-9]*|0) PARKED_GATE_READ_TIMEOUT=10 ;; esac
# Bound for a poll-loop lock wait other than the wake queue, whose own owner
# (fm_wake_queue_lock_acquire) carries its bound; a timeout defers that work.
WATCH_LOCK_WAIT=${FM_WATCH_LOCK_WAIT:-}
case "$WATCH_LOCK_WAIT" in ''|*[!0-9]*|0) WATCH_LOCK_WAIT=10 ;; esac
# Bound for a helper script the poll loop runs synchronously (fleet ledger,
# stall ledger, Herdr groups, process-event reconcile, inactive-outcome scan);
# each already tolerates failure, so a helper stopped at the bound is skipped
# for the cycle.
WATCH_HELPER_BUDGET=${FM_WATCH_HELPER_BUDGET:-}
case "$WATCH_HELPER_BUDGET" in ''|*[!0-9]*|0) WATCH_HELPER_BUDGET=120 ;; esac
HUNG_LADDER_SAMPLE_SECS=${FM_HUNG_LADDER_SAMPLE_SECS:-}
case "$HUNG_LADDER_SAMPLE_SECS" in ''|*[!0-9]*|0) HUNG_LADDER_SAMPLE_SECS=60 ;; esac
FLEET_LEDGER_HEARTBEAT_SECS=${FM_FLEET_LEDGER_HEARTBEAT_SECS:-}
case "$FLEET_LEDGER_HEARTBEAT_SECS" in ''|*[!0-9]*|0) FLEET_LEDGER_HEARTBEAT_SECS=300 ;; esac
LIVE_STATUS_REFRESH_SECS=${FM_LIVE_STATUS_REFRESH_SECS:-}
case "$LIVE_STATUS_REFRESH_SECS" in ''|*[!0-9]*|0) LIVE_STATUS_REFRESH_SECS=60 ;; esac
HUNG_LADDER_BUDGET=${FM_HUNG_LADDER_BUDGET:-}
case "$HUNG_LADDER_BUDGET" in ''|*[!0-9]*|0) HUNG_LADDER_BUDGET=30 ;; esac
DISPATCH_RECORD_CHECK_BUDGET=${FM_DISPATCH_RECORD_CHECK_BUDGET:-}
case "$DISPATCH_RECORD_CHECK_BUDGET" in ''|*[!0-9]*|0) DISPATCH_RECORD_CHECK_BUDGET=15 ;; esac
# A busy pane is unconditional proof of liveness with no built-in duration bound,
# so a hung foreground call can remain hidden even while its rendered busy
# footer changes every poll. BUSY_TURN_MAX_SECS bounds how long any busy pane
# may go without a completed turn or explicit native-harness progress (the
# marker-selection contract is in busy_turn_over_age below). Once this bound
# is crossed, busy_turn_over_age routes the pane through
# busy_turn_bound_check, which hands a crossed bound to the same
# STALE_ESCALATE_SECS-paced wedge_timer_check used for a provably-working
# non-busy stale. A live agent escalates via the existing stale reason,
# escalation counter, and demand-deep-inspection marker, for human
# inspection only, never an automatic interrupt, signal, or restart.
# A proven-gone endpoint takes the dead-record path, which can relaunch.
# A declared wait takes the long pause cadence instead. Set generously above
# any legitimate interval without observable progress, including silent long
# tool calls, builds, or test runs.
BUSY_TURN_MAX_SECS=${FM_BUSY_TURN_MAX_SECS:-3600}
# Optional foreground Pi model observation. Invalid/unset/zero stays off; a
# current stream silent past this many seconds crosses BUSY_TURN_MAX_SECS early
# and names that silence in its escalation reason.
# The generation/request record contract is owned by fm-busy-lib.sh.
STREAM_SILENT_MAX_SECS=$(fm_busy_stream_seconds "${FM_STREAM_SILENT_MAX_SECS:-}")
BUSY_STREAM_SNAPSHOT=
# A local secondmate's foreign queue is checked on every poll, but only after this
# bounded interval with no drain progress can it produce a parent notification.
# A healthy mate drains its queue between turns, not inside one, so this default
# sits above a real turn; it is only the backstop behind the active-turn gate in
# secondmate_wake_stall_tick, never a substitute for it.
SECONDMATE_WAKE_STALL_SECS=${FM_SECONDMATE_WAKE_STALL_SECS:-}
case "$SECONDMATE_WAKE_STALL_SECS" in ''|*[!0-9]*|0) SECONDMATE_WAKE_STALL_SECS=180 ;; esac
# Secondmate ENDPOINT liveness (distinct from the wake-loop stall observation
# above): on this cadence the watcher probes each registered mate's recorded
# endpoint through fm-secondmate-liveness-lib.sh and relaunches only on the
# same recovery-grade `dead` or `missing` verdicts the session-start sweep
# uses. The cadence survives watcher restarts via a state marker's mtime, so a
# relaunch wake cannot restart the probe into a tight loop.
SECONDMATE_LIVENESS_SECS=${FM_SECONDMATE_LIVENESS_SECS:-}
case "$SECONDMATE_LIVENESS_SECS" in ''|*[!0-9]*|0) SECONDMATE_LIVENESS_SECS=60 ;; esac
# Per-relaunch wall-clock bound, so a wedged spawn cannot stall the poll.
SECONDMATE_LIVENESS_TIMEOUT=${FM_SECONDMATE_LIVENESS_TIMEOUT:-}
case "$SECONDMATE_LIVENESS_TIMEOUT" in ''|*[!0-9]*|0) SECONDMATE_LIVENESS_TIMEOUT=120 ;; esac
# Relaunch bound: at most this many automatic attempts per window per mate,
# counted from the durable attempt ledger the shared library appends to. A mate
# that keeps dying past the bound wakes once and is parked until a probe reads
# it alive again, so a flapping endpoint cannot relaunch forever unseen.
SECONDMATE_LIVENESS_MAX_ATTEMPTS=${FM_SECONDMATE_LIVENESS_MAX_ATTEMPTS:-}
case "$SECONDMATE_LIVENESS_MAX_ATTEMPTS" in ''|*[!0-9]*|0) SECONDMATE_LIVENESS_MAX_ATTEMPTS=3 ;; esac
SECONDMATE_LIVENESS_WINDOW_SECS=${FM_SECONDMATE_LIVENESS_WINDOW_SECS:-}
case "$SECONDMATE_LIVENESS_WINDOW_SECS" in ''|*[!0-9]*|0) SECONDMATE_LIVENESS_WINDOW_SECS=3600 ;; esac
# Ship/scout automatic relaunch on a proven-dead agent (crew_auto_relaunch):
# at most this many attempts per task inside the window, 0 turning it off, and
# a wall-clock bound on each relaunch so a wedged one cannot stall the poll.
CREW_RELAUNCH_MAX_ATTEMPTS=${FM_CREW_RELAUNCH_MAX_ATTEMPTS:-}
case "$CREW_RELAUNCH_MAX_ATTEMPTS" in ''|*[!0-9]*) CREW_RELAUNCH_MAX_ATTEMPTS=2 ;; esac
CREW_RELAUNCH_WINDOW_SECS=${FM_CREW_RELAUNCH_WINDOW_SECS:-}
case "$CREW_RELAUNCH_WINDOW_SECS" in ''|*[!0-9]*|0) CREW_RELAUNCH_WINDOW_SECS=3600 ;; esac
CREW_RELAUNCH_TIMEOUT=${FM_CREW_RELAUNCH_TIMEOUT:-}
case "$CREW_RELAUNCH_TIMEOUT" in ''|*[!0-9]*|0) CREW_RELAUNCH_TIMEOUT=300 ;; esac
# Provider failover of an idle ship, scout, or mate (provider_failover_check): the
# wall-clock bound on one whole bin/fm-failover.sh worker call, every runtime
# it tries included (FM_FAILOVER_WATCH_TIMEOUT), on each relaunch inside it
# (FM_FAILOVER_WATCH_RELAUNCH_TIMEOUT), and the earlier deadline fm-failover.sh
# gets so it starts no relaunch it cannot finish and records any switch before
# the kill. The call blocks this window's iteration, so
# fm_failover_watch_bounds keeps it strictly inside the watcher stale grace.
read -r FAILOVER_WATCH_TIMEOUT FAILOVER_WATCH_RELAUNCH_TIMEOUT FAILOVER_WATCH_DEADLINE_MARGIN <<< \
  "$(fm_failover_watch_bounds "$WATCHER_STALE_GRACE" "${FM_FAILOVER_WATCH_TIMEOUT:-}" "${FM_FAILOVER_WATCH_RELAUNCH_TIMEOUT:-}")"
# A crew with a declared pause is idling on a known external wait, so its stale
# pane is absorbed rather than wedge-escalated.
# A captain-held crew whose agent has confidently exited uses the same
# bounded cadence, while a paused crew whose endpoint is confidently dead is
# NOT a pause at all: it takes the ordinary stale path so the death is seen.
# A live or ambiguously read agent surfaces on first sight
# and is then held to that same cadence; a secondmate earns the cadence on its
# declaration alone, because its endpoint liveness is deliberately never read
# (pause_state_class owns that split).
# These cases re-surface once for a recheck every PAUSE_RESURFACE_SECS - far
# longer than the wedge threshold, but finite so a forgotten wait cannot rot
# invisibly - except an item held for the captain while the away-posture record
# exists, which is never rechecked (away_record_present below).
PAUSE_RESURFACE_SECS=${FM_PAUSE_RESURFACE_SECS:-$FM_PAUSE_RESURFACE_SECS_DEFAULT}
# A declared wait that names WHEN it clears (`paused: ... until <UTC ISO 8601>`,
# status_paused_until in fm-classify-lib.sh) is condition-aware: it is not
# rechecked before that time, and it is rechecked once as soon as that time
# passes even when the flat cadence has not elapsed, then held to the cadence.
# Consecutive event-path failures (fm_backend_wait_transition returning 2 -
# connect/subscribe failure) before the push fast-path is disabled for the rest
# of this watcher process and the loop reverts to pure polling (report section
# 5c trigger 3: proven-unreliable-at-runtime). A watcher restart re-probes
# capability, so a transient backend hiccup self-heals on the next cycle chain.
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

# away_record_present: 0 while an away record exists (the captain is away, in
# either supervision shape); quiet mode's record is a present captain, so it
# reads 1 (fm_afk_contract_away_present). "The away-posture record exists"
# below means this. While it exists an item held for the captain is never
# rechecked: there is nobody to answer it, the return brief lists it, and a
# recheck would only churn (the 2026-09-07 away-window audit counted hourly
# rechecks of captain-held items as pure noise). Declared external waits keep
# their condition-aware cadence in both postures.
away_record_present() { fm_afk_contract_away_present "$STATE"; }

# captain_held_silenced <status-line>: 0 when the line declares a captain-held
# transfer and an away record exists, so every stale path absorbs the pane
# silently instead of rechecking it.
captain_held_silenced() {  # <status-line>
  status_is_captain_held "$1" && away_record_present
}

hash_pane() {
  if command -v md5 >/dev/null 2>&1; then md5 -q; else md5sum | cut -d' ' -f1; fi
}

# hash_pane_into <out-var> <text>: `printf '%s' <text> | hash_pane`, with the
# digest tool chosen once per watcher and no extra cut or function subshell.
if command -v md5 >/dev/null 2>&1; then WATCH_HASH_MD5=1; else WATCH_HASH_MD5=0; fi
hash_pane_into() {  # <out-var> <text>
  local __hpi_hash
  if [ "$WATCH_HASH_MD5" = 1 ]; then
    __hpi_hash=$(printf '%s' "$2" | md5 -q)
  else
    __hpi_hash=$(printf '%s' "$2" | md5sum)
    __hpi_hash=${__hpi_hash%% *}
  fi
  printf -v "$1" '%s' "$__hpi_hash"
}

# watcher_capture_window <window>: watcher_capture of the window's last 40 rows
# through its recorded backend and label.
watcher_capture_window() {  # <window>
  local __wcw_backend __wcw_label
  window_backend_into __wcw_backend "$1"
  window_label_into __wcw_label "$1"
  watcher_capture "$__wcw_backend" "$1" 40 "$__wcw_label"
}

p0_blocker_alarm() {  # <window> <task>
  local win=$1 task=$2 meta statusf last opened now age marker scope reason read_rc=0
  local open key verb until opening surfaced scopes='' detail
  [ -n "$task" ] || return 0
  meta="$STATE/$task.meta"
  [ "$(fm_meta_get "$meta" priority 2>/dev/null || true)" = 0 ] || return 0
  statusf="$STATE/$task.status"
  # Keyed by task, not endpoint: recovery can give the task a new terminal
  # while keeping its status log, and that must not re-alarm a surfaced opening.
  marker="$STATE/.p0-blocker-surfaced-$task"
  if [ ! -e "$statusf" ] && [ ! -L "$statusf" ]; then
    rm -f "$marker"
    return 0
  fi
  # A status log that exists but cannot be read right now proves nothing about
  # its openings, so the marker stays; dropping it would re-alarm them later.
  # The strict read reports a failed stat or span read the same way, instead of
  # an empty open set when no trusted cursor exists.
  if [ ! -f "$statusf" ] || [ ! -r "$statusf" ] || [ -L "$statusf" ]; then
    return 0
  fi
  open=$(status_open_decisions_incremental "$statusf" '' timed-all strict) || read_rc=$?
  case "$read_rc" in
    0) ;;
    3) return 0 ;;
    *) exit 1 ;;
  esac
  surfaced=$(cat "$marker" 2>/dev/null || true)
  fm_watch_now now
  while IFS=$'\t' read -r key verb opened until opening last; do
    [ "$verb" = blocked ] || continue
    scope="$key:$opening"
    case "$surfaced" in
      "$scope"|"$scope"$'\n'*|*$'\n'"$scope"|*$'\n'"$scope"$'\n'*)
        scopes="${scopes:+$scopes
}$scope"
        continue
        ;;
    esac
    case "$opened" in
      ''|unknown|*[!0-9]*) detail='P0 blocker opening timestamp missing or malformed' ;;
      *)
        if [ "$opened" -gt "$now" ]; then
          detail='P0 blocker opening timestamp is in the future'
        else
          age=$((now - opened))
          [ "$age" -ge "$P0_BLOCKER_SECS" ] || continue
          detail="P0 blocker open for ${age}s"
        fi
        ;;
    esac
    [ -n "$last" ] || continue
    reason="stale: $win ($detail: $last)"
    fm_wake_append stale "$win" "$reason" || exit 1
    scopes="${scopes:+$scopes
}$scope"
    P0_BLOCKER_ALARMS="${P0_BLOCKER_ALARMS:+$P0_BLOCKER_ALARMS
}$reason"
  done <<EOF
$open
EOF
  if [ -n "$scopes" ]; then
    { printf '%s' "$scopes" > "$marker.tmp.$$" && mv -f "$marker.tmp.$$" "$marker"; } || {
      rm -f "$marker.tmp.$$"
      echo "error: P0 blocker wakes were queued for $task but their once-only marker could not be written" >&2
      exit 1
    }
  else
    rm -f "$marker"
  fi
}

# window_is_busy: 0 when the semantic busy-state contract (bin/fm-busy-lib.sh)
# reports busy. Idle, unknown, and dead return 1, so a converted
# adapter whose semantic state is missing, malformed, stale, or unverified is
# treated as not-provably-working and surfaces rather than being absorbed.
# <tail40> is the same bounded capture already read for hashing and is passed
# into the contract's harness-scoped rendered-text checks: the Grok/Rovo/AGY
# busy fallbacks and the launch-prompt backstop that keeps a launch pinned at
# its fm-spawn seed from reading as provably working.
# WINDOW_BUSY_VERDICT keeps the full verdict the last call read (for example
# `idle`, or `unknown codex-unverified`), so a caller can say what it saw.
WINDOW_BUSY_VERDICT=
window_is_busy() {  # <window> <tail40>
  local w=$1 tail40=$2 task meta verdict harness=${4:-}
  local backend
  if [ "$#" -ge 3 ]; then task=$3; else window_to_task_into task "$w" "$STATE"; fi
  meta="$STATE/$task.meta"
  if [ -n "$task" ] && [ -f "$meta" ]; then
    verdict=$(fm_busy_classify_meta "$meta" "$task" "$STATE" "$tail40")
  else
    [ -n "$harness" ] || window_harness_into harness "$w"
    window_backend_into backend "$w"
    verdict=$(fm_busy_classify "$backend" "$w" "$harness" \
      "${task:-unknown}" "$STATE" "$tail40")
  fi
  WINDOW_BUSY_VERDICT=$verdict
  case "$verdict" in
    busy\ *) return 0 ;;
    *) return 1 ;;
  esac
}

# The window_* readers below each have an _into form that assigns <out-var>
# instead of printing, so the per-poll window loop forks nothing for them; the
# printing forms are thin wrappers kept for every other caller.

# watch_meta_values_into <out-var> <meta> <key>: what
# `$(grep '^<key>=' <meta> | cut -d= -f2-)` captures, as one newline-joined
# value with trailing newlines stripped as the substitution strips them, so a
# repeated key whose values are all empty reads as empty and takes the caller's
# default.
watch_meta_values_into() {  # <out-var> <meta> <key>
  local __wmv_line __wmv_values='' __wmv_n=0
  {
    while IFS= read -r __wmv_line || [ -n "$__wmv_line" ]; do
      case "$__wmv_line" in
        "$3="*)
          [ "$__wmv_n" -eq 0 ] || __wmv_values+=$'\n'
          __wmv_values+=${__wmv_line#*=}
          __wmv_n=$((__wmv_n + 1))
          ;;
      esac
      __wmv_line=
    done
  } 2>/dev/null < "$2"
  while [[ $__wmv_values == *$'\n' ]]; do __wmv_values=${__wmv_values%$'\n'}; done
  printf -v "$1" '%s' "$__wmv_values"
}

window_kind() {
  local __wk_kind
  window_kind_into __wk_kind "$1"
  echo "$__wk_kind"
}

window_kind_into() {  # <out-var> <window>
  local __wk_meta='' __wk_value=''
  fm_backend_meta_for_window_into __wk_meta "$2" "$STATE" 2>/dev/null || true
  if [ -n "$__wk_meta" ]; then
    watch_meta_values_into __wk_value "$__wk_meta" kind
    printf -v "$1" '%s' "${__wk_value:-ship}"
    return 0
  fi
  printf -v "$1" '%s' unknown
}

# window_backend: the backend recorded in the meta whose window= matches <w>,
# defaulting to tmux (absent backend= means tmux; the P1 compatibility
# contract) when no matching meta carries the field, or none matches at all.
window_backend() {
  local __wb_backend
  window_backend_into __wb_backend "$1"
  echo "$__wb_backend"
}

window_backend_into() {  # <out-var> <window>
  local __wb_meta='' __wb_value=''
  fm_backend_meta_for_window_into __wb_meta "$2" "$STATE" 2>/dev/null || true
  [ -z "$__wb_meta" ] || watch_meta_values_into __wb_value "$__wb_meta" backend
  printf -v "$1" '%s' "${__wb_value:-tmux}"
}

window_harness() {
  local __wh_harness
  window_harness_into __wh_harness "$1"
  [ -z "$__wh_harness" ] || printf '%s\n' "$__wh_harness"
}

window_harness_into() {  # <out-var> <window>
  local __wh_meta='' __wh_value=''
  fm_backend_meta_for_window_into __wh_meta "$2" "$STATE" 2>/dev/null || true
  [ -z "$__wh_meta" ] || watch_meta_values_into __wh_value "$__wh_meta" harness
  printf -v "$1" '%s' "$__wh_value"
}

window_label() {
  local __wl_label
  window_label_into __wl_label "$1"
  [ -n "$__wl_label" ] && printf '%s' "$__wl_label"
}

window_label_into() {  # <out-var> <window>
  local __wl_task=''
  window_to_task_into __wl_task "$2" "$STATE"
  if [ -n "$__wl_task" ]; then printf -v "$1" 'fm-%s' "$__wl_task"; else printf -v "$1" '%s' ''; fi
}

# All per-window marker identities come from this shared owner.
# shellcheck source=bin/fm-watch-key-lib.sh
. "$SCRIPT_DIR/fm-watch-key-lib.sh"

inbox_steer_escalate_unavailable() {  # <window> <task> <record>
  local w=$1 task=$2 rec=$3 reason
  reason="stale: $w (unread firstmate instruction: $rec is unhandled and the worker's agent has exited or its endpoint is missing, so the doorbell was not typed; recover the worker)"
  if [ ! -d "${rec%/*}" ] || [ ! -f "$rec" ]; then
    fm_task_inbox_due_action "$STATE" "$task" >/dev/null || true
    return 0
  fi
  stale_wake_append "$w" "$reason" || exit 1
  if ! fm_task_inbox_record_escalated "$STATE" "$task" "$rec"; then
    echo "error: stale wake was queued for $task but its inbox escalation marker could not be written" >&2
    exit 1
  fi
  wake "$reason"
}

# Automatic bounded recovery for a local secondmate's unacknowledged ladder
# record (the lowest one not yet escalated): bin/fm-task-inbox-lib.sh owns the budget, the age bound and the
# answered proof; this runs the existing lifecycle interrupt under
# FM_WATCH_RECOVER_INTERRUPT_SECS and the ordinary doorbell as the redirect.
# Returns 0 when a recovery ran, 1 when the window is out of scope, 2 when its
# bookkeeping is unwritable, 3 when the budget is spent, 4 when the record is
# younger than the recovery bound (nothing claimed or sent), 5 when the
# claimed interrupt failed or timed out, with its status in
# INBOX_RECOVER_INTERRUPT_RC and no doorbell typed, and 6 when the redirect
# doorbell failed (the ring leaves composer text it does not own in place),
# with its status in INBOX_RECOVER_RING_RC.
INBOX_RECOVER_INTERRUPT_RC=
INBOX_RECOVER_RING_RC=
INBOX_STEER_USAGE_LIMIT_KIND=
inbox_steer_usage_limit() {  # <window>
  local dialog
  INBOX_STEER_USAGE_LIMIT_KIND=
  watcher_capture_window "$1" || return 1
  dialog=$(fm_wd_pane_dialog "$WATCHER_CAPTURE" 2>/dev/null) || dialog=
  if [ "$dialog" = usage-limit ]; then
    INBOX_STEER_USAGE_LIMIT_KIND='pane-text'
    return 0
  fi
  dialog=$(fm_composer_blocking_dialog "$WATCHER_CAPTURE" 2>/dev/null) || dialog=
  if [ "$dialog" = 'Grok weekly-limit choice' ]; then
    INBOX_STEER_USAGE_LIMIT_KIND=grok
    return 0
  fi
  return 1
}

inbox_steer_recover() {  # <window> <task> <record>
  local w=$1 task=$2 rec=$3 meta gen slot rc=0 mode=interrupt ctl_rc=0 ring_rc=0 bound
  meta="$STATE/$task.meta"
  [ "$(window_kind "$w")" = secondmate ] || return 1
  [ -z "$(fm_meta_get "$meta" remote_host 2>/dev/null)" ] || return 1
  if inbox_steer_usage_limit "$w"; then
    return 7
  fi
  gen=$(fm_meta_get "$meta" spawn_gen 2>/dev/null)
  ! fm_task_inbox_recover_spent "$STATE" "$task" "$rec" "$gen" || return 3
  [ "$(fm_path_age "$rec")" -ge "$(fm_task_inbox_recover_after)" ] || return 4
  slot=$(fm_task_inbox_recover_next "$STATE" "$task" "$rec" "$gen") || rc=$?
  case "$rc" in 0) ;; 1) return 3 ;; *) return 2 ;; esac
  if [ "$slot" = 1 ] && fm_task_inbox_record_answered "$STATE" "$task" "$rec"; then
    mode=ring
  else
    # shellcheck source=bin/fm-timeout-lib.sh
    command -v fm_run_timed_fn >/dev/null 2>&1 || . "$SCRIPT_DIR/fm-timeout-lib.sh"
    bound=${FM_WATCH_RECOVER_INTERRUPT_SECS:-30}
    case "$bound" in ''|0|*[!0-9]*) bound=30 ;; esac
    FM_HOME=$FM_HOME fm_run_timed_fn "$bound" "${FM_CONTROL_BIN:-$SCRIPT_DIR/fm-control.sh}" "$task" interrupt \
      >/dev/null 2>&1 || ctl_rc=$?
  fi
  if [ "$ctl_rc" -eq 0 ]; then
    fm_task_inbox_ring "$(window_backend "$w")" "$w" "$rec" "$(window_label "$w")" || ring_rc=$?
  fi
  triage_log "steer-inbox auto-recovery $slot/$FM_TASK_INBOX_RECOVER_MAX: $task ${rec##*/} mode=$mode interrupt_rc=$ctl_rc ring_rc=$ring_rc"
  [ "$ctl_rc" -eq 0 ] || { INBOX_RECOVER_INTERRUPT_RC=$ctl_rc; return 5; }
  [ "$ring_rc" -eq 0 ] || { INBOX_RECOVER_RING_RC=$ring_rc; return 6; }
}

inbox_steer_recovery_action() {  # <window> <task> <recover-rc>
  if [ "$(window_kind "$1")" = secondmate ]; then
    if [ "$3" = 7 ]; then
      if [ "${INBOX_STEER_USAGE_LIMIT_KIND:-}" = grok ]; then
        printf 'do not interrupt this usage-limit session; run bin/fm-quota-reroute.sh suggest, then bin/fm-control.sh %s relaunch --harness with the named pick' "$2"
      else
        printf 'do not interrupt this usage-limit session; queue until reset. Relaunch closes only a verified Grok weekly-limit composer'
      fi
      return 0
    fi
    if [ "$3" = 3 ]; then
      printf 'automatic recovery already interrupted and redirected it %s times without an acknowledgement; ' "$FM_TASK_INBOX_RECOVER_MAX"
    fi
    printf 'with FM_HOME set to this firstmate home, interrupt the secondmate now with bin/fm-control.sh %s interrupt, then redirect it with bin/fm-send.sh %s to drain its inbox and dispatch independent work; do not wait for its other crews' "$2" "$2"
  else
    printf 'inspect the worker'
  fi
}

# dismiss_pane_feedback_dialog: when an idle supervised pane shows a known
# feedback or bug-report dialog for its harness, claim and dismiss it via the
# shared helper (bin/fm-control-lib.sh) and log the outcome.
# Returns 0 when the dialog is gone, 1 when this call does not dismiss (no
# matching dialog, or no screen or harness), and 2 when the dialog may still
# be up, so a caller must not type.
dismiss_pane_feedback_dialog() {  # <window> <screen>
  local w=$1 screen=${2-} backend harness label rc=0
  [ -n "$screen" ] || return 1
  window_harness_into harness "$w"
  [ -n "$harness" ] || return 1
  window_backend_into backend "$w"
  window_label_into label "$w"
  fm_control_dismiss_feedback_dialog "$STATE" "$backend" "$w" "$harness" "$screen" "$label" 0.2 || rc=$?
  case "$rc" in
    0)
      triage_log "auto-dismissed feedback dialog ($FM_CONTROL_FEEDBACK_DIALOG_ID key=$FM_CONTROL_FEEDBACK_DISMISS_KEY): $w"
      return 0
      ;;
    1)
      return 1
      ;;
    4)
      triage_log "feedback dialog still showing after dismiss ($FM_CONTROL_FEEDBACK_DIALOG_ID key=$FM_CONTROL_FEEDBACK_DISMISS_KEY): $w"
      return 2
      ;;
    5)
      triage_log "feedback dialog needs $FM_CONTROL_FEEDBACK_DISMISS_KEY, which the $backend backend cannot deliver to $harness; no key pressed: $w"
      return 2
      ;;
    *)
      return 2
      ;;
  esac
}

# inbox_steer_busy: the steering-inbox delivery guard. Every backend keeps the
# recorded task's busy verdict (window_is_busy). T3 Code alone also treats its
# native uncertainty as busy (fm_busy_is_busy), so a doorbell waits for proven
# idle; pane staleness elsewhere still needs busy proof.
inbox_steer_busy() {  # <window> <backend> <task> <tail40>
  local w=$1 backend=$2 task=$3 tail40=$4
  if [ "$backend" = t3code ]; then
    fm_busy_is_busy t3code "$w" "$(window_harness "$w")" "$task" "$STATE" "$tail40"
  else
    window_is_busy "$w" "$tail40"
  fi
}

# Steering-inbox loss detection, one cheap check per recorded window per poll.
# bin/fm-task-inbox-lib.sh owns delivery, busy-deferral, retry, and escalation policy.
# Endpoint and busy checks precede delivery so recovery never types into a busy,
# dead, or missing worker; the ring helper protects pending composer text.
# A known feedback or bug-report dialog for the recorded harness is dismissed
# first, and the doorbell is withheld unless that call reports the dialog gone
# or not shown.
# Normal retries keep the watcher blocking rather than waking firstmate.
# Runs for secondmates too: their pane-staleness exemption is about quiet panes
# being healthy, while an unacknowledged instruction can still be a stuck steer.
inbox_steer_check() {  # <window> <task>
  local w=$1 task=$2 action verb rec count tail40 reason='' ring_rc backend agent_state recover_rc=1 stuck_busy=0 age dismiss_rc=0
  local inbox_kind inbox_harness
  # shellcheck source=bin/fm-timeout-lib.sh
  command -v fm_run_timed >/dev/null 2>&1 || . "$SCRIPT_DIR/fm-timeout-lib.sh"
  # shellcheck disable=SC2016 # The inner shell expands its own arguments.
  [ ! -s "$STATE/$task.inbox/.receipt-open" ] ||
    fm_run_timed "$WATCH_HELPER_BUDGET" env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
      bash -c '. "$1/fm-classify-lib.sh" && . "$1/fm-task-inbox-lib.sh" && fm_task_inbox_receipts_sync "$2" "$3"' \
      _ "$SCRIPT_DIR" "$STATE" "$task" 2>/dev/null || true
  fm_meta_get_into inbox_kind "$STATE/$task.meta" kind
  if [ "$inbox_kind" = secondmate ]; then
    fm_meta_get_into inbox_harness "$STATE/$task.meta" harness
    [ "$inbox_harness" != droid ] || return 0
  fi
  fm_task_inbox_due_action_into action "$STATE" "$task" || return 0
  verb=${action%% *}
  [ "$verb" != quiet ] || return 0
  if [ "$verb" = retry ] && [ -n "$(status_own_open_decisions "$STATE/$task.status")" ]; then
    return 0
  fi
  rec=${action#* }
  count=
  case "$verb" in
    escalate)
      count=${rec##* }
      rec=${rec% *}
      ;;
    escalate-age)
      age=${rec##* }
      rec=${rec% *}
      if [ ! -f "$rec" ]; then
        fm_task_inbox_due_action "$STATE" "$task" >/dev/null || true
        return 0
      fi
      reason="stale: $w (unread firstmate instruction: $rec is unhandled after ${age}s; reported without another interrupt)"
      stale_wake_append "$w" "$reason" || exit 1
      if ! fm_task_inbox_record_age_escalated "$STATE" "$task" "$rec"; then
        echo "error: stale wake was queued for $task but its inbox age-escalation marker could not be written" >&2
        exit 1
      fi
      wake "$reason"
      return 0
      ;;
  esac
  window_backend_into backend "$w"
  agent_state=$(fm_backend_agent_state "$backend" "$w" 2>/dev/null || true)
  case "$agent_state" in
    dead|missing)
      if [ "$verb" = retry ]; then
        fm_task_inbox_clear_retry "$STATE" "$task" "$rec" || true
      else
        inbox_steer_escalate_unavailable "$w" "$task" "$rec"
      fi
      return 0
      ;;
  esac
  watcher_capture "$backend" "$w" 40 "$(window_label "$w")" || WATCHER_CAPTURE=
  tail40=$WATCHER_CAPTURE
  if inbox_steer_busy "$w" "$backend" "$task" "$tail40"; then
    [ "$verb" != retry ] || return 0
    if ! count=$(fm_task_inbox_record_busy "$STATE" "$task" "$rec"); then
      [ -f "$rec" ] || return 0
      reason="stale: $w (steering-inbox busy bookkeeping unwritable: ${rec%/*}/.busy-state cannot be written while $rec stays unhandled; inspect the inbox directory)"
    elif [ "$count" -ge "$(fm_task_inbox_busy_max)" ]; then
      stuck_busy=1
    else
      return 0
    fi
    verb=escalate
  elif [ "$verb" != retry ] && ! fm_task_inbox_clear_busy "$STATE" "$task"; then
    reason="stale: $w (steering-inbox busy bookkeeping unwritable: ${rec%/*}/.busy-state cannot be reset after a non-busy check; inspect the inbox directory)"
    verb=escalate
  else
    dismiss_pane_feedback_dialog "$w" "$tail40" || dismiss_rc=$?
    case "$dismiss_rc" in
      0) sleep 0.2 ;;
      1) ;;
      *) return 0 ;;
    esac
  fi
  case "$verb" in
    ring)
      ring_rc=0
      FM_COMPOSER_HARNESS=$(window_harness "$w") \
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
          stale_wake_append "$w" "$reason" || exit 1
          wake "$reason"
        fi
      fi
      triage_log "steer-inbox delivery attempt: $task ${rec##*/} result=$ring_rc"
      ;;
    retry)
      ring_rc=0
      FM_COMPOSER_HARNESS=$(window_harness "$w") \
        fm_task_inbox_ring "$backend" "$w" "$rec" "$(window_label "$w")" || ring_rc=$?
      if ! fm_task_inbox_clear_retry "$STATE" "$task" "$rec" && [ -f "$rec" ]; then
        reason="stale: $w (steering-inbox retry mark unremovable: ${rec%/*}/.retry-ring cannot be removed, so $rec would ring on every poll - inspect the inbox directory)"
        stale_wake_append "$w" "$reason" || exit 1
        wake "$reason"
      fi
      triage_log "steer-inbox retry ring: $task ${rec##*/} result=$ring_rc"
      ;;
    escalate)
      if [ -z "$reason" ]; then
        recover_rc=0
        inbox_steer_recover "$w" "$task" "$rec" || recover_rc=$?
        case "$recover_rc" in
          0|4) return 0 ;;
          2) reason="stale: $w (steering-inbox recovery bookkeeping unwritable: ${rec%/*}/.ring-state, .busy-state or .recover-state cannot be written while $rec stays unhandled; no recovery slot was spent and no interrupt was sent - inspect the inbox directory)" ;;
          5) reason="stale: $w (steering-inbox recovery interrupt failed: bin/fm-control.sh $task interrupt exited $INBOX_RECOVER_INTERRUPT_RC while $rec stays unhandled, so no doorbell was typed; $(inbox_steer_recovery_action "$w" "$task" "$recover_rc"))" ;;
          6) reason="stale: $w (steering-inbox recovery doorbell failed: the redirect doorbell exited $INBOX_RECOVER_RING_RC, so $rec stays unhandled and was not redirected, and any composer text was left in place; $(inbox_steer_recovery_action "$w" "$task" "$recover_rc"))" ;;
          7) reason="stale: $w (usage-limit: $rec stays unhandled; $(inbox_steer_recovery_action "$w" "$task" "$recover_rc"))" ;;
        esac
      fi
      if [ -z "$reason" ] && [ "$stuck_busy" -eq 1 ]; then
        reason="stale: $w (unread firstmate instruction: stuck-busy after $count consecutive busy-deferred due doorbells; $rec stays unhandled and no doorbell was typed; $(inbox_steer_recovery_action "$w" "$task" "$recover_rc"))"
      fi
      # Name the pane state actually read: "idle" only for an idle verdict, so
      # a harness whose busy state cannot be read is never reported idle.
      case "$WINDOW_BUSY_VERDICT" in
        unknown*) reason=${reason:-"stale: $w (unread firstmate instruction: $rec still unhandled after $count doorbell delivery attempts while its pane state is unknown (${WINDOW_BUSY_VERDICT#unknown }); $(inbox_steer_recovery_action "$w" "$task" "$recover_rc"))"} ;;
        *) reason=${reason:-"stale: $w (unread firstmate instruction: $rec still unhandled after $count doorbell delivery attempts with an idle pane; $(inbox_steer_recovery_action "$w" "$task" "$recover_rc"))"} ;;
      esac
      if [ ! -d "${rec%/*}" ] || [ ! -f "$rec" ]; then
        fm_task_inbox_due_action "$STATE" "$task" >/dev/null || true
        return 0
      fi
      stale_wake_append "$w" "$reason" || exit 1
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
# recorded on the previous poll; fm-watch-key-lib.sh owns its marker identity.
# Absorbing here DEFERS a wake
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
# .stale- classification and wedge episode are cleared because churn begins a new
# quiet interval; retaining either would make the new interval inherit the prior
# one. The episode release goes through wedge_episode_end, so a cap that episode
# fired goes with the rest of its bookkeeping. Reached only for a non-afk,
# no-captain-verb signal, so it never runs on the ordinary per-wake path.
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
      *.turn-ended) task=${base%".turn-ended"}; kind="turn-ended" ;;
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
    [ -n "$w" ] && window_key_into key "$w"
    label="fm-$rec_task"
    snapshot_tasks+=("$rec_task")
    snapshot_kinds+=("$kind")
    snapshot_windows+=("$w")
    snapshot_keys+=("$key")
    snapshot_backends+=("$backend")
    snapshot_labels+=("$label")
  done
  # These linear lookups deliberately support stock macOS Bash 3.2.57, enforced
  # by macos-stock-bash when that job is restored, and this repository uses no
  # associative arrays in bin/ or tests/. A batch is normally one to three
  # tasks and captures dominate its cost. Indexed lookup is the upgrade path
  # if coalesced batches grow large.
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
    watcher_capture "$backend" "$w" 40 "$label" || return 1
    now=$WATCHER_CAPTURE
    [ -n "$now" ] || return 1
    [ "$(printf '%s' "$now" | hash_pane)" != "$prev" ] || return 1
    churned_keys+=("$key")
  done
  # Enforce the deferral bound BEFORE any .stale- state is touched, so a wake that
  # surfaces here leaves the staleness backbone's own classification alone.
  now_s=$(fm_watch_now)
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
    if ! rm -f "$STATE/.stale-$key" || ! wedge_episode_end "$key"; then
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
    fm_backend_target_of_meta_into w "$meta"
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
secondmate_oldest_queue_row() {  # <queue-path>
  local queue=$1
  [ -f "$queue" ] && [ ! -L "$queue" ] || return 0
  awk -F '\t' '
    function declared_external_pause(kind, payload) {
      return kind == "stale" \
        && payload ~ /^stale: .*\(paused [0-9]+s, awaiting external - declared (pause,|paused\))/
    }
    NF >= 5 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ \
      && !declared_external_pause($3, $5) {
      if (!found || $2 < seq) {
        found = 1
        seq = $2
        row = $0
      }
    }
    END { if (found) print row }
  ' "$queue" 2>/dev/null || true
}

# 0 iff <task> is demonstrably inside an active turn, through the watcher's own
# busy-state knowledge: an exact busy verdict from the semantic contract, bounded
# by the same BUSY_TURN_MAX_SECS that stops a busy pane from proving liveness
# forever. A mate mid-turn has not stopped draining its queue - it simply drains
# between turns - so this gate, not the elapsed interval, is what separates a
# healthy mate from a frozen wake loop. The bound is measured on <idle>, how long
# the queue's drain position has not moved, because a mate's turns end in its own
# home and this home holds no completed-turn evidence to age them by
# (busy_turn_over_age, whose spawn-record fallback would age every mate from its
# launch). Any absence of proof (no window, a failed capture, an idle or unknown
# verdict, a queue frozen past the bound) is NOT an active turn, so a frozen
# queue still escalates.
secondmate_in_active_turn() {  # <window> <idle>
  local w=$1 idle=$2 tail40
  [ -n "$w" ] || return 1
  [ "$idle" -lt "$BUSY_TURN_MAX_SECS" ] || return 1
  watcher_capture_window "$w" || return 1
  tail40=$WATCHER_CAPTURE
  window_is_busy "$w" "$tail40"
}

# Set SECONDMATE_BUSY_CLASS to the first token of the semantic busy
# classification for <window>: busy, idle, unknown, or dead. Capture failure and
# a missing window are unknown, never idle. Empty inbox and a fresh watcher
# beacon are not consulted. Call it directly, never in $(...), so its pane
# capture runs in the watcher's own shell.
SECONDMATE_BUSY_CLASS=
secondmate_busy_class() {  # <window>
  local w=$1 task meta tail40 verdict
  SECONDMATE_BUSY_CLASS=unknown
  window_to_task_into task "$w" "$STATE"
  meta="$STATE/$task.meta"
  if [ -z "$w" ] || [ -z "$task" ] || [ ! -f "$meta" ]; then
    return 0
  fi
  watcher_capture_window "$w" || return 0
  tail40=$WATCHER_CAPTURE
  verdict=$(fm_busy_classify_meta "$meta" "$task" "$STATE" "$tail40")
  SECONDMATE_BUSY_CLASS=${verdict%% *}
}

# 0 iff a child ring is authorized: exact idle, a live agent, and a composer
# that is not proven pending. Busy, unknown, dead, missing, and pending
# composer all refuse, so a Kimi or Claude pane without an exact idle
# verdict is never typed into.
secondmate_idle_ring_safe() {  # <window>
  local w=$1 backend agent_state cstate
  [ -n "$w" ] || return 1
  secondmate_busy_class "$w"
  [ "$SECONDMATE_BUSY_CLASS" = idle ] || return 1
  window_backend_into backend "$w"
  agent_state=$(fm_backend_agent_state "$backend" "$w" 2>/dev/null || true)
  [ "$agent_state" = alive ] || return 1
  cstate=$(fm_backend_composer_state "$backend" "$w" "$(window_label "$w")" 2>/dev/null) || cstate=unknown
  [ "$cstate" != pending ] || return 1
  return 0
}

# Write one fire-and-forget drain steer and ring the child's doorbell. The
# steer carries the same from-firstmate fire-and-forget carrier fm-send uses
# for a secondmate (marker, then delivery=<16-hex-id>, then the text), so the
# mate reads it as a parent request that expects no reply, never as captain
# intervention. The worker's ordinary wake-handling turn drains its own home's
# wake queue; this parent never rewrites that foreign queue. 0 iff the ring
# call returned 0.
secondmate_ring_to_drain() {  # <task> <window>
  local task=$1 w=$2 rec backend delivery_id
  window_backend_into backend "$w"
  delivery_id=$(LC_ALL=C od -An -v -tx1 -N 8 /dev/urandom 2>/dev/null | tr -d ' \n') || return 1
  case "$delivery_id" in ''|*[!0-9a-f]*) return 1 ;; esac
  [ "${#delivery_id}" -eq 16 ] || return 1
  rec=$(fm_task_inbox_write "$STATE" "$task" \
    "${FM_FROMFIRST_MARK}delivery=${delivery_id} Drain pending rows in this home's wake queue, then resume idle supervision." \
    fire-and-forget) || return 1
  fm_task_inbox_ring "$backend" "$w" "$rec" "$(window_label "$w")"
}

# Mirror one original parent inbox record into the child queue while holding its
# normal publication lock. Read and acknowledge the mail through the original
# inbox, then acknowledge its wake with the normal drain cutoff.
droid_secondmate_parent_ingress() { # <child-state> <original-record>
  local STATE=$1 record=$2 key FM_WAKE_QUEUE="$1/.wake-queue" FM_WAKE_QUEUE_LOCK="$1/.wake-queue.lock" status=0
  [ -f "$record" ] && [ ! -L "$record" ] || return 0
  [ "$(sed -n '1p' "$record")" = schema=fm-task-inbox.v1 ] || return 0
  key="parent-mail:${record##*/}"
  [ ! -L "$FM_WAKE_QUEUE" ] && [ ! -L "$STATE/.wake-queue.seq" ] && [ ! -L "$STATE/.watcher-down" ] || return 1
  fm_lock_try_acquire "$FM_WAKE_QUEUE_LOCK" || return 0
  if [ -f "$record" ] && [ ! -L "$record" ] &&
    ! fm_wake_queued_carries_locked check "$key" 'check: parent mail '; then
    fm_wake_append_locked check "$key" "check: parent mail ${record##*/} is waiting in the bound steering inbox" || status=$?
  fi
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  return "$status"
}

# bin/fm-droid-supervision.sh owns the process identity and hook acknowledgement
# shared with launch publication. A failed read keeps wakes pending.
droid_secondmate_process_identity() { # <pty-id>
  fm_droid_process_identity "$1"
}

droid_secondmate_hook_ack() { # <task> <busy-generation>
  fm_droid_hook_ack "$STATE" "$1" "$2"
}

# One supervisor-owned watcher per enrolled Droid home. The mate never arms
# its own watcher; this parent keeps the home's watcher running in managed
# hold, so it stays alive across queued wakes and child crew events keep
# reaching the child's durable queue while the mate is busy. The parent's
# own ring is the only delivery. The child's watcher lock keeps it single-owner.
droid_secondmate_child_watch_ensure() { # <home>
  local home=$1 pid
  [ -d "$home/state" ] && [ ! -L "$home/state" ] || return 0
  pid=$(cat "$home/state/.watch.lock/pid" 2>/dev/null || true)
  case "$pid" in ''|*[!0-9]*) ;; *) kill -0 "$pid" 2>/dev/null && return 0 ;; esac
  ( cd "$home" && env -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE FM_HOME="$home" FM_ROOT_OVERRIDE="$FM_ROOT" \
      FM_WATCH_MANAGED_HOLD=1 nohup setsid "$SCRIPT_DIR/fm-watch.sh" --managed-hold \
      >>"$home/state/.droid-child-watch.log" 2>&1 </dev/null & ) || true
}

# Read-only readiness check used before the already fenced watcher sends.
# A current hook record is necessary even when Orca has an owned live terminal.
droid_secondmate_delivery_ready() { # <task> <target> <home> <incarnation> <process-identity> <busy-generation>
  local task=$1 target=$2 home=$3 incarnation=$4 expected_process=$5 busy_gen=$6
  local ack facts read_status connected host pty wt writable observed process
  [ -n "$incarnation" ] && [ -n "$expected_process" ] || return 1
  ack=$(droid_secondmate_hook_ack "$task" "$busy_gen") || return 1
  fm_backend_source orca || return 1
  facts=$(fm_run_timed_fn 5 fm_backend_orca_terminal_facts "$target" incarnation) || return 1
  IFS=$'\037' read -r read_status connected _ host pty wt writable observed <<< "$facts"
  [ "$read_status" = ok ] && [ "$connected" = true ] && [ "$writable" = true ] &&
    [ "$host" = local ] && [ -n "$pty" ] && [ "$wt" = "$home" ] && [ "$observed" = "$incarnation" ] || return 1
  process=$(fm_run_timed_fn 5 droid_secondmate_process_identity "$pty") || return 1
  [ "$process" = "$expected_process" ] &&
    [ "$(fm_run_timed_fn 5 fm_backend_composer_state orca "$target" "fm-$task")" = empty ] &&
    [ "$(fm_run_timed_fn 5 fm_backend_orca_terminal_facts "$target" incarnation)" = "$facts" ] &&
    [ "$(fm_run_timed_fn 5 droid_secondmate_process_identity "$pty")" = "$process" ] &&
    [ "$(fm_busy_current_gen "$STATE" "$task")" = "$busy_gen" ] || return 1
  [ "$(droid_secondmate_hook_ack "$task" "$busy_gen")" = "$ack" ]
}

# Print the enrolled home of a local Droid secondmate on Orca, read-only.
# The home must be canonical, outside this home, recorded as the worktree,
# and bound back to this home's steering inbox for the task.
droid_secondmate_enrolled_home() { # <task>
  local task=$1 meta="$STATE/$1.meta" home parent inbox
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 1
  [ "$(fm_meta_get "$meta" backend)" = orca ] && [ "$(fm_meta_get "$meta" kind)" = secondmate ] &&
    [ "$(fm_meta_get "$meta" harness)" = droid ] && [ -z "$(fm_meta_get "$meta" remote_host)" ] || return 1
  home=$(fm_backend_meta_exact_value "$meta" home) || return 1
  parent=$(cd -P -- "$FM_HOME" 2>/dev/null && pwd -P) || return 1
  case "$home/" in "$parent/"*) return 1 ;; esac
  case "$parent/" in "$home/"*) return 1 ;; esac
  [ "$home" = "$(cd -P -- "$home" 2>/dev/null && pwd -P)" ] &&
    [ "$home" = "$(fm_backend_meta_exact_value "$meta" worktree)" ] &&
    [ -d "$home/state" ] && [ ! -L "$home/state" ] || return 1
  # shellcheck source=bin/fm-primary-scope-lib.sh
  . "$SCRIPT_DIR/fm-primary-scope-lib.sh"
  inbox=$(fm_secondmate_home_inbox "$home") || return 1
  [ "$inbox" = "$STATE/$task.inbox" ] && [ ! -L "$inbox" ] || return 1
  printf '%s\n' "$home"
}

# The ring checks for an enrolled Droid home, shared by the lock-free pre-check
# and the locked re-check. Sets target, row, marker and proof in the caller.
droid_secondmate_ring_ready() { # <task> <home>
  local task=$1 home=$2 meta="$STATE/$1.meta" epoch seq generation busy_gen incarnation expected_process
  fm_backend_validate_task_endpoint "$meta" "$task" || return 1
  [ "$FM_BACKEND_VALIDATED_BACKEND" = orca ] || return 1
  target=$FM_BACKEND_VALIDATED_TARGET
  [ "$(droid_secondmate_enrolled_home "$task")" = "$home" ] || return 1
  row=$(secondmate_oldest_queue_row "$home/state/.wake-queue")
  [ -n "$row" ] || return 1
  IFS=$'\t' read -r epoch seq _ <<< "$row"
  generation=$(fm_backend_meta_exact_value "$meta" spawn_gen) || return 1
  busy_gen=$(fm_backend_meta_exact_value "$meta" busy_gen) || return 1
  # A later qualified launch must publish these only after binding its hooks.
  incarnation=$(fm_backend_meta_exact_value "$meta" orca_wake_incarnation) || return 1
  expected_process=$(fm_backend_meta_exact_value "$meta" orca_wake_process) || return 1
  fm_busy_token_valid "$generation" && fm_busy_token_valid "$busy_gen" || return 1
  marker="$STATE/.droid-wake-ring-$task"
  [ ! -L "$marker" ] && { [ ! -e "$marker" ] || [ -f "$marker" ]; } || return 1
  proof="$generation $busy_gen $epoch-$seq"
  [ "$(cat "$marker" 2>/dev/null)" != "$proof" ] || return 1
  droid_secondmate_delivery_ready "$task" "$target" "$home" "$incarnation" "$expected_process" "$busy_gen"
}

# Parent watcher owns ring attempts for an enrolled Droid home. Intake runs
# first and takes no lifecycle lock: it keeps the home's watcher running and
# mirrors parent mail into the home's queue, so events that arrive during a
# launch or relaunch are queued rather than delayed. The ring checks then run
# once without locks, so an undeliverable row never holds a lifecycle lock
# across its slow terminal reads, and again under the same control and
# metadata locks used by lifecycle operations, which fence the actual ring
# against replacement and teardown. This is a polling transport, so a failed or
# interrupted ring leaves the queue untouched and a replacement may ring the
# same row again.
droid_secondmate_wake_tick() ( # <task> <watcher-pid>
  local task=$1 delivery_owner_pid=$2 meta="$STATE/$1.meta" control="$STATE/.control-$1.lock"
  local meta_lock home inbox rec row marker proof target verdict tmp
  [ "$(cat "$STATE/.watch.lock/pid" 2>/dev/null)" = "$delivery_owner_pid" ] || return 0
  fm_watcher_lock_matches_pid "$STATE" "$WATCH_PATH" "$delivery_owner_pid" "$FM_HOME" || return 0
  home=$(droid_secondmate_enrolled_home "$task") || return 0
  inbox="$STATE/$task.inbox"
  droid_secondmate_child_watch_ensure "$home"
  rec=$(fm_task_inbox_records_in "$inbox" | sed -n '1p')
  [ -z "$rec" ] || droid_secondmate_parent_ingress "$home/state" "$inbox/$rec" || return 1
  droid_secondmate_ring_ready "$task" "$home" || return 0
  fm_lock_try_acquire "$control" || return 0
  meta_lock=
  trap '[ -z "$meta_lock" ] || fm_lock_release "$meta_lock"; fm_lock_release "$control"' EXIT
  meta_lock=$(fm_meta_lock_path "$meta") || return 1
  fm_lock_try_acquire "$meta_lock" || return 0
  droid_secondmate_ring_ready "$task" "$home" || return 0
  [ "$(cat "$STATE/.watch.lock/pid" 2>/dev/null)" = "$delivery_owner_pid" ] &&
    fm_watcher_lock_matches_pid "$STATE" "$WATCH_PATH" "$delivery_owner_pid" "$FM_HOME" || return 0
  [ "$(secondmate_oldest_queue_row "$home/state/.wake-queue")" = "$row" ] || return 0
  verdict=$(fm_run_timed_fn 20 fm_backend_send_text_submit orca "$target" \
    ': Firstmate wake waiting: run bin/fm-wake-drain.sh, handle the wake and any referenced unread steering record, file the handled steering record, then acknowledge the wake.' \
    2 0.4 0.3 "fm-$task") || return 0
  [ "$verdict" = empty ] || return 0
  tmp=$(mktemp "$STATE/.droid-wake-ring.XXXXXX") || return 1
  if ! printf '%s\n' "$proof" > "$tmp" || ! _fm_atomic_replace "$tmp" "$marker"; then
    rm -f -- "$tmp"
    return 1
  fi
)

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
# A mate whose busy class is exactly idle, whose agent is alive, and whose
# composer is not pending is rung once so its own home can drain, and the
# parent notification is withheld until that same row stays frozen for another
# stall interval. Unknown, busy-over-bound, and ring-unsafe panes keep the
# parent alarm. Empty inbox and a fresh child beacon are not idle proof.
# Receipts close the append-before-marker crash window without changing the
# foreign queue.
secondmate_wake_stall_tick() {
  local now=$(( $(fm_watch_now) )) threshold=$SECONDMATE_WAKE_STALL_SECS
  local meta task kind remote_host home queue row epoch seq row_key marker progress_marker ring_marker progress observed_at observed_key
  local receipt receipt_dir notify_key queued idle reason episode_alerted already_rung w watcher_pid droid
  fm_current_pid watcher_pid || return 1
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
    droid=0
    if [ "$(fm_meta_get "$meta" harness)" = droid ]; then
      droid=1
      droid_secondmate_wake_tick "$task" "$watcher_pid" ||
        echo "watcher: Droid secondmate $task wake tick failed" >&2
    fi
    home=$(fm_meta_get "$meta" home)
    [ -n "$home" ] || continue
    [ -f "$home/.fm-secondmate-home" ] && [ ! -L "$home/.fm-secondmate-home" ] || continue
    [ "$(cat "$home/.fm-secondmate-home" 2>/dev/null || true)" = "$task" ] || continue
    queue="$home/state/.wake-queue"
    row=$(secondmate_oldest_queue_row "$queue")
    marker="$STATE/.secondmate-wake-stall-$task"
    progress_marker="$STATE/.secondmate-wake-progress-$task"
    ring_marker="$STATE/.secondmate-wake-ring-$task"
    receipt_dir="$STATE/.secondmate-wake-stall-receipts/$task"
    if [ -z "$row" ]; then
      rm -f "$marker" "$progress_marker" "$ring_marker"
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
      rm -f "$ring_marker" || return 1
      continue
    fi
    [ "$episode_alerted" -eq 0 ] || continue
    idle=$((now - observed_at))
    [ "$idle" -ge "$threshold" ] || continue
    w=$(fm_backend_target_of_meta "$meta")
    ! secondmate_in_active_turn "$w" "$idle" || continue
    already_rung=0
    if [ -e "$ring_marker" ] || [ -L "$ring_marker" ]; then
      [ -f "$ring_marker" ] && [ ! -L "$ring_marker" ] || return 1
      [ "$(cat "$ring_marker" 2>/dev/null || true)" = "$row_key" ] && already_rung=1
    fi
    if [ "$droid" -eq 0 ] && [ "$already_rung" -eq 0 ] && secondmate_idle_ring_safe "$w"; then
      if secondmate_ring_to_drain "$task" "$w"; then
        fm_wake_secondmate_ring_marker_write "$task" "$row_key" || return 1
        fm_wake_secondmate_progress_marker_write "$task" "$now" "$row_key" || return 1
        continue
      fi
    fi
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

# The ordinary-supervision half of the secondmate liveness guarantee, paired
# with bin/fm-bootstrap.sh's session-start sweep over the shared library in
# bin/fm-secondmate-liveness-lib.sh (which owns the state contract, the remote
# probe rules, the kill ordering, and the guarded relaunch). On a bounded
# cadence each registered mate's recorded endpoint is probed once; only a
# recovery-grade `dead` or `missing` verdict relaunches, every relaunch
# (success or failure) becomes exactly one durable `check` wake row, and every
# other verdict lands only in the triage log. The tick finishes every mate's
# bounded recovery before it wakes once on the first outcome; the drain
# surfaces every queued row. A mate that keeps
# dying is parked after SECONDMATE_LIVENESS_MAX_ATTEMPTS ledgered attempts
# inside SECONDMATE_LIVENESS_WINDOW_SECS: the bound marker wakes once, further
# probes stay silent, and a later live probe ledgers a `rearmed` row and clears
# the marker so a manually recovered mate rejoins the guarantee with a full
# budget. The per-mate liveness lock serializes this tick against a concurrent
# session-start sweep, so neither side can kill or re-probe an endpoint the
# other is mid-relaunch on.
secondmate_liveness_tick() {
  local tick_marker="$STATE/.secondmate-liveness-tick"
  age_at_least "$tick_marker" "$SECONDMATE_LIVENESS_SECS" || return 0
  touch "$tick_marker" || return 1
  local now=$(( $(fm_watch_now) )) meta id kind
  local bound_marker attempts notify_key reason queued err first_reason='' failed=0
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    kind=$(fm_meta_get "$meta" kind 2>/dev/null || true)
    [ "$kind" = secondmate ] || continue
    id=${meta##*/}
    id=${id%.meta}
    case "$id" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
    fm_secondmate_liveness_lock "$id" || continue
    fm_secondmate_liveness_probe "$meta" "$id" poll
    bound_marker="$STATE/.secondmate-relaunch-bound-$id"
    reason='' notify_key='' err=''
    case "$FM_SM_LIVE_STATUS" in
      relaunchable)
        if [ -e "$bound_marker" ] || [ -L "$bound_marker" ]; then
          :
        elif ! attempts=$(fm_secondmate_liveness_recent_attempts "$id" "$SECONDMATE_LIVENESS_WINDOW_SECS"); then
          err="relaunch ledger is unreadable; endpoint left $FM_SM_LIVE_STATE"
        elif [ "$attempts" -ge "$SECONDMATE_LIVENESS_MAX_ATTEMPTS" ]; then
          if printf '%s\t%s\n' "$now" "$FM_SM_LIVE_STATE" > "$bound_marker"; then
            reason="check: secondmate $id auto-relaunch paused after $SECONDMATE_LIVENESS_MAX_ATTEMPTS attempts in ${SECONDMATE_LIVENESS_WINDOW_SECS}s; endpoint still $FM_SM_LIVE_STATE - relaunch it manually or retire the route"
            notify_key="secondmate-relaunch-bound-$id"
          else
            err="relaunch park marker could not be written; endpoint left $FM_SM_LIVE_STATE"
          fi
        elif fm_secondmate_liveness_relaunch "$meta" "$id" "$SECONDMATE_LIVENESS_TIMEOUT"; then
          reason="check: secondmate $id auto-relaunched after $FM_SM_LIVE_CAUSE ($FM_SM_LIVE_WHERE)"
          notify_key="secondmate-relaunch-$id-$now"
        elif [ "$FM_SM_LIVE_STATUS" = skipped ]; then
          err=$FM_SM_LIVE_REASON
        elif [ "$FM_SM_LIVE_STATUS" = deferred ]; then
          triage_log "secondmate $id liveness: relaunch deferred: $FM_SM_LIVE_REASON"
        else
          reason="check: secondmate $id auto-relaunch failed after $FM_SM_LIVE_CAUSE: $(fm_sm_live_first_line "$FM_SM_LIVE_OUT")"
          notify_key="secondmate-relaunch-failed-$id-$now"
        fi
        ;;
      alive)
        if [ -e "$bound_marker" ] || [ -L "$bound_marker" ]; then
          if ! fm_secondmate_liveness_ledger_add "$id" rearmed; then
            err="relaunch ledger is unwritable; auto-relaunch stays paused"
          elif ! rm -f "$bound_marker"; then
            err="relaunch park marker could not be cleared; auto-relaunch stays paused"
          else
            triage_log "secondmate $id live again; auto-relaunch pause cleared"
          fi
        fi
        ;;
      skipped)
        triage_log "secondmate $id liveness: $FM_SM_LIVE_REASON"
        ;;
    esac
    if [ -n "$reason" ]; then
      queued=$(fm_wake_queued_keys check)
      if printf '%s\n' "$queued" | grep -Fx "$notify_key" >/dev/null 2>&1 \
        || fm_wake_append check "$notify_key" "$reason"; then
        [ -n "$first_reason" ] || first_reason=$reason
      else
        err="check wake row could not be queued: $reason"
      fi
    fi
    fm_secondmate_liveness_unlock "$id"
    if [ -n "$err" ]; then
      echo "watcher: secondmate $id liveness: $err" >&2
      triage_log "secondmate $id liveness error: $err" || true
      failed=1
    fi
  done
  [ -z "$first_reason" ] || wake "$first_reason"
  [ "$failed" -eq 0 ]
}

# Consecutive wedge-escalation count for a window past FM_WEDGE_DEMAND_INSPECT_COUNT
# (default 3): a pane that keeps re-wedging on the SAME stale hash - each
# escalation gets absorbed again as "still working" one poll later, since the
# hash never changes - can otherwise repeat forever with no signal that this is
# no longer a one-off. At the threshold, wedge_timer_check appends a
# "demand-deep-inspection" marker to the wake payload so the wake reason itself
# (not just repetition the supervisor has to notice on its own) forces a closer
# look instead of another routine supervision resume. Reset wherever a window's
# pane/hash state resets to genuinely active (see the two rm-on-reset call sites
# below).
FM_WEDGE_DEMAND_INSPECT_COUNT=${FM_WEDGE_DEMAND_INSPECT_COUNT:-3}

# Bounds for the opt-in operator guard consult (wedge_guard_evidence): seconds
# one guard may run before it is treated as no answer, and consecutive windows
# a CRITICAL answer may defer before the escalation fires anyway. Read only
# where config/wedge-evidence-guards exists.
FM_WEDGE_GUARD_TIMEOUT_SECS=${FM_WEDGE_GUARD_TIMEOUT_SECS:-5}
FM_WEDGE_GUARD_DEFER_MAX=${FM_WEDGE_GUARD_DEFER_MAX:-3}

# _wedge_cap_int: normalize a numeric value that is about to reach a bash
# comparison or an arithmetic expansion into one bash handles correctly.
#
# bash's `test` cannot compare a decimal integer outside its own range: the
# comparison ERRORS and is read as false, so an operator value such as
# 99999999999999999999 would silently disable the very ceiling it is meant to
# bound, and would make the cap marker and the rollback sentinel expire at
# once. The same value inside an arithmetic expansion wraps around silently
# instead of erroring, so a count read back from the state dir would come out
# negative. The accepted range is therefore bounded HERE, at the one place
# each value is read, and everything outside it - a non-digit, a value bash
# cannot compare, or a value below the setting's minimum - takes the caller's
# documented default. Values are accepted below 10^18, so the arithmetic the
# watcher does on them (a difference of two timestamps, a count plus one)
# cannot overflow either.
# _wedge_cap_int <out-var> <raw> <default> <min>
_wedge_cap_int() {
  local out=$1 raw=$2 default=$3 min=$4 stripped
  case "$raw" in
    ''|*[!0-9]*)
      printf -v "$out" '%s' "$default"
      return 0
      ;;
  esac
  # Leading zeros carry no value and would make the digit count below a lie.
  stripped=${raw#"${raw%%[!0]*}"}
  [ -n "$stripped" ] || stripped=0
  if [ "${#stripped}" -gt 18 ] || [ "$stripped" -lt "$min" ]; then
    printf -v "$out" '%s' "$default"
    return 0
  fi
  printf -v "$out" '%s' "$stripped"
}

# Upper bound on consecutive wedge escalations for a single (window) before a
# PERMANENTLY-WEDGED wake is emitted and the window-scoped cap marker is written.
# Disabled by default (0): the unconfigured path keeps the existing
# escalates-every-STALE_ESCALATE_SECS behavior, so this never changes anything
# unless the captain sets it. Past the bound the wake is published once and the
# cap marker silences further wakes for this WINDOW until FM_CAP_HORIZON_SECS
# elapses, the crew resumes (the marker is per-window wedge bookkeeping and is
# cleared with the rest of it), or the operator manually removes it.
FM_WEDGE_MAX_ESCALATIONS=${FM_WEDGE_MAX_ESCALATIONS:-0}
_wedge_cap_int FM_WEDGE_MAX_ESCALATIONS "$FM_WEDGE_MAX_ESCALATIONS" 0 0
# Cap marker lifetime: how long the window-scoped cap marker silences the wedge
# path after a cap fire. Re-fires after this horizon elapses.
FM_CAP_HORIZON_SECS=${FM_CAP_HORIZON_SECS:-86400}
_wedge_cap_int FM_CAP_HORIZON_SECS "$FM_CAP_HORIZON_SECS" 86400 1
# How long a rollback-failure sentinel silences the wedge path before the
# sentinel expires and a normal re-escalation is allowed again. A value of 0
# would let the wedge re-fire immediately under persistent fs failure, which
# is the queue-flood behavior this setting exists to bound.
FM_ROLLBACK_SENTINEL_TTL_SECS=${FM_ROLLBACK_SENTINEL_TTL_SECS:-3600}
_wedge_cap_int FM_ROLLBACK_SENTINEL_TTL_SECS "$FM_ROLLBACK_SENTINEL_TTL_SECS" 3600 1

# _wedge_cap_markers_clear: drop every cap marker a fired cap wrote for one
# window - the window-scoped cap marker, the terminal-row episode marker, and the
# rollback-failure sentinel. Owned by wedge_episode_end below, the one call that
# ends a wedge episode, so a crew that resumes and wedges again escalates from
# scratch rather than inheriting a window an earlier episode left silent. The
# cap-fire route is the one caller that keeps these markers instead of calling it
# here: they are the ceiling it has just published, so the episode it ends must
# leave them standing. The away-posture first sight is the one caller that
# releases them WITHOUT ending an episode, and says so at its own call site.
# _wedge_cap_markers_clear <window-key>
_wedge_cap_markers_clear() {
  local key=$1
  rm -f "$STATE/.wedge-permanent-$key" \
    "$STATE/.wedge-terminal-queued-$key" \
    "$STATE/.wedge-rollback-failed-$key"
}

# wedge_episode_end: THE choke point for ENDING a wedge episode.
#
# .stale-since-<key> is the marker that defines one, and the boundary where a
# window stops counting as wedged is where the cap that episode fired has to go,
# so every route that ends an episode calls this: a pane that leaves the stale
# path, a declared wait and its lift, a first-sight absorb, a surface, and the
# turn-end churn absorb. The cap release is then structural rather than a list of
# sites to keep in step - a new episode-ending route is one call, and it cannot
# drop the episode marker without dropping the cap with it.
#
# One first-sight route is not an episode end: the away-posture branch, where the
# away daemon owns the one-shot per stale hash. It classifies a fresh render
# without arming or dropping any wedge timer - the first poll after the
# away-posture record goes picks the episode it was already in back up on that
# hash - so it releases the cap markers alone, through
# _wedge_cap_markers_clear. Dropping the timer and count there would leave a hash
# the daemon already surfaced with no wedge timer behind it at all.
#
# Non-zero when a reset could not be written, so a caller that has to undo an
# absorb of its own on a failed reset (signal_turnend_panes_churned) can see it.
#
# The ladder's own timer reset inside wedge_timer_check is deliberately NOT an
# episode end and keeps its own removal of the marker: that pane is still wedged,
# and its escalation count must keep climbing.
#
# keep-count=1 marks a call site whose pre-cap shape kept the escalation
# counter instead of resetting it - the first-sight stale SURFACES, where
# upstream dropped the wedge timer (or re-armed it) and left the count
# standing, so a pane that surfaced there and wedged again resumed the ladder
# where it had left off. The count is cap state, so at those sites it still
# resets under a configured cap: an episode boundary includes the count
# restart, and that is what lets a re-wedged window escalate from 1 again past
# a released marker. With the cap at its default 0 the counter is left exactly
# as the pre-cap watcher left it, so a home that has not configured anything
# keeps today's ladder unchanged - a stuck pane still reaches the
# demand-deep-inspection prompt on the same rung it always did.
#
# The other episode-ending routes are NOT keep-count sites: the pre-cap
# watcher reset the count there too (the declared-wait absorb, the turn-end
# churn absorb, the busy-pane and hash-change resets, and the provably-working
# absorb, whose clear_pause_tracking removed it), so those keep resetting it
# in both postures.
#
# keep-cap=1 is the cap-fire route itself. It ends the episode and resets the
# escalation count itself, but the cap markers it has just written are the whole
# point of that route and outlive the episode they silenced - that is what holds
# the window quiet until the horizon, a recovery, or the operator intervenes.
# wedge_episode_end <window-key> [keep-cap] [keep-count]
wedge_episode_end() {
  local key=$1 keep_cap=${2:-0} keep_count=${3:-0} status=0
  if [ "$keep_cap" = 1 ]; then
    rm -f "$STATE/.stale-since-$key" || status=1
  else
    if [ "$keep_count" = 1 ] && [ "$FM_WEDGE_MAX_ESCALATIONS" -eq 0 ]; then
      rm -f "$STATE/.stale-since-$key" || status=1
    else
      rm -f "$STATE/.stale-since-$key" "$STATE/.wedge-escalations-$key" || status=1
    fi
    _wedge_cap_markers_clear "$key" || status=1
  fi
  return "$status"
}

# _wedge_cap_marker_stands: 0 while the cap marker a fired cap wrote for this
# WINDOW is still inside FM_CAP_HORIZON_SECS, 1 once it is absent or expired.
# The cap is window-scoped by design, so this one marker is the whole ceiling:
# a pane that rebuilds its escalation counter on a fresh hash is silenced by
# the same marker a static one is, which is the loop this cap exists to stop.
# An expired marker is deliberately left on disk for the cap-fire path to
# overwrite; it simply no longer silences anything, which is what lets a fresh
# wedge re-fire past the horizon.
# _wedge_cap_marker_stands <window-key>
_wedge_cap_marker_stands() {
  local _wkey=$1 _now _ts
  [ -e "$STATE/.wedge-permanent-$_wkey" ] || return 1
  fm_watch_now _now
  _ts=$(cat "$STATE/.wedge-permanent-$_wkey" 2>/dev/null || true)
  _wedge_cap_int _ts "$_ts" 0 0
  [ $(( _now - _ts )) -lt "$FM_CAP_HORIZON_SECS" ]
}

# _wedge_cap_terminal_append: publish one terminal PERMANENTLY-WEDGED row per
# wedge EPISODE for a window. The row is written BEFORE the cap markers, because
# a wedge the operator cannot see is worse than a repeated one; the repeat is
# bounded here instead. A marker write that keeps failing rolls the cap state
# back, so the cap re-accumulates and re-fires every cycle, and without this
# predicate each of those cycles would append its own terminal row.
# The suppression is episode-scoped, not window-scoped: the cap markers are
# released on every legitimate episode-ending reset, so an unacknowledged row
# from an earlier episode must not silence the next episode's row. The episode
# marker .wedge-terminal-queued-<key> records which episode published the row
# and is cleared with the rest of the cap state; the durable queue stays the
# authority, because the marker only narrows the match to the episode that
# published it and can never on its own answer yes. The marker is written
# BEFORE the suppression check so a state dir that permits the queue append but
# refuses to create the marker is known here rather than discovered after a row
# has already gone out: the same queue check then runs window-scoped instead of
# being skipped, so an unwritable marker can never widen into one terminal row
# per cap cycle. Writing the marker ahead of the append cannot swallow the
# append's retry, because the queue rather than the marker decides, and a failed
# append left no row for it to match. The check, the marker write and the append
# share the wake-queue append lock, so no concurrent publisher can slip a second
# terminal row between them. Returns 0 having appended, 3 when an
# unacknowledged terminal row already stands for THIS episode (or, where the
# marker is unwritable, for this window) and the append was skipped, 4 when the
# append lock itself could not be taken or held, and the append's own status
# otherwise.
# _wedge_cap_terminal_append <window> <window-key> <reason>
# A guard is optional and runs last, under the queue lock and after the
# duplicate check, so a terminal wake authored by an observation (the opt-in
# foreground Pi stream snapshot) is still discarded when that observation
# changed during the lock wait. Rejection returns 5, distinct from 3 (a
# terminal wake is already queued): the caller clears the observation's own
# episode state instead of treating the stale append as duplicate suppression.
_wedge_cap_terminal_append() {  # <win> <wkey> <reason> [guard [guard args...]]
  local _win=$1 _wkey=$2 _reason=$3 _status=0 _queued _degraded=0 _had=0 _now _guard=${4:-} _created=0
  [ "$#" -lt 4 ] || shift 3
  [ -z "$_guard" ] || shift
  _queued="$STATE/.wedge-terminal-queued-$_wkey"
  fm_wake_queue_lock_acquire || return 4
  if [ -e "$_queued" ]; then
    _had=1
  elif ! { fm_watch_now _now; printf '%s\n' "$_now" > "$_queued"; } 2>/dev/null; then
    _degraded=1
    triage_log "wedge cap for $_win could not record its episode terminal marker; duplicate suppression falls back to the queue check alone for this window"
  else
    _created=1
  fi
  if [ -n "$_guard" ] && ! "$_guard" "$@"; then
    [ "$_created" -eq 0 ] || rm -f "$_queued"
    fm_lock_release "$FM_WAKE_QUEUE_LOCK" || return 4
    return 5
  fi
  if [ "$_had" -eq 1 ] || [ "$_degraded" -eq 1 ]; then
    if fm_wake_queued_carries_locked stale "$_win" PERMANENTLY-WEDGED; then
      fm_lock_release "$FM_WAKE_QUEUE_LOCK" || return 4
      return 3
    fi
  fi
  if [ -n "$_guard" ]; then
    fm_wake_append_locked stale "$_win" "$_reason" "$_guard" "$@" || _status=$?
    [ "$_status" -ne 3 ] || _status=5
  else
    fm_wake_append_locked stale "$_win" "$_reason" || _status=$?
  fi
  if [ "$_status" -ne 0 ]; then
    rm -f "$_queued"
  fi
  fm_lock_release "$FM_WAKE_QUEUE_LOCK" || [ "$_status" -ne 0 ] || _status=4
  [ "$_status" -ne 0 ] || ledger_task_stalled "$_win" "$_reason"
  return "$_status"
}

# wedge_write_escalation_count: commit one validated escalation count.
# The count is cap state - the only state the ceiling below is computed from - so
# whatever the counter file held was validated to a count by the caller, like
# every other marker this ladder reads, rather than reaching this arithmetic as
# whatever bytes a partial write left in it.
# Brace-wrapped so a failed redirect's own diagnostic is captured by the
# wrapper's stderr rather than leaking past it. With the cap OFF there is no
# ceiling to enforce, so the count stays a reporting aid and the failure is
# logged alone: the next poll restarts this window's count at 1, which is the
# schedule an unconfigured home has always had.
# With the cap ON that same failure is fatal to the ceiling rather than to the
# watcher: the count the cap would have stopped at was never recorded, so every
# later poll reads 1 again and republishes an escalation - the unbounded train
# this cap exists to bound, with only a triage line, in a log documented as safe
# to delete, to show for it. So it takes the same three-tier defence the
# cap-marker write takes, ending the cycle before an escalation whose count is
# unrecorded can be published: roll the wedge state back, silence the path
# through the rollback-failure sentinel whatever that rollback managed to do,
# and end the cycle only when even the sentinel cannot be written. An operator
# can rm that sentinel to re-engage at once, exactly as on that route.
wedge_write_escalation_count() {  # <window> <window-key> <escalation-file> <since-file> <count>
  local win=$1 _wkey=$2 escalation_file=$3 since_file=$4 n=$5 _wrb_cap_status _wrb_rm_status
  _wrb_cap_status=0
  { echo "$n" > "$escalation_file"; } 2>/dev/null || _wrb_cap_status=1
  if [ "$_wrb_cap_status" -ne 0 ]; then
    if [ "$FM_WEDGE_MAX_ESCALATIONS" -eq 0 ]; then
      triage_log "wedge_timer_check: escalation counter write FAILED for $win ($escalation_file); the next poll restarts this window's count at 1"
    else
      _wrb_rm_status=0
      _wedge_cap_rollback "$_wkey" "$escalation_file" "$since_file" 1 || _wrb_rm_status=$?
      if [ "$_wrb_rm_status" -eq 2 ]; then
        triage_log "wedge escalation counter write FAILED AND rollback AND sentinel write ALL FAILED on $win - the cap cannot be enforced and nothing could silence the wedge path; operator MUST intervene"
        exit 1
      fi
      triage_log "wedge escalation counter write FAILED on $win - cap state rolled back and the wedge path silenced (TTL $FM_ROLLBACK_SENTINEL_TTL_SECS), since a ceiling whose count cannot be recorded cannot stop the next poll's escalation; operator can rm the sentinel for immediate re-engagement"
      exit 1
    fi
  fi
}

# _wedge_cap_rollback: reset the per-window wedge state after a failed
# cap-state write so the next poll re-accumulates from escalation 1 instead of
# inheriting the saturated counter and an expired stale timer that would
# amplify a single write failure into a wake-queue flood. On rollback
# failure a transient `.wedge-rollback-failed-<key>` sentinel is written so
# the wedge path stays silent for FM_ROLLBACK_SENTINEL_TTL_SECS; the top of
# wedge_timer_check checks it before any wake or marker logic runs, consulting
# only the dead-endpoint probe on that silenced path.
# [silence]=1 is the escalation-count route, where a reset that itself succeeded
# is not enough to return cleanly: resetting the counter cannot restore the count
# its failed write lost, so the ceiling that count bounds stays unenforceable and
# the sentinel is written anyway - that route therefore never returns 0. Returns 0
# on a clean reset (default route only), 1 when the sentinel was written, and 2
# when not even the sentinel could be written.
# _wedge_cap_rollback <key> <escalation-file> <since-file> [silence]
_wedge_cap_rollback() {
  local _key=$1 _esc=$2 _since=$3 _silence=${4:-0} _failed=0 _sentinel _sentinel_rc=0 _now
  fm_watch_now _now
  _wedge_cap_int _now "$_now" 0 0
  { : > "$_esc"; } 2>/dev/null || _failed=1
  { printf '%s\n' "$_now" > "$_since"; } 2>/dev/null || _failed=1
  clear_write_tracking "$_key" 2>/dev/null || true
  [ "$_failed" -eq 0 ] && [ "$_silence" -eq 0 ] && return 0
  _sentinel="$STATE/.wedge-rollback-failed-$_key"
  _sentinel_rc=0
  { printf '%s rollback-failed\n' "$_now" > "$_sentinel"; } 2>/dev/null || _sentinel_rc=$?
  [ "$_sentinel_rc" -eq 0 ] || return 2
  return 1
}

# One bounded re-surface for a pane the watcher is deliberately absorbing, so no
# absorb can rot invisibly. <age> is how long the current absorb has held and
# <throttle> is the per-window marker whose mtime records the last re-surface, so
# once past PAUSE_RESURFACE_SECS the pane wakes once per window rather than every
# poll. An optional <scope> binds that cadence to its current declaration; callers
# without a scoped declaration keep the timestamp body. Shared by the
# declared-pause absorb and the wedge deferrals so their cadences cannot drift
# apart; each caller owns its own marker and reason.
# Returns without waking while either the absorb or the throttle is inside the
# window; wake() itself exits the cycle, exactly as it does inline. An optional
# <min-age> replaces the cadence as the absorb-age gate for one call (0 lets a
# declared `until` time that has just passed re-surface at once), while the
# throttle keeps the cadence between repeats.
resurface_absorbed() {  # <window> <throttle-marker> <age> <reason> [scope] [min-age] [status-file] [blocked-line] [overdue-marker]
  local win=$1 throttle=$2 age=$3 reason=$4 scope=${5-} min_age=${6:-$PAUSE_RESURFACE_SECS} statusf=${7-} blocked_line=${8-} overdue_marker=${9-} snapshot=${10-} append_rc task
  if [ -z "$scope" ] || [ ! -e "$throttle" ] \
    || [ "$(cat "$throttle" 2>/dev/null || true)" = "$scope" ]; then
    [ "$age" -ge "$min_age" ] || return 0
    age_at_least "$throttle" "$PAUSE_RESURFACE_SECS" || return 0   # 999999 when no prior re-surface
  fi
  if [ -n "$blocked_line" ]; then
    task=${overdue_marker##*/}; task=${task#.paused-overdue-}
    ! status_open_decisions "$statusf" | grep -Fq "paused-overdue-$task" || return 0
    fm_wake_status_append_self_announced "$STATE" "$statusf" "$blocked_line"; append_rc=$?
    [ "$append_rc" -eq 0 ] || [ "$append_rc" -eq 1 ] || exit 1
    if printf '%s\n' "$snapshot" > "$overdue_marker"; then
      pause_overdue_reconcile "$task" "$statusf" || return 0
    fi
  fi
  stale_wake_append "$win" "$reason" || exit 1
  if [ -n "$scope" ]; then printf '%s' "$scope" > "$throttle"; else fm_watch_now > "$throttle"; fi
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
  window_key_into key "$win"
  wsf="$STATE/.writing-since-$key"
  [ -e "$wsf" ] || fm_watch_now > "$wsf"
  age_of_into wage "$wsf"
  fm_watch_now > "$since_file"
  resurface_absorbed "$win" "$STATE/.writing-resurfaced-$key" "$wage" \
    "stale: $win (idle ${age}s, writing its worktree for ${wage}s, rechecked on a long cadence not a wedge; confirm the writes are real progress)"
  triage_log "absorbed $label (worktree written since the idle window opened, idle ${age}s): $win"
}

# One wait record, carrying every field a recheck needs to be correct. Emitting
# them together is the point: a recheck that names the wrong human, or asks for
# an action that does not clear the lane, points the reader away from the only
# person who can end the wait, so a new kind of evidence must not be able to
# reach wedge_defer_wait without deciding all of them.
#   <kind>       what the evidence IS, as the recheck names it.
#   <subject>    WHO the wait is on, in the recheck's own words.
#   <whom>       `captain` when that subject is the captain, `supervisor` when
#                it is firstmate itself, `external` otherwise; this is what
#                applies the away-posture rule below, which only `captain` takes.
#   <action>     the one thing that clears the lane.
#   <age-record> the file whose mtime is when this wait started, or EMPTY when
#                the wait has no written record. Empty is a real answer, not a
#                degraded one: a gate the pipeline parked was never written down
#                by the worker, so there is no honest age to publish and the
#                deferral publishes none.
# The fields are joined with US (\037) rather than TAB because TAB is an IFS
# WHITESPACE character: consecutive tabs collapse under `read`, so a record with
# an empty middle field would not fail to parse, it would SHIFT every later field
# left into another field's position. US is not IFS whitespace, so consecutive
# delimiters yield genuinely empty fields and the record either parses as written
# or fails the deferral's guard.
wait_record() {  # <kind> <subject> <whom> <action> <age-record>
  printf '%s\037%s\037%s\037%s\037%s' "$1" "$2" "$3" "$4" "$5"
}

# The evidence that a quiet pane is a BOUNDED WAIT rather than a wedge suspect,
# read at the one moment it decides anything: when an escalation is about to
# fire. Two records answer it, and they are independent: the worker's own status
# line - a declared `paused:` external wait, or a verified `captain-held`
# transfer - and, when that line explains nothing, the crew's authoritative
# current state. Between them sits the backlog record of the same captain hold
# (task_captain_call_open), which a worker's line never shows once firstmate
# hands the call to the captain; it is read only here, at the threshold. That
# line predates the hold, so it is no record of when the hold began and the hold
# publishes no wait age.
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
# the silence, and the pane is judged by the records below as if it had declared
# nothing - the unchanged schedule unless one of them holds. The records are read in
# this order rather than pooled because the routing already guarantees it is the
# right one: a pane whose last line is `paused:` or `captain-held:` reaches this
# timer only through pause_state_class answering `working`, so its crew state is
# a running step, never a parked gate.
#
# Where the home creates config/wedge-defer-worker-wait, the status line also
# explains the quiet when its newest event is the worker's own still-open
# `blocked:` or `needs-decision:` line (status_worker_wait_verb in
# fm-classify-lib.sh owns which lines count and what ends them). That line
# already woke firstmate, so the lane is owed firstmate's answer rather than a
# wedge alarm, and the recheck names the verb's own clearing action. Absent the
# flag no read is spent and the lane keeps the unchanged ladder.
#
# The second record is OFF unless the home creates config/wedge-defer-parked-gate,
# and that one guard is what makes an unconfigured home's behaviour identical to
# having no second record at all: it is read before the fold, so no fold or
# crew-state read is spent, no wait record exists to defer on, no recheck wording
# is reachable, and the lane keeps the unchanged escalation schedule, reason and
# demand-deep-inspection wording. Unlike the status line, which is the worker's
# own declaration about its own silence, this record is derived from a pipeline's
# gate state, so which lanes lose the ladder for it is a home's choice to make
# rather than a default every fleet inherits - the same reason
# config/turnend-churn-absorb gates its own widened absorb.
#
# The second record takes TWO signals, and needs both. The crew's authoritative
# current state must be a no-mistakes gate whose answer is owed by the supervisor
# (crew_gate_awaits_human_decision in fm-classify-lib.sh, minted from the
# findings table's `action` column by position), AND the task's own decision fold
# must still hold an open `needs-decision` record whose key is `nm-<run>-<step>`
# for the run that verdict reports. The gate's table alone says only that the
# answer is owed by the supervisor; the open decision bound to that run is the
# positive evidence that firstmate was told about THIS gate and has not answered
# yet, which is what makes the lane's quiet a wait rather than a suspected wedge.
# An open decision under any other key - an unrelated question never closed - is
# not that evidence, and neither is a verdict that names no run. The wait is owed
# by firstmate, not the captain: ask-user findings are routed to firstmate, which
# decides most of them itself, and one it escalates becomes a captain-held
# transfer that the first record above already catches. So the away-posture
# silence does not apply to it: under away posture the supervision branch is the
# actor allowed to answer it, and it is rechecked on the long cadence throughout.
# The two signals come apart in both directions, and the ladder is kept in each:
#   - the decision was ANSWERED and the crewmate has not yet relayed it with
#     `axi respond`: the gate is still reported parked and still carries the
#     ask-user row, but `fm-send --resolve-key` wrote the closing `resolved` line
#     at answer time, so the fold is empty and what is outstanding is the
#     crewmate's OWN next move;
#   - the crewmate parked at a supervisor-owed gate and went quiet before
#     escalating it at all: nobody was ever told, so there is no wait to defer to.
# A `blocked` record does not count here: a blocker is not an unanswered gate
# decision and a different action clears it. A gate awaiting the CREWMATE's own answer is
# deliberately NOT evidence either: a crewmate that goes quiet before answering
# its own gate is exactly the wedge this ladder exists to catch, so those keep
# the unchanged schedule, reason and demand-deep-inspection wording.
# Nothing here weakens detection for a pane with no wait at all - their
# escalation schedule, reason and wording are untouched, and every way this
# signal can come back empty (an unreadable status file, a fold with nothing
# open, a key convention nobody followed) escalates on the unchanged schedule
# rather than losing the ladder. The status-line and fold reads are file reads;
# the crew-state read is the costly one (it may make a bounded no-mistakes call),
# so it is taken only behind a first fold read that finds some open
# `needs-decision` at all, and only in the at-threshold branch - at most once per
# window per STALE_ESCALATE_SECS, never on an ordinary poll.
WEDGE_BACKLOG_HOLD_KIND='captain hold'
wedge_wait_evidence() {  # <task> -> one wait_record on stdout
  local task=$1 last until statusf run verb win agent_alive
  [ -n "$task" ] || return 1
  statusf="$STATE/$task.status"
  status_declared_wait_line_into last "$statusf"
  if status_is_captain_held "$last"; then
    wait_record 'captain-held' 'awaiting the captain - verified hold transfer' \
      captain 'answer the held decision or release the hold' "$statusf"
    return 0
  fi
  if status_is_paused "$last" \
    && { ! until=$(status_paused_until "$last") || [ "$(fm_watch_now)" -lt "$until" ]; }; then
    # A confidently dead endpoint behind a `paused:` line is not a wait: it
    # supplies no wait evidence, so the ladder falls through to its dead-record
    # probe instead of deferring the death on the pause cadence (Refs #149).
    # A captain-held transfer above keeps its evidence even after its agent
    # exits, and any other captain call below still bounds the ladder.
    win=$(sed -n 's/^window=//p' "$STATE/$task.meta" 2>/dev/null | tail -1)
    agent_alive=unknown
    if [ -n "$win" ]; then
      agent_alive=$(fm_backend_agent_alive "$(window_backend "$win")" "$win" 2>/dev/null) || agent_alive=unknown
    fi
    if [ "$agent_alive" != dead ]; then
      wait_record 'declared wait' 'awaiting external' \
        external 'confirm the wait still holds' "$statusf"
      return 0
    fi
  fi
  if task_captain_call_open "$task"; then
    wait_record "$WEDGE_BACKLOG_HOLD_KIND" 'awaiting the captain - held in the backlog' \
      captain 'answer the held decision or release the hold' ''
    return 0
  fi
  if [ -e "$CONFIG/wedge-defer-worker-wait" ] && verb=$(status_worker_wait_verb "$statusf"); then
    if [ "$verb" = blocked ]; then
      wait_record 'declared blocker' 'awaiting firstmate - its own newest line reports a blocker' \
        supervisor 'clear the reported blocker and close it with fm-send --resolve-key' "$statusf"
    else
      wait_record 'declared decision' 'awaiting firstmate - its own newest line asks for a decision' \
        supervisor 'answer the reported decision with fm-send --resolve-key' "$statusf"
    fi
    return 0
  fi
  [ -e "$CONFIG/wedge-defer-parked-gate" ] || return 1
  if status_has_open_needs_decision "$statusf" \
    && run=$(crew_gate_awaits_human_decision "$task") \
    && status_has_open_needs_decision "$statusf" "$run"; then
    wait_record 'verified wait at a parked gate' "awaiting firstmate's ask-user decision" \
      supervisor "decide the gate's ask-user finding and relay the decision to the crewmate" ''
    return 0
  fi
  return 1
}

# Defer ONE wedge escalation for a pane whose wait record explains the quiet
# (wedge_wait_evidence above). Deliberately the same shape as
# wedge_defer_writing: a DEFERRAL, not a cancellation, so the idle timer restarts
# and the next window probes the evidence again - a wait that ends is escalating
# again within one STALE_ESCALATE_SECS, which is why the worst-case detection
# time for a pane that stops waiting does not move.
# Every word of the recheck that could be wrong per kind of evidence - the human
# it names, the action it asks for, the age it publishes - is READ FROM THE
# RECORD rather than re-derived here, so this function cannot word one kind of
# wait as another.
# A wait with a written record is aged from that file, which is when the worker
# wrote the line - anchored there rather than on a per-window marker for the same
# reason handle_paused_stale is: an idle pane churns its display (a clock, a
# token counter), and a marker this deferral kept touching would let that churn
# reset the cadence. A wait with NO written record publishes no age at all: the
# quiet window is the only clock in hand and this deferral resets it on every
# pass, so a number read from it would never grow and would tell a supervisor
# that a day-old gate opened four minutes ago. The bounded re-surface still
# fires, governed by its own throttle instead of by a wait age.
# A CAPTAIN-facing wait is not rechecked at all while the away-posture record
# exists: the one human who can answer it is away, the return brief already lists
# it, and every other captain-facing path in this file absorbs it silently for
# that reason (handle_paused_stale, surface_nonterminal_stale,
# captain_call_stale_bound). That absorb arms no throttle and, for a
# `captain-held:` line, leaves the idle timer alone: that arm of
# wedge_wait_evidence returns before any backlog, decision-fold or current-state
# read, so the only read that repeats under the away record is the one
# status-line read that predates this deferral. There is nothing costly to
# throttle there, so the recheck owed on return stays owed in full the moment the
# record is archived rather than starting a cadence nobody could act on. A
# backlog-only hold is proven by a backlog read, so its timer is restarted. The
# costly parked-gate consult is owed to the supervisor instead, never silenced
# here, and its own deferral restarts the timer below.
# The escalation counter is left alone, exactly as the write deferral leaves it:
# this is not an escalation, and a later genuine one must keep the
# demand-inspection history it had already earned.
wedge_defer_wait() {  # <window> <since-file> <triage-label> <idle-age> <wait-record>
  local win=$1 since_file=$2 label=$3 age=$4 record=$5
  local kind subject whom action anchor key mtime wage min_age waited us ok
  us=$(printf '\037')
  IFS=$us read -r kind subject whom action anchor <<EOF
$record
EOF
  # Enforce the whole of the record's own contract here, which the US delimiter
  # now makes checkable: `kind`, `subject`, `whom` and `action` are each a field
  # the recheck prints and must be non-empty, `whom` is exactly one of the three
  # values the record contract names, only `anchor` may legitimately
  # be empty, and the record holds exactly four delimiters - a surplus one is
  # visible because `read` puts everything past the last field into `anchor`.
  # A record that fails any of these is refused rather than deferred: deferring
  # is what takes the ladder away, so the unparseable case must fall back to the
  # escalation the caller was about to make.
  ok=1
  case "$whom" in
    captain|supervisor|external) ;;
    *) ok=0 ;;
  esac
  case "$anchor" in
    *"$us"*) ok=0 ;;
  esac
  if [ -z "$kind" ] || [ -z "$subject" ] || [ -z "$action" ]; then ok=0; fi
  if [ "$ok" -eq 0 ]; then
    triage_log "refused a malformed wait record for $label: $win"
    return 1
  fi
  window_key_into key "$win"
  if [ "$whom" = captain ] && away_record_present; then
    # The backlog hold alone costs a backlog read to prove, so restart its idle
    # timer to keep that read at one per STALE_ESCALATE_SECS instead of every poll.
    [ "$kind" != "$WEDGE_BACKLOG_HOLD_KIND" ] || fm_watch_now > "$since_file"
    triage_log "absorbed $label ($kind, never rechecked while the away-posture record exists): $win"
    return 0
  fi
  mtime=''
  [ -n "$anchor" ] && mtime=$(stat_mtime "$anchor")
  case "$mtime" in
    ''|*[!0-9]*)
      # No readable record of when the wait started - either none exists, or the
      # status file could not be read. Age from the quiet window already in hand
      # and publish nothing: anchoring on the current time instead would
      # recompute the wait age as 0 at every threshold, and the bounded
      # re-surface could then never fire at all - the one outcome this deferral
      # must not produce.
      wage=$age; min_age=0; waited=''
      ;;
    *)
      wage=$(( $(fm_watch_now) - mtime ))
      [ "$wage" -ge 0 ] || wage=0
      min_age=$PAUSE_RESURFACE_SECS; waited=", waiting ${wage}s"
      ;;
  esac
  clear_write_tracking "$key"
  fm_watch_now > "$since_file"
  resurface_absorbed "$win" "$STATE/.waiting-resurfaced-$key" "$wage" \
    "stale: $win (idle ${age}s${waited} - $kind, $subject, rechecked on a long cadence not a wedge; $action)" \
    '' "$min_age"
  triage_log "absorbed $label ($kind explains the quiet, idle ${age}s): $win"
  return 0
}

# Drop a window's write- and validating-deferral chains wherever its stale
# bookkeeping resets, so the bounded re-surface cadence is measured from the
# CURRENT quiet stretch and a long-finished one cannot make the next deferral
# resurface immediately. The guard-deferral run (wedge_defer_guard) ends at the
# same resets, so its cap counts only consecutive guard deferrals of one
# unbroken quiet stretch.
clear_write_tracking() {  # <window-key>
  local key=$1
  rm -f "$STATE/.writing-since-$key" "$STATE/.writing-resurfaced-$key" "$STATE/.guard-deferrals-$key" \
    "$STATE/.validating-since-$key" "$STATE/.validating-resurfaced-$key"
}

# Defer ONE wedge escalation for a pane whose crew's attributed no-mistakes run is
# running or fixing (crew_run_is_validating in fm-classify-lib.sh). The worker is
# correctly idle behind its own drive call while the pipeline executes the round,
# so the quiet pane is positive liveness rather than a wedge candidate; a parked,
# terminal, absent or unreadable run keeps the unchanged schedule.
# Deliberately the same DEFERRAL shape as wedge_defer_writing rather than a
# cancellation: the idle timer restarts, and a .validating-since-<key> marker
# holding the run id ages the chain, so a run record that keeps saying running
# with nothing executing it still re-surfaces once every PAUSE_RESURFACE_SECS
# through resurface_absorbed. A different run id starts a new chain.
# The escalation counter is left alone, as the other deferrals leave it.
# OFF unless the home creates config/wedge-defer-validating: absent the flag the
# crew state is never read here and the ladder is byte-identical.
wedge_defer_validating() {  # <window> <since-file> <triage-label> <idle-age> <task>
  local win=$1 since_file=$2 label=$3 age=$4 task=$5 verdict run step key vsf vage
  [ -e "$CONFIG/wedge-defer-validating" ] || return 1
  verdict=$(crew_run_is_validating "$task") || return 1
  run=${verdict%% *}; step=${verdict#* }
  window_key_into key "$win"
  vsf="$STATE/.validating-since-$key"
  [ "$(cat "$vsf" 2>/dev/null || true)" = "$run" ] || printf '%s' "$run" > "$vsf"
  age_of_into vage "$vsf"
  date +%s > "$since_file"
  resurface_absorbed "$win" "$STATE/.validating-resurfaced-$key" "$vage" \
    "stale: $win (idle ${age}s, no-mistakes run $run validating ($step) for ${vage}s, rechecked on a long cadence not a wedge; confirm the run is still progressing)"
  triage_log "absorbed $label (no-mistakes run $run validating ($step), idle ${age}s): $win"
}

# Automatic relaunch of a ship or scout whose agent died in its existing
# endpoint, or whose endpoint is gone where relaunch can reclaim it;
# docs/architecture.md owns the contract and its exclusions. The
# attempt ledger state/.crew-relaunch-<id> (one row per attempt and per outcome)
# is both the durable record and the bound's input, and the per-task lock makes
# its count-then-append atomic. Returns 0 when it ran a relaunch, with the check
# wake's key and reason in CREW_RELAUNCH_KEY and CREW_RELAUNCH_REASON and
# CREW_RELAUNCH_OK set to 1 only when that relaunch succeeded; returns 1
# when the record is not eligible or the bound holds, leaving a suffix for the
# ordinary stale reason in CREW_RELAUNCH_NOTE (empty when nothing was tried).
# A deliberate stop is never revived: the intentional-stop marker that
# `fm-control.sh <id> exit` writes, or a clean exit 0 the launch wrapper
# recorded for this incarnation's spawn_gen (bin/fm-spawn.sh), both skip it.
# No record for the current incarnation means the wrapper died with its agent,
# which only a signal does.
crew_auto_relaunch() {  # <window> <task> <idle-age> <dead|missing> <spawn-gen>
  local win=$1 task=$2 age=$3 verdict=$4 gen=$5 meta kind backend wt statusf last ledger lock now attempts note out rc=0 detail what
  CREW_RELAUNCH_KEY='' CREW_RELAUNCH_REASON='' CREW_RELAUNCH_NOTE='' CREW_RELAUNCH_OK=0
  [ "$CREW_RELAUNCH_MAX_ATTEMPTS" -gt 0 ] || return 1
  case "$task" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  meta="$STATE/$task.meta"
  kind=$(fm_meta_get "$meta" kind 2>/dev/null || true)
  case "$kind" in ship|scout) ;; *) return 1 ;; esac
  if [ -e "$STATE/$task.backlog-close" ] || [ -L "$STATE/$task.backlog-close" ]; then
    CREW_RELAUNCH_NOTE="; automatic relaunch skipped because teardown is pending"
    return 1
  fi
  [ -z "$(fm_meta_get "$meta" remote_host 2>/dev/null || true)" ] || return 1
  # shellcheck source=bin/fm-control-lib.sh
  command -v fm_control_backend_relaunch_supported >/dev/null 2>&1 || . "$SCRIPT_DIR/fm-control-lib.sh"
  window_backend_into backend "$win"
  fm_control_backend_relaunch_supported "$backend" || return 1
  case "$verdict" in
    dead) what="its agent died in $win" ;;
    missing)
      fm_control_backend_reclaim_supported "$backend" "$meta" || return 1
      what="its endpoint $win disappeared"
      ;;
    *) return 1 ;;
  esac
  wt=$(fm_meta_get "$meta" worktree 2>/dev/null || true)
  [ -n "$wt" ] && [ -d "$wt" ] || return 1
  statusf="$STATE/$task.status"
  last=$(last_status_line "$statusf")
  ! status_is_terminal_verb "$last" || return 1
  if status_is_captain_held "$(status_declared_wait_line "$statusf")" || task_captain_call_open "$task"; then
    CREW_RELAUNCH_NOTE="; automatic relaunch skipped because the worker's decision is held for the captain"
    return 1
  fi
  if [ -e "$STATE/.crew-stopped-$task" ] || [ -L "$STATE/.crew-stopped-$task" ]; then
    CREW_RELAUNCH_NOTE="; automatic relaunch skipped because the worker was stopped on purpose (state/.crew-stopped-$task)"
    return 1
  fi
  if [ -n "$gen" ] && [ "$(cat "$STATE/$task.agent-exit" 2>/dev/null || true)" = "$gen"$'\t'0 ]; then
    CREW_RELAUNCH_NOTE="; automatic relaunch skipped because the agent exited cleanly with status 0"
    return 1
  fi
  lock="$STATE/.crew-relaunch-$task.lock"
  fm_lock_try_acquire "$lock" || return 1
  ledger="$STATE/.crew-relaunch-$task"
  fm_watch_now now
  attempts=0
  if [ -e "$ledger" ] || [ -L "$ledger" ]; then
    if ! attempts=$(awk -F '\t' -v cutoff="$((now - CREW_RELAUNCH_WINDOW_SECS))" \
      '$1 ~ /^[0-9]+$/ && $1 >= cutoff && $2 == "attempt" { n++ } END { print n + 0 }' "$ledger" 2>/dev/null); then
      fm_lock_release "$lock" 2>/dev/null || true
      CREW_RELAUNCH_NOTE="; automatic relaunch skipped because $ledger is unreadable"
      return 1
    fi
  fi
  if [ "$attempts" -ge "$CREW_RELAUNCH_MAX_ATTEMPTS" ]; then
    fm_lock_release "$lock" 2>/dev/null || true
    CREW_RELAUNCH_NOTE="; automatic relaunch paused after $attempts relaunches in ${CREW_RELAUNCH_WINDOW_SECS}s, so recover it by hand"
    return 1
  fi
  if ! printf '%s\tattempt\n' "$now" >> "$ledger" 2>/dev/null; then
    fm_lock_release "$lock" 2>/dev/null || true
    CREW_RELAUNCH_NOTE="; automatic relaunch skipped because $ledger is unwritable"
    return 1
  fi
  attempts=$((attempts + 1))
  if [ "$verdict" = missing ]; then
    note="Automatic relaunch: the watcher found this task's recorded endpoint gone after ${age}s idle, so it restarted the worker from its checkpoint in a new endpoint (relaunch $attempts of $CREW_RELAUNCH_MAX_ATTEMPTS allowed in ${CREW_RELAUNCH_WINDOW_SECS}s)."
  else
    note="Automatic relaunch: the watcher found no agent running in this task's existing endpoint after ${age}s idle, so it restarted the worker from its checkpoint (relaunch $attempts of $CREW_RELAUNCH_MAX_ATTEMPTS allowed in ${CREW_RELAUNCH_WINDOW_SECS}s)."
  fi
  note="$note
The local copy, its commits, and any uncommitted changes were left exactly as the previous worker had them.
Its newest status events, oldest first:
$(tail -n 5 "$statusf" 2>/dev/null | sed 's/^/    /')
Re-read your instructions, check \`git status\` and \`git log\`, check \`no-mistakes axi status\` for any run on this branch, then continue from that checkpoint."
  out=$(FM_HOME=$FM_HOME FM_SPAWN_NO_GUARD=1 FM_CONTROL_EXPECT_SPAWN_GEN=$gen fm_run_timed_fn "$CREW_RELAUNCH_TIMEOUT" \
    "${FM_CONTROL_BIN:-$SCRIPT_DIR/fm-control.sh}" "$task" relaunch --note "$note" </dev/null 2>&1) || rc=$?
  if [ "$rc" -eq 0 ]; then
    printf '%s\trelaunched\n' "$now" >> "$ledger" 2>/dev/null || true
    CREW_RELAUNCH_OK=1
    CREW_RELAUNCH_KEY="crew-relaunch-$task-$now"
    CREW_RELAUNCH_REASON="check: $task auto-relaunched from its checkpoint after $what (relaunch $attempts of $CREW_RELAUNCH_MAX_ATTEMPTS in ${CREW_RELAUNCH_WINDOW_SECS}s) - its local copy was kept; reconcile its current state rather than relaunching it again"
  else
    printf '%s\tfailed\n' "$now" >> "$ledger" 2>/dev/null || true
    detail=$(printf '%s\n' "$out" | LC_ALL=C tr -d '\r' | awk 'NF { line = $0 } END { print substr(line, 1, 240) }')
    CREW_RELAUNCH_KEY="crew-relaunch-failed-$task-$now"
    CREW_RELAUNCH_REASON="check: $task auto-relaunch failed after $what (exit $rc): ${detail:-no output} - recover it by hand, and check for unlanded work before any cleanup"
  fi
  fm_lock_release "$lock" 2>/dev/null || true
  return 0
}
# Provider failover of an idle ship, scout, or second mate whose last turn ended
# on a provider refusal (HTTP 429, rate, usage, or billing limit). The verdict
# comes from the task's provider-error record, which its Claude StopFailure hook
# writes and which counts only for the agent's current turn end. Without that
# record, a second mate moves only when its idle screen shows the usage-limit
# menu (fm_wd_observe_dialog), and a ship or scout moves on the refusal row the
# idle screen shows (fm_wd_provider_error_screen). A screen is judged
# once (state/<task>.failover-judged), and a Claude task whose hook recorded an
# ordinary turn end is not judged by its screen at all. It runs
# bin/fm-failover.sh worker once per distinct idle screen, remembered in
# state/<task>.failover-seen, on the first idle poll that shows it, so a
# refused worker moves within one cycle; that script owns the order, the
# attempt bound, the per-task lock, and the dispatch-log record. A captain-held
# or remote task is left to the ordinary stale path. Returns 0 when it ran and
# queued a check wake, 1 when the window is out of scope or nothing ran.
provider_failover_check() {  # <window> <task> <kind> <screen> <pane-hash>
  local w=$1 task=$2 kind=$3 screen=$4 h=$5 seen judged class src out rc=0 line detail display key now reason kept='its local copy, branch, and gates were kept'
  case "$kind" in ship|scout|secondmate) ;; *) return 1 ;; esac
  [ "$kind" != secondmate ] || kept='its home and records were kept'
  case "$task" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  seen="$STATE/$task.failover-seen"
  [ "$(cat "$seen" 2>/dev/null || true)" != "$h" ] || return 1
  if class=$(fm_failover_record_class "$STATE" "$task" 2>/dev/null); then
    src=record
  elif [ "$kind" = secondmate ]; then
    [ "$(fm_wd_observe_dialog "$screen" 2>/dev/null)" = usage-limit ] || return 1
    class=usage_limit
    src=dialog
  else
    judged="$STATE/$task.failover-judged"
    [ "$(cat "$judged" 2>/dev/null || true)" != "$h" ] || return 1
    src=screen
  fi
  [ -z "$(fm_meta_get "$STATE/$task.meta" remote_host 2>/dev/null || true)" ] || return 1
  if status_is_captain_held "$(status_declared_wait_line "$STATE/$task.status")" || task_captain_call_open "$task"; then
    return 1
  fi
  if [ "$kind" = secondmate ] && watch_in_declared_wait "$STATE/$task.status"; then
    return 1
  fi
  if [ "$src" = screen ]; then
    printf '%s' "$h" > "$judged" 2>/dev/null || true
    ! fm_failover_turn_end_known "$STATE" "$task" || return 1
    class=$(fm_wd_provider_error_screen "$screen") || return 1
  fi
  printf '%s' "$h" > "$seen" 2>/dev/null || return 1
  # shellcheck source=bin/fm-timeout-lib.sh
  command -v fm_run_timed_fn >/dev/null 2>&1 || . "$SCRIPT_DIR/fm-timeout-lib.sh"
  fm_watch_now now
  out=$(FM_HOME=$FM_HOME FM_FAILOVER_RELAUNCH_TIMEOUT=$FAILOVER_WATCH_RELAUNCH_TIMEOUT \
    FM_FAILOVER_DEADLINE=$((now + FAILOVER_WATCH_TIMEOUT - FAILOVER_WATCH_DEADLINE_MARGIN)) \
    fm_run_timed_fn "$FAILOVER_WATCH_TIMEOUT" bash "$SCRIPT_DIR/fm-failover.sh" worker "$task" \
    --reason "$class" --state "$STATE" </dev/null 2>&1) || rc=$?
  line=$(printf '%s\n' "$out" | LC_ALL=C tr -d '\r' | awk '/^(switched|relaunched|none|bound|off|busy|skip) / { l = $0 } END { print l }')
  display=${line:0:240}
  detail=${line#* }
  detail=${detail:0:240}
  triage_log "provider failover ($class from $src) rc=$rc: $task ${display:-no result line}"
  fm_watch_now now
  key="failover-$task-$now"
  case "$rc" in
    0)
      case "$line" in
        relaunched\ *waiting=usage-limit*) reason="check: $task was relaunched on the next runtime after a $class refusal from its provider, and the new session is on a usage-limit screen ($detail) - $kept; do not type into that usage-limit pane, queue until reset or relaunch onto another runtime rather than relaunching it again" ;;
        relaunched\ *waiting=launch_screen*|relaunched\ *launch=unverified*) reason="check: $task was relaunched on the next runtime after a $class refusal from its provider, but the new session was not seen past its launch screen ($detail) - $kept; check its terminal rather than relaunching it again" ;;
        relaunched\ *) reason="check: $task was relaunched on the next runtime after a $class refusal from its provider, and the new session is waiting on a prompt ($detail) - $kept; answer the prompt in its terminal rather than relaunching it again" ;;
        *) reason="check: $task moved to the next runtime after a $class refusal from its provider ($detail) - $kept; reconcile its current state rather than relaunching it again" ;;
      esac ;;
    1) reason="check: $task stopped on a $class refusal from its provider and no runtime in the failover order took over (${display:-no result line}) - relaunch it by hand on an available runtime, or queue it until the limit resets" ;;
    3) reason="check: $task stopped on a $class refusal from its provider again, and automatic failover paused at its attempt bound (${display:-no result line}) - recover it by hand" ;;
    5) rm -f "$seen"; return 1 ;;
    6) return 1 ;;
    *) reason="check: $task stopped on a $class refusal from its provider and its automatic failover failed (exit $rc): $(printf '%s\n' "$out" | LC_ALL=C tr -d '\r' | awk 'NF { l = $0 } END { print substr(l, 1, 240) }') - recover it by hand, and check for unlanded work before any cleanup" ;;
  esac
  fm_wake_append check "$key" "$reason" || exit 1
  wake "$reason"
  return 0
}

captain_provider_failover_check() {
  local endpoint="$STATE/.lock-session" backend terminal screen class hash seen out rc=0 line now key reason owner_pid captain_h rows prompt before after
  fm_supervision_needed "$STATE" || return 1
  [ -f "$endpoint" ] && [ ! -L "$endpoint" ] || return 1
  backend=$(sed -n 's/^backend=//p' "$endpoint")
  terminal=$(sed -n 's/^terminal=//p' "$endpoint")
  [ -n "$terminal" ] && [ "$terminal" != unknown ] || return 1
  watcher_capture "$backend" "$terminal" 40 || return 1
  screen=$WATCHER_CAPTURE
  owner_pid=$(cat "$STATE/.lock" 2>/dev/null || true)
  captain_h=$("$SCRIPT_DIR/fm-harness.sh" process "$owner_pid" 2>/dev/null) || captain_h=
  captain_h=${captain_h##* }
  if [ -z "$captain_h" ]; then
    command -v fm_session_lock_recorded_owner_live >/dev/null 2>&1 || . "$SCRIPT_DIR/fm-session-lock-lib.sh"
    fm_session_lock_recorded_owner_live "$STATE" || return 1
    captain_h=${FM_SESSION_LOCK_OWNER_HARNESS:-}
  fi
  [ -n "$captain_h" ] || return 1
  window_is_busy "$terminal" "$screen" captain "$captain_h" && return 1
  ! fm_failover_turn_end_known "$STATE" captain || return 1
  rows=$(_fm_wd_tail_rows "$screen" 12)
  prompt=$(printf '%s\n' "$rows" | awk -v glyph="$FM_WD_PROMPT_RE" '$0 ~ glyph { n = NR } END { print n + 0 }')
  [ "$prompt" -gt 1 ] || return 1
  before=$(printf '%s\n' "$rows" | head -n "$((prompt - 1))")
  after=$(printf '%s\n' "$rows" | tail -n "+$((prompt + 1))")
  printf '%s\n%s\n' "$before" "$after" | LC_ALL=C grep -Eiq '^[^a-z]*(working|thinking|processing|connecting|retrying|esc to interrupt)' && return 1
  class=$(fm_wd_provider_error_class "$before") || return 1
  hash=$(printf '%s' "$screen" | hash_pane)
  seen="$STATE/.captain-failover-seen"
  [ "$(cat "$seen" 2>/dev/null || true)" != "$hash" ] || return 1
  printf '%s' "$hash" > "$seen" || return 1
  command -v fm_run_timed_fn >/dev/null 2>&1 || . "$SCRIPT_DIR/fm-timeout-lib.sh"
  fm_watch_now now
  out=$(FM_HOME=$FM_HOME FM_CAPTAIN_WATCHER_FAILOVER=1 FM_FAILOVER_HANDOFF_TIMEOUT=$FAILOVER_WATCH_RELAUNCH_TIMEOUT \
    FM_FAILOVER_DEADLINE=$((now + FAILOVER_WATCH_TIMEOUT - FAILOVER_WATCH_DEADLINE_MARGIN)) \
    fm_run_timed_fn "$FAILOVER_WATCH_TIMEOUT" bash "$SCRIPT_DIR/fm-failover.sh" captain \
    --reason "$class" </dev/null 2>&1) || rc=$?
  line=$(printf '%s\n' "$out" | LC_ALL=C tr -d '\r' | awk '/^(switched|none|bound|busy|skip) / { l = $0 } END { print substr(l, 1, 240) }')
  if [ "$rc" -eq 6 ]; then rm -f "$seen"; return 1; fi
  key="failover-captain-$now"
  if [ "$rc" -eq 0 ]; then
    reason="check: captain moved to the next runtime after a $class refusal ($line)"
  else
    reason="check: captain stopped on a $class refusal and automatic failover did not confirm a successor (exit $rc): ${line:-no result line}"
  fi
  fm_wake_append check "$key" "$reason" || exit 1
  wake "$reason"
}

# The question the wedge timer never asked before it alarmed: is there still an
# agent here to BE wedged? A wedge is something stuck that might recover, so
# re-alarming it earns its cost; an agent that is gone never moves again, its pane
# never churns, the idle timer never resets, and the escalate path below clears its
# own timer and re-arms with nothing bounding the count by default (FM_WEDGE_MAX_ESCALATIONS is the opt-in ceiling).
# docs/architecture.md owns that contract and why only these two verdicts license
# it; what the code needs stated here is the rest.
#
# fm_backend_agent_state (bin/fm-backend.sh) owns the vocabulary and the
# process-level proof behind it. Every verdict short of proof - `alive`,
# `ambiguous`, `unreadable`, `unverified`, or a read that failed outright - keeps
# the unchanged escalation schedule, reason and count, so this narrows WHICH panes
# escalate and never how loudly the ones that still do.
#
# Deliberately NOT a deferral like the two above it. They restart the idle timer
# because the pane might still be working; this is terminal for as long as the
# endpoint stays gone, because there is nothing left to re-probe on a cadence and a
# repeat is exactly the noise it exists to stop. WHICH verdict fired is named for
# the same reason wedge_wait_evidence names its kind of wait: the two ask the supervisor
# for different things.
#
# The marker is owned entirely by this function and records the verdict together
# with the agent incarnation it was reported for: the task's per-incarnation busy
# gen (bin/fm-busy-lib.sh, state/<id>.busy-gen), which changes exactly when the
# agent is replaced, so a repeat is absorbed only while BOTH still match, a read
# that stops being gone still drops it, and no other reset site has to know this
# file exists. The incarnation half re-arms a relaunch: a successor's own later
# death is reported in full even when its dead display hashes identically to the
# reported one. Only when no incarnation token is readable for the task does the
# pane hash stand in as the discriminator - an unreadable token must never mean
# re-report on every threshold, so that fallback keeps today's hash-keyed absorb
# for a reported display. Under one unchanged incarnation a dead pane's static
# display absorbs on every threshold either way.
# A first `dead` or `missing` report for an eligible ship or scout is replaced
# by one crew_auto_relaunch attempt and its check wake, under the same
# once-marker. A successful relaunch on the hash fallback keys the marker to the
# successor's spawn generation instead: the successor can die into a
# byte-identical dead display with no live read in between, and the old hash
# would absorb that death without spending the next attempt or, past the bound,
# the ordinary report. A failed relaunch is keyed to the identity the next
# probe reads, so that same dead agent is absorbed rather than retried.
# Returns 0 when it has handled the window, 1 to escalate on the unchanged path.
wedge_dead_record() {  # <window> <since-file> <triage-label> <idle-age> <pane-hash> <task>
  local win=$1 since_file=$2 label=$3 age=$4 hash=$5 task=$6 key marker agent_state detail reason gen id successor next expected_gen
  window_key_into key "$win"
  marker="$STATE/.dead-reported-$key"
  expected_gen=$(fm_meta_get "$STATE/$task.meta" spawn_gen 2>/dev/null || true)
  agent_state=$(fm_backend_agent_state "$(window_backend "$win")" "$win" 2>/dev/null) || agent_state=unreadable
  case "$agent_state" in
    dead) detail='the endpoint is still there with no agent running in it' ;;
    missing) detail='the recorded endpoint is gone' ;;
    *) rm -f "$marker"; return 1 ;;
  esac
  # Re-arm the idle timer on BOTH paths below, so the backend probe above stays on
  # its once-per-STALE_ESCALATE_SECS budget instead of running on every poll.
  fm_watch_now > "$since_file"
  id=$hash
  if gen=$(fm_busy_current_gen "$STATE" "$task"); then
    id=$gen
  else
    gen=''
  fi
  if [ "$(cat "$marker" 2>/dev/null || true)" = "$agent_state $id" ]; then
    triage_log "absorbed $label (agent $agent_state, already reported once, idle ${age}s): $win"
    return 0
  fi
  CREW_RELAUNCH_NOTE=''
  if crew_auto_relaunch "$win" "$task" "$age" "$agent_state" "$expected_gen"; then
    fm_wake_append check "$CREW_RELAUNCH_KEY" "$CREW_RELAUNCH_REASON" || exit 1
    successor=$id
    if [ "$CREW_RELAUNCH_OK" != 1 ]; then
      successor=$hash
      if next=$(fm_busy_current_gen "$STATE" "$task"); then
        successor=$next
      fi
    elif [ -z "$gen" ]; then
      successor=$(fm_meta_get "$STATE/$task.meta" spawn_gen 2>/dev/null || true)
      successor="relaunched:${successor:-$CREW_RELAUNCH_KEY}"
    fi
    printf '%s %s' "$agent_state" "$successor" > "$marker"
    clear_write_tracking "$key"
    wake "$CREW_RELAUNCH_REASON"
    return 0
  fi
  reason="stale: $win (idle ${age}s, agent $agent_state - $detail, so this is not a wedge; reported once and not re-escalated while it stays that way - reconcile this record, and check for unlanded work before any cleanup${CREW_RELAUNCH_NOTE})"
  # Append before the marker, for the reason stale_wait_record gives: a marker
  # written ahead of a failed append outlives it, and the next sighting would then
  # absorb the retry - the one way this bound could swallow the report outright
  # rather than deliver it once.
  stale_wake_append "$win" "$reason" || exit 1
  printf '%s %s' "$agent_state" "$id" > "$marker"
  clear_write_tracking "$key"
  wake "$reason"
}

# A guard file is trusted only when it is a regular file, not a symlink, owned
# by the watcher's own user, and writable by nobody else, so no other account
# can choose what this watcher executes.
wedge_guard_file_trusted() {  # <path>
  local f=$1 mode
  [ -f "$f" ] && [ ! -L "$f" ] && [ -O "$f" ] || return 1
  mode=$(fm_pr_file_mode "$f") || return 1
  case "$mode" in ''|*[!0-7]*) return 1 ;; esac
  [ $(( 8#$mode & 8#022 )) -eq 0 ]
}

# Opt-in operator evidence for a pane about to wedge-escalate: the caller
# docs/jev-guards.md describes for a CRITICAL verdict. OFF unless the home
# creates config/wedge-evidence-guards, and that one existence test is what
# keeps an unconfigured home identical to having no consult at all: no guard
# runs, no record is written, and the ladder, timing and wording are unchanged.
# The file lists one absolute guard executable path per line; blank lines and
# `#` comments are skipped. The file and every listed executable must pass
# wedge_guard_file_trusted, so guard commands come only from trusted home
# config; an untrusted file or entry is skipped with a triage line.
# Each guard runs directly (no shell, no eval) as `<guard> --json`, with the
# task id and endpoint in FM_GUARD_TASK and FM_GUARD_ENDPOINT, stdin closed and
# stderr discarded, bounded by FM_WEDGE_GUARD_TIMEOUT_SECS. Its stdout must be
# exactly one JSON object whose `status` is a string and whose `recommendation`
# is a non-empty string. Only `status` CRITICAL counts; a timeout, non-zero
# exit, malformed output, OK, WARNING or UNKNOWN is no answer, and the next
# guard is asked. The first CRITICAL answer is printed as a record of the
# guard's file name and the first line of its recommendation, joined with US
# (\037) like wait_record, with control characters removed and capped at 160
# characters so it fits one wake reason. The answer is evidence only: it can defer
# one window through wedge_defer_guard and name itself in the wake, and it never
# authorizes a decision, merge, cleanup or any other action.
wedge_guard_evidence() {  # <task> <window> -> one guard record on stdout
  local task=$1 win=$2 cfg guard out verdict timeout
  cfg="$CONFIG/wedge-evidence-guards"
  [ -e "$cfg" ] || return 1
  if ! wedge_guard_file_trusted "$cfg"; then
    triage_log "refused untrusted config/wedge-evidence-guards (must be a regular file owned by this user and not group or world writable)"
    return 1
  fi
  timeout=$FM_WEDGE_GUARD_TIMEOUT_SECS
  case "$timeout" in ''|*[!0-9]*|0) timeout=5 ;; esac
  while IFS= read -r guard || [ -n "$guard" ]; do
    case "$guard" in ''|'#'*) continue ;; esac
    case "$guard" in
      /*) ;;
      *) triage_log "skipped wedge guard '$guard' (not an absolute path)"; continue ;;
    esac
    if ! wedge_guard_file_trusted "$guard" || [ ! -x "$guard" ]; then
      triage_log "skipped wedge guard $guard (not a trusted executable owned by this user)"
      continue
    fi
    out=$(fm_run_timed "$timeout" env "FM_GUARD_TASK=$task" "FM_GUARD_ENDPOINT=$win" \
      "$guard" --json </dev/null 2>/dev/null) || continue
    verdict=$(printf '%s' "$out" | jq -rs '
      if length == 1 and (.[0] | type) == "object"
         and (.[0].status | type) == "string"
         and (.[0].recommendation | type) == "string"
      then .[0].status + "\t"
           + (.[0].recommendation | split("\n")[0] | gsub("[[:cntrl:]]"; " ") | .[0:160])
      else empty end' 2>/dev/null) || continue
    case "$verdict" in
      CRITICAL$'\t'*[![:space:]]*) ;;
      *) continue ;;
    esac
    printf '%s\037%s' "${guard##*/}" "${verdict#*$'\t'}"
    return 0
  done < "$cfg"
  return 1
}

# Defer ONE wedge escalation on a guard's CRITICAL answer, the same deferral
# shape as wedge_defer_wait: the idle timer restarts so the next window asks
# again, and the escalation counter is left alone. Unlike the waits above, a
# guard is not the worker's own account of its silence, so the run of
# consecutive guard deferrals is capped at FM_WEDGE_GUARD_DEFER_MAX and counted
# in the .guard-deferrals-<key> record next to the other wedge-window records,
# never in memory, so a watcher restart keeps the count. At the cap this
# returns 1 and the caller escalates, naming the guard and its reason; that
# escalation, like every other reset of the window, ends the run
# (clear_write_tracking), so a guard that says CRITICAL forever still lets
# the lane escalate once every cap+1 windows.
wedge_defer_guard() {  # <window> <since-file> <triage-label> <idle-age> <guard-record>
  local win=$1 since_file=$2 label=$3 age=$4 record=$5 key countf n max
  window_key_into key "$win"
  countf="$STATE/.guard-deferrals-$key"
  max=$FM_WEDGE_GUARD_DEFER_MAX
  case "$max" in ''|*[!0-9]*) max=3 ;; esac
  n=$(cat "$countf" 2>/dev/null || true)
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  [ "$n" -lt "$max" ] || return 1
  printf '%s\n' "$((n + 1))" > "$countf" || return 1
  date +%s > "$since_file"
  triage_log "absorbed $label (guard ${record%%$'\037'*} reports CRITICAL, deferral $((n + 1)) of $max, idle ${age}s): $win"
  return 0
}

# Repeat-poll wedge-timer bookkeeping for an already-classified stale hash
# absorbed as provably-working - repairs a missing/corrupt timer (self-heals a
# watcher restart between recording the hash and recording the timer), or
# escalates once STALE_ESCALATE_SECS have elapsed. Shared by both places a hash
# can be absorbed this way: the plain non-terminal path, and the
# stale_is_terminal-overridden path (a captain-relevant status-log line that an
# active run/busy pane outranked).
# The wait-evidence consult (wedge_wait_evidence), the worktree write probe, and
# the dead-record probe (wedge_dead_record) run ONLY here, inside the
# at-threshold branch that is about to escalate: on the UNCAPPED path, at most
# one each per window per STALE_ESCALATE_SECS, never on an ordinary poll,
# because the escalation that follows clears the timer they share. The
# crew-state read
# wedge_wait_evidence may take under config/wedge-defer-parked-gate keeps that
# same bound however long the wait lasts, because the deferral it feeds restarts
# the idle timer like every other deferral below; an unconfigured home never
# reaches that read at all. On the UNCAPPED path the wait consult runs first,
# because a pane that can account for its own quiet has nothing to prove through
# its worktree, and the dead-record probe runs last of the three, so the two
# cheaper deferrals keep the panes they already own on their existing bounded
# cadences and only a pane that would otherwise alarm pays for a backend read.
# Under a fired cap the dead-record probe runs first instead, because the cap
# silences escalations only and must never silence a death the operator still
# needs; the caller re-arms the shared timer on its not-dead outcome, so the
# probe keeps that same once-per-STALE_ESCALATE_SECS cadence even though no
# escalation follows here to clear it for it. The rollback-failure sentinel is
# the same contract one step earlier: it silences from the top of this function,
# where it still consults that probe before returning rather than short-circuiting
# ahead of it, and behind the same gate - nothing escalates after it either, so
# there too the probe's own re-arm of the shared idle timer is what paces it.
# The opt-in validating-run consult (wedge_defer_validating) runs after those three,
# so an endpoint with no agent left in it is still reported once even while its
# run executes; its crew-state read keeps the same one-per-threshold bound
# because its deferral restarts the idle timer. A T3 Code window gets one more
# consult after that (wedge_defer_t3code_running): its transcript can stay
# byte-identical through a long tool call, so the shared thread classification
# is rechecked before active work is reported as a wedge. The opt-in operator
# guard consult (wedge_guard_evidence) runs after all of these, so a dead or
# missing endpoint is never deferred by a guard, and a home without
# config/wedge-evidence-guards never reaches it. An opted-in foreground Pi
# stream snapshot is revalidated last, after every deferral and endpoint read
# above, immediately before the wake it authorized is published: a close, a
# fresh progress write, or a replacement request during those reads cancels
# that wake and its count instead of surfacing an obsolete observation.
wedge_timer_check() {  # <window> <since-file> <triage-label> <escalation-count-file> <task> <pane-hash> [dialog-name] [stream snapshot]
  local win=$1 since_file=$2 label=$3 escalation_file=$4 task=$5 hash=$6 dialog=${7-} since age n prev reason evidence guard guard_note
  local stream_snapshot=${8:-} stream_ts stream_detail='' append_status
  local _wkey _wrollback_sentinel _wrb_ts _wrb_cap_reason _wrb_cap_status _wrb_rm_status
  local _wrb_since _wrb_now _wrb_age _wrb_cap_ts _wrb_gate
  window_key_into _wkey "$win"
  # Cap-fire short-circuit: a previous poll wrote a rollback-failure sentinel,
  # from any of the routes that have to defend cap state this state dir would not
  # persist - the cap-marker write whose own rollback also failed, the
  # escalation-count write whose failed write left the ceiling that count
  # bounds unenforceable, or the cap-fire counter reset whose failed reset
  # leaves the saturated counter standing. Within FM_ROLLBACK_SENTINEL_TTL_SECS the wedge path is silent -
  # no wake, no marker write - so the operator observes one failure per
  # wedge-event instead of a wake-queue flood under persistent fs failure.
  # Read only where the cap is configured: with FM_WEDGE_MAX_ESCALATIONS at its
  # default 0 neither this sentinel nor the cap marker below is ever written, so
  # a leftover from an earlier configured run must not keep silencing a window
  # whose operator has turned the cap back off.
  _wrollback_sentinel="$STATE/.wedge-rollback-failed-$_wkey"
  if [ "$FM_WEDGE_MAX_ESCALATIONS" -gt 0 ] && [ -e "$_wrollback_sentinel" ]; then
    _wrb_ts=$(head -1 "$_wrollback_sentinel" 2>/dev/null | awk '{print $1}')
    _wedge_cap_int _wrb_ts "$_wrb_ts" 0 0
    fm_watch_now _wrb_now
    if [ "$_wrb_ts" -ne 0 ] && [ $(( _wrb_now - _wrb_ts )) -lt "$FM_ROLLBACK_SENTINEL_TTL_SECS" ]; then
      # A ceiling on escalations is not a ceiling on detecting a dead worker, so
      # this silence consults the same probe the cap marker consults below rather
      # than returning ahead of it: an agent that exits while its pane keeps
      # rendering the identical frame is still reported once for the TTL. That
      # probe sits behind the same STALE_ESCALATE_SECS gate the uncapped ladder
      # escalates behind, and its own re-arm of the shared idle timer - the
      # caller's on its not-dead outcome here, its own on the death it reports -
      # is what advances that gate, so a silenced window pays one backend read
      # and one line here per STALE_ESCALATE_SECS rather than one of each per
      # poll for the whole TTL. An unreadable idle timer is repaired and probed
      # at once, exactly as the uncapped ladder below repairs and absorbs it: a
      # sentinel must never be the reason a silenced window stops learning
      # whether its worker is alive, and the repair is what lets the gate bound
      # that probe afterwards.
      _wrb_gate=1
      _wrb_age=0
      _wrb_since=$(cat "$since_file" 2>/dev/null || true)
      case "$_wrb_since" in
        ''|*[!0-9]*)
          clear_write_tracking "$_wkey"
          { printf '%s\n' "$_wrb_now" > "$since_file"; } 2>/dev/null || true
          ;;
        *)
          _wrb_age=$(( _wrb_now - _wrb_since ))
          [ "$_wrb_age" -ge "$STALE_ESCALATE_SECS" ] || _wrb_gate=0
          ;;
      esac
      if [ "$_wrb_gate" -eq 1 ]; then
        triage_log "wedge_timer_check: rollback-failed sentinel active for $win (TTL $FM_ROLLBACK_SENTINEL_TTL_SECS); escalations silenced to prevent queue-flood under persistent fs failure; operator can rm the sentinel for immediate re-engagement"
        wedge_dead_record "$win" "$since_file" "$label" "$_wrb_age" "$hash" "$task" \
          || { fm_watch_now _wrb_now; printf '%s\n' "$_wrb_now" > "$since_file"; }
      fi
      return 0
    fi
    rm -f "$_wrollback_sentinel"
  fi
  since=$(cat "$since_file" 2>/dev/null || true)
  case "$since" in
    ''|*[!0-9]*)
      # Publish the repaired timer only after its old deferral chains are
      # gone, so observers cannot mistake a new idle window for the old chain.
      clear_write_tracking "$_wkey"
      date +%s > "$since_file"
      triage_log "absorbed $label timer reset: $win"
      ;;
    *)
      fm_watch_now age
      age=$(( age - since ))
      if [ "$age" -ge "$STALE_ESCALATE_SECS" ]; then
        # The cap marker a fired cap wrote for this WINDOW silences further
        # wedge escalations within FM_CAP_HORIZON_SECS, so a hash-churning busy
        # pane cannot rebuild the escalation counter on a fresh hash and re-fire
        # PERMANENTLY-WEDGED every FM_WEDGE_MAX_ESCALATIONS polls. Honored until
        # the horizon elapses; after that the marker is stale and a new wedge
        # re-fires.
        # The dead-record probe is consulted BEFORE the silence, because a
        # ceiling on escalations is not a ceiling on detecting a dead worker:
        # an agent that exits while its pane keeps rendering the identical frame
        # would otherwise never be reported again for the rest of the horizon.
        # The probe bounds itself through .dead-reported-<key> and re-arms the
        # idle timer on the death it reports, so a death is still delivered
        # exactly once rather than once per poll, and the caller re-arms that
        # timer on its not-dead outcome because no escalation follows here to
        # clear it: the probe keeps its once-per-STALE_ESCALATE_SECS cadence
        # across the whole horizon instead of paying a backend read per poll.
        # Every deferral and the cap fire itself stay behind this check, so no
        # re-surface wake or duplicate terminal row can slip through the cap.
        # The marker is read only where the cap is configured, so a leftover from
        # an earlier configured run cannot silence a window once the cap is off.
        if [ "$FM_WEDGE_MAX_ESCALATIONS" -gt 0 ] && _wedge_cap_marker_stands "$_wkey"; then
          wedge_dead_record "$win" "$since_file" "$label" "$age" "$hash" "$task" \
            || { fm_watch_now _wrb_now; printf '%s\n' "$_wrb_now" > "$since_file"; }
          return 0
        fi
        if evidence=$(wedge_wait_evidence "$task") &&
           wedge_defer_wait "$win" "$since_file" "$label" "$age" "$evidence"; then
          return 0
        fi
        if crew_worktree_written_since "$task" "$STATE" "$since_file"; then
          wedge_defer_writing "$win" "$since_file" "$label" "$age"
          return 0
        fi
        if wedge_dead_record "$win" "$since_file" "$label" "$age" "$hash" "$task"; then
          return 0
        fi
        if wedge_defer_validating "$win" "$since_file" "$label" "$age" "$task"; then
          return 0
        fi
        if wedge_defer_t3code_running "$win" "$since_file" "$label" "$age"; then
          return 0
        fi
        guard_note=''
        if guard=$(wedge_guard_evidence "$task" "$win"); then
          if wedge_defer_guard "$win" "$since_file" "$label" "$age" "$guard"; then
            return 0
          fi
          guard_note="; guard ${guard%%$'\037'*} still reports CRITICAL (${guard#*$'\037'}) after its consecutive-deferral cap, so recheck the lane"
        fi
        if [ -n "$stream_snapshot" ]; then
          # Deferral and endpoint reads can outlive a request. Revalidate after
          # those reads, immediately before this observation authorizes a wake.
          if ! busy_stream_snapshot_current "$task" "$stream_snapshot"; then
            wedge_episode_end "$_wkey"
            rm -f "$STATE/.model-stream-episode-$_wkey"
            clear_write_tracking "$_wkey"
            return 0
          fi
          read -r _ _ _ stream_ts <<< "$stream_snapshot"
          stream_detail=", model stream silent for $(( $(date +%s) - stream_ts ))s (foreground request)"
        fi
        # The count is cap state - the only state the ceiling below is computed
        # from - so whatever the counter file holds is validated to a count here,
        # like every other marker this ladder reads, rather than reaching the
        # arithmetic as whatever bytes a partial write left in it.
        prev=$(cat "$escalation_file" 2>/dev/null || true)
        _wedge_cap_int prev "$prev" 0 0
        n=$(( prev + 1 ))
        # A stream observation writes its count only after the guarded append,
        # so a close, progress, or replacement during the publication lock wait
        # cannot leave an escalation counted for a wake that never went out.
        [ -n "$stream_snapshot" ] || wedge_write_escalation_count "$win" "$_wkey" "$escalation_file" "$since_file" "$n"
        reason="stale: $win (idle ${age}s, possible wedge, escalation $n$stream_detail$guard_note)"
        if [ "$n" -ge "$FM_WEDGE_DEMAND_INSPECT_COUNT" ]; then
          reason="stale: $win (idle ${age}s, possible wedge, escalation $n$stream_detail, demand-deep-inspection: same pane has wedge-escalated $n times in a row - do not re-absorb on the run-step/pane state alone$guard_note)"
        fi
        # Cap-fire block: when FM_WEDGE_MAX_ESCALATIONS is configured above 0
        # and the per-window escalation counter has reached the bound, emit
        # ONE terminal wake (PERMANENTLY-WEDGED) and write the WINDOW-scoped
        # cap marker so subsequent polls for this window short-circuit on the
        # marker check whatever hash they render. The terminal wake carries the
        # same evidence the escalation it replaces would have carried, because
        # it is the only one this window publishes for the rest of the horizon.
        # Every cap-state write on this route - the escalation count above, the
        # cap marker, and the escalation-counter reset the fire ends its episode
        # with - takes that one three-tier defence, so a state dir that refuses
        # any of them is never walked past with cap state it did not take: roll
        # the cap state back rather than amplify a single write failure into a
        # queue flood, and where the rollback itself fails write a transient
        # sentinel so the next polls stay silent for FM_ROLLBACK_SENTINEL_TTL_SECS.
        if [ "$FM_WEDGE_MAX_ESCALATIONS" -gt 0 ] && [ "$n" -ge "$FM_WEDGE_MAX_ESCALATIONS" ]; then
          _wrb_cap_reason="$reason, PERMANENTLY-WEDGED: FM_WEDGE_MAX_ESCALATIONS=$FM_WEDGE_MAX_ESCALATIONS reached - no further wedge escalations for this WINDOW while its cap marker stands: until FM_CAP_HORIZON_SECS elapses, the crew resumes, or the operator manually removes STATE/.wedge-permanent-<key>"
          _wrb_cap_reason=$(stale_reason_naming_dialog "$_wrb_cap_reason" "$dialog")
          _wrb_cap_status=0
          if [ -n "$stream_snapshot" ]; then
            _wedge_cap_terminal_append "$win" "$_wkey" "$_wrb_cap_reason" busy_stream_snapshot_current "$task" "$stream_snapshot" || _wrb_cap_status=$?
          else
            _wedge_cap_terminal_append "$win" "$_wkey" "$_wrb_cap_reason" || _wrb_cap_status=$?
          fi
          if [ -n "$stream_snapshot" ] && [ "$_wrb_cap_status" -eq 5 ]; then
            # The snapshot changed under the lock wait, so this terminal wake
            # belongs to an observation that no longer stands: discard it and
            # its count exactly like a rejected escalation append.
            wedge_episode_end "$_wkey"
            rm -f "$STATE/.model-stream-episode-$_wkey"
            clear_write_tracking "$_wkey"
            return 0
          fi
          if [ "$_wrb_cap_status" -eq 3 ]; then
            triage_log "wedge cap for $win already has an unacknowledged PERMANENTLY-WEDGED wake queued; suppressing the duplicate terminal wake"
          elif [ "$_wrb_cap_status" -eq 4 ]; then
            triage_log "wedge cap could not hold the wake-queue append lock for $win, no cap marker written (next poll will retry)"
            exit 1
          elif [ "$_wrb_cap_status" -ne 0 ]; then
            triage_log "wedge fm_wake_append FAILED for cap on $win, no cap marker written (next poll will retry)"
            exit 1
          fi
          # A stream observation deferred its count until its guarded terminal
          # append was published; commit it before the cap marker supersedes it.
          [ -z "$stream_snapshot" ] || wedge_write_escalation_count "$win" "$_wkey" "$escalation_file" "$since_file" "$n"
          fm_watch_now _wrb_cap_ts
          if ! { printf '%s\n' "$_wrb_cap_ts" > "$STATE/.wedge-permanent-$_wkey"; } 2>/dev/null; then
            _wrb_rm_status=0
            _wedge_cap_rollback "$_wkey" "$escalation_file" "$since_file" || _wrb_rm_status=$?
            case "$_wrb_rm_status" in
              2) triage_log "wedge cap-marker write FAILED AND rollback AND sentinel write ALL FAILED on $win - no queue-flood suppression; operator MUST intervene"; exit 1 ;;
              1) triage_log "wedge cap-marker write FAILED AND rollback ALSO FAILED on $win - sentinel set (TTL $FM_ROLLBACK_SENTINEL_TTL_SECS); no wake-amplification"; exit 1 ;;
              *) triage_log "wedge cap-marker write FAILED on $win - cap state rolled back"; exit 1 ;;
            esac
          fi
          wedge_episode_end "$_wkey" 1
          clear_write_tracking "$_wkey"
          # The reset is cap state like the count write above it, and the one
          # whose failure the horizon would otherwise hide: it is what lets the
          # count climb a fresh 1..N once the cap marker expires, so a state dir
          # that refuses it leaves the counter saturated at the bound and the
          # first post-horizon threshold would re-fire this terminal silence
          # instead of escalating. The cycle ends in every failure tier, so the
          # capped wake never goes out inline off a reset that failed; the durable
          # terminal row this fire already queued stands for the drain.
          if ! { : > "$escalation_file"; } 2>/dev/null; then
            _wrb_rm_status=0
            _wedge_cap_rollback "$_wkey" "$escalation_file" "$since_file" || _wrb_rm_status=$?
            case "$_wrb_rm_status" in
              2) triage_log "wedge escalation-counter reset FAILED AND rollback AND sentinel write ALL FAILED on $win - the counter stays saturated once the marker's horizon elapses; operator MUST intervene"; exit 1 ;;
              1) triage_log "wedge escalation-counter reset FAILED AND rollback ALSO FAILED on $win - sentinel set (TTL $FM_ROLLBACK_SENTINEL_TTL_SECS); no wake-amplification"; exit 1 ;;
              *) triage_log "wedge escalation-counter reset FAILED on $win - escalation count rolled back; the cap marker stands, so this window stays silent until its horizon (FM_CAP_HORIZON_SECS) elapses or an episode-ending route releases it (an operator can delete the marker to re-engage at once)"; exit 1 ;;
            esac
          fi
          triage_log "wedge permanently capped: $win (escalation $n, max $FM_WEDGE_MAX_ESCALATIONS, hash ${hash:0:12})"
          [ "$_wrb_cap_status" -eq 3 ] || wake "$_wrb_cap_reason"
          return 0
        fi
        reason=$(stale_reason_naming_dialog "$reason" "$dialog")
        if [ -n "$stream_snapshot" ]; then
          append_status=0
          fm_wake_append_guarded busy_stream_snapshot_current stale "$win" "$reason" "$task" "$stream_snapshot" || append_status=$?
          if [ "$append_status" -eq 3 ]; then
            wedge_episode_end "$_wkey"
            rm -f "$STATE/.model-stream-episode-$_wkey"
            clear_write_tracking "$_wkey"
            return 0
          fi
          [ "$append_status" -eq 0 ] || exit 1
          ledger_task_stalled "$win" "$reason"
          wedge_write_escalation_count "$win" "$_wkey" "$escalation_file" "$since_file" "$n"
        else
          stale_wake_append "$win" "$reason" || exit 1
        fi
        # The ladder's own step, not an episode end: this pane is still wedged,
        # so the idle timer restarts for the next rung of the same escalation
        # count and the cap that fired stays exactly where it is.
        rm -f "$since_file"
        clear_write_tracking "$_wkey"
        wake "$reason"
      fi
      ;;
  esac
}

# wedge_defer_t3code_running: the T3 Code consult of the wedge ladder. A T3
# window's capture is the thread's messages plus a session line, so it stays
# byte-identical through a long tool call where a pane would keep repainting;
# a still-running session is therefore read from the server itself before the
# quiet transcript is reported. Only the adapter's `running` word defers,
# covering V2's running turn and waiting post-turn drain. Starting, settled,
# failed, missing, and unreadable threads keep the unchanged escalation.
# The deferral is itself bounded by BUSY_TURN_MAX_SECS, measured from the latest
# run boundary T3 records: a turn or post-turn drain that has lasted that long
# without a newer boundary escalates like any
# busy pane past the bound, and a missing turn timestamp never defers.
# Returns 0 when it has handled the window, 1 to escalate on the unchanged path.
wedge_defer_t3code_running() {  # <window> <since-file> <triage-label> <idle-age>
  local win=$1 since_file=$2 label=$3 age=$4 turn_age
  [ "$(window_backend "$win")" = t3code ] || return 1
  fm_backend_source t3code || return 1
  [ "$(fm_backend_t3code_probe "$win")" = running ] || return 1
  turn_age=$(fm_backend_t3code_turn_age "$win") || return 1
  [ "$turn_age" -lt "$BUSY_TURN_MAX_SECS" ] || return 1
  clear_write_tracking "$(window_key "$win")"
  date +%s > "$since_file"
  triage_log "absorbed $label (T3 session still running, turn ${turn_age}s, idle ${age}s), timer reset: $win"
  return 0
}

# busy_turn_over_age: 0 iff the last completed turn or explicit native-harness
# progress is at least BUSY_TURN_MAX_SECS old. Progress is actual observed model
# or tool activity, never a timer or a busy footer. It does not emit a wake or
# change semantic busy state. Before either marker exists, age the spawn record.
# The caller checks busy state and routes a crossed bound through inspection.
busy_turn_over_age() {  # <task>
  local task=$1 f progress harness snapshot gen request ts age model_ts model_age
  BUSY_STREAM_SNAPSHOT=
  if [ "$STREAM_SILENT_MAX_SECS" -gt 0 ]; then
    harness=$(grep '^harness=' "$STATE/$task.meta" 2>/dev/null | cut -d= -f2- || true)
    if snapshot=$(fm_busy_stream_read "$STATE" "$task" "$harness"); then
      read -r gen request _ ts <<< "$snapshot"
      age=$(( $(date +%s) - ts ))
      if [ "$age" -ge "$STREAM_SILENT_MAX_SECS" ]; then
        BUSY_STREAM_SNAPSHOT=$snapshot
        return 0
      fi
    fi
  fi
  f="$STATE/$task.turn-ended"
  [ -e "$f" ] || f="$STATE/$task.meta"
  progress="$STATE/$task.progress"
  if [ -f "$progress" ] && [ "$progress" -nt "$f" ]; then f="$progress"; fi
  age_of_into age "$f"
  if [ "$STREAM_SILENT_MAX_SECS" -gt 0 ] &&
     model_ts=$(fm_busy_model_progress_ts "$STATE" "$task" "$harness"); then
    model_age=$(( $(date +%s) - model_ts ))
    if [ "$model_age" -ge 0 ] && [ "$model_age" -lt "$age" ]; then
      age=$model_age
    fi
  fi
  [ "$age" -ge "$BUSY_TURN_MAX_SECS" ]
}

busy_stream_snapshot_current() {  # <task> <observed snapshot>
  local harness current gen request ts
  [ "$STREAM_SILENT_MAX_SECS" -gt 0 ] || return 1
  harness=$(grep '^harness=' "$STATE/$1.meta" 2>/dev/null | cut -d= -f2- || true)
  current=$(fm_busy_stream_read "$STATE" "$1" "$harness") || return 1
  [ "$current" = "$2" ] || return 1
  read -r gen request _ ts <<< "$current"
  [ "$(( $(date +%s) - ts ))" -ge "$STREAM_SILENT_MAX_SECS" ]
}

# Absorb a stale pane under a declared external-wait pause (paused:) or a
# dead-agent captain-held transfer. Non-overdue waits re-surface every
# PAUSE_RESURFACE_SECS; an overdue pause opens a keyed blocked decision and stays
# quiet until the worker writes another status event. Called on any
# stale poll once pause_state_class permits the bounded cadence, so it must be
# cheap: it NEVER re-reads crew state. The re-surface age is anchored on the
# status file mtime, not a per-hash marker, so a churny idle pane (a ticking
# clock, a token counter) cannot keep resetting the cadence the way a hash-tied
# timer would. The bounded re-surface itself is the shared resurface_absorbed
# above, throttled by this window's own .paused-resurfaced-<key> marker. Advances
# the stale suppressor to <hash> and flags the key paused.
#
# The recheck distinguishes the declared dependency from a captain decision:
# the legacy external-wait wording for paused: (bin/fm-classify-lib.sh), and the
# captain themself for a verified hold. Only the captain-held verb takes the second
# wording; a caller that reached the bounded cadence off pause tracking alone, with
# no declaring verb left on the log, keeps the external-wait wording it always had.
handle_paused_stale() {  # <window> <task> <hash>
  local win=$1 task=$2 h=$3 key statusf mtime age detail reason declaration last until now min_age rc snapshot pause_age
  window_key_into key "$win"
  pause_overdue_reconcile "$task" "$STATE/$task.status"; rc=$?
  if [ "$rc" -eq 0 ]; then
    triage_log "absorbed stale (overdue pause decision remains open): $win"
    return 0
  fi
  printf '%s' "$h" > "$STATE/.stale-$key"
  : > "$STATE/.paused-$key"
  wedge_episode_end "$key"
  clear_write_tracking "$key"
  statusf="$STATE/$task.status"
  snapshot="$(stat_devino "$statusf"):$(_fm_status_file_size "$statusf")"
  mtime=$(stat_mtime "$statusf")
  case "$mtime" in ''|*[!0-9]*) mtime=$(fm_watch_now) ;; esac
  now=$(fm_watch_now)
  age=$(( now - mtime ))
  status_declared_wait_line_into last "$statusf"
  min_age=$PAUSE_RESURFACE_SECS
  declaration="declared:$(fm_wake_signal_sig "$statusf" || true)"
  pause_age=$(status_pause_age "$last" "$age" "$now")
  if status_is_paused "$last" && status_pause_is_overdue "$last" "$pause_age" "$now"; then
    detail="paused, wait overdue"
    reason="paused ${pause_age}s, wait overdue - decide or release"
    declaration="$declaration:overdue"
    min_age=0
  elif status_is_captain_held "$last"; then
    if away_record_present; then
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
  if [ "$detail" = "paused, wait overdue" ]; then
    resurface_absorbed "$win" "$STATE/.paused-resurfaced-$key" "$age" "stale: $win ($reason)" "$declaration" "$min_age" "$statusf" "blocked [key=paused-overdue-$task]: paused ${pause_age}s, wait overdue - decide or release" "$STATE/.paused-overdue-$task" "$snapshot"
  else
    resurface_absorbed "$win" "$STATE/.paused-resurfaced-$key" "$age" "stale: $win ($reason)" "$declaration" "$min_age"
  fi
  triage_log "absorbed stale ($detail, age ${age}s): $win"
}

# Apply the busy-pane completed-turn bound to a window whose bound has already
# crossed, honoring the task's declared external wait. Prints/queues
# nothing itself; it only chooses which absorber owns the crossed bound.
# 0 when the declared-pause cadence took the pane, 1 when the wedge timer did.
#
# A busy pane past BUSY_TURN_MAX_SECS is normally a wedge suspect because a hung
# foreground call can hide behind a busy signature. A `paused:` declaration or
# verified captain-held transfer instead identifies that live foreground call as
# the expected external wait. The caller has already confirmed liveness through
# the busy verdict, so this exception does not suppress undeclared wedges or
# alter the separate non-busy classification. handle_paused_stale keeps the
# exception bounded by re-surfacing it once per PAUSE_RESURFACE_SECS.
# A pane that declared nothing falls through to the shared wedge timer, which,
# in a home that armed config/wedge-defer-parked-gate, applies the same rule to
# the one wait a busy pane cannot declare: a validation gate of its own awaiting
# a supervisor decision that is still open also takes the bounded recheck rather
# than the ladder, because who owes that answer does not depend on what the pane
# is rendering, and the recheck names that supervisor and the action that clears
# it. An unconfigured home keeps the unchanged ladder there.
# Away mode remains daemon-owned and receives the undecorated wake identity for
# its own classification, which is why the declaration is read before the afk
# branch rather than after it.
busy_turn_bound_check() {  # <window> <task> <hash> <since-file> <escalation-file> [dialog-name]
  local win=$1 task=$2 h=$3 since_file=$4 escalation_file=$5 dialog=${6-} key statusf declared
  local stream_episode stream_snapshot=$BUSY_STREAM_SNAPSHOT label="busy (no completed turn)"
  statusf="$STATE/$task.status"
  if pause_overdue_reconcile "$task" "$statusf"; then
    wedge_episode_end "$(window_key "$win")"
    clear_write_tracking "$(window_key "$win")"
    return 0
  fi
  if watch_in_declared_wait "$statusf"; then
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
      # deferral chains are cleared exactly as handle_paused_stale clears
      # them, so an undeclared busy phase that had already started the timer does
      # not resume its count the moment the declaration is lifted. Normal-mode
      # pause tracking stays unwritten here, exactly as the idle away-mode handoff
      # leaves it, because the daemon owns that bookkeeping.
      window_key_into key "$win"
      wedge_episode_end "$key"
      clear_write_tracking "$key"
      declared="declared:$(fm_wake_signal_sig "$statusf" || true)"
      if captain_held_silenced "$(status_declared_wait_line "$statusf")"; then
        printf '%s' "$declared" > "$STATE/.stale-$key"
        triage_log "absorbed busy over-age pane (captain-held, never rechecked while the away-posture record exists): $win"
        return 0
      fi
      if [ "$(cat "$STATE/.stale-$key" 2>/dev/null || true)" != "$declared" ]; then
        stale_wake_append "$win" "stale: $win" || exit 1
        printf '%s' "$declared" > "$STATE/.stale-$key"
        wake "stale: $win"
      fi
      return 0
    fi
    handle_paused_stale "$win" "$task" "$h"
    return 0
  fi
  stream_episode="$STATE/.model-stream-episode-$(window_key "$win")"
  if [ -n "$stream_snapshot" ]; then
    if [ "$(cat "$stream_episode" 2>/dev/null || true)" != "$stream_snapshot" ]; then
      wedge_episode_end "$(window_key "$win")"
      clear_write_tracking "$(window_key "$win")"
      printf '%s' "$stream_snapshot" > "$stream_episode"
    fi
    label="busy (model stream silent)"
  else
    if [ -e "$stream_episode" ]; then
      wedge_episode_end "$(window_key "$win")"
      clear_write_tracking "$(window_key "$win")"
    fi
    rm -f "$stream_episode"
  fi
  wedge_timer_check "$win" "$since_file" "$label" "$escalation_file" "$task" "$h" "$dialog" "$stream_snapshot"
  return 1
}

clear_pause_state() {  # <window-key>
  local key=$1
  rm -f "$STATE/.paused-$key" "$STATE/.paused-rechecked-$key" "$STATE/.paused-resurfaced-$key"
}

# The hash-scoped half of clear_pause_tracking: the stale suppressor, its wedge
# timer, escalation count, and any cap markers that episode fired, and both
# deferral chains the timer can take - the write- and validating-deferral
# chains and the wait-deferral throttle.
# Split out so a caller
# that must keep a window's DECLARATION-scoped pause state - its .paused-* flag,
# recheck, and re-surface throttle - can still reset the per-hash half alone.
clear_stale_hash_tracking() {  # <window-key>
  local key=$1
  clear_write_tracking "$key"
  wedge_episode_end "$key"
  rm -f "$STATE/.stale-$key" \
    "$STATE/.waiting-resurfaced-$key"
}

# The away daemon copies a dialog name off a self-handled stale wake into this
# file, keyed the same way as its persistence marker. A later poll that does
# not show the picker removes it, so a closed picker is not named on the wedge
# that marker still ages toward. The test for the file runs first and forks
# nothing when there is none.
clear_dialog_suffix() {  # <task>
  local key=${1-}
  [ -n "$key" ] || return 0
  key=${key//:/_}
  key=${key//\//_}
  key=${key//./_}
  [ -e "$STATE/.subsuper-dialog-$key" ] || return 0
  rm -f "$STATE/.subsuper-dialog-$key"
}

# Name a blocking dialog on a plain stale reason or the final wedge escalation,
# the only two reasons that carry it. The name stays inside the one
# parenthetical, after every clause already there, because the away daemon
# matches "idle *s, possible wedge, escalation *" as a prefix. A reason with no
# parenthetical gains one.
stale_reason_naming_dialog() {  # <reason> [dialog-name]
  local reason=$1 name=${2-}
  [ -n "$name" ] || { printf '%s' "$reason"; return 0; }
  case "$reason" in
    *\)) printf '%s' "${reason%)}" ", blocked-on-prompt: $name)" ;;
    *) printf '%s' "$reason (blocked-on-prompt: $name)" ;;
  esac
}

clear_pause_tracking() {  # <window-key>
  local key=$1
  clear_pause_state "$key"
  clear_stale_hash_tracking "$key"
}

# Keep the overdue decision open until the worker appends another status event.
# Without config/pause-ceiling every marker reads as absent.
pause_overdue_reconcile() {  # <task> <status-file> -> 0 unchanged, 1 cleared or absent
  local task=$1 statusf=$2 marker="$STATE/.paused-overdue-$1" identity marker_identity offset actual added line verb key append_rc resume=0 prior_pause new_pause pause_line pause_verb=${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT} resolve_verb=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT} legacy_re="^[[:space:]]*(${FM_CAPTAIN_RE:-$FM_CLASSIFY_CAPTAIN_RE_DEFAULT})"
  fm_pause_ceiling_enabled || return 1
  [ -f "$marker" ] || return 1
  [ -f "$statusf" ] || { rm -f "$marker"; return 1; }
  identity=$(stat_devino "$statusf") || return 0
  IFS=: read -r marker_identity offset < "$marker" || [ -n "$offset" ] || { rm -f "$marker"; return 1; }
  actual=$(_fm_status_file_size "$statusf") || return 0
  case "$offset:$actual" in *[!0-9:]*) rm -f "$marker"; return 1 ;; esac
  if [ "$identity" != "$marker_identity" ] || [ "$actual" -lt "$offset" ]; then
    rm -f "$marker"
    return 1
  fi
  [ "$actual" -gt "$offset" ] || return 0
  added=$(_fm_status_read_span "$statusf" "$offset" "$((actual - offset))") || return 0
  pause_line=$(_fm_status_read_span "$statusf" 0 "$offset" | grep -E "^$pause_verb([[:space:]]|:)" | tail -n 1)
  _fm_status_unstamped "$pause_line" prior_pause
  while IFS= read -r line || [ -n "$line" ]; do
    verb=$(status_line_verb "$line")
    _fm_status_line_is_event "$line" "$legacy_re" || continue
    case "$verb" in
      blocked) ;;
      "$resolve_verb")
        key=$(_fm_decision_key "$line" '') || key=''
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
  fm_wake_status_append_self_announced "$STATE" "$statusf" "$resolve_verb [key=paused-overdue-$task]: worker pause changed"
  append_rc=$?
  [ "$append_rc" -eq 0 ] || [ "$append_rc" -eq 1 ] || return 0
  rm -f "$marker"
  return 1
}

reconcile_overdue_pauses() {
  local marker task statusf
  for marker in "$STATE"/.paused-overdue-*; do
    [ -f "$marker" ] || continue
    task=${marker##*/}; task=${task#.paused-overdue-}
    statusf="$STATE/$task.status"
    pause_overdue_reconcile "$task" "$statusf" || true
  done
}

# A paused external PR-check wait must name an actual, task-bound condition
# source. This local status read never polls GitHub; fm-procevent-when owns the
# check condition and its durable terminal wake. The marker keeps an unchanged
# bad declaration from waking firstmate on every watcher cycle.
# An optional third argument is the task's declared wait line as the caller
# read it just before this call, so the same poll does not read it twice.
external_pr_check_pause_notice() {  # <window> <task> [<declared-wait-line>]
  local win=$1 task=$2 key marker last lower ref='' reason='' state='' bound_ref='' bound_task='' bound_pr=''
  local bound_head='' bound_check='' bound_producer='' expected_head='' expected_check='' expected_producer=''
  local meta_pr='' meta_head='' field note watch_status
  window_key_into key "$win"
  marker="$STATE/.paused-check-$key"
  if [ "$#" -ge 3 ]; then last=$3; else status_declared_wait_line_into last "$STATE/$task.status"; fi
  if ! status_is_paused "$last"; then
    rm -f "$marker"
    return 0
  fi
  lower=$(printf '%s' "$last" | tr '[:upper:]' '[:lower:]')
  case "$lower" in *no-mistakes*) rm -f "$marker"; return 0 ;; esac
  if [[ "$last" =~ check-watch=([^[:space:]]+) ]]; then
    ref=${BASH_REMATCH[1]}
  else
    case "$lower" in
      *'pr check'*|*'github check'*)
        reason="check: external PR check pause has no registered watch for task=$task; arm bin/fm-pr-check-watch.sh and steer its watch_ref to the worker"
        ;;
      *) rm -f "$marker"; return 0 ;;
    esac
  fi
  if [ -n "$ref" ]; then
    case "$last" in
      *'external PR check '*' check-watch='*)
        expected_check=${last#*external PR check }
        expected_check=${expected_check%% check-watch=*}
        ;;
    esac
    if [[ "$last" =~ [[:space:]]head=([0-9a-f]{40}|[0-9a-f]{64})([[:space:]]|$) ]]; then
      expected_head=${BASH_REMATCH[1]}
    fi
    if [[ "$last" =~ [[:space:]]producer=app:([1-9][0-9]*)([[:space:]]|$) ]]; then
      expected_producer=app:${BASH_REMATCH[1]}
    fi
    watch_status=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-pr-check-watch.sh" status "$ref" 2>/dev/null) || watch_status=
    while IFS= read -r field; do
      case "$field" in
        state=*) state=${field#state=} ;;
        watch_ref=*) bound_ref=${field#watch_ref=} ;;
        task=*) bound_task=${field#task=} ;;
        pr=*) bound_pr=${field#pr=} ;;
        head=*) bound_head=${field#head=} ;;
        check=*) bound_check=${field#check=} ;;
        producer=*) bound_producer=${field#producer=} ;;
      esac
    done <<< "$watch_status"
    meta_pr=$(sed -n 's/^pr=//p' "$STATE/$task.meta" 2>/dev/null | tail -1)
    meta_head=$(sed -n 's/^pr_head=//p' "$STATE/$task.meta" 2>/dev/null | tail -1)
    if { [ "$state" = live ] || [ "$state" = result-unhandled ]; } \
      && [ "$bound_ref" = "$ref" ] && [ "$bound_task" = "$task" ] \
      && [ -n "$meta_pr" ] && [ "$bound_pr" = "$meta_pr" ] \
      && { [ -z "$meta_head" ] || [ "$bound_head" = "$meta_head" ]; } \
      && [ -n "$expected_head" ] && [ "$bound_head" = "$expected_head" ] \
      && [ -n "$expected_check" ] && [ "$bound_check" = "$expected_check" ] \
      && [ -n "$expected_producer" ] && [ "$bound_producer" = "$expected_producer" ]; then
      rm -f "$marker"
      return 0
    fi
    reason="check: external PR check pause has no matching live or unhandled watch for task=$task ref=$ref; inspect bin/fm-pr-check-watch.sh status and re-arm or resolve the result"
  fi
  note="$last"$'\n'"$reason"
  [ "$(cat "$marker" 2>/dev/null || true)" != "$note" ] || return 0
  fm_wake_append check "pr-check-watch-$task" "$reason" || return 1
  [ ! -L "$marker" ] || return 1
  (umask 077; printf '%s' "$note" > "$marker") || return 1
  wake "$reason"
}

# Reconcile a declared pause or captain-held status with authoritative crew state.
# After fm-crew-state has fallen back to stopped or unknown, paused classification is
# recovered only for a confidently dead captain-held crew, or for a secondmate, whose
# endpoint liveness this function deliberately never reads. A `paused:` crew whose
# endpoint is confidently dead is not recovered as a pause: PAUSE_CLASS stays none,
# so the caller routes it to the ordinary stale path and the death is surfaced
# instead of being rechecked on the long pause cadence forever (Refs #149).
# Sets PAUSE_CLASS to working|paused|none, PAUSE_AGENT_ALIVE to the backend
# liveness verdict it read (unknown when it read none), and PAUSE_CREW_LINE to the
# fm-crew-state.sh line it read - empty when it answered from the recheck window
# without a read - so that one read also serves parked_gate_notice below.
PAUSE_CLASS=none
PAUSE_CREW_LINE=
PAUSE_AGENT_ALIVE=unknown
pause_state_class() {  # <window> <task>
  local win=$1 task=$2 key last recheck_file agent_alive kind statusf rc
  window_key_into key "$win"
  statusf="$STATE/$task.status"
  pause_overdue_reconcile "$task" "$statusf"; rc=$?
  if [ "$rc" -eq 0 ]; then printf 'paused'; return; fi
  status_declared_wait_line_into last "$statusf"
  recheck_file="$STATE/.paused-rechecked-$key"
  if status_is_paused "$last"; then
    local mtime now age
    mtime=$(stat_mtime "$statusf"); now=$(date +%s)
    case "$mtime" in ''|*[!0-9]*) mtime=$now ;; esac
    age=$(status_pause_age "$last" "$(( now - mtime ))" "$now")
    status_pause_is_overdue "$last" "$age" "$now" && { printf 'paused'; return; }
  fi
  if ! status_is_paused_or_captain_held "$last"; then
    rm -f "$recheck_file"
    PAUSE_CREW_LINE=$(crew_state_line "$task" "$PARKED_GATE_READ_TIMEOUT")
    PAUSE_CLASS=$(crew_line_absorb_class "$PAUSE_CREW_LINE")
    return 0
  fi
  # Read once past the declared-wait gate and reused by both liveness gates below,
  # so a mate's stale poll costs one metadata scan rather than one per gate, and the
  # far more common no-declaration path above still costs none.
  window_kind_into kind "$win"
  if [ -e "$STATE/.paused-$key" ] && age_younger_than "$recheck_file" "$STALE_ESCALATE_SECS"; then
    if [ "$kind" != secondmate ]; then
      agent_alive=$(fm_backend_agent_alive "$(window_backend "$win")" "$win" 2>/dev/null) || agent_alive=unknown
      PAUSE_AGENT_ALIVE=$agent_alive
      if [ "$agent_alive" != dead ]; then
        rm -f "$recheck_file"
        return 0
      fi
      # Confidently dead behind a `paused:` line: not a pause. Only a
      # captain-held transfer keeps the bounded cadence after its agent exits.
      if ! status_is_captain_held "$last"; then
        rm -f "$recheck_file"
        return 0
      fi
    fi
    PAUSE_CLASS=paused
    return 0
  fi
  PAUSE_CREW_LINE=$(crew_state_line "$task" "$PARKED_GATE_READ_TIMEOUT")
  PAUSE_CLASS=$(crew_line_absorb_class "$PAUSE_CREW_LINE")
  if [ "$PAUSE_CLASS" = working ]; then
    rm -f "$recheck_file"
    return 0
  fi
  if [ "$kind" != secondmate ]; then
    agent_alive=$(fm_backend_agent_alive "$(window_backend "$win")" "$win" 2>/dev/null) || agent_alive=unknown
    PAUSE_AGENT_ALIVE=$agent_alive
    if [ "$agent_alive" != dead ]; then
      rm -f "$recheck_file"
      PAUSE_CLASS=none
      return 0
    fi
    # Confidently dead behind a `paused:` line: not a pause, whatever crew
    # state fell back to. Only a captain-held transfer is recovered below.
    if ! status_is_captain_held "$last"; then
      rm -f "$recheck_file"
      PAUSE_CLASS=none
      return 0
    fi
  fi
  # Recover paused classification for a declared wait that authoritative crew state
  # could not name. Reaching here already proves the only two admissible cases: a
  # captain-held crew whose agent the gate above confirmed dead, so no live decision gate
  # is being silenced, or a secondmate, whose endpoint liveness is deliberately never
  # read and so cannot supply that confirmation. Without the mate case a mate's
  # status-declared `captain-held` transfer - which has no current-state mapping
  # and so arrives as `none` - would be silenced by every caller rather than taking
  # the bounded re-surface cadence, and a forgotten declaration would rot invisibly.
  [ "$PAUSE_CLASS" != none ] || PAUSE_CLASS=paused
  case "$PAUSE_CLASS" in
    paused) fm_watch_now > "$recheck_file" ;;
    *) rm -f "$recheck_file" ;;
  esac
  return 0
}

# The two records of one ordinary crew wait, and why its stale alarm reads both.
#
# status_is_paused_or_captain_held reads the status LINE a worker wrote, which is
# the only record when the worker itself is waiting. It is not the only record
# there is: once firstmate hands work to the captain, the wait is written into the
# BACKLOG by bin/fm-captain-hold.sh, and the worker's last line stays whatever it
# was - routinely `done` after a PR delivery, which no line predicate can
# read as a wait. An alarm bounded only by the line therefore re-fires for the
# captain's whole thinking time, on exactly the work they already have in hand.
#
# `open` is that record's own read-only predicate and owns its semantics: exit 0
# still an open captain call, 1 not, 2 could not be established. Only a 0 bounds
# an alarm here, so an unreadable backlog, an incompatible or absent tasks-axi,
# and a row this home does not carry all keep alarming exactly as they do today -
# a wait this watcher cannot prove is not a wait.
#
# The read costs one subprocess and runs where the watcher is about to
# alarm: for stale-pane callers, at most once per distinct stale hash per window, or once per
# STALE_ESCALATE_SECS at the wedge threshold (wedge_wait_evidence), beside the
# crew-state read the same paths already pay. The secondmate stale gate deliberately runs
# before this bound and admits only status-declared waits: a backlog-only hold
# whose mate still says `working:` or `done:` does not reach this read. Reaching
# it would put backlog reads into windows deliberately skipped on ordinary polls.
# The opt-in open-decision reminder tick also reads it for overdue keys whose
# per-key backoff has elapsed, independently of pane classification.
STALE_WAIT_DECLARATION=

CAPTAIN_CALL_IDENTITY=

# The hung-worker ladder's observe pass (bin/fm-hung-ladder.sh owns every
# rule). It runs inside this pass, never as its own loop: an absent
# config/hung-ladder costs one file test, each task is sampled at most once
# per FM_HUNG_LADDER_SAMPLE_SECS (an in-memory stamp, so the bound holds in
# every mode, including off and refused), the helper is time-bounded, and its
# result never changes what this pass does next. It is called before the
# busy-turn bound can defer the pane, so a pane that renders busy is still
# observed.
hung_ladder_observe() {  # <task> <kind> <1 when the pane reads busy> <dialog> <pane-text>
  local task=$1 kind=$2 stamp last now
  [ -e "$CONFIG/hung-ladder" ] || return 0
  [ -n "$task" ] || return 0
  case "$kind" in ship|scout) ;; *) return 0 ;; esac
  # Escape `_` first, then `-` and `.`, so every task slug gets its own stamp.
  stamp=${task//_/_5f}; stamp=${stamp//-/_2d}; stamp=${stamp//./_2e}
  stamp="HUNG_LADDER_AT_${stamp//[!A-Za-z0-9_]/_}"
  last=${!stamp:-0}
  now=$(date +%s)
  [ $((now - last)) -ge "$HUNG_LADDER_SAMPLE_SECS" ] || return 0
  printf -v "$stamp" '%s' "$now"
  printf '%s\n' "$5" | fm_run_timed "$HUNG_LADDER_BUDGET" "$BASH" "$SCRIPT_DIR/fm-hung-ladder.sh" \
    tick --task "$task" --kind "$kind" --busy "$3" --dialog "$4" >/dev/null 2>"$STATE/.hung-ladder.err" || true
}

# One shell-variable name per task slug, so per-task throttles need no file
# read on the poll path. `_` is escaped first, then `-` and `.`.
task_stamp_var() {  # <prefix> <task> <out-var>
  local slug=${2//_/_5f}
  slug=${slug//-/_2d}; slug=${slug//./_2e}
  printf -v "$3" '%s_%s' "$1" "${slug//[!A-Za-z0-9_]/_}"
}

# Opt-in fleet activity ledger (docs/fleet-ledger.md): a busy worker whose
# screen changed is making progress, recorded as task.started for a new
# incarnation and task.heartbeat after that, at most once per
# FLEET_LEDGER_HEARTBEAT_SECS per task. The last record time also lives in
# state/.<task>.fleet-ledger-beat so a restarted watcher keeps the spacing.
ledger_task_activity() {  # <task>
  local task=$1 stamp last now beat
  [ -e "$CONFIG/fleet-ledger" ] || return 0
  [ -n "$task" ] || return 0
  task_stamp_var LEDGER_BEAT_AT "$task" stamp
  beat="$STATE/.$task.fleet-ledger-beat"
  last=${!stamp:-}
  if [ -z "$last" ]; then
    { IFS= read -r last < "$beat"; } 2>/dev/null || last=0
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
  fi
  fm_epoch_seconds_to now
  [ $((now - last)) -ge "$FLEET_LEDGER_HEARTBEAT_SECS" ] || { printf -v "$stamp" '%s' "$last"; return 0; }
  printf -v "$stamp" '%s' "$now"
  { printf '%s\n' "$now" > "$beat"; } 2>/dev/null || true
  fm_run_timed "$WATCH_HELPER_BUDGET" env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    FM_CONFIG_OVERRIDE="$CONFIG" "$SCRIPT_DIR/fm-fleet-ledger.sh" activity "$task" \
    >/dev/null 2>&1 || true
}

# Readable per-task live status, state/<task>.live.json (docs/configuration.md
# "Task live status" owns the schema). Built from what this poll already read
# plus the inbox's own records: the queued steering count, the last delivery
# attempt, and the composer verdict that attempt read (bin/fm-task-inbox-lib.sh
# writes both), and the dialog classified from this poll's screen. The dialog is
# reclassified only when the screen hash changed. The file is atomically
# replaced when its content changes and at least every LIVE_STATUS_REFRESH_SECS,
# so its ts shows the monitor is still refreshing it. Best effort.
live_status_refresh() {  # <task> <kind> [<screen-hash> <screen>]
  local task=$1 kind=$2 h=${3-} screen=${4-} dir f b n queued=0 oldest='' oldest_n=0 oldest_at=''
  local line ring_msg='' ring_result='' ring_at='' comp='' comp_at='' sig_var at_var hash_var dialog_var
  local dialog dialog_at now body last_at file
  [ -n "$task" ] || return 0
  # Both go into the JSON unescaped, so only plain identifier text qualifies.
  case "$task$kind" in *[!A-Za-z0-9._-]*) return 0 ;; esac
  dir="$STATE/$task.inbox"
  for f in "$dir"/*.msg; do
    [ -f "$f" ] || continue
    b=${f##*/}
    n=${b%.msg}
    case "$n" in ''|*[!0-9]*) continue ;; esac
    queued=$((queued + 1))
    if [ -z "$oldest" ] || [ "$((10#$n))" -lt "$oldest_n" ]; then
      oldest=$b
      oldest_n=$((10#$n))
    fi
  done
  if [ -n "$oldest" ]; then
    while IFS= read -r line; do
      case "$line" in
        at=*) oldest_at=${line#at=}; break ;;
        --) break ;;
      esac
    done < "$dir/$oldest" 2>/dev/null
    case "$oldest_at" in *[!0-9TZ:.-]*) oldest_at='' ;; esac
  fi
  { IFS=$'\t' read -r ring_msg ring_result ring_at < "$dir/.last-ring"; } 2>/dev/null || ring_msg=''
  n=${ring_msg%.msg}
  case "$n" in ''|*[!0-9]*) ring_msg='' ;; esac
  case "$ring_result" in rang|composer-pending|composer-unproven|send-failed|endpoint-gone) ;; *) ring_msg='' ;; esac
  case "$ring_at" in ''|*[!0-9]*) ring_msg='' ;; esac
  { IFS=$'\t' read -r comp comp_at < "$dir/.composer"; } 2>/dev/null || comp=''
  case "$comp" in empty|pending|pending-unproven|unknown) ;; *) comp='' ;; esac
  case "$comp_at" in ''|*[!0-9]*) comp='' ;; esac
  task_stamp_var LIVE_SIG "$task" sig_var
  task_stamp_var LIVE_AT "$task" at_var
  task_stamp_var LIVE_HASH "$task" hash_var
  task_stamp_var LIVE_DIALOG "$task" dialog_var
  fm_epoch_seconds_to now
  if [ -z "$screen" ]; then
    dialog=not-read
    dialog_at=null
  elif [ "$h" = "${!hash_var:-}" ] && [ -n "${!dialog_var:-}" ]; then
    dialog=${!dialog_var% *}
    dialog_at=${!dialog_var#* }
  else
    dialog=$(fm_wd_pane_dialog "$screen" 2>/dev/null) || dialog=none
    case "$dialog" in feedback|permission|usage-limit|model-switch|question) ;; *) dialog=none ;; esac
    dialog_at=$now
    printf -v "$hash_var" '%s' "$h"
    printf -v "$dialog_var" '%s %s' "$dialog" "$dialog_at"
  fi
  body="\"task\":\"$task\",\"kind\":\"$kind\""
  if [ -n "$comp" ]; then
    body+=",\"composer\":{\"state\":\"$comp\",\"at\":$comp_at}"
  else
    body+=',"composer":{"state":"not-read","at":null}'
  fi
  body+=",\"inbox\":{\"queued\":$queued"
  if [ -n "$oldest" ]; then
    body+=",\"oldest\":\"$oldest\""
  else
    body+=',"oldest":null'
  fi
  if [ -n "$oldest_at" ]; then
    body+=",\"oldest_queued_at\":\"$oldest_at\""
  else
    body+=',"oldest_queued_at":null'
  fi
  if [ -n "$ring_msg" ]; then
    body+=",\"last_delivery\":{\"msg\":\"$ring_msg\",\"result\":\"$ring_result\",\"at\":$ring_at}}"
  else
    body+=',"last_delivery":null}'
  fi
  body+=",\"dialog\":{\"state\":\"$dialog\",\"at\":$dialog_at}"
  last_at=${!at_var:-0}
  if [ "$body" = "${!sig_var:-}" ] && [ $((now - last_at)) -lt "$LIVE_STATUS_REFRESH_SECS" ]; then
    return 0
  fi
  file="$STATE/$task.live.json"
  { printf '{"v":1,"ts":%s,%s}\n' "$now" "$body" > "$file.tmp" && mv -f "$file.tmp" "$file"; } 2>/dev/null \
    || { rm -f "$file.tmp" 2>/dev/null; return 0; }
  printf -v "$sig_var" '%s' "$body"
  printf -v "$at_var" '%s' "$now"
}

# Ladder records of tasks that are gone are resolved and pruned once an hour
# from the pass itself, so cleanup never depends on another worker being
# observed.
hung_ladder_prune() {
  local now
  [ -d "$STATE/hung-ladder" ] || return 0
  now=$(date +%s)
  [ $((now - ${HUNG_LADDER_PRUNED_AT:-0})) -ge 3600 ] || return 0
  HUNG_LADDER_PRUNED_AT=$now
  fm_run_timed "$HUNG_LADDER_BUDGET" "$BASH" "$SCRIPT_DIR/fm-hung-ladder.sh" prune >/dev/null 2>&1 || true
}

# Hourly read of this home's live board dispatch records. Cadence is the mtime
# of $STATE/.last-dispatch-record-check (age_of, missing is due immediately),
# so a watcher that exits after a wake does not re-run the check every arm.
# Skips unless config/board has the exact line dispatch-record=on. A bound
# timeout (124/137) is a failed check: one wake via the same failure marker
# until a later check succeeds. LIVE lines are not a wake. STUCK lines
# (sent/acknowledged with no new artifact for dispatch-stale-hours) wake once
# per dispatch id until that record settles; the id is recorded only after
# fm_wake_append succeeds. A warn for a malformed root of this home's origin
# wakes once per thread id. Failure wakes use fixed text. The failure marker
# is recorded only after fm_wake_append succeeds, like the STUCK id. Parse
# stdout only; CLI stderr stays in the triage log.
dispatch_record_hourly_check() {
  local rc=0 out err errfile reason line id tid woke=0 fail_mark stuck_now malformed_now
  local dr_watch_tmp=
  # shellcheck source=/dev/null
  command -v fm_board_dispatch_record_on >/dev/null 2>&1 \
    || . "$SCRIPT_DIR/fm-board-lib.sh"
  fm_board_dispatch_record_on || return 0
  age_at_least "$STATE/.last-dispatch-record-check" 3600 || return 0
  touch "$STATE/.last-dispatch-record-check"
  # shellcheck source=bin/fm-timeout-lib.sh
  command -v fm_run_timed >/dev/null 2>&1 || . "$SCRIPT_DIR/fm-timeout-lib.sh"
  dr_watch_tmp=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/fm-dr-watch.XXXXXX") || dr_watch_tmp=
  errfile=
  [ -n "$dr_watch_tmp" ] && errfile="$dr_watch_tmp/check"
  out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    fm_run_timed "$DISPATCH_RECORD_CHECK_BUDGET" \
    "$BASH" "$SCRIPT_DIR/fm-dispatch-record.sh" check 2>"${errfile:-/dev/null}") || rc=$?
  err=$(cat "$errfile" 2>/dev/null || true)
  [ -n "$err" ] && triage_log "dispatch-record check stderr: $(printf '%s' "$err" | tr '\n' ' ' | cut -c1-400)"
  fail_mark="$STATE/.dispatch-record-check-fail"
  if [ "$rc" -ne 0 ]; then
    if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
      reason="check: dispatch-record timed out (exit $rc)"
    else
      reason="check: dispatch-record failed (exit $rc)"
    fi
    if [ ! -e "$fail_mark" ]; then
      if fm_wake_append check dispatch-record "$reason"; then
        : > "$fail_mark"
        woke=1
      fi
    fi
    [ -n "$dr_watch_tmp" ] && rm -rf -- "$dr_watch_tmp"
    [ "$woke" -eq 1 ] && wake "check: dispatch-record"
    return 0
  fi
  rm -f "$fail_mark"
  stuck_now=
  malformed_now=
  if [ -n "$dr_watch_tmp" ]; then
    stuck_now="$dr_watch_tmp/stuck"
    malformed_now="$dr_watch_tmp/malformed"
    : > "$stuck_now"
    : > "$malformed_now"
  fi
  while IFS= read -r line; do
    case "$line" in
      STUCK\ *)
        id=${line#STUCK }
        id=${id%% *}
        [ -n "$id" ] || continue
        if [ "${#id}" -gt 64 ]; then
          [ -n "$malformed_now" ] && printf '%s\n' long-id >> "$malformed_now"
          if ! grep -Fxq long-id "$STATE/.dispatch-record-malformed" 2>/dev/null; then
            fm_wake_append check "dispatch-record-malformed-id" \
              "check: dispatch record: malformed dispatch_id" || true
            woke=1
          fi
          continue
        fi
        if grep -Fxq -- "$id" "$STATE/.dispatch-record-stuck" 2>/dev/null; then
          [ -n "$stuck_now" ] && printf '%s\n' "$id" >> "$stuck_now"
        elif fm_wake_append check "dispatch-record-$id" "check: dispatch record $id is stuck"; then
          [ -n "$stuck_now" ] && printf '%s\n' "$id" >> "$stuck_now"
          woke=1
        fi
        ;;
      warn:*)
        tid=${line##*thread }
        tid=${tid%%$'\n'*}
        case "$tid" in *[!0-9]*|'') continue ;; esac
        [ -n "$malformed_now" ] && printf '%s\n' "$tid" >> "$malformed_now"
        if ! grep -Fxq -- "$tid" "$STATE/.dispatch-record-malformed" 2>/dev/null; then
          reason="check: dispatch record: $(printf '%s' "$line" | tr '\n' ' ' | cut -c1-200)"
          fm_wake_append check "dispatch-record-malformed-$tid" "$reason" || true
          woke=1
        fi
        ;;
    esac
  done <<< "$out"
  if [ -n "$stuck_now" ]; then
    mv -f "$stuck_now" "$STATE/.dispatch-record-stuck"
  fi
  if [ -n "$malformed_now" ]; then
    mv -f "$malformed_now" "$STATE/.dispatch-record-malformed"
  fi
  [ -n "$dr_watch_tmp" ] && rm -rf -- "$dr_watch_tmp"
  [ "$woke" -eq 1 ] && wake "check: dispatch-record"
}

task_captain_call_open() {  # <task>
  local task=$1
  CAPTAIN_CALL_IDENTITY=
  [ -n "$task" ] || return 1
  CAPTAIN_CALL_IDENTITY=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-captain-hold.sh" \
    open "$task" --identity 2>/dev/null) || return 1
  return 0
}

# 0 while a relayed captain hold stays exempt: undated (`-`), or before 00:00
# UTC on its well-formed [until=] date. A malformed (`?`) or unreadable date
# re-arms the key, so a bad field never silences it.
open_decision_hold_deferred() {  # <until-column> <now-epoch>
  local until=$1 now=$2 rearm
  case "$until" in
    -) return 0 ;;
    [0-9][0-9][0-9][0-9]-[0-1][0-9]-[0-3][0-9]) ;;
    *) return 1 ;;
  esac
  rearm=$(fm_utc_iso_to_epoch "${until}T00:00:00Z") || return 1
  [ "$now" -lt "$rearm" ]
}

# Opt-in durable decision-age backstop. The shared fold owns all transitions;
# its separate timed view preserves source [at=] and [until=] values without
# changing drain output. Scan only this home's logs, excluding its outbound
# parent channel. Queue at most the oldest due key per poll.
# STATE/.open-decision-reminders stores <task> TAB <key> TAB <opened> TAB
# <last-reminder> TAB <next-delay>, so watcher restarts preserve per-key
# backoff. A row matches its open key only on the same opened time; the timed
# view keeps that time across an unchanged republish of a still-open key, so
# the republish keeps its backoff, while a resolution and reopen or a changed
# verb or note starts a new episode. Resolution removes a row on the next poll;
# pauses and captain calls suppress reminders without resetting it.
# A `captain-hold-` key is a child home's captain hold relayed on its parent
# channel (bin/fm-captain-hold.sh), already in the captain's hands, so it is
# exempt by that key prefix alone. Its optional structured [until=YYYY-MM-DD]
# field (`hold --until`) re-arms it from 00:00 UTC on that date; a malformed
# field re-arms it at once rather than silencing it. Note text is never read
# for either decision.
# FM_OPEN_DECISION_OVERDUE_SECS defaults to 1800; repeats start at that delay,
# double after each repeat, and cap at FM_OPEN_DECISION_BACKOFF_MAX_SECS (14400).
# Both settings must be canonical positive integers of at most nine digits,
# and the cap must be at least the threshold. Invalid enabled settings fail
# the tick rather than creating an unbounded reminder loop.
open_decision_reminder_tick() {  # [now-epoch], for deterministic clock callers
  local now=${1:-} threshold=${FM_OPEN_DECISION_OVERDUE_SECS:-1800}
  local cap=${FM_OPEN_DECISION_BACKOFF_MAX_SECS:-14400} value
  local f task open key verb opened note exclude ledger rows='' old=''
  local old_task old_key old_opened old_last old_delay last delay
  local due_task='' due_key='' due_opened='' due_delay='' tmp reason
  OPEN_DECISION_REMINDER=
  [ -e "$CONFIG/open-decision-reminders" ] || return 0
  for value in "$threshold" "$cap"; do
    case "$value" in ''|0*|*[!0-9]*) echo 'watcher: invalid open-decision reminder settings' >&2; return 1 ;; esac
    [ "${#value}" -le 9 ] || return 1
  done
  [ "$cap" -ge "$threshold" ] || { echo 'watcher: open-decision backoff cap is below threshold' >&2; return 1; }
  [ -n "$now" ] || fm_watch_now now
  ledger="$STATE/.open-decision-reminders"
  if [ -e "$ledger" ] || [ -L "$ledger" ]; then
    [ -f "$ledger" ] && [ -r "$ledger" ] && [ ! -L "$ledger" ] || return 1
    old=$(cat "$ledger") || return 1
  fi
  exclude=$(status_scan_parent_channel_exclude "$STATE")
  for f in "$STATE"/*.status; do
    [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || continue
    [ "$f" != "$exclude" ] || continue
    task=${f##*/}; task=${task%.status}
    open=$(status_open_decisions_incremental "$f" '' timed) || return 1
    [ -n "$open" ] || continue
    while IFS=$'\t' read -r key verb opened note; do
      case "$opened" in ''|unknown|*[!0-9]*) continue ;; esac
      last=0; delay=$threshold
      while IFS=$'\t' read -r old_task old_key old_opened old_last old_delay; do
        [ "$old_task" = "$task" ] && [ "$old_key" = "$key" ] && [ "$old_opened" = "$opened" ] || continue
        case "$old_last:$old_delay" in *[!0-9:]*) continue ;; esac
        [ -n "$old_last" ] && [ "${#old_last}" -le 12 ] \
          && [ -n "$old_delay" ] && [ "${#old_delay}" -le 9 ] || continue
        last=$((10#$old_last)); delay=$((10#$old_delay))
        [ "$delay" -ge "$threshold" ] || delay=$threshold
        [ "$delay" -le "$cap" ] || delay=$cap
        break
      done <<EOF
$old
EOF
      rows="$rows$task"$'\t'"$key"$'\t'"$opened"$'\t'"$last"$'\t'"$delay"$'\n'
      [ "$now" -ge "$opened" ] && [ "$((now - opened))" -ge "$threshold" ] || continue
      [ "$last" -eq 0 ] || [ "$((now - last))" -ge "$delay" ] || continue
      watch_in_declared_wait "$f" && continue
      task_captain_call_open "$task" && continue
      if [ -z "$due_opened" ] || [ "$opened" -lt "$due_opened" ]; then
        due_task=$task; due_key=$key; due_opened=$opened; due_delay=$delay
        if [ "$last" -ne 0 ]; then
          due_delay=$((delay * 2))
          [ "$due_delay" -le "$cap" ] || due_delay=$cap
        fi
      fi
    done <<EOF
$open
EOF
  done
  if [ -n "$due_task" ]; then
    reason="check: open decision overdue: $due_task key=$due_key age=$((now - due_opened))s"
    fm_wake_append check "open-decision:$due_task:$due_key" "$reason" || return 1
    rows=$(printf '%s' "$rows" | awk -F '\t' -v OFS='\t' -v task="$due_task" -v key="$due_key" \
      -v now="$now" -v delay="$due_delay" '{ if (($1 "") == (task "") && ($2 "") == (key "")) { $4=now; $5=delay } print }') || return 1
    OPEN_DECISION_REMINDER=$reason
  fi
  tmp=$(mktemp "$STATE/.open-decision-reminders.XXXXXX") || return 1
  if ! printf '%s' "$rows" > "$tmp" || ! mv -f "$tmp" "$ledger"; then
    rm -f -- "$tmp"
    return 1
  fi
}

# Disk-refused launches are dispatched again by bin/fm-disk-retry.sh once the
# alarm admits a launch. A spawn can outlast a poll, so the scan runs in the
# background in its own process group, and this tick wakes with each report
# file the scan leaves. With no record and no report this costs two globs and
# never reads the disk.
disk_retry_tick() {
  local f monitor=0
  DISK_RETRY_REASON=
  for f in "$STATE/disk-refused"/.report.*; do
    [ -f "$f" ] || continue
    DISK_RETRY_REASON=$(cat "$f" 2>/dev/null) || DISK_RETRY_REASON=
    rm -f -- "$f" 2>/dev/null || true
    [ -z "$DISK_RETRY_REASON" ] || return 0
  done
  for f in "$STATE/disk-refused"/*; do
    [ -f "$f" ] || continue
    case $- in *m*) monitor=1 ;; esac
    set -m 2>/dev/null || true
    FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
      nohup "$SCRIPT_DIR/fm-disk-retry.sh" scan >/dev/null 2>&1 </dev/null &
    disown "$!" 2>/dev/null || true
    [ "$monitor" -eq 1 ] || set +m 2>/dev/null || true
    return 0
  done
}

# Opt-in stall check (bin/fm-stall-watch.sh; docs/configuration.md "Stall
# watch"): while config/stall-watch exists, start one tick at most once a
# minute and single-flight, in its own process group like the disk retry scan,
# so a model call or a failover never holds a poll and a watcher restart does
# not cut one short; the tick keeps its own interval. This tick wakes with each
# report file a tick left, even after the opt-in is removed. Off costs one glob
# and one file test.
STALL_WATCH_PID=
STALL_WATCH_START=
stall_watch_tick() {
  local f stamp="$STATE/stall-watch/.last-launch" monitor=0 current
  STALL_WATCH_REASON=
  for f in "$STATE/stall-watch"/.report.*; do
    [ -f "$f" ] || continue
    STALL_WATCH_REASON=$(cat "$f" 2>/dev/null) || STALL_WATCH_REASON=
    rm -f -- "$f" 2>/dev/null || true
    [ -z "$STALL_WATCH_REASON" ] || break
  done
  [ -e "$CONFIG/stall-watch" ] || return 0
  command -v fm_pid_start_time >/dev/null 2>&1 || . "$SCRIPT_DIR/fm-wake-lib.sh"
  command -v fm_run_timed_fn >/dev/null 2>&1 || . "$SCRIPT_DIR/fm-timeout-lib.sh"
  if [ -n "$STALL_WATCH_PID" ] && [ -n "$STALL_WATCH_START" ]; then
    current=$(fm_run_timed_fn 2 fm_pid_start_time "$STALL_WATCH_PID" 2>/dev/null) || current=''
    [ "$current" != "$STALL_WATCH_START" ] || return 0
  fi
  STALL_WATCH_PID='' STALL_WATCH_START=''
  age_at_least "$stamp" 60 || return 0
  mkdir -p "$STATE/stall-watch" 2>/dev/null && touch "$stamp" 2>/dev/null || return 0
  case $- in *m*) monitor=1 ;; esac
  set -m 2>/dev/null || true
  FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG \
    nohup "$SCRIPT_DIR/fm-stall-watch.sh" tick </dev/null >/dev/null 2>&1 &
  STALL_WATCH_PID=$!
  STALL_WATCH_START=$(fm_run_timed_fn 2 fm_pid_start_time "$STALL_WATCH_PID" 2>/dev/null) || STALL_WATCH_START=
  disown "$STALL_WATCH_PID" 2>/dev/null || true
  [ "$monitor" -eq 1 ] || set +m 2>/dev/null || true
}

# Away decisions use the timed status fold. Without a council entrypoint every
# overdue decision is a captain page; nothing authorizes an unattended decision.
# The claim covers task, key and opening epoch, so a repeat scan or a new away
# session does not page the same decision generation twice, while a new
# decision episode gets its own claim. The away confirmation is only rechecked
# before acting.
away_decision_claimed() {  # <claims-file> <task> <key> <opened>
  local file=$1 task=$2 key=$3 opened=$4 row_task row_key row_opened
  [ -f "$file" ] || return 1
  while IFS=$'\t' read -r row_task row_key row_opened _; do
    [ "$row_task" = "$task" ] && [ "$row_key" = "$key" ] \
      && [ "$row_opened" = "$opened" ] && return 0
  done < "$file"
  return 1
}

away_decision_retry_page() {  # <claim-file> <now-epoch>
  local file=$1 now=$2 candidates task key opened last open row_key verb row_opened note page_result page_state
  [ -f "$file" ] || return 0
  candidates=$(awk -F '\t' '
    { k=$1 FS $2 FS $3; status[k]=$5; stamp[k]=$6; task[k]=$1; key[k]=$2; opened[k]=$3 }
    END { for (k in status) if (status[k] == "claiming" || status[k] == "page-pending" || status[k] == "page-failed")
      print task[k] FS key[k] FS opened[k] FS status[k] FS stamp[k] }
  ' "$file") || return 1
  while IFS=$'\t' read -r task key opened _ last; do
    [ -n "$task" ] || continue
    watch_record_progress_beat
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
    [ "$now" -ge "$last" ] && [ "$((now - last))" -ge 60 ] || continue
    open=$(status_open_decisions_incremental "$STATE/$task.status" '' timed) || return 1
    while IFS=$'\t' read -r row_key verb row_opened note; do
      [ "$row_key" = "$key" ] && [ "$row_opened" = "$opened" ] || continue
      case "$verb" in needs-decision|blocked) ;; *) continue ;; esac
      page_result=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
        bash "$SCRIPT_DIR/fm-supervise-daemon.sh" page \
        "Away decision needs captain: $task key=$key" "$file" 2>/dev/null) || true
      page_state=${page_result#page: }
      case "$page_state" in sent|failed|pending) ;; *) page_state=pending ;; esac
      printf '%s\t%s\t%s\t%s\tpage-%s\t%s\n' "$task" "$key" "$opened" \
        "$(fm_afk_contract_read_field "$STATE/.afk-contract" confirmed_epoch)" \
        "$page_state" "$now" >> "$file" || return 1
      watch_record_progress_beat
      return 0
    done <<EOF
$open
EOF
  done <<EOF
$candidates
EOF
  watch_record_progress_beat
}

away_decision_age_tick() {  # [now-epoch]
  local now=${1:-} threshold=${FM_AWAY_DECISION_OVERDUE_SECS:-1800}
  local record="$STATE/.afk-contract" confirmed exclude f task open key verb opened note
  local due_task='' due_key='' due_opened='' claim_file claim_lock
  local page_result page_state current=0 record_error
  away_record_present || return 0
  if ! record_error=$(fm_afk_contract_validate "$record" 2>&1); then
    # Archive may remove the record after the presence check above.
    away_record_present || return 0
    printf '%s\n' "$record_error" >&2
    return 1
  fi
  case "$threshold" in ''|0*|*[!0-9]*) echo 'watcher: invalid away decision threshold' >&2; return 1 ;; esac
  [ "${#threshold}" -le 9 ] || return 1
  [ -n "$now" ] || fm_watch_now now
  confirmed=$(fm_afk_contract_read_field "$record" confirmed_epoch)
  claim_file="$STATE/.away-decision-age-claims"
  if [ -e "$claim_file" ] || [ -L "$claim_file" ]; then
    [ -f "$claim_file" ] && [ -r "$claim_file" ] && [ ! -L "$claim_file" ] || return 1
  fi
  away_decision_retry_page "$claim_file" "$now" || return 1
  exclude=$(status_scan_parent_channel_exclude "$STATE")
  for f in "$STATE"/*.status; do
    # The pre-scan checks have returned and so has every prior status fold, so
    # a scan that keeps progressing refreshes the liveness beacon while a fold
    # or page that never returns still ages past guard grace. Not a timer.
    watch_record_progress_beat
    [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || continue
    [ "$f" != "$exclude" ] || continue
    watch_in_declared_wait "$f" && continue
    task=${f##*/}; task=${task%.status}
    task_captain_call_open "$task" && continue
    open=$(status_open_decisions_incremental "$f" '' timed) || return 1
    while IFS=$'\t' read -r key verb opened note; do
      [ -n "$key" ] || continue
      case "$verb" in needs-decision|blocked) ;; *) continue ;; esac
      case "$opened" in ''|unknown|*[!0-9]*) continue ;; esac
      [ "$now" -ge "$opened" ] && [ "$((now - opened))" -ge "$threshold" ] || continue
      away_decision_claimed "$claim_file" "$task" "$key" "$opened" && continue
      if [ -z "$due_opened" ] || [ "$opened" -lt "$due_opened" ]; then
        due_task=$task; due_key=$key; due_opened=$opened
      fi
    done <<EOF
$open
EOF
  done
  watch_record_progress_beat
  [ -n "$due_task" ] || return 0
  claim_lock="$STATE/.away-decision-age-claims.lock"
  fm_lock_try_acquire "$claim_lock" || return 0
  if away_decision_claimed "$claim_file" "$due_task" "$due_key" "$due_opened"; then
    fm_lock_release "$claim_lock"
    return 0
  fi
  # The test seam forces the same pre-invocation race as an external council
  # result without allowing arbitrary hooks in production.
  if [ "${FM_GATE_REFUSE_BYPASS:-}" = 1 ] && [ -n "${FM_TEST_DECISION_ROUTE_BEFORE_ACTION:-}" ]; then
    FM_STATE_OVERRIDE="$STATE" bash "$FM_TEST_DECISION_ROUTE_BEFORE_ACTION" || {
      fm_lock_release "$claim_lock"; return 1;
    }
  fi
  if ! away_record_present || ! fm_afk_contract_validate "$record" \
    || [ "$(fm_afk_contract_read_field "$record" confirmed_epoch)" != "$confirmed" ]; then
    fm_lock_release "$claim_lock"
    return 0
  fi
  open=$(status_open_decisions_incremental "$STATE/$due_task.status" '' timed) || {
    fm_lock_release "$claim_lock"; return 1;
  }
  while IFS=$'\t' read -r key verb opened note; do
    [ "$key" = "$due_key" ] && [ "$opened" = "$due_opened" ] \
      && case "$verb" in needs-decision|blocked) true ;; *) false ;; esac \
      && current=1
  done <<EOF
$open
EOF
  if [ "$current" -ne 1 ]; then
    printf '%s\t%s\t%s\t%s\tstale\n' "$due_task" "$due_key" "$due_opened" "$confirmed" >> "$claim_file"
    fm_lock_release "$claim_lock"
    return 0
  fi
  printf '%s\t%s\t%s\t%s\tclaiming\t%s\n' "$due_task" "$due_key" "$due_opened" "$confirmed" "$now" >> "$claim_file" || {
    fm_lock_release "$claim_lock"; return 1;
  }
  fm_lock_release "$claim_lock"
  page_result=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    bash "$SCRIPT_DIR/fm-supervise-daemon.sh" page \
    "Away decision needs captain: $due_task key=$due_key" "$claim_file" 2>/dev/null) || true
  page_state=${page_result#page: }
  case "$page_state" in sent|failed|pending) ;; *) page_state=pending ;; esac
  printf '%s\t%s\t%s\t%s\tpage-%s\t%s\n' \
    "$due_task" "$due_key" "$due_opened" "$confirmed" "$page_state" "$now" >> "$claim_file" || return 1
  watch_record_progress_beat
}

# Away gate council trigger. While an away record exists and the home-local
# config/gate-council file is present, a no-mistakes ask-user gate (status key
# nm-<run>-<step>, verb needs-decision, note `ask-user findings=<ids>
# file=<path>`) that stays open at least after-secs (default 3600) for a task
# whose recorded project directory name is on the config's projects= list is
# handed to AgentKit's `ak council run` with the configured roster. This is a
# trigger only: the card, roster, seats, outbound gate and record belong to
# AgentKit. The council runs detached; a later poll surfaces its record as one
# `check: gate council ruled:` wake. The ruling is evidence for firstmate, which
# applies it through the normal gate response; this code never answers the
# gate, waives a check, or merges. docs/configuration.md "Away gate council"
# owns the config keys and the run-directory layout.
# STATE/.away-gate-council-claims rows are <task> TAB <key> TAB <opened> TAB
# <state> TAB <epoch> TAB <run-dir>; the newest row for one task, key and
# opening epoch wins, so one gate episode gets at most one council.
GATE_COUNCIL_WAKE=

gate_council_config_value() {  # <file> <key>
  awk -v key="$2" '
    /^[[:space:]]*(#|$)/ { next }
    { line=$0; sub(/\r$/, "", line); eq=index(line, "="); if (!eq) next
      name=substr(line, 1, eq - 1); gsub(/^[[:space:]]+|[[:space:]]+$/, "", name)
      if (name != key) next
      value=substr(line, eq + 1); gsub(/^[[:space:]]+|[[:space:]]+$/, "", value); found=value }
    END { if (found != "") print found }
  ' "$1"
}

# 0 when <project-dir>'s final component is on the comma-separated <list>.
gate_council_project_allowed() {  # <list> <project-dir>
  local list=",$1," name=${2%/}
  name=${name##*/}
  [ -n "$name" ] || return 1
  list=$(printf '%s' "$list" | tr -d ' \t')
  case "$list" in *",$name,"*) return 0 ;; esac
  return 1
}

# The newest claim state for one gate episode, or nothing.
gate_council_claim_state() {  # <claims-file> <task> <key> <opened>
  [ -f "$1" ] || return 0
  awk -F '\t' -v t="$2" -v k="$3" -v o="$4" \
    '($1 "") == (t "") && ($2 "") == (k "") && ($3 "") == (o "") { s=$4 } END { if (s != "") print s }' "$1"
}

# 0 while <task>'s <key> is still the same open needs-decision episode, 1 when
# it has closed or its status log is gone, and 2 when the log exists but any
# part of it could not be read, so a failed read is never mistaken for a closed
# gate, even with no trusted cursor to fall back on.
gate_council_still_open() {  # <task> <key> <opened>
  local f="$STATE/$1.status" open key verb opened
  [ -e "$f" ] || [ -L "$f" ] || return 1
  [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || return 2
  open=$(status_open_decisions_incremental "$f" '' timed strict) || return 2
  while IFS=$'\t' read -r key verb opened _; do
    [ "$key" = "$2" ] && [ "$opened" = "$3" ] && [ "$verb" = needs-decision ] && return 0
  done <<EOT
$open
EOT
  return 1
}

# The resolved findings path an ask-user gate note names, when it is a regular
# file whose real location is under this home's real data directory for <task>,
# so a symlinked folder anywhere on the path cannot point the council elsewhere.
gate_council_findings_path() {  # <task> <note>
  local task=$1 note=$2 path real_dir real_data
  case "$note" in 'ask-user findings='*' file='*) ;; *) return 1 ;; esac
  path=${note##* file=}
  path=${path%% *}
  case "$path" in "$FM_HOME/data/$task/"*) ;; *) return 1 ;; esac
  case "/$path/" in */../*|*/./*) return 1 ;; esac
  real_dir=$(cd -P -- "${path%/*}" 2>/dev/null && pwd -P) || return 1
  real_data=$(cd -P -- "$FM_HOME/data" 2>/dev/null && pwd -P) || return 1
  case "$real_dir/" in "$real_data/$task/"*) ;; *) return 1 ;; esac
  path="$real_dir/${path##*/}"
  [ -f "$path" ] && [ -r "$path" ] && [ ! -L "$path" ] || return 1
  printf '%s\n' "$path"
}

# 0 unless the backlog answers that <task> is not an open captain call, so a
# hold lookup that cannot answer counts as held and the council skips the task.
gate_council_task_held() {  # <task>
  local rc=0
  FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-captain-hold.sh" open "$1" --distinguish-absent >/dev/null 2>&1 || rc=$?
  case "$rc" in 1|3) return 1 ;; esac
  return 0
}

gate_council_record_field() {  # <record> <top-level-field>
  sed -n "s/^  \"$2\": \"\\([a-z0-9-]*\\)\",*\$/\\1/p" "$1" 2>/dev/null | head -n 1
}

# Surface the oldest finished council run as one wake. A run whose gate has
# since closed is recorded and dropped; a run still unfinished after
# FM_GATE_COUNCIL_UNFINISHED_SECS (default 7200) surfaces as unfinished.
gate_council_surface() {  # <claims-file> <now>
  local file=$1 now=$2 rows task key opened state stamp dir outcome choice reason
  local limit=${FM_GATE_COUNCIL_UNFINISHED_SECS:-7200} code
  [ -f "$file" ] || return 0
  rows=$(awk -F '\t' '{ k=$1 FS $2 FS $3; row[k]=$0; if (!(k in seen)) { seen[k]=1; order[++n]=k } }
    END { for (i = 1; i <= n; i++) { split(row[order[i]], f, FS); if (f[4] == "running") print row[order[i]] } }' "$file") || return 1
  while IFS=$'\t' read -r task key opened state stamp dir; do
    [ -n "$task" ] && [ -n "$dir" ] || continue
    watch_record_progress_beat
    case "$stamp" in ''|*[!0-9]*) stamp=0 ;; esac
    if [ -f "$dir/exit" ]; then
      code=$(head -n 1 "$dir/exit" 2>/dev/null | tr -cd '0-9')
      outcome=$(gate_council_record_field "$dir/record.json" outcome)
      choice=$(gate_council_record_field "$dir/record.json" choice)
      [ -n "$outcome" ] || outcome="error exit=${code:-?}"
      reason="check: gate council ruled: $task key=$key outcome=$outcome choice=${choice:--}"
      if [ -f "$dir/record.json" ]; then reason="$reason record=$dir/record.json"; else reason="$reason log=$dir/log"; fi
    elif [ "$now" -ge "$stamp" ] && [ "$((now - stamp))" -ge "$limit" ]; then
      reason="check: gate council ruled: $task key=$key outcome=unfinished choice=- log=$dir/log"
    else
      continue
    fi
    gate_council_still_open "$task" "$key" "$opened" || {
      [ "$?" = 1 ] || continue
      printf '%s\t%s\t%s\tgate-closed\t%s\t%s\n' "$task" "$key" "$opened" "$now" "$dir" >> "$file" || return 1
      continue
    }
    fm_wake_append check "gate-council:$task:$key" "$reason" || return 1
    printf '%s\t%s\t%s\tsurfaced\t%s\t%s\n' "$task" "$key" "$opened" "$now" "$dir" >> "$file" || return 1
    GATE_COUNCIL_WAKE=$reason
    watch_record_progress_beat
    return 0
  done <<EOT
$rows
EOT
  watch_record_progress_beat
}

# Start `ak council run` in its own session so it outlives this watcher cycle.
# The exit file is written last, so its presence means the run finished.
gate_council_launch() {  # <ak> <run-dir> <roster> <findings> <intent-or-empty>
  local ak=$1 dir=$2 roster=$3 findings=$4 intent=$5
  # shellcheck disable=SC2016 # Expanded by the detached bash, not here.
  local runner='"$@" >>"$0/log" 2>&1; s=$?; printf "%s\n" "$s" > "$0/exit.tmp" && mv -f "$0/exit.tmp" "$0/exit"'
  set -- council run --card "$dir/card.json" --council-config "$roster" --context "$findings"
  [ -z "$intent" ] || set -- "$@" --context "$intent"
  set -- "$@" --out "$dir/record.json"
  if command -v setsid >/dev/null 2>&1; then
    ( setsid nohup bash -c "$runner" "$dir" "$ak" "$@" </dev/null >/dev/null 2>&1 & )
  else
    ( nohup bash -c "$runner" "$dir" "$ak" "$@" </dev/null >/dev/null 2>&1 & )
  fi
}

away_gate_council_tick() {  # [now-epoch]
  local now=${1:-} config="$CONFIG/gate-council" roster projects after ak
  local record="$STATE/.afk-contract" confirmed exclude f task open key verb opened note
  local claim_file="$STATE/.away-gate-council-claims" claim_lock meta project findings
  local due_task='' due_key='' due_opened='' due_findings='' dir id intent='' record_error held
  GATE_COUNCIL_WAKE=
  [ -e "$config" ] || [ -L "$config" ] || return 0
  [ -f "$config" ] && [ -r "$config" ] && [ ! -L "$config" ] \
    || { echo 'watcher: gate council config is not a readable regular file' >&2; return 1; }
  if [ -e "$claim_file" ] || [ -L "$claim_file" ]; then
    [ -f "$claim_file" ] && [ -r "$claim_file" ] && [ ! -L "$claim_file" ] || return 1
  fi
  [ -n "$now" ] || fm_watch_now now
  gate_council_surface "$claim_file" "$now" || return 1
  [ -z "$GATE_COUNCIL_WAKE" ] || return 0
  away_record_present || return 0
  if ! record_error=$(fm_afk_contract_validate "$record" 2>&1); then
    away_record_present || return 0
    printf '%s\n' "$record_error" >&2
    return 1
  fi
  roster=$(gate_council_config_value "$config" roster)
  projects=$(gate_council_config_value "$config" projects)
  after=$(gate_council_config_value "$config" after-secs)
  ak=$(gate_council_config_value "$config" ak)
  [ -n "$after" ] || after=3600
  case "$after" in 0*|*[!0-9]*) echo 'watcher: invalid gate council after-secs' >&2; return 1 ;; esac
  [ "${#after}" -le 9 ] || { echo 'watcher: invalid gate council after-secs' >&2; return 1; }
  [ -n "$roster" ] && [ -f "$roster" ] && [ -r "$roster" ] \
    || { echo 'watcher: gate council roster is missing or unreadable' >&2; return 1; }
  [ -n "$ak" ] || ak=$(command -v ak 2>/dev/null) || ak=
  [ -n "$ak" ] && [ -x "$ak" ] || { echo 'watcher: gate council needs an executable ak' >&2; return 1; }
  [ -n "$projects" ] || return 0
  confirmed=$(fm_afk_contract_read_field "$record" confirmed_epoch)
  exclude=$(status_scan_parent_channel_exclude "$STATE")
  for f in "$STATE"/*.status; do
    # Same completed-boundary contract as the age scan above: every prior
    # returned fold refreshes the beacon; a hanging one does not.
    watch_record_progress_beat
    [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || continue
    [ "$f" != "$exclude" ] || continue
    task=${f##*/}; task=${task%.status}
    case "$task" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
    meta="$STATE/$task.meta"
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    project=$(sed -n 's/^project=//p' "$meta" | head -n 1)
    gate_council_project_allowed "$projects" "$project" || continue
    watch_in_declared_wait "$f" && continue
    held=
    open=$(status_open_decisions_incremental "$f" '' timed) || return 1
    while IFS=$'\t' read -r key verb opened _ note; do
      [ "$verb" = needs-decision ] || continue
      case "$key" in nm-?*-?*) ;; *) continue ;; esac
      case "$key" in *[!A-Za-z0-9._-]*) continue ;; esac
      case "$opened" in ''|unknown|*[!0-9]*) continue ;; esac
      [ "$now" -ge "$opened" ] && [ "$((now - opened))" -ge "$after" ] || continue
      [ -z "$(gate_council_claim_state "$claim_file" "$task" "$key" "$opened")" ] || continue
      findings=$(gate_council_findings_path "$task" "$note") || continue
      if [ -z "$due_opened" ] || [ "$opened" -lt "$due_opened" ]; then
        if [ -z "$held" ]; then
          held=no
          gate_council_task_held "$task" && held=yes
        fi
        [ "$held" = no ] || continue
        due_task=$task; due_key=$key; due_opened=$opened; due_findings=$findings
      fi
    done <<EOT
$open
EOT
  done
  watch_record_progress_beat
  [ -n "$due_task" ] || return 0
  if ! fm_quota_council_usable "$roster"; then
    watch_record_progress_beat
    echo 'watcher: gate council skipped: a council seat failed the pre-dispatch quota check' >&2
    return 0
  fi
  watch_record_progress_beat
  claim_lock="$STATE/.away-gate-council-claims.lock"
  fm_lock_try_acquire "$claim_lock" || return 0
  if [ -n "$(gate_council_claim_state "$claim_file" "$due_task" "$due_key" "$due_opened")" ] \
    || ! away_record_present || ! fm_afk_contract_validate "$record" >/dev/null 2>&1 \
    || [ "$(fm_afk_contract_read_field "$record" confirmed_epoch)" != "$confirmed" ] \
    || ! gate_council_still_open "$due_task" "$due_key" "$due_opened"; then
    fm_lock_release "$claim_lock"
    return 0
  fi
  dir="$FM_HOME/data/$due_task/gate-council-$due_key-$due_opened"
  id=$(printf 'gate-%s-%s-%s' "$due_task" "$due_key" "$due_opened" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C tr -c 'a-z0-9' '-')
  if [ -L "$FM_HOME/data/$due_task" ] || ! mkdir -p -- "$dir" || [ -L "$dir" ] || ! chmod 700 "$dir" \
    || ! printf '{"id":"%s","question":"%s","options":["fix","decline"],"approve":"fix"}\n' "$id" \
      "A Firstmate worker's no-mistakes validation gate ($due_task, $due_key) has waited at least $after seconds on ask-user findings. Using the findings file and the task's intent in the context, should the worker fix the findings or decline them?" \
      > "$dir/card.json"; then
    printf '%s\t%s\t%s\tlaunch-failed\t%s\t%s\n' "$due_task" "$due_key" "$due_opened" "$now" "$dir" >> "$claim_file"
    fm_lock_release "$claim_lock"
    echo "watcher: gate council could not prepare $dir" >&2
    return 0
  fi
  if [ -f "$FM_HOME/data/$due_task/brief.md" ]; then
    # shellcheck source=bin/fm-brief-heading-lib.sh
    declare -F fm_brief_task_heading_body >/dev/null || . "$SCRIPT_DIR/fm-brief-heading-lib.sh"
    if fm_brief_task_heading_body "$FM_HOME/data/$due_task/brief.md" "## Captain's intent" > "$dir/task-intent.md" \
      && [ -s "$dir/task-intent.md" ]; then
      intent="$dir/task-intent.md"
    fi
  fi
  printf '%s\t%s\t%s\trunning\t%s\t%s\n' "$due_task" "$due_key" "$due_opened" "$now" "$dir" >> "$claim_file" || {
    fm_lock_release "$claim_lock"; return 1;
  }
  fm_lock_release "$claim_lock"
  gate_council_launch "$ak" "$dir" "$roster" "$due_findings" "$intent"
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
    && age_younger_than "$throttle" "$PAUSE_RESURFACE_SECS"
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
  away_record_present && return 0
  stale_wait_throttled "$key" "$STALE_WAIT_DECLARATION"
}

# The same bound for a task whose newest status event is its worker's own
# still-open `blocked:` line (status_worker_open_wait_verb in fm-classify-lib.sh
# owns which lines count and what ends them). That line already woke firstmate,
# and an idle pane's ticking display re-enters the terminal path on every new
# hash, so without this one blocker re-alarms on every tick. A pane showing a
# blocking dialog, or one whose agent is confirmed gone, is never absorbed here,
# because either is news. Bound to the status-log signature, so any append
# starts a fresh window; a busy pane drops the throttle
# (clear_worker_blocker_throttle), so a worker that works - including reading a
# steer - and goes idle again alarms afresh. Two quiets wait for the recheck
# instead: a prompt fm_composer_blocking_dialog does not recognise, and a gone
# agent on a backend whose liveness read answers only unknown.
worker_blocker_stale_bound() {  # <window> <window-key> <task>
  local win=$1 key=$2 task=$3 verb
  STALE_WAIT_DECLARATION=
  verb=$(status_worker_open_wait_verb "$STATE/$task.status") || return 1
  [ "$verb" = blocked ] || return 1
  [ "$(fm_backend_agent_alive "$(window_backend "$win")" "$win" 2>/dev/null)" != dead ] || return 1
  STALE_WAIT_DECLARATION="worker-blocked:$(fm_wake_signal_sig "$STATE/$task.status" || true)"
  stale_wait_throttled "$key" "$STALE_WAIT_DECLARATION"
}

clear_worker_blocker_throttle() {  # <window-key>
  local throttle="$STATE/.paused-resurfaced-$1"
  [ -e "$throttle" ] || return 0
  case "$(cat "$throttle" 2>/dev/null || true)" in
    worker-blocked:*) rm -f "$throttle" ;;
  esac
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
# A <queued-reason> is a wake the caller has ALREADY durably queued for this
# window (parked_gate_notice): the throttle is not consulted and nothing more is
# appended, and the sighting is otherwise recorded and reported exactly as a wake
# fired here, so the throttle it advances absorbs the generic first-sight alert
# for the same declaration instead of queueing a second wake behind it.
surface_nonterminal_stale() {  # <window> <hash> [dialog-name] [queued-reason]
  local win=$1 h=$2 dialog=${3-} queued=${4-} key task last declared=1 bounded=1 throttled=1 until now reason
  reason=${queued:-$(stale_reason_naming_dialog "stale: $win" "$dialog")}
  window_key_into key "$win"
  window_to_task_into task "$win" "$STATE"
  status_declared_wait_line_into last "$STATE/$task.status"
  STALE_WAIT_DECLARATION=
  if status_is_paused "$last"; then
    declared=0
    bounded=0
    STALE_WAIT_DECLARATION=$(stale_wait_declaration "$task")
    if until=$(status_paused_until "$last") && [ "$PAUSE_AGENT_ALIVE" != dead ]; then
      now=$(fm_watch_now)
      if [ "$now" -lt "$until" ]; then
        throttled=0
      else
        STALE_WAIT_DECLARATION="$STALE_WAIT_DECLARATION:due"
        stale_wait_throttled "$key" "$STALE_WAIT_DECLARATION" && throttled=0
      fi
    else
      # A confidently dead endpoint (PAUSE_AGENT_ALIVE=dead, set by the
      # pause_state_class read that routed this crew here) gets no future-
      # `until` silence: the declared time belongs to a worker that is gone,
      # so the death takes the ordinary declaration throttle instead of
      # waiting out a horizon nobody will clear (Refs #149). The death also
      # gets its OWN throttle identity: the earlier live alarm for this same
      # declaration already recorded `declared:<sig>`, and reusing that
      # identity would let the live alarm's fresh marker absorb the first
      # dead sighting for the rest of the cadence - a confirmed-gone agent
      # is news, never a repeat of the live wait.
      if [ "$PAUSE_AGENT_ALIVE" = dead ]; then
        STALE_WAIT_DECLARATION="$STALE_WAIT_DECLARATION:dead"
      fi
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
  elif [ -z "$STALE_WAIT_DECLARATION" ] && unknown_alive_stale_bound "$win" "$task"; then
    bounded=0
    throttled=0
  elif [ -n "$STALE_WAIT_DECLARATION" ]; then
    bounded=0
  fi
  [ -z "$queued" ] || throttled=1
  if [ "$throttled" -ne 0 ]; then
    [ -n "$queued" ] || stale_wake_append "$win" "$reason" || exit 1
    stale_wait_record "$key"
  fi
  printf '%s' "$h" > "$STATE/.stale-$key"
  # First-sight surface: the pre-cap watcher kept the escalation counter here,
  # so the count resets only under a configured cap (keep-count contract).
  wedge_episode_end "$key" 0 1
  clear_write_tracking "$key"
  if [ "$declared" -eq 0 ]; then
    : > "$STATE/.paused-$key"
    fm_watch_now > "$STATE/.paused-rechecked-$key"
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
  wake "$reason"
}

# A paused worker whose own no-mistakes run is waiting on IT.
#
# A worker that drives its run declares `paused:` for the wait and may end its
# turn. When that run later parks at a gate (fix_review, awaiting_agent, an
# ask-user finding) the declaration is still the newest thing its status log
# says, so every path above keeps honoring it on the long PAUSE_RESURFACE_SECS
# cadence while the run waits on the very worker that is waiting on the run.
# Nothing else tells the worker: the pipeline does not ring it, and its pane is
# idle by its own declaration.
#
# So the first crew-state read that reports the run parked under a standing
# `paused:` line writes ONE ordinary record into the worker's steering inbox and
# rings its doorbell. The record is ordinary on purpose: an unacknowledged one
# re-rings and escalates through inbox_steer_check's ladder, and that same check
# reports a dead or missing agent, so this path owns no retry or escalation of
# its own. The body is a constant: nothing read from the run - its gate name,
# its findings - is ever copied into a first-party instruction or a wake.
#
# Firstmate is woken only for crew_line_parked_gate's `human` owner, because an
# ask-user finding is not the worker's to answer; a gate the worker can answer
# is the worker's alone. That wake is queued HERE, before the marker below, and
# returned in PARKED_GATE_REASON for the caller to report through the stale
# bookkeeping of its own arm: wake-before-marker favors a rare duplicate over a
# swallowed alarm, the same ordering the inbox ladder uses.
#
# One notice per park. It deliberately outlives
# the .paused-* tracking a busy pane resets: the ring itself makes the pane busy,
# and a marker cleared there would ring a worker that acknowledged the notice
# and did nothing once per turn, forever.
#
# Never rung: a secondmate; a `captain-held` wait, which is the captain's; a
# gate this run already has an open `needs-decision` for, which the worker has
# escalated and now rightly waits on; and a pause bin/fm-load-relief.sh made
# ([key=load-relief]), which only that script lifts - ringing the worker there
# would undo the pause while load stays high. Its resume appends the matching
# resolved line, so the worker's own wait, and this notice, return with it.
PARKED_GATE_STEER="Your no-mistakes run is parked at a gate that is waiting on you while your status still declares a pause: run \`no-mistakes axi status\` now, then answer the gate or escalate its ask-user findings as your brief directs, instead of waiting."
PARKED_GATE_REASON=
parked_gate_notice() {  # <window> <task> <crew-state-line>
  local win=$1 task=$2 line=$3 key marker gate run rec pause notice ring_rc=0
  PARKED_GATE_REASON=
  [ -n "$line" ] || return 0
  window_key_into key "$win"
  marker="$STATE/.paused-gate-$key"
  if ! gate=$(crew_line_parked_gate "$line"); then
    rm -f "$marker"
    return 0
  fi
  status_declared_wait_line_into pause "$STATE/$task.status"
  status_is_paused "$pause" || return 0
  [ "$(_fm_decision_key "$pause" '' 2>/dev/null || true)" != load-relief ] || return 0
  pause=$(grep -nFx -- "$pause" "$STATE/$task.status") || return 0
  pause=${pause##*$'\n'}
  notice=$(_fm_open_decisions_file_ident "$STATE/$task.status") || return 0
  notice="$notice"$'\n'"$pause"$'\n'"$(printf '%s' "$line" | sed 's/ · parked: [0-9A-Za-z]*//')"
  [ "$(cat "$marker" 2>/dev/null || true)" != "$notice" ] || return 0
  [ "$(window_kind "$win")" != secondmate ] || return 0
  run=${gate#*$'\t'}
  if [ -n "$run" ] && status_has_open_needs_decision "$STATE/$task.status" "$run"; then
    printf '%s' "$notice" > "$marker"
    return 0
  fi
  if ! rec=$(fm_task_inbox_write "$STATE" "$task" "$PARKED_GATE_STEER"); then
    triage_log "parked-gate notice not written (steering inbox unwritable, retried on the next read): $win"
    return 0
  fi
  fm_task_inbox_ring "$(window_backend "$win")" "$win" "$rec" "$(window_label "$win")" || ring_rc=$?
  triage_log "parked-gate notice: $task ${rec##*/} owner=${gate%%$'\t'*} ring=$ring_rc"
  if [ "${gate%%$'\t'*}" = human ]; then
    PARKED_GATE_REASON="stale: $win (declared pause on a parked run - its no-mistakes run is parked on an ask-user finding and waits on a decision, not on anything external; the worker was pointed at the gate through its steering inbox, so expect its escalation or inspect the gate)"
    stale_wake_append "$win" "$PARKED_GATE_REASON" || exit 1
  fi
  printf '%s' "$notice" > "$marker"
}

# pause_state_class, then the parked-gate notice on the line that same read
# produced. Leaves PAUSE_CLASS as `gate` when the notice queued a firstmate
# wake, which the caller reports with surface_nonterminal_stale's queued-reason
# form.
pause_gate_class() {  # <window> <task>
  pause_state_class "$1" "$2"
  parked_gate_notice "$1" "$2" "$PAUSE_CREW_LINE"
  [ -z "$PARKED_GATE_REASON" ] || PAUSE_CLASS=gate
}

# The away posture's parked-gate read. The daemon owns triage there, so nothing
# else reads a `paused:` pane's current state, and a slow or unanswering
# no-mistakes must not hold the fleet scan behind that read. So it is bounded
# three ways: each pane is read at most once per STALE_ESCALATE_SECS, the cadence
# on which the attended path re-reads such a pane (pause_state_class); a poll
# starts at most one such read; and that read is killed past
# PARKED_GATE_READ_TIMEOUT and counts as no verdict. The one read goes to the due
# pane read least recently, never to the first in scan order: each completed scan
# reserves the next poll's read for the pane it passed over whose last read is
# oldest (a pane never read counts as oldest), and the read clears the
# reservation. The pane just read waits out its cadence whatever the read
# returned, so however many panes are paused, a pane passed over is read within
# one read per pane ahead of it, and one whose read always hangs or a reserved
# pane that is no longer due holds up the rest for at most a poll.
PARKED_GATE_NEXT_FILE="$STATE/.parked-gate-read-next"
parked_gate_scan_begin() {
  PARKED_GATE_READ_SPENT=0
  PARKED_GATE_RESERVED=
  [ ! -s "$PARKED_GATE_NEXT_FILE" ] || IFS= read -r PARKED_GATE_RESERVED < "$PARKED_GATE_NEXT_FILE" || true
  PARKED_GATE_NEXT=
  PARKED_GATE_NEXT_AGE=-1
}
parked_gate_scan_end() {
  if [ -n "$PARKED_GATE_NEXT" ]; then
    printf '%s\n' "$PARKED_GATE_NEXT" > "$PARKED_GATE_NEXT_FILE"
  elif [ -e "$PARKED_GATE_NEXT_FILE" ]; then
    rm -f "$PARKED_GATE_NEXT_FILE"
  fi
}
parked_gate_away_read() {  # <window> <task>
  local key marker age line
  PARKED_GATE_REASON=
  window_key_into key "$1"
  marker="$STATE/.paused-gate-read-$key"
  age_of_into age "$marker"
  [ "$age" -ge "$STALE_ESCALATE_SECS" ] || return 0
  if [ "$PARKED_GATE_READ_SPENT" -ne 0 ] \
    || { [ -n "$PARKED_GATE_RESERVED" ] && [ "$PARKED_GATE_RESERVED" != "$key" ]; }; then
    if [ "$PARKED_GATE_READ_SPENT" -ne 0 ]; then
      triage_log "parked-gate read deferred to the next poll (this poll already spent its read): $1"
    else
      triage_log "parked-gate read deferred to the next poll (this poll's read is reserved for a pane read less recently): $1"
    fi
    if [ "$age" -gt "$PARKED_GATE_NEXT_AGE" ]; then
      PARKED_GATE_NEXT=$key
      PARKED_GATE_NEXT_AGE=$age
    fi
    return 0
  fi
  PARKED_GATE_READ_SPENT=1
  if [ -n "$PARKED_GATE_RESERVED" ]; then
    PARKED_GATE_RESERVED=
    rm -f "$PARKED_GATE_NEXT_FILE"
  fi
  fm_watch_now > "$marker"
  line=$(crew_state_line "$2" "$PARKED_GATE_READ_TIMEOUT")
  [ -n "$line" ] || triage_log "parked-gate read gave no verdict (unreadable, or past its ${PARKED_GATE_READ_TIMEOUT}s bound): $1"
  parked_gate_notice "$1" "$2" "$line"
}

# Bound repeat first-sight alarms only when the semantic busy reader cannot
# classify the pane, the recovery-grade endpoint probe confirms its agent is
# still alive, AND the pane shows progress evidence inside one
# STALE_ESCALATE_SECS window: its own status log written within it, or its own
# task worktree written within it (crew_worktree_written_since, the same probe,
# prune list and depth the wedge timer's write deferral uses). An unknown-but-
# alive pane with neither keeps surfacing on every new hash exactly as any
# not-provably-working stale does, so a wedged pane that still animates is never
# silenced by liveness alone. The first inconclusive sight remains actionable.
# Exact idle, dead, missing, unreadable, and ambiguous endpoints retain their
# existing paths, and an already-classified quiet pane still reaches
# wedge_timer_check.
unknown_alive_stale_bound() {  # <window> <task>
  local win=$1 task=$2 meta verdict agent_alive
  [ -n "$task" ] || return 1
  meta="$STATE/$task.meta"
  if [ -f "$meta" ]; then
    verdict=$(fm_busy_classify_meta "$meta" "$task" "$STATE")
  else
    verdict=$(fm_busy_classify "$(window_backend "$win")" "$win" "$(window_harness "$win")" \
      "$task" "$STATE")
  fi
  [ "${verdict%% *}" = unknown ] || return 1
  agent_alive=$(fm_backend_agent_alive "$(window_backend "$win")" "$win" 2>/dev/null) || agent_alive=unknown
  [ "$agent_alive" = alive ] || return 1
  unknown_alive_progressing "$task" || return 1
  STALE_WAIT_DECLARATION="unknown-alive:$task:$(window_backend "$win"):$win:$verdict"
  stale_wait_throttled "$(window_key "$win")" "$STALE_WAIT_DECLARATION"
}

unknown_alive_progressing() {  # <task>
  local task=$1 anchor cutoff stamp rc=1
  age_younger_than "$STATE/$task.status" "$STALE_ESCALATE_SECS" && return 0
  cutoff=$(( $(fm_watch_now) - STALE_ESCALATE_SECS ))
  stamp=$(TZ=UTC0 date -d "@$cutoff" +%Y%m%d%H%M.%S 2>/dev/null) \
    || stamp=$(TZ=UTC0 date -r "$cutoff" +%Y%m%d%H%M.%S 2>/dev/null) \
    || return 1
  anchor=$(mktemp "$STATE/.unknown-alive-anchor.XXXXXX") || return 1
  TZ=UTC0 touch -t "$stamp" "$anchor" \
    && crew_worktree_written_since "$task" "$STATE" "$anchor" && rc=0
  rm -f "$anchor"
  return "$rc"
}

# Check and heartbeat cadence must survive actionable exits and restarts: the
# watcher may be relaunched before in-memory counters reach their threshold on a
# busy fleet. Persist the schedule as file mtimes instead.
age_of() {  # seconds since file mtime; "due immediately" if missing
  local age
  age_of_into age "$1"
  echo "$age"
}

# age_of_into <out-var> <file>: the age age_of prints, assigned instead. A path
# that is not there at all is due immediately without running stat.
age_of_into() {
  local __aoi_m __aoi_now
  if { [ ! -e "$2" ] && [ ! -L "$2" ]; } || ! stat_mtime_into __aoi_m "$2"; then
    printf -v "$1" '%s' 999999
    return 0
  fi
  fm_watch_now __aoi_now
  [ "$__aoi_m" -le "$__aoi_now" ] || { printf -v "$1" '%s' 999999; return 0; }
  printf -v "$1" '%s' "$(( __aoi_now - __aoi_m ))"
}

# age_at_least <file> <secs> / age_younger_than <file> <secs>: the age_of
# comparisons the poll loop makes, without a command substitution per test.
age_at_least() {
  local __aal_age
  age_of_into __aal_age "$1"
  [ "$__aal_age" -ge "$2" ]
}
age_younger_than() {
  local __ayt_age
  age_of_into __ayt_age "$1"
  [ "$__ayt_age" -lt "$2" ]
}

# Layer 2 + 3 signal scan: status files and turn-end markers.
# Each file is compared against its persisted reported signature in .seen-* rather
# than mtime-vs-a-startup-touch, so signals that land while no watcher is running
# are caught by the next one and same-second writes cannot slip through a strict
# -nt comparison.
# Status signatures include observable file and readability state, while turn-end
# markers retain their size-and-mtime signature.
# A status file is asked the wider wake question instead, so it also stays quiet
# when the only bytes it grew past the classified offset are this home's own
# bookkeeping appends; fm_wake_signal_seen_current (bin/fm-wake-lib.sh) owns that
# rule and every other signature change still reads as unreported.
# Pure read: prints one "<seen-file>\t<sig>\t<file>" line per changed file.
# The caller records reported state only after surfacing or intentional absorption,
# and commits a status classification position only after a successful span read.
scan_signals() {
  local f sig sf exclude
  # A remote mate's own parent channel is not a self-home task status log; the
  # home-shape-aware exclusion and its precedent live in
  # status_scan_parent_channel_exclude (fm-classify-lib.sh).
  exclude=$(status_scan_parent_channel_exclude "$STATE")
  for f in "$STATE"/*.status "$STATE"/*.turn-ended; do
    [ "$f" = "$exclude" ] && continue
    if [ ! -e "$f" ]; then
      case "$f" in *.status) [ -L "$f" ] || continue ;; *) continue ;; esac
    fi
    fm_wake_signal_sig_into sig "$f" || continue
    [ -n "$sig" ] || continue
    fm_wake_signal_seen_path_into sf "$STATE" "$f"
    case "$f" in
      *.status) fm_wake_signal_seen_current "$STATE" "$f" "$sig" && continue ;;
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

# Verify this process still owns the home's singleton watcher lock before
# refreshing shared liveness/stage files mid-cycle. Live watchers must match
# $WATCH_LOCK/pid == $WATCHER_PID; sourced callers/tests without WATCHER_PID
# refuse if another process holds a live lock file at $STATE/.watch.lock/pid.
watch_owns_singleton_lock() {
  local lock_dir="${WATCH_LOCK:-$STATE/.watch.lock}" lock_pid_file owner=''
  lock_pid_file="$lock_dir/pid"
  if [ -n "${WATCHER_PID:-}" ]; then
    [ -f "$lock_pid_file" ] && [ ! -L "$lock_pid_file" ] || return 1
    watch_file_into owner "$lock_pid_file" || true
    [ "$owner" = "$WATCHER_PID" ]
    return $?
  fi
  if [ -e "$lock_pid_file" ] || [ -L "$lock_pid_file" ]; then
    [ -f "$lock_pid_file" ] && [ ! -L "$lock_pid_file" ] || return 1
    watch_file_into owner "$lock_pid_file" || true
    [ "$owner" = "$$" ]
    return $?
  fi
  return 0
}

# Refresh the beacon at a completed boundary: when the next stage begins after
# the previous stage has returned, after away scan pre-checks or a prior
# status/claim fold returns, when a pane-staleness record begins after the
# previous record has returned, or when a scan itself returns. A blocked stage,
# fold, page, or capture must not refresh its own liveness evidence. This is
# not a timer.
# docs/turnend-guard.md "Guard grace and the poll cadence" owns the contract.
# Never follows symlinks, never beats for a superseded watcher, and never
# aborts the caller on a beacon write failure.
watch_record_progress_beat() {
  local beat="$STATE/.last-watcher-beat"
  watch_owns_singleton_lock || return 0
  [ ! -L "$beat" ] && [ ! -d "$beat" ] || return 0
  touch -- "$beat" 2>/dev/null || return 0
}

# watch_record_cycle: state/.watcher-cycle is a decimal that increases by one
# after a poll's signal, pane, and heartbeat decisions and before the wait for
# the next poll. Tests wait on this file. It is not the liveness beacon, so a
# stage touch cannot end that wait. A poll that exits on a wake never reaches
# this call. Never follows symlinks and never writes for a superseded watcher.
watch_record_cycle() {
  local n=0 tmp cycle_file="$STATE/.watcher-cycle"
  watch_owns_singleton_lock || return 0
  [ ! -L "$cycle_file" ] && { [ ! -e "$cycle_file" ] || [ -f "$cycle_file" ]; } || return 0
  if [ -f "$cycle_file" ]; then
    watch_file_into n "$cycle_file" || true
    case "$n" in
      ''|*[!0-9]*) n=0 ;;
    esac
  fi
  n=$((10#$n + 1))
  # A per-process scratch name instead of mktemp: only the lock owner writes it.
  tmp="$STATE/.watcher-cycle-${WATCHER_PID:-$$}"
  [ ! -L "$tmp" ] && [ ! -d "$tmp" ] || return 0
  if ! { printf '%s\n' "$n" > "$tmp" && mv -f -- "$tmp" "$cycle_file"; } 2>/dev/null; then
    rm -f -- "$tmp" 2>/dev/null || true
  fi
}

# watch_stage <name>: record which part of its poll this watcher is in, as one
# line "<pid>\t<epoch>\t<stage>" in state/.watcher-stage, so the guard's
# watcher-down banner can name where a stalled watcher stopped (bin/fm-guard.sh).
# Publish by rename so concurrent readers always see a complete record.
# Entering a stage also refreshes the liveness beacon, because the previous
# stage returned. A retry loop that calls this again would refresh it too.
watch_stage() {  # <name>
  local now tmp stage_file="$STATE/.watcher-stage"
  watch_owns_singleton_lock || return 0
  # Entering a stage means the previous one returned: a completed boundary.
  watch_record_progress_beat
  [ ! -L "$stage_file" ] && [ ! -d "$stage_file" ] || return 0
  fm_watch_now now
  tmp="$STATE/.watcher-stage-${WATCHER_PID:-$$}"
  [ ! -L "$tmp" ] && [ ! -d "$tmp" ] || return 0
  if ! { printf '%s\t%s\t%s\n' "${WATCHER_PID:-$$}" "$now" "$1" > "$tmp" && mv -f -- "$tmp" "$stage_file"; } 2>/dev/null; then
    rm -f -- "$tmp" 2>/dev/null || true
  fi
}

# watch_lock_deferred <name> <holder-pid>: this cycle skipped work behind a
# lock a live process held past its bound. That work advances its durable state
# only after it holds the lock, so a later cycle simply redoes it. The record
# state/.watcher-deferral.<name> keeps the first consecutive deferral's epoch
# for this watcher, which bin/fm-guard.sh reports as an outage once it outlives
# the stall bound; watch_lock_acquired clears it.
watch_lock_deferred() {  # <name> <holder-pid>
  local name=$1 holder=${2:-} file now owner tmp first=
  file="$STATE/.watcher-deferral.$name"
  fm_watch_now now
  if [ -f "$file" ]; then
    IFS=$'\t' read -r owner first _ < "$file" 2>/dev/null || first=
    [ "${owner:-}" = "$$" ] || first=
  fi
  if tmp=$(mktemp "$STATE/.watcher-deferral-$name-XXXXXX" 2>/dev/null); then
    if ! { printf '%s\t%s\t%s\t%s\n' "$$" "${first:-$now}" "$name" "$holder" > "$tmp" && mv -f -- "$tmp" "$file"; } 2>/dev/null; then
      rm -f -- "$tmp" 2>/dev/null || true
    fi
  fi
  triage_log "deferred $name work this cycle: its lock is held by $(fm_lock_holder_name "$holder") past its bound"
}

watch_lock_acquired() {  # <name>
  rm -f "$STATE/.watcher-deferral.$1" 2>/dev/null || true
}

procevent_surface_queued() {
  local key reason captured="" stranded="" unstarted=""
  PROCEVENT_SURFACED=
  [ -s "$FM_WAKE_QUEUE" ] || return 0
  if ! fm_wake_queue_lock_acquire; then
    watch_lock_deferred wake-queue "${FM_LOCK_HELD_PID:-}"
    return 0
  fi
  watch_lock_acquired wake-queue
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
    exec perl -e 'my $t = shift; my $owned = shift; my $pid = fork; die "fork failed" unless defined $pid; if (!$pid) { setpgrp(0, 0) unless $owned; exec @ARGV } my $group = $owned ? getpgrp(0) : $pid; my $stop = sub { $SIG{HUP} = $SIG{INT} = $SIG{TERM} = "IGNORE"; kill "TERM", -$group; select undef, undef, undef, 0.2; kill "KILL", $owned ? $pid : -$group; waitpid $pid, 0; exit 124 }; local $SIG{ALRM} = $stop; local $SIG{HUP} = $stop; local $SIG{INT} = $stop; local $SIG{TERM} = $stop; alarm $t; waitpid $pid, 0; exit($? >> 8)' "$CHECK_TIMEOUT" "${FM_CHECK_OWNED_GROUP:-0}" bash "$c" "$@"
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

# Stop-signal dispositions, installed with the EXIT trap below. HUP and TERM
# keep bash's native fatal-signal handling, which runs watcher_cleanup through
# the EXIT trap and then exits on every supported bash. A trap body such as
# 'exit 1' is not reliable for them: bash 5.2 runs a pending trap inside the
# parse of the next command substitution, the body then fails to parse ("trap:
# line 2: unexpected EOF while looking for matching `)'", or nothing at all),
# and the signal is consumed, so a stop request could leave this watcher
# polling forever while its stopper waits (fixed upstream in bash 5.3). Bash
# 3.2 holds HUP and TERM until a running command substitution's child exits, so
# pane reads and the event wait go through watcher_waited instead. INT keeps
# its trap because bash ignores a direct SIGINT while a child runs.
watcher_stop_signals() {
  trap - HUP TERM
  trap 'exit 1' INT
}

run_check_capture() {
  local pgid rc=0
  fm_check_output_cleanup
  FM_CHECK_RESULT=
  FM_CHECK_OUTPUT=$(mktemp "$STATE/.fm-check-output.XXXXXX") || return 1
  chmod 0600 "$FM_CHECK_OUTPUT" || { fm_check_output_cleanup; return 1; }
  FM_CHECK_SIGNAL_PENDING=
  # Defer stop signals only until the check's process group is recorded for
  # watcher_cleanup. Keep command substitutions out of this window: bash 5.2
  # can drop a trap that is pending when one is parsed (watcher_stop_signals).
  trap 'FM_CHECK_SIGNAL_PENDING=1' HUP INT TERM
  set -m
  ( FM_CHECK_OWNED_GROUP=1 run_check_process "$@" ) > "$FM_CHECK_OUTPUT" 2>/dev/null &
  FM_ACTIVE_CHECK_PID=$!
  FM_ACTIVE_CHECK_PGID=$FM_ACTIVE_CHECK_PID
  set +m
  watcher_stop_signals
  [ -z "$FM_CHECK_SIGNAL_PENDING" ] || exit 1
  watch_pgid_into pgid "$FM_ACTIVE_CHECK_PID"
  if [ -n "$pgid" ] && [ "$pgid" != "$FM_ACTIVE_CHECK_PGID" ]; then
    fm_active_check_stop || true
    fm_check_output_cleanup
    return 1
  fi
  wait "$FM_ACTIVE_CHECK_PID" || true
  FM_ACTIVE_CHECK_PID=
  fm_active_check_stop || return 1
  watch_file_into FM_CHECK_RESULT "$FM_CHECK_OUTPUT" || true
  fm_check_output_cleanup
  # Keep what the check printed before the cut, then report the cut itself.
  [ "$rc" -ne 124 ] || FM_CHECK_RESULT="${FM_CHECK_RESULT:+$FM_CHECK_RESULT$'\n'}timed out after ${CHECK_TIMEOUT}s"
}

# watch_pgid_into <out-var> <pid>: the process group `ps -o pgid= -p <pid>`
# reports, empty when the process is gone. Where /proc exists the group is read
# from /proc/<pid>/stat with builtins (the fields after the parenthesised
# command name are state, parent, group), so each pane read and check skips
# two forks; elsewhere ps answers as before.
if [ -r /proc/self/stat ]; then
  WATCH_PGID_PROC=1
else
  WATCH_PGID_PROC=0
fi
watch_pgid_into() {  # <out-var> <pid>
  local __wpi_line='' __wpi_pgid=''
  if [ "$WATCH_PGID_PROC" = 1 ]; then
    case "$2" in ''|*[!0-9]*) ;; *)
      if { IFS= read -r __wpi_line || :; } 2>/dev/null < "/proc/$2/stat" && [ -n "$__wpi_line" ]; then
        __wpi_line=${__wpi_line##*) }
        __wpi_line=${__wpi_line#* }
        __wpi_line=${__wpi_line#* }
        __wpi_pgid=${__wpi_line%% *}
      fi
    ;; esac
  else
    __wpi_pgid=$(ps -o pgid= -p "$2" 2>/dev/null | tr -d '[:space:]')
  fi
  printf -v "$1" '%s' "$__wpi_pgid"
}

FM_CAPTURE_OUTPUT=
WATCHER_CAPTURE=

fm_capture_output_cleanup() {
  [ -z "$FM_CAPTURE_OUTPUT" ] || rm -f -- "$FM_CAPTURE_OUTPUT"
  FM_CAPTURE_OUTPUT=
}

# watcher_waited: <command...> into WATCHER_CAPTURE with its exit status. The
# command runs as a waited background process group rather than inside $(...),
# so a stop is not held for a blocked read (watcher_stop_signals): pane reads
# (watcher_capture) and the event wait that spans a whole POLL
# (event_wait_or_sleep) both run here. The group is recorded like a check's, so
# watcher_cleanup stops one still in flight. Its own setup failures return 2,
# which the event wait reads as an unusable event path (sleep the budget).
# A completed read empties its output file and keeps it for the next one; a
# stopped or failed one removes it, so the next read starts a fresh file.
watcher_waited() {  # <command...>
  local rc pgid
  WATCHER_CAPTURE=
  if [ -z "$FM_CAPTURE_OUTPUT" ] || [ -L "$FM_CAPTURE_OUTPUT" ] || [ ! -f "$FM_CAPTURE_OUTPUT" ] \
    || [ -s "$FM_CAPTURE_OUTPUT" ]; then
    fm_capture_output_cleanup
    FM_CAPTURE_OUTPUT=$(mktemp "$STATE/.fm-capture-output.XXXXXX") || return 2
  fi
  FM_CHECK_SIGNAL_PENDING=
  trap 'FM_CHECK_SIGNAL_PENDING=1' HUP INT TERM
  # The group's stderr is redirected before the fork: bash 3.2 on macOS can
  # print a harmless "child setpgid ... Operation not permitted" race from the
  # child before the command's own redirections apply.
  set -m
  { "$@" < /dev/null > "$FM_CAPTURE_OUTPUT" & } 2>/dev/null
  FM_ACTIVE_CHECK_PID=$!
  FM_ACTIVE_CHECK_PGID=$FM_ACTIVE_CHECK_PID
  set +m
  watcher_stop_signals
  [ -z "$FM_CHECK_SIGNAL_PENDING" ] || exit 1
  watch_pgid_into pgid "$FM_ACTIVE_CHECK_PID"
  if [ -n "$pgid" ] && [ "$pgid" != "$FM_ACTIVE_CHECK_PGID" ]; then
    fm_active_check_stop || true
    fm_capture_output_cleanup
    return 2
  fi
  wait "$FM_ACTIVE_CHECK_PID"
  rc=$?
  FM_ACTIVE_CHECK_PID=
  fm_active_check_stop || { fm_capture_output_cleanup; return 2; }
  watch_file_into WATCHER_CAPTURE "$FM_CAPTURE_OUTPUT" || true
  { : > "$FM_CAPTURE_OUTPUT"; } 2>/dev/null || fm_capture_output_cleanup
  return "$rc"
}

# watcher_capture: fm_backend_capture through watcher_waited. The backend's
# adapter is loaded in this shell first (once; fm_backend_source keeps it
# loaded), so the waited read inherits it instead of sourcing its libraries
# again on every pane read. A load failure is left for the read to report.
watcher_capture() {  # <backend> <target> <lines> [expected-label]
  fm_backend_source "$1" >/dev/null 2>&1 || true
  watcher_waited fm_backend_capture "$@"
}

# The event wait's scratch directory, given to it as TMPDIR. A stop kills the
# wait before its own cleanup removes its reader FIFO, so the watcher owns the
# directory and removes it after each wait and in watcher_cleanup.
WATCHER_WAIT_TMP=

fm_wait_tmp_cleanup() {
  [ -z "$WATCHER_WAIT_TMP" ] || rm -rf -- "$WATCHER_WAIT_TMP"
  WATCHER_WAIT_TMP=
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
# heartbeat_open_work: an attended primary home with open work
# (fm_health_open_work in bin/fm-health-lib.sh) gets the 15-minute heartbeat
# floor; held and paused waits keep their own PAUSE_RESURFACE_SECS cadence and
# the HEARTBEAT_MAX backoff. A secondmate home never gets the floor.
heartbeat_open_work() {
  [ ! -e "$FM_HOME/.fm-secondmate-parent" ] || return 1
  fm_health_open_work "$FM_HOME" "$(fm_watch_now)" "$STATE"
}

heartbeat_scan_finds_actionable() {
  local f task record rest endpoint ident rc found=1 sig marker exclude
  # Same self-home exclusion as scan_signals: a remote mate's parent channel
  # must not come back through the heartbeat fail-safe backstop.
  exclude=$(status_scan_parent_channel_exclude "$STATE")
  FM_HEARTBEAT_SURFACE_ENDPOINTS=''
  for f in "$STATE"/*.status; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    [ "$f" = "$exclude" ] && continue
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

# checkpoint_inbox_sleep: the cycle's wait inside a secondmate's foreground
# checkpoint (bin/fm-watch-checkpoint.sh owns the contract and passes the
# parent-owned inbox). It sleeps the bounded poll budget in one-second steps
# followed by any fractional remainder, and exits 0 with
# "checkpoint-inbox: <names>" as soon as that inbox holds a record not yet
# announced, once the announced names are recorded in
# state/.checkpoint-inbox-seen; an unwritable record keeps it an ordinary wait.
# Only record names are printed, never bodies.
checkpoint_inbox_sleep() {
  local i=0 name names current seen="$STATE/.checkpoint-inbox-seen"
  local budget=${WATCH_WAIT_BUDGET:-$POLL} whole fraction=''
  whole=${budget%%.*}
  [ -n "$whole" ] || whole=0
  case "$budget" in *.*) fraction=0.${budget#*.} ;; esac
  while :; do
    names=''
    current=$(fm_task_inbox_records_in "$FM_WATCH_CHECKPOINT_INBOX")
    while IFS= read -r name; do
      [ -n "$name" ] || continue
      grep -Fqx "$name" "$seen" 2>/dev/null || names="$names $name"
    done <<EOF
$current
EOF
    if [ -z "$current" ]; then
      rm -f "$seen" 2>/dev/null || true
    elif [ -n "$names" ] && { printf '%s\n' "$current" > "$seen"; } 2>/dev/null; then
      echo "checkpoint-inbox:$names"
      exit 0
    fi
    if [ "$i" -ge "$whole" ]; then
      [ -z "$fraction" ] || sleep "$fraction"
      return 0
    fi
    sleep 1
    i=$((i + 1))
  done
}

# event_wait_or_sleep: the terminal wait of each supervision cycle. For a home
# with push-capable windows (herdr, rex), it replaces the blind `sleep POLL` with a
# bounded wait on the backend's native transition stream, so a crew going
# `blocked` wakes the supervisor sub-second instead of after the stale-pane
# wedge timer. For every other home - no push-capable window, backend not
# capable, or the event path proven unreliable this process - it sleeps the
# current poll budget,
# byte-for-byte today's behavior. The poll loop above still runs every cycle, so
# this only ever SHORTENS latency; it can never drop an escalation (the poll
# loop is the permanent fail-closed backstop). This preserves the single live
# supervision cycle: the reader is a short-lived subprocess of THIS watcher, not
# a second watcher, so every guard/beacon/arm/turn-end mechanism is unchanged.
event_wait_or_sleep() {
  local w b session first_backend="" first_session="" rec rc
  local wait_seconds=${WATCH_WAIT_BUDGET:-$POLL}
  local windows=() t3_windows=()
  if [ "${FM_WATCH_FOREGROUND_CHECKPOINT:-0}" = 1 ] && [ -n "${FM_WATCH_CHECKPOINT_INBOX:-}" ]; then
    checkpoint_inbox_sleep
    return
  fi
  local kind
  while IFS= read -r w; do
    window_backend_into b "$w"
    fm_backend_has_push "$b" || continue
    # Secondmate endpoints are supervised via status writes, not pane/agent
    # state (an idle or blocked secondmate agent pane is healthy by design), so
    # they are excluded from the fast escalation exactly as the stale loop skips
    # them.
    window_kind_into kind "$w"
    [ "$kind" = secondmate ] && continue
    # T3 Code's bounded wait runs only when no other push backend is recorded,
    # so adding a T3 task to a herdr home never takes herdr's fast path away.
    if [ "$b" = t3code ]; then
      t3_windows+=("$w")
      continue
    fi
    session=${w%%:*}
    if [ -z "$first_backend" ]; then first_backend=$b; first_session=$session; fi
    # One socket connection covers one backend+session; a home normally has a
    # single herdr or rex session. A window in a different backend/session stays on the
    # poll path this cycle.
    if [ "$b" != "$first_backend" ] || [ "$session" != "$first_session" ]; then
      continue
    fi
    windows+=("$w")
  done < <(recorded_windows)
  if [ "${#windows[@]}" -eq 0 ] && [ "${#t3_windows[@]}" -gt 0 ]; then
    first_backend=t3code
    first_session=$(fm_backend_event_session t3code "${t3_windows[0]}")
    windows=("${t3_windows[@]}")
  fi

  if [ "${#windows[@]}" -eq 0 ]; then
    sleep "$wait_seconds"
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
    sleep "$wait_seconds"
    return
  fi

  # Waited, never $(...): this blocks up to POLL, and bash 3.2 would hold a stop
  # signal for all of it (watcher_waited).
  fm_wait_tmp_cleanup
  WATCHER_WAIT_TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-watch-wait.XXXXXX") || WATCHER_WAIT_TMP=
  TMPDIR=${WATCHER_WAIT_TMP:-${TMPDIR:-/tmp}} FM_BACKEND_EVENTS_CAPABILITY_CONFIRMED=1 watcher_waited \
    fm_backend_wait_transition "$first_backend" "$first_session" "$wait_seconds" "$STATE" "${windows[@]}"
  rc=$?
  rec=$WATCHER_CAPTURE
  fm_wait_tmp_cleanup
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
      sleep "$wait_seconds"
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

# Probe the CPU count behind the load-throttle threshold once, so every later
# load-factor read in this loop and its tickers reuses it (bin/fm-load-lib.sh).
fm_load_cpus >/dev/null || true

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

# evict_stalled_holder <pid>: retire a live lock holder whose beacon stalled past
# WATCHER_STALL_BOUND. The pid is signalled only while it still proves the
# lock's own recorded identity (fm_watcher_lock_matches_pid: this home, this
# script, and the starttime+cmdline proof the lock carries), so a recycled pid
# is never touched, and never through a name or pattern match. The holder and
# everything it started are stopped together (fm_watcher_stop_tree): TERM, then
# KILL after 5 s, because a holder wedged in a blocking write never runs its
# TERM trap, and a helper it leaves behind can keep a home-wide lock.
# Succeeds only once the holder has exited.
evict_stalled_holder() {
  local pid=$1
  fm_watcher_lock_matches_pid "$STATE" "$WATCH_PATH" "$pid" "$FM_HOME" || return 1
  fm_watcher_stop_tree "$pid" "$(fm_pid_identity "$pid" 2>/dev/null)" 5 || true
  ! fm_pid_alive "$pid"
}

# Cleanup must exist before singleton PID publication and recovery startup.
# A checkpoint can interrupt either while the recovery lock is contended.
# Use the main shell PID that fm_lock_claim publishes, without a subshell.
WATCHER_PID=${BASHPID:-$$}
WATCHER_STARTUP_RETAIN_LOCK=0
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
  fm_lock_release "$WATCH_LOCK.steal"
  pr_poll_publish_release || cleanup_status=1
  pr_poll_control_release || cleanup_status=1
  if [ "$(cat "$WATCH_LOCK/pid" 2>/dev/null || true)" = "${WATCHER_PID:-}" ]; then
    owns_lock=1
    if [ "${WATCHER_RECOVERY_PENDING:-0}" -eq 1 ] \
      && [ "${FM_WATCH_DELIVERED_REASON:-}" = "check: rearm-resurface" ]; then
      transition=release-lock-existing
    fi
  fi
  # Quietly: a stop usually lands inside the waited event wait, and bash would
  # report the group it kills here as a "Terminated" job line on stderr.
  fm_active_check_stop 2>/dev/null || cleanup_status=1
  # The heartbeat ticker stops with this watcher (fleet_heartbeat_publish_detached).
  # A subshell can run this cleanup with the ticker's pid inherited, so only the
  # watcher's own shell stops it; the ticker also exits on its own once the
  # watcher is gone.
  if [ -n "${FLEET_HEARTBEAT_TICKER_PID:-}" ] && [ "${BASH_SUBSHELL:-0}" -eq 0 ]; then
    kill -TERM "$FLEET_HEARTBEAT_TICKER_PID" 2>/dev/null || true
  fi
  fm_check_output_cleanup
  fm_capture_output_cleanup
  fm_wait_tmp_cleanup
  fm_custom_check_snapshot_cleanup
  if [ "$owns_lock" -eq 1 ] && [ "$WATCHER_STARTUP_RETAIN_LOCK" -eq 0 ] \
    && ! fm_recovery_transition "$WATCHER_DOWNTIME_MARKER" "$transition" "$WATCH_LOCK" \
      downtime "$CLEANUP_LOCK_BOUND"; then
    echo "watcher: recovery state could not be persisted; retaining stale lock evidence" >&2
    cleanup_status=1
  fi
  return "$cleanup_status"
}
trap watcher_cleanup EXIT
watcher_stop_signals

EVICTED_PID=
EVICTED_BEAT_AGE=
BEAT="$STATE/.last-watcher-beat"
while ! fm_lock_try_acquire "$WATCH_LOCK" "$STARTUP_LOCK_BOUND"; do
  if [ -n "${FM_LOCK_HELD_PATH:-}" ]; then
    # The reclaim helper releases its steal and marker locks on publish
    # failure. No blocking pid means the write failed, not contention.
    if [ -z "${FM_LOCK_HELD_PID:-}" ]; then
      echo "watcher: FAILED - could not publish downtime marker $WATCHER_DOWNTIME_MARKER"
      exit 1
    fi
    # A live holder is the typed startup failure; a dying or clearing one is
    # worth another pass of the claim loop.
    if fm_pid_alive "$FM_LOCK_HELD_PID"; then
      echo "watcher: FAILED - startup lock $FM_LOCK_HELD_PATH held by live pid $FM_LOCK_HELD_PID"
      exit 1
    fi
    continue
  fi
  if [ -n "${FM_LOCK_HELD_PID:-}" ]; then
    if [ -e "$BEAT" ]; then
      beat_age=$(watch_lock_age "$BEAT")
      if [ "$beat_age" -ge "$WATCHER_STALE_GRACE" ]; then
        # One eviction per arm: the retry re-reads the lock and beacon, so a
        # holder that exited leaves a dead-pid lock the normal reclaim takes,
        # and a rival arm that won first reads as a fresh running watcher.
        if [ -z "$EVICTED_PID" ] && [ "$beat_age" -ge "$WATCHER_STALL_BOUND" ] \
          && [ "$(watch_lock_age "$WATCH_LOCK/pid")" -ge "$WATCHER_STALL_BOUND" ] \
          && evict_stalled_holder "$FM_LOCK_HELD_PID"; then
          EVICTED_PID=$FM_LOCK_HELD_PID
          EVICTED_BEAT_AGE=$beat_age
          continue
        fi
        echo "watcher: lock held by live pid $FM_LOCK_HELD_PID but heartbeat is stale for ${beat_age}s (>${WATCHER_STALE_GRACE}s); inspect or stop that watcher before re-arming." >&2
        exit 1
      fi
    elif [ "$(watch_lock_age "$WATCH_LOCK")" -ge "$WATCHER_STALE_GRACE" ]; then
      echo "watcher: lock held by live pid $FM_LOCK_HELD_PID but no heartbeat exists; inspect or stop that watcher before re-arming." >&2
      exit 1
    fi
    echo "watcher: already running pid $FM_LOCK_HELD_PID"
  else
    echo "watcher: already running"
  fi
  exit 0
done
if ! fm_lock_acquire_wait_max "$WATCH_LOCK.steal" "$STARTUP_LOCK_BOUND"; then
  echo "watcher: FAILED - could not serialize pid identity publication"
  exit 1
fi
if [ "$(cat "$WATCH_LOCK/pid" 2>/dev/null || true)" != "$WATCHER_PID" ]; then
  exit 1
fi
printf '%s\n' "$FM_HOME" > "$WATCH_LOCK/fm-home" || true
printf '%s\n' "$WATCH_PATH" > "$WATCH_LOCK/watcher-path" || true
# shellcheck disable=SC2034 # Consumed by wake() in the separately linted transition owner.
FM_WATCH_DELIVERY_PID=$WATCHER_PID
FM_WATCH_DELIVERY_IDENTITY=
WATCH_IDENTITY_ATTEMPT=0
while [ "$WATCH_IDENTITY_ATTEMPT" -lt 5 ]; do
  WATCH_IDENTITY_ATTEMPT=$((WATCH_IDENTITY_ATTEMPT + 1))
  FM_WATCH_DELIVERY_IDENTITY=$(fm_pid_identity "$WATCHER_PID" 2>/dev/null || true)
  [ -n "$FM_WATCH_DELIVERY_IDENTITY" ] && break
  [ "$WATCH_IDENTITY_ATTEMPT" -lt 5 ] && sleep 0.2
done
if [ -z "$FM_WATCH_DELIVERY_IDENTITY" ]; then
  echo "watcher: FAILED - could not read own pid identity after 5 attempts; releasing the singleton lock for a clean relaunch"
  exit 1
fi
if ! printf '%s\n' "$FM_WATCH_DELIVERY_IDENTITY" > "$WATCH_LOCK/pid-identity" 2>/dev/null \
  || [ "$(cat "$WATCH_LOCK/pid-identity" 2>/dev/null || true)" != "$FM_WATCH_DELIVERY_IDENTITY" ]; then
  # A lock or state directory torn down during publication is not an
  # identity failure: the poll loop's teardown checks own that exit reason,
  # so only a still-held lock makes an unpublished identity fatal here.
  if [ -d "$STATE" ] && [ "$(cat "$WATCH_LOCK/pid" 2>/dev/null || true)" = "$WATCHER_PID" ]; then
    echo "watcher: FAILED - could not publish own pid identity; releasing the singleton lock for a clean relaunch"
    exit 1
  fi
fi

fm_lock_release "$WATCH_LOCK.steal"

if [ -n "$EVICTED_PID" ]; then
  echo "watcher: replaced stalled pid $EVICTED_PID (beacon ${EVICTED_BEAT_AGE}s past hard bound ${WATCHER_STALL_BOUND}s)"
fi
# 0 when a row is queued, 1 when none is, and 124 when a live holder keeps the
# queue lock past its bound.
handling_successor_has_queued_row() {
  local queued=1
  fm_wake_queue_lock_acquire || return $?
  [ ! -s "$FM_WAKE_QUEUE" ] || queued=0
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  return "$queued"
}
WATCHER_RECOVERY_PENDING=0
if [ "${FM_WATCH_HANDLING_SUCCESSOR:-0}" != 1 ] \
  && [ "${FM_WATCH_FOREGROUND_CHECKPOINT:-0}" != 1 ]; then
  if ! fm_recovery_marker_reopen_announced "$WATCHER_DOWNTIME_MARKER"; then
    WATCHER_STARTUP_RETAIN_LOCK=1
    echo "watcher: recovery state could not be reopened safely; retaining stale lock evidence" >&2
    exit 1
  fi
fi
if ! fm_recovery_marker_arm_check "$WATCHER_DOWNTIME_MARKER"; then
  WATCHER_STARTUP_RETAIN_LOCK=1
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
# side-band nicety with bounds owned by fm-home-summary-refresh.sh's header.
# An eligible attempt can take far longer than one poll, even with failure
# backoff, so running it inline can put a full publication deadline between
# two beacon touches and starve the guard's grace. Nothing
# in the poll depends on the ledger, so start it and move on: the beacon keeps
# advancing no matter how slow the publication is.
#
# The trade the detachment makes: a reader can briefly see a ledger that
# predates the event this poll just surfaced, where the inline call published
# first. Publication is eventually consistent by design and every reader
# re-derives current state from the owning home anyway, while beacon freshness
# is what the whole supervision chain rests on.
#
# A status signal launches the helper at once when load is calm. Under load,
# subsequent launches in this watcher wait at least the load-scaled minimum
# idle gap (interval minus jitter) after its last launch. Without a status
# signal, it launches only when both the ledger and this watcher's last launch
# are older than the idle gap drawn at that launch, scaled by the current load
# factor, so a stale ledger cannot cause launches on every poll.
# A launch due while one is still running is held as a single pending
# follow-up that starts once the running one exits (still subject to the load
# pacing above), so signals coalesce rather than stacking.
# A launch that exits 75 (another fleet snapshot was running) published
# nothing, so it launches again regardless of gap or load pacing: at the poll
# that sees the first such exit, then, after each further consecutive one,
# once a wait counted from that exit has passed - one poll, doubling each
# time up to the summary interval. Any other exit ends the streak. Until the
# retry is due, a status signal adds nothing to it: the retry already owes a
# fresh pass. A collection that holds the home for minutes therefore costs a
# few retries rather than one per poll, and a retry never waits longer than
# the idle interval would have. The streak lives in state/.home-summary-busy
# (count and last busy epoch), written on each exit 75 and removed when the
# streak ends, so a watcher generation started after a wake carries on its
# predecessor's pacing, owing it the retry, instead of launching at once.
# fm-home-summary-refresh.sh's header owns whether an attempt is skipped.
HOME_SUMMARY_PID=
HOME_SUMMARY_PENDING=0
HOME_SUMMARY_LAST=0
HOME_SUMMARY_GAP=$HOME_SUMMARY_INTERVAL
HOME_SUMMARY_RETRY=0
HOME_SUMMARY_BUSY=0
HOME_SUMMARY_BUSY_AT=0
HOME_SUMMARY_BUSY_FILE=$STATE/.home-summary-busy
if read -r HOME_SUMMARY_BUSY HOME_SUMMARY_BUSY_AT _ 2>/dev/null < "$HOME_SUMMARY_BUSY_FILE"; then
  case "$HOME_SUMMARY_BUSY:$HOME_SUMMARY_BUSY_AT" in
    [1-9]*:[1-9]*) case "$HOME_SUMMARY_BUSY$HOME_SUMMARY_BUSY_AT" in *[!0-9]*) HOME_SUMMARY_BUSY=0 ;; esac ;;
    *) HOME_SUMMARY_BUSY=0 ;;
  esac
  if [ "$HOME_SUMMARY_BUSY" -gt 0 ]; then HOME_SUMMARY_RETRY=1; else HOME_SUMMARY_BUSY_AT=0; fi
else
  HOME_SUMMARY_BUSY=0
  HOME_SUMMARY_BUSY_AT=0
fi
home_summary_reap() {
  local rc=0
  [ -n "$HOME_SUMMARY_PID" ] || return 0
  ! kill -0 "$HOME_SUMMARY_PID" 2>/dev/null || return 0
  wait "$HOME_SUMMARY_PID" || rc=$?
  HOME_SUMMARY_PID=
  if [ "$rc" -eq 75 ]; then
    HOME_SUMMARY_RETRY=1
    HOME_SUMMARY_BUSY=$((HOME_SUMMARY_BUSY + 1))
    fm_watch_now HOME_SUMMARY_BUSY_AT
    printf '%s %s\n' "$HOME_SUMMARY_BUSY" "$HOME_SUMMARY_BUSY_AT" > "$HOME_SUMMARY_BUSY_FILE" 2>/dev/null || true
  elif [ "$HOME_SUMMARY_BUSY" -gt 0 ]; then
    HOME_SUMMARY_BUSY=0
    rm -f -- "$HOME_SUMMARY_BUSY_FILE" 2>/dev/null || true
  fi
}
# home_summary_busy_held <now>: true while a retry after consecutive exit-75
# launches must still wait (see the pacing note above).
home_summary_busy_held() {
  local wait=0 n=1
  [ "$HOME_SUMMARY_BUSY" -gt 1 ] && [ "$HOME_SUMMARY_BUSY_AT" -le "$1" ] || return 1
  wait=$POLL_CEILING
  while [ "$n" -lt $((HOME_SUMMARY_BUSY - 1)) ] && [ "$wait" -lt "$HOME_SUMMARY_INTERVAL" ]; do
    wait=$((wait * 2))
    n=$((n + 1))
  done
  [ "$wait" -le "$HOME_SUMMARY_INTERVAL" ] || wait=$HOME_SUMMARY_INTERVAL
  [ $(($1 - HOME_SUMMARY_BUSY_AT)) -lt "$wait" ]
}
home_summary_refresh_detached() {
  local now factor
  home_summary_reap
  if [ -n "$HOME_SUMMARY_PID" ]; then
    HOME_SUMMARY_PENDING=1
    return 0
  fi
  fm_watch_now now
  ! home_summary_busy_held "$now" || return 0
  factor=$(fm_load_factor)
  if [ "$HOME_SUMMARY_RETRY" -eq 0 ] && [ "$factor" -gt 1 ] && [ "$HOME_SUMMARY_LAST" -gt 0 ] \
    && [ $((now - HOME_SUMMARY_LAST)) -lt $(((HOME_SUMMARY_INTERVAL - HOME_SUMMARY_JITTER) * factor)) ]; then
    return 0
  fi
  FM_HOME_SUMMARY_IF_IDLE=1 \
    "$SCRIPT_DIR/fm-home-summary-refresh.sh" --best-effort </dev/null >/dev/null 2>&1 &
  HOME_SUMMARY_PID=$!
  HOME_SUMMARY_RETRY=0
  HOME_SUMMARY_PENDING=0
  if [ "$HOME_SUMMARY_LAST" -eq 0 ] && [ "${FM_TEST_SEAM:-0}" = 1 ] && [ -n "${FM_WATCH_RANDOM_SEED:-}" ]; then
    RANDOM=$FM_WATCH_RANDOM_SEED
  fi
  fm_watch_now HOME_SUMMARY_LAST
  watch_idle_due HOME_SUMMARY_GAP 0 "$HOME_SUMMARY_INTERVAL" "$HOME_SUMMARY_JITTER"
}
home_summary_idle_due() {
  local now gap
  home_summary_reap
  if [ "$HOME_SUMMARY_PENDING" -eq 1 ] || [ "$HOME_SUMMARY_RETRY" -eq 1 ]; then
    [ -z "$HOME_SUMMARY_PID" ] || return 1
    fm_watch_now now
    ! home_summary_busy_held "$now"
    return
  fi
  fm_watch_now now
  gap=$((HOME_SUMMARY_GAP * $(fm_load_factor)))
  [ $((now - HOME_SUMMARY_LAST)) -ge "$gap" ] \
    && age_at_least "$STATE/home-summary.json" "$gap"
}

# Opt-in lane capacity facts (docs/configuration.md "Lane capacity"): publish
# state/lane-capacity.json detached for the same beacon-freshness reason as the
# home summary above. bin/fm-capacity.sh's header owns the document.
LANE_CAPACITY_PID=
lane_capacity_publish_detached() {
  if [ -n "$LANE_CAPACITY_PID" ]; then
    if kill -0 "$LANE_CAPACITY_PID" 2>/dev/null; then
      return 0
    fi
    wait "$LANE_CAPACITY_PID" 2>/dev/null || true
    LANE_CAPACITY_PID=
  fi
  FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG \
    "$SCRIPT_DIR/fm-capacity.sh" --publish </dev/null >/dev/null 2>&1 &
  LANE_CAPACITY_PID=$!
}

# Automatic load relief (bin/fm-load-relief.sh owns the contract): one
# detached check beside the capacity publish while the same opt-in file
# exists, and every 30 s while a pause record exists without it, so removing
# the opt-in never strands a paused worker; single-flight like the publish.
LOAD_RELIEF_PID=
LOAD_RELIEF_LAST=0
load_relief_interval_due() {
  local now
  fm_watch_now now
  [ $((now - LOAD_RELIEF_LAST)) -ge 30 ]
}
load_relief_records_due() {
  local f
  for f in "$STATE/load-relief/paused"/*; do
    [ -f "$f" ] || continue
    load_relief_interval_due
    return
  done
  return 1
}
load_relief_check_detached() {
  if [ -n "$LOAD_RELIEF_PID" ]; then
    if kill -0 "$LOAD_RELIEF_PID" 2>/dev/null; then
      return 0
    fi
    wait "$LOAD_RELIEF_PID" 2>/dev/null || true
    LOAD_RELIEF_PID=
  fi
  FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG \
    "$SCRIPT_DIR/fm-load-relief.sh" check </dev/null >/dev/null 2>&1 &
  LOAD_RELIEF_PID=$!
  fm_watch_now LOAD_RELIEF_LAST
}

# Self-watching heartbeat ledger: publish state/heartbeat.json detached and
# single-flight so no read can hold a poll. bin/fm-heartbeat.sh's header owns the
# document and its bounds. An independent single-flight ticker, apart from this
# loop's own work, checks every POLL seconds and launches one detached
# publication when a relevant change has landed since its last launch - a new
# wake-queue sequence from any producer, or this loop's status-signal mark - and
# otherwise once its idle due arrives, drawn from [HEARTBEAT_LEDGER_IDLE -
# HEARTBEAT_LEDGER_JITTER, HEARTBEAT_LEDGER_IDLE] after each launch. A change
# launches only once HEARTBEAT_LEDGER_MIN_GAP seconds (at most the idle
# interval; 0 turns the gap off) have passed since this home's last launch by
# any watcher generation, stamped in STATE/.heartbeat-ledger-launch; a change
# inside the gap stays pending and launches at the first poll after the gap, so
# a burst of wakes coalesces into one publication. The idle due is never gated,
# so the stale bound below is unchanged. The larger
# of POLL rounded up to whole seconds and HEARTBEAT_LEDGER_IDLE is the cycle
# period passed to the heartbeat's stale bound (stale_after_secs, HB-3).
# While the host load is above the bin/fm-load-lib.sh throttle threshold each
# idle due is drawn from the throttled idle interval instead, and a relevant
# change waits for that idle due rather than launching at once. Once calm,
# a relevant change can launch early; without one the existing due remains.
# The next launch draws its idle due using the current load factor. Each
# launch reads the throttle factor once and passes it to the heartbeat as
# FM_HEARTBEAT_LOAD_FACTOR, so its stale bound and its own too-soon guard use
# the same factor as that launch's next idle due.
# An in-flight publication defers the next launch until a poll sees it finish.
# A launch that exits 75 (another fleet snapshot was running) published nothing,
# so the next poll launches again rather than waiting for the idle due.
# Event delivery and the watcher beat never wait on this ledger. The first launch is
# immediate unless it falls inside the gap, which leaves it pending for the
# ticker; the ticker stops when this watcher exits or no longer holds the
# singleton lock, and a publication already under way still completes.
FLEET_HEARTBEAT_PID=
FLEET_HEARTBEAT_TICKER_PID=
FLEET_HEARTBEAT_SEEN=
FLEET_HEARTBEAT_CHANGE_FILE=$STATE/.heartbeat-ledger-change
FLEET_HEARTBEAT_CHANGE_GEN=0
FLEET_HEARTBEAT_LAUNCH_FILE=$STATE/.heartbeat-ledger-launch
FLEET_HEARTBEAT_CYCLE=$HEARTBEAT_LEDGER_IDLE
FLEET_HEARTBEAT_FACTOR=1
[ "$FLEET_HEARTBEAT_CYCLE" -ge "$POLL_CEILING" ] || FLEET_HEARTBEAT_CYCLE=$POLL_CEILING
fleet_heartbeat_launch() {
  # Pass the cycle period defined above, never the wake heartbeat cadence
  # (bin/fm-heartbeat.sh stale_after_secs).
  FLEET_HEARTBEAT_FACTOR=$(fm_load_factor)
  FM_HOME=$FM_HOME FM_ROOT_OVERRIDE=$FM_ROOT FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG \
    FM_HEARTBEAT_CYCLE_SECS=$FLEET_HEARTBEAT_CYCLE FM_HEARTBEAT_LOAD_FACTOR=$FLEET_HEARTBEAT_FACTOR \
    "${FM_HEARTBEAT_BIN:-$SCRIPT_DIR/fm-heartbeat.sh}" --write </dev/null >/dev/null 2>&1 &
  FLEET_HEARTBEAT_PID=$!
  local stamp
  fm_watch_now stamp
  { printf '%s\n' "$stamp" > "$FLEET_HEARTBEAT_LAUNCH_FILE.$$" \
    && mv -f "$FLEET_HEARTBEAT_LAUNCH_FILE.$$" "$FLEET_HEARTBEAT_LAUNCH_FILE"; } 2>/dev/null \
    || rm -f "$FLEET_HEARTBEAT_LAUNCH_FILE.$$" 2>/dev/null || true
}

# fleet_heartbeat_in_gap <now>: true while this home's last launch, by any
# watcher generation, is fewer than HEARTBEAT_LEDGER_MIN_GAP seconds old. A
# missing, unreadable, or future stamp never holds a launch back.
fleet_heartbeat_in_gap() {
  local last=''
  [ "$HEARTBEAT_LEDGER_MIN_GAP" -gt 0 ] || return 1
  read -r last 2>/dev/null < "$FLEET_HEARTBEAT_LAUNCH_FILE" || return 1
  case "$last" in ''|*[!0-9]*) return 1 ;; esac
  last=$((10#$last))
  [ "$last" -le "$1" ] && [ $(($1 - last)) -lt "$HEARTBEAT_LEDGER_MIN_GAP" ]
}

# fleet_heartbeat_change_token <output-variable>: the change evidence the ticker
# compares between launches, read with builtins only: the wake-queue sequence
# (bin/fm-wake-lib.sh fm_wake_append) and this loop's status-signal mark.
fleet_heartbeat_change_token() {
  local seq='' mark=''
  read -r seq 2>/dev/null < "$STATE/.wake-queue.seq" || true
  read -r mark 2>/dev/null < "$FLEET_HEARTBEAT_CHANGE_FILE" || true
  printf -v "$1" '%s/%s' "$seq" "$mark"
}

# fleet_heartbeat_mark_change: the loop's coalesced status-signal set is a
# relevant change for the ledger even when triage absorbs it without a wake.
fleet_heartbeat_mark_change() {
  FLEET_HEARTBEAT_CHANGE_GEN=$((FLEET_HEARTBEAT_CHANGE_GEN + 1))
  printf '%s:%s\n' "$WATCHER_PID" "$FLEET_HEARTBEAT_CHANGE_GEN" > "$FLEET_HEARTBEAT_CHANGE_FILE" 2>/dev/null || true
}

# fleet_heartbeat_ledger_generated <output-variable>: the launch epoch of
# the last publication whose stale bound counted the throttled cycle.
fleet_heartbeat_ledger_generated() {
  local v
  [ -f "$STATE/heartbeat.json" ] || return 1
  v=$(jq -r 'select(.throttled == true) | .generated_epoch // empty' \
    "$STATE/heartbeat.json" 2>/dev/null) || return 1
  case "$v" in ''|*[!0-9]*) return 1 ;; esac
  printf -v "$1" '%s' "$((10#$v))"
}

fleet_heartbeat_ticker() {  # runs in its own subshell; $1 is the change token seen at its first launch
  local nap now due token generated='' launch_generated='' anchor candidate rc ticker_owner
  FLEET_HEARTBEAT_SEEN=$1
  trap - EXIT
  trap 'exit 0' HUP INT TERM
  if [ "${FM_TEST_SEAM:-0}" = 1 ] && [ -n "${FM_WATCH_RANDOM_SEED:-}" ]; then
    RANDOM=$FM_WATCH_RANDOM_SEED
  fi
  fm_watch_now now
  if fleet_heartbeat_in_gap "$now"; then
    # No real change token has this value, so the pending publication
    # launches at the first poll after the gap; the idle due below still
    # draws from the current load factor.
    FLEET_HEARTBEAT_SEEN=pending
    FLEET_HEARTBEAT_FACTOR=$(fm_load_factor)
  else
    fleet_heartbeat_launch
  fi
  fm_watch_now now
  # A re-armed ticker anchors its first due to the last actual publication,
  # so an immediate launch that the heartbeat skips cannot move that due a
  # full throttled interval past the publication's freshness bound.
  anchor=$now
  if fleet_heartbeat_ledger_generated generated && [ "$generated" -le "$now" ]; then
    anchor=$generated
    launch_generated=$generated
  fi
  watch_idle_due due "$anchor" "$((HEARTBEAT_LEDGER_IDLE * FLEET_HEARTBEAT_FACTOR))" "$HEARTBEAT_LEDGER_JITTER"
  if [ "$due" -le "$now" ]; then
    watch_idle_due due "$now" "$((HEARTBEAT_LEDGER_IDLE * FLEET_HEARTBEAT_FACTOR))" "$HEARTBEAT_LEDGER_JITTER"
  fi
  while :; do
    # Sleep one poll, or only until a nearer idle due, so the idle interval is
    # the launch interval rather than the next poll after it.
    nap=$POLL
    fm_watch_now now
    [ "$due" -le "$now" ] || [ $((due - now)) -ge "$POLL_CEILING" ] || nap=$((due - now))
    sleep "$nap" &
    nap=$!
    wait "$nap" 2>/dev/null || true
    kill -0 "$WATCHER_PID" 2>/dev/null || exit 0
    watch_file_into ticker_owner "$WATCH_LOCK/pid" || true
    [ "$ticker_owner" = "$WATCHER_PID" ] || exit 0
    if [ -n "$FLEET_HEARTBEAT_PID" ] && kill -0 "$FLEET_HEARTBEAT_PID" 2>/dev/null; then
      continue
    fi
    if [ -n "$FLEET_HEARTBEAT_PID" ]; then
      rc=0
      wait "$FLEET_HEARTBEAT_PID" 2>/dev/null || rc=$?
      FLEET_HEARTBEAT_PID=
      fm_watch_now now
      [ "$rc" -ne 75 ] || due=$now
      # A launch that published nothing leaves generated_epoch unchanged.
      # Preserve the deadline anchored to that publication instead of the
      # later full interval drawn when the skipped launch started.
      if fleet_heartbeat_ledger_generated generated; then
        if [ -n "$launch_generated" ] && [ "$generated" = "$launch_generated" ]; then
          candidate=$((generated + HEARTBEAT_LEDGER_IDLE * FLEET_HEARTBEAT_FACTOR))
          if [ "$candidate" -gt "$now" ] && [ "$candidate" -lt "$due" ]; then
            due=$candidate
          fi
        fi
        launch_generated=$generated
      else
        launch_generated=
      fi
    fi
    fleet_heartbeat_change_token token
    fm_watch_now now
    if [ "$now" -lt "$due" ]; then
      [ "$token" != "$FLEET_HEARTBEAT_SEEN" ] || continue
      ! fleet_heartbeat_in_gap "$now" || continue
      [ "$(fm_load_factor)" = 1 ] || continue
    fi
    [ -z "$FLEET_HEARTBEAT_PID" ] || wait "$FLEET_HEARTBEAT_PID" 2>/dev/null || true
    FLEET_HEARTBEAT_SEEN=$token
    if fleet_heartbeat_ledger_generated generated; then
      launch_generated=$generated
    else
      launch_generated=
    fi
    fleet_heartbeat_launch
    watch_idle_due due "$now" "$((HEARTBEAT_LEDGER_IDLE * FLEET_HEARTBEAT_FACTOR))" "$HEARTBEAT_LEDGER_JITTER"
  done
}

fleet_heartbeat_publish_detached() {
  if [ -n "$FLEET_HEARTBEAT_TICKER_PID" ] && kill -0 "$FLEET_HEARTBEAT_TICKER_PID" 2>/dev/null; then
    return 0
  fi
  [ -z "$FLEET_HEARTBEAT_TICKER_PID" ] || wait "$FLEET_HEARTBEAT_TICKER_PID" 2>/dev/null || true
  FLEET_HEARTBEAT_TICKER_PID=
  fleet_heartbeat_change_token FLEET_HEARTBEAT_SEEN
  ( fleet_heartbeat_ticker "$FLEET_HEARTBEAT_SEEN" ) </dev/null >/dev/null 2>&1 &
  FLEET_HEARTBEAT_TICKER_PID=$!
}

# Durable orders (bin/fm-order.sh owns the contract): re-deliver or escalate an
# order still pending past its leash clock, and recover leased acked orders
# whose lease has expired. Detached, because re-delivery may ring a terminal
# and escalation may file an issue, and throttled to once a minute while any
# pending order or leased acked work order exists.
ORDER_SWEEP_PID=
ORDER_SWEEP_STAMP="$STATE/.order-sweep"
orders_pending() {
  local orders_dir="${FM_DATA_OVERRIDE:-$FM_HOME/data}/orders" f
  [ -d "$orders_dir" ] && [ ! -L "$orders_dir" ] || return 1
  [ -d "$orders_dir/pending" ] && [ ! -L "$orders_dir/pending" ] || return 1
  for f in "$orders_dir/pending"/*.order; do
    [ -f "$f" ] && [ ! -L "$f" ] && return 0
  done
  return 1
}
order_acked_lease_present() {  # <file>: true for non-hold leased work orders
  local file=$1 line kind='' ack_at='' lease_secs=''
  local seen_kind=0 seen_ack_at=0 seen_lease=0 lines=0
  [ -f "$file" ] && [ ! -L "$file" ] && [ -r "$file" ] || return 1
  {
    while IFS= read -r line || [ -n "$line" ]; do
      lines=$((lines + 1))
      [ "$lines" -le 32 ] || break
      case "$line" in
        --) break ;;
        kind=*)
          if [ "$seen_kind" -eq 0 ]; then
            kind=${line#kind=}
            seen_kind=1
          fi
          ;;
        ack_at=*)
          if [ "$seen_ack_at" -eq 0 ]; then
            ack_at=${line#ack_at=}
            seen_ack_at=1
          fi
          ;;
        ack_lease_secs=*)
          if [ "$seen_lease" -eq 0 ]; then
            lease_secs=${line#ack_lease_secs=}
            seen_lease=1
          fi
          ;;
      esac
    done < "$file"
  } 2>/dev/null || return 1
  [ "$kind" = order ] && [ -n "$ack_at" ] && [ -n "$lease_secs" ]
}
orders_sweep_needed() {
  local orders_dir="${FM_DATA_OVERRIDE:-$FM_HOME/data}/orders" f
  orders_pending && return 0
  [ -d "$orders_dir" ] && [ ! -L "$orders_dir" ] || return 1
  [ -d "$orders_dir/acked" ] && [ ! -L "$orders_dir/acked" ] || return 1
  for f in "$orders_dir/acked"/*.order; do
    order_acked_lease_present "$f" && return 0
  done
  return 1
}
order_sweep_detached() {
  if [ -n "$ORDER_SWEEP_PID" ]; then
    if kill -0 "$ORDER_SWEEP_PID" 2>/dev/null; then
      return 0
    fi
    wait "$ORDER_SWEEP_PID" 2>/dev/null || true
    ORDER_SWEEP_PID=
  fi
  touch "$ORDER_SWEEP_STAMP" 2>/dev/null || true
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$SCRIPT_DIR/fm-order.sh" sweep </dev/null >/dev/null 2>&1 &
  ORDER_SWEEP_PID=$!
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
    if ! wait "$RECONCILE_REQUEST_PID"; then
      triage_log "secondmate reconcile notify request deferred"
    fi
    RECONCILE_REQUEST_PID=
  fi
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$SCRIPT_DIR/fm-secondmate-reconcile.sh" process-requests </dev/null >/dev/null 2>&1 &
  RECONCILE_REQUEST_PID=$!
}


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
  if ! fm_lock_acquire_wait_bounded "$PR_POLL_CONTROL_LOCK" "$WATCH_LOCK_WAIT"; then
    PR_POLL_CONTROL_LOCK=
    watch_lock_deferred "pr-poll-control-$id" "${FM_LOCK_HELD_PID:-}"
    PR_POLL_LOCK_DEFERRED=1
    return 1
  fi
  PR_POLL_PUBLISH_LOCK="$STATE/.pr-poll-publish-$id.lock"
  if ! fm_lock_acquire_wait_bounded "$PR_POLL_PUBLISH_LOCK" "$WATCH_LOCK_WAIT"; then
    PR_POLL_PUBLISH_LOCK=
    pr_poll_control_release || exit 1
    watch_lock_deferred "pr-poll-publish-$id" "${FM_LOCK_HELD_PID:-}"
    PR_POLL_LOCK_DEFERRED=1
    return 1
  fi
  watch_lock_acquired "pr-poll-control-$id"
  watch_lock_acquired "pr-poll-publish-$id"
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
  local managed_queue_rc=0
  if [ "${FM_WATCH_MANAGED_HOLD:-}" = 1 ] \
    && [ "${FM_MANAGED_WAKE_DELIVERED:-0}" = 1 ]; then
    handling_successor_has_queued_row || managed_queue_rc=$?
    case "$managed_queue_rc" in
      0) return 0 ;; # The wake was delivered and still awaits acknowledgement.
      1) FM_MANAGED_WAKE_DELIVERED=0 ;; # The queue drained; retire the episode below.
      *) return 0 ;; # A contended queue cannot justify another delivery.
    esac
  fi
  # Handling successors already have a predecessor-delivered wake on the way.
  # Re-announcing from this cycle is what turned a lost handshake into an
  # unbounded recovery loop. A handled host turn explicitly settles its
  # handoff after consuming the predecessor's rows, making any row left for
  # main a recoverable downtime episode.
  if [ "${FM_WATCH_HANDLING_SUCCESSOR:-0}" = 1 ]; then
    local successor_rc=0
    fm_recovery_marker_arm_check "$WATCHER_DOWNTIME_MARKER" || successor_rc=$?
    if [ "$successor_rc" -eq 124 ]; then
      watch_lock_deferred wake-queue "${FM_LOCK_HELD_PID:-}"
      return 0
    elif [ "$successor_rc" -ne 0 ]; then
      echo "watcher: recovery state could not be consumed safely" >&2
      exit 1
    fi
    watch_lock_acquired wake-queue
    [ "$FM_RECOVERY_MARKER_ACTION" = recover ] || return 0
    handling_successor_has_queued_row || successor_rc=$?
    if [ "$successor_rc" -eq 124 ]; then
      watch_lock_deferred wake-queue "${FM_LOCK_HELD_PID:-}"
    elif [ "$successor_rc" -ne 0 ]; then
      return 0
    fi
    wake "check: rearm-resurface"
  fi
  if [ "$WATCHER_RECOVERY_PENDING" -ne 1 ]; then
    local arm_rc=0
    fm_recovery_marker_arm_check "$WATCHER_DOWNTIME_MARKER" || arm_rc=$?
    if [ "$arm_rc" -eq 124 ]; then
      # Only reads the marker: a wake-queue lock held past its bound defers it.
      watch_lock_deferred wake-queue "${FM_LOCK_HELD_PID:-}"
      return 0
    elif [ "$arm_rc" -ne 0 ]; then
      echo "watcher: recovery state could not be consumed safely" >&2
      exit 1
    fi
    watch_lock_acquired wake-queue
    [ "$FM_RECOVERY_MARKER_ACTION" = recover ] || return 0
  fi
  wake "check: rearm-resurface"
  if [ "${FM_WATCH_SECONDMATE_HOLD:-}" = 1 ]; then
    # The hold loop retries a failed notification separately. Reusing the
    # startup indication on every pass rings again after the mate handles
    # the inbox record, even when it has already drained the recovered wake.
    WATCHER_RECOVERY_PENDING=0
  fi
}

# Stall ledger: at most one observe per minute. The stamp check skips the
# helper on the polls in between. A ledger failure never stops supervision.
stall_ledger_tick() {
  local min stamp now age
  min=${FM_STALL_LEDGER_MIN_SECS:-60}
  case "$min" in
    ''|*[!0-9]*) min=60 ;;
  esac
  stamp=$STATE/.stall-ledger-observed
  if [ "$min" -gt 0 ] && [ -f "$stamp" ] && [ ! -L "$stamp" ]; then
    now=$(fm_watch_now)
    age=$(cat "$stamp" 2>/dev/null || true)
    case "$now" in
      ''|*[!0-9]*) ;;
      *)
        case "$age" in
          ''|*[!0-9]*) ;;
          *)
            if [ "$now" -ge "$age" ] && [ $((now - age)) -lt "$min" ]; then
              return 0
            fi
            ;;
        esac
        ;;
    esac
  fi
  fm_run_timed "$WATCH_HELPER_BUDGET" env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$SCRIPT_DIR/fm-stall-ledger.sh" observe >/dev/null 2>&1 || true
}

while :; do
  if [ "${FM_WATCH_SECONDMATE_HOLD:-}" = 1 ]; then
    if fm_secondmate_watch_binding_valid; then
      FM_SM_BINDING_MISSES=0
      [ "${FM_SM_NOTIFY_RETRY:-0}" -eq 0 ] || ! fm_secondmate_watch_notify || FM_SM_NOTIFY_RETRY=0
    else
      FM_SM_BINDING_MISSES=$(( ${FM_SM_BINDING_MISSES:-0} + 1 ))
      [ "$FM_SM_BINDING_MISSES" -lt 3 ] || exit 1
    fi
  fi
  # Native Codex may tear down the async hook and its watchdog together.
  # fm-codex-stop-park.sh owns this optional identity binding. Self-expiry
  # closes the normal recovery generation and lets the arm/host exit too.
  if [ -n "${FM_CODEX_PARK_OWNER_PID:-}" ] \
    && { ! fm_pid_alive "$FM_CODEX_PARK_OWNER_PID" \
      || [ "$(fm_pid_identity "$FM_CODEX_PARK_OWNER_PID" 2>/dev/null)" != "${FM_CODEX_PARK_OWNER_IDENTITY:-}" ]; }; then
    echo 'watcher: exiting - native Codex park owner is gone' >&2
    exit 1
  fi
  # Home-gone exit: a deleted home, state directory, or code root means this
  # watcher's world is gone (a torn-down temporary home or a discarded
  # disposable checkout). Exit with a logged reason rather than writing state
  # into nothing, or into a live home from a checkout that no longer exists.
  # A detached helper this watcher started (home-summary refresh, reconcile)
  # can recreate a deleted state directory before the next poll, so a lock
  # with no holder at all is read as the same teardown when the state directory
  # is no longer the one this watcher holds open. A lock with no holder in the
  # same directory was released by a successor - one still relinking the lock
  # it reclaimed from this watcher, or one that already delivered its wake and
  # exited before this poll - so it is the self-eviction below.
  # Scoped to this process alone: no other watcher is signalled.
  if [ "$WATCH_HOME_EXISTED" -eq 1 ] && [ ! -d "$FM_HOME" ]; then
    echo "watcher: exiting - home no longer exists: $FM_HOME" >&2
    exit 1
  elif [ ! -d "$STATE" ]; then
    echo "watcher: exiting - state directory no longer exists: $STATE" >&2
    exit 1
  elif [ ! -e "$WATCH_LOCK/pid" ] \
    && { [ "$WATCH_STATE_HELD" -ne 1 ] || [ "$(watch_state_inode)" != "$WATCH_STATE_INODE" ]; }; then
    echo "watcher: exiting - state directory was torn down (singleton lock removed): $STATE" >&2
    exit 1
  elif [ ! -d "$SCRIPT_DIR" ]; then
    echo "watcher: exiting - code root no longer exists: $SCRIPT_DIR" >&2
    exit 1
  fi

  # Self-eviction: if the singleton lock no longer names this process, a second
  # watcher has taken over (e.g. a transient duplicate from a racy arm). Stand
  # down so the rightful singleton continues alone. The EXIT trap's release
  # no-ops because the lock pid is not ours, so the survivor's lock is untouched.
  # This makes any duplicate self-resolve within one poll instead of persisting
  # and doubling every wake.
  watch_file_into WATCH_LOCK_OWNER "$WATCH_LOCK/pid" || true
  if [ "$WATCH_LOCK_OWNER" != "$WATCHER_PID" ]; then
    exit 0
  fi

  # Liveness beacon for fm-guard.sh: a fresh mtime here means a watcher is
  # alive. Supervision scripts warn when this goes stale with tasks in flight.
  watch_record_progress_beat

  if [ -d "$STATE/delegated" ] && [ ! -L "$STATE/delegated" ]; then
    FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" fm_run_timed "$WATCH_HELPER_BUDGET" bash "$SCRIPT_DIR/fm-delegated.sh" check >/dev/null || true
  fi

  P0_BLOCKER_ALARMS=
  while IFS= read -r w; do
    watch_record_progress_beat
    window_to_task_into task "$w" "$STATE"
    p0_blocker_alarm "$w" "$task"
  done < <(recorded_windows)

  # The P0 alarms are already queued, so a captain failover wake that ends this
  # poll first still leaves them for the supervisor; the reverse order would
  # skip the failover check until a later poll.
  captain_provider_failover_check || true
  [ -z "$P0_BLOCKER_ALARMS" ] || wake "$P0_BLOCKER_ALARMS"

  fleet_heartbeat_publish_detached

  for budget_meta in "$STATE"/*.meta; do
    [ -f "$budget_meta" ] && [ ! -L "$budget_meta" ] || continue
    grep -q '^budget_inclusive_hard=' "$budget_meta" || continue
    fm_run_timed "$WATCH_HELPER_BUDGET" "$BASH" "$SCRIPT_DIR/fm-task-budget.sh" \
      tick "$budget_meta" "$CONFIG" "$FM_HOME" || true
  done

  # Opt-in fleet activity ledger (docs/fleet-ledger.md): pick up newly appended
  # status lines before this cycle can exit on a wake. Off costs one file test.
  [ ! -e "$CONFIG/fleet-ledger" ] || fm_run_timed "$WATCH_HELPER_BUDGET" env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" "$SCRIPT_DIR/fm-fleet-ledger.sh" capture || true
  stall_ledger_tick || true
  # Opt-in Herdr project groups (docs/herdr-backend.md "Project groups"):
  # display-only tags and agents view, never a wake. Off costs one file test.
  [ ! -e "$CONFIG/herdr-project-groups" ] || fm_run_timed "$WATCH_HELPER_BUDGET" env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" "$SCRIPT_DIR/fm-herdr-groups.sh" sync || true
  # Opt-in Rex attention marks, validation progress, and tint (docs/rex-backend.md
  # "Attention marks"): display and desktop notification only, never a wake.
  # Off (no config file and no cached record) costs two file tests and a glob.
  if [ -e "$CONFIG/rex-status-marks" ] || [ -e "$CONFIG/rex-tint" ] \
    || compgen -G "$STATE/.rex-mark-*" >/dev/null || compgen -G "$STATE/.rex-progress-*" >/dev/null \
    || compgen -G "$STATE/.rex-tint-*" >/dev/null; then
    FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG "$SCRIPT_DIR/fm-rex-marks.sh" sync >/dev/null 2>&1 || true
  fi

  if home_summary_idle_due; then
    home_summary_refresh_detached
  fi
  # Opt-in lane capacity facts: off costs one file test.
  # A relief pass runs at most every 30s on its own clock, so a capacity
  # document that never appears (no jq, a failed write) cannot run one per
  # poll and resume every paused worker at once.
  if [ -e "$CONFIG/lane-capacity" ] && age_at_least "$STATE/lane-capacity.json" 30; then
    lane_capacity_publish_detached
    ! load_relief_interval_due || load_relief_check_detached
  elif [ ! -e "$CONFIG/lane-capacity" ] && load_relief_records_due; then
    load_relief_check_detached
  fi

  # Durable orders: off (no pending or leased acked order) costs at most two globs.
  if orders_sweep_needed && age_at_least "$ORDER_SWEEP_STAMP" 60; then
    order_sweep_detached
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
  watch_stage pending-reply
  fm_pending_reply_tick "$STATE" || true

  open_decision_reminder_tick || {
    echo 'watcher: open-decision reminder check failed' >&2
    exit 1
  }
  [ -z "$OPEN_DECISION_REMINDER" ] || wake "$OPEN_DECISION_REMINDER"

  watch_stage disk-retry
  disk_retry_tick
  [ -z "$DISK_RETRY_REASON" ] || wake "$DISK_RETRY_REASON"

  watch_stage stall-watch
  stall_watch_tick
  [ -z "$STALL_WATCH_REASON" ] || wake "$STALL_WATCH_REASON"

  # Each away tick is its own stage: their per-status scans and any captain
  # page can run for minutes on a large fleet, so the guard's stage record
  # must name where the watcher actually is instead of leaving that whole span
  # under the stall-watch label (bin/fm-guard.sh names this record in its
  # watcher-down banner).
  watch_stage away-decision-age
  away_decision_age_tick || {
    echo 'watcher: away decision age check failed' >&2
    exit 1
  }
  watch_stage away-gate-council
  away_gate_council_tick \
    || echo 'watcher: away gate council check failed; the council is skipped this cycle' >&2
  [ -z "$GATE_COUNCIL_WAKE" ] || wake "$GATE_COUNCIL_WAKE"
  # Endpoint liveness runs before queue observation: a positively dead or
  # missing secondmate endpoint is relaunched here on a bounded cadence, which
  # is also what unsticks that mate's foreign wake queue. The tick's single
  # wake exits the cycle like every other wake, so its marker is stamped before
  # any relaunch and the restarted watcher will not re-probe early.
  watch_stage secondmate-liveness
  secondmate_liveness_tick || {
    echo "watcher: secondmate liveness check failed" >&2
    exit 1
  }

  # A live secondmate endpoint does not prove that its own wake loop is alive.
  # Observe the foreign queue before the rest of this cycle so an aged row wakes
  # the parent without consuming or rewriting the receiving home's record.
  watch_stage secondmate-wake-loop
  secondmate_wake_stall_tick || {
    echo "watcher: secondmate wake-loop observation failed" >&2
    exit 1
  }

  # Process-to-event liveness repair. This never discovers a result by polling:
  # each registered source has its own child blocking on that source, and this
  # only republishes results already captured durably and restarts a source
  # whose owner is gone. It is a no-op with nothing registered.
  watch_stage process-events
  if [ -d "$STATE/procevent" ]; then
    fm_run_timed "$WATCH_HELPER_BUDGET" env FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-procevent.sh" reconcile >/dev/null 2>&1 || true
  fi
  # Then deliver any queued-but-unsurfaced result, including one a runner
  # published while this watcher was between cycles.
  procevent_surface_queued

  # A process-event result carries richer adapter-owned wake context than the
  # generic recovery reason, so give that owner first refusal.
  watch_stage recovery-marker
  resurface_after_downtime

  # The existing poll loop also owns the bounded inactive-outcome cadence.
  # This is mechanical and silent unless a durable terminal-outcome obligation
  # was created, so quiet cycles never wake firstmate or consume model tokens.
  watch_stage inactive-outcomes
  inactive_out=
  if inactive_out=$(fm_run_timed "$WATCH_HELPER_BUDGET" env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$SCRIPT_DIR/fm-inactive-reconcile.sh" scan 2>/dev/null); then
    if [ -n "$inactive_out" ]; then
      wake "check: inactive-outcome"
    fi
  else
    triage_log "inactive-outcome reconciliation unavailable"
  fi

  # Linked-worktree cleanup. bin/fm-worktree-cleanup.sh owns each decision
  # and the log. The pass prints nothing, so it does not wake supervision.
  watch_stage worktree-cleanup
  if [ "${FM_WORKTREE_CLEANUP:-1}" != 0 ] \
    && age_at_least "$STATE/.last-worktree-cleanup" "$CHECK_INTERVAL"; then
    if ! fm_run_timed "$WATCH_HELPER_BUDGET" env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
      "$SCRIPT_DIR/fm-worktree-cleanup.sh" scan; then
      triage_log "worktree cleanup unavailable"
    fi
    touch "$STATE/.last-worktree-cleanup"
  fi

  # Slow per-task checks (firstmate writes these, e.g. a merged-PR poll).
  # Time-based via .last-check mtime so the cadence survives watcher restarts.
  # Evaluated BEFORE the signal scan: wake() exits the cycle, so a check placed
  # after the signal scan would be starved whenever a chatty sibling crewmate
  # keeps producing signals - the slow poll (e.g. merge detection) would then
  # never run until the fleet went quiet. Checks are due only every
  # CHECK_INTERVAL, so most cycles skip this block and fall straight through.
  watch_stage checks
  if age_at_least "$STATE/.last-check" "$CHECK_INTERVAL"; then
    rejected_checks=
    contribution_check_output=
    # Close merged tasks in the background: teardown can take minutes and this
    # cycle may exit at any wake (bin/fm-closeout.sh due serializes itself).
    for due_mark in "$STATE"/*.closeout-due; do
      [ -e "$due_mark" ] || break
      FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" nohup "$SCRIPT_DIR/fm-closeout.sh" due \
        </dev/null >>"$STATE/.closeout-due.log" 2>&1 &
      break
    done
    # Record each PR a task reported but nobody recorded, so its merge poll
    # below runs in this same sweep (bin/fm-pr-check.sh owns the scan).
    pr_register_reason=
    if [ -e "$CONFIG/pr-register-scan" ]; then
      FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" run_check_capture "$SCRIPT_DIR/fm-pr-check.sh" scan || exit 1
      if [ -n "$FM_CHECK_RESULT" ]; then
        pr_register_reason="check: pr-register: $FM_CHECK_RESULT"
        fm_wake_append check pr-register "$pr_register_reason" || exit 1
      fi
    fi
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
          if ! fm_lock_acquire_wait_bounded "$PR_POLL_CONTROL_LOCK" "$WATCH_LOCK_WAIT"; then
            PR_POLL_CONTROL_LOCK=
            watch_lock_deferred "pr-poll-control-$id" "${FM_LOCK_HELD_PID:-}"
            continue
          fi
          watch_lock_acquired "pr-poll-control-$id"
          if ! fm_pr_poll_snapshot_matches "$STATE" "$id" "$SCRIPT_DIR/fm-pr-poll.sh"; then
            pr_poll_control_release || exit 1
            triage_log "PR poll for $id changed before its validated check; skipping the stale snapshot"
            continue
          fi
          run_check_capture "$SCRIPT_DIR/fm-pr-poll.sh" --validated \
            "$provider" "$url" "$host" "$path" "$number" || exit 1
          out=$FM_CHECK_RESULT
        elif [ "${PR_POLL_LOCK_DEFERRED:-}" = 1 ]; then
          PR_POLL_LOCK_DEFERRED=
          continue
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
        # One line, as the queued row stores it: wake consumers keep only
        # prefixed lines, so a later output line would otherwise be dropped.
        reason="check: $c: $(printf '%s' "$out" | fm_wake_clean_field)"
        if [ "$is_pr_poll" -eq 1 ] && [ "$out" = merged ]; then
          if [ "$(fm_meta_get "$STATE/$id.meta" kind)" = secondmate ]; then
            # A merge poll armed on a secondmate is residue: the mate is a
            # persistent worker, never landed work, and the merge it detected
            # belongs to a task in the mate's own home. Retire the poll with no
            # outcome and no wake; bin/fm-pr-check.sh refuses to arm another.
            retire_merged_pr_poll "$id"
            pr_poll_control_release || exit 1
            touch "$STATE/.last-check"
            triage_log "retired a merge poll armed on secondmate $id without reporting an outcome"
            continue
          fi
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
          # bin/fm-closeout.sh owns what happens to the queued task.
          FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-closeout.sh" queue "$id" \
            || triage_log "merged task $id could not be queued for closeout"
          retire_merged_pr_poll "$id"
          pr_poll_control_release || exit 1
          touch "$STATE/.last-check"
          if [ "$FM_MERGE_OUTCOME_ALREADY_RECORDED" = true ]; then
            triage_log "absorbed duplicate merged PR poll result for $id"
            continue
          fi
          wake "$reason"
          continue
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
    # A ship whose local branch fell behind its own still-open PR head gets one
    # relaunch request per new head (bin/fm-pr-behind.sh owns the contract).
    pr_behind_reason=
    if [ "${FM_PR_BEHIND:-1}" != 0 ]; then
      # Refresh the watcher beacon before and after the bounded scan so prior
      # check polls plus a relaunch never age .last-watcher-beat past stale grace.
      watch_record_progress_beat
      watch_stage pr-behind
      pr_behind_now=0
      fm_watch_now pr_behind_now
      pr_behind_out=$(fm_run_timed "$FAILOVER_WATCH_TIMEOUT" env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
        FM_PR_BEHIND_DEADLINE=$((pr_behind_now + FAILOVER_WATCH_TIMEOUT - FAILOVER_WATCH_DEADLINE_MARGIN)) \
        FM_PR_BEHIND_RELAUNCH_TIMEOUT="$FAILOVER_WATCH_RELAUNCH_TIMEOUT" \
        "$SCRIPT_DIR/fm-pr-behind.sh" scan </dev/null 2>/dev/null) || triage_log "PR-behind scan ended early"
      watch_record_progress_beat
      while IFS=$'\t' read -r pr_behind_key pr_behind_line; do
        [ -n "$pr_behind_key" ] && [ -n "$pr_behind_line" ] || continue
        fm_wake_append check "$pr_behind_key" "$pr_behind_line" || exit 1
        pr_behind_reason=${pr_behind_reason:-$pr_behind_line}
      done <<EOF
$pr_behind_out
EOF
    fi
    touch "$STATE/.last-check"
    [ -z "$pr_register_reason" ] || wake "$pr_register_reason"
    if [ -n "$contribution_check_output" ]; then
      wake "$contribution_check_output"
    fi
    # Its rows are already durable, so an earlier wake above loses none of them.
    [ -z "$pr_behind_reason" ] || wake "$pr_behind_reason"
  fi

  # On the first changed signal, linger one grace period and re-scan before
  # classifying: a crewmate's final status write and the same turn's turn-end
  # hook land seconds apart, and reporting them as separate actionable wakes
  # costs a full firstmate turn each. The re-scan also picks up a newer
  # signature for an already-pending file (last write wins below).
  watch_stage status-signals
  pending=$(scan_signals)
  if [ -n "$pending" ]; then
    # Mark the change for the heartbeat ledger at once, so its refresh does not
    # wait out the grace; the coalesced set marks it again below.
    fleet_heartbeat_mark_change
    sleep "$SIGNAL_GRACE"
    reconcile_overdue_pauses
    pending=$(printf '%s\n%s' "$pending" "$(scan_signals)")
    # The final coalesced signal set is the watcher-carried status-change
    # trigger for this home's published summary and its heartbeat ledger.
    # Start the summary before either surfacing or absorbing the signal, but
    # never wait on it: see home_summary_refresh_detached for why publication
    # stays off the beacon's path. Publication failure stays side-band.
    home_summary_refresh_detached
    fleet_heartbeat_mark_change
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
      else
        triage_log "absorbed benign $reason"
      fi
    fi
  fi

  # Layer 1 backbone: pane staleness. Two consecutive identical hashes with no busy
  # signature means the crewmate finished, is waiting, or is wedged. Each distinct
  # stale hash is surfaced, absorbed, or timed toward escalation once (.stale-*
  # remembers the hash already classified, or the declaration a busy pane's
  # crossed turn bound already handed to the away-mode daemon).
  watch_stage pane-staleness
  parked_gate_scan_begin
  while IFS= read -r w; do
    watch_record_progress_beat
    window_kind_into kind "$w"
    window_to_task_into task "$w" "$STATE"
    # Steering-inbox loss detection runs before the secondmate stale
    # exemption below, because a mate's steers land in an inbox too.
    [ -z "$task" ] || inbox_steer_check "$w" "$task"
    window_key_into key "$w"
    status_declared_wait_line_into last "$STATE/$task.status"
    if [ "$kind" = ship ] && [ -n "$task" ]; then
      external_pr_check_pause_notice "$w" "$task" "$last" || exit 1
    fi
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
      # A Claude mate's StopFailure hook records a provider refusal. Without
      # that record, an idle mate whose pane shows the usage-limit menu is the
      # same refusal: the menu can appear with no hook record, and the mate
      # would otherwise sit on it. provider_failover_check runs once per pane
      # hash, closes the endpoint by relaunch, and never types into the menu.
      wbackend=''
      window_backend_into wbackend "$w"
      window_label_into wlabel "$w" || wlabel=''
      if [ -n "$task" ] \
        && watcher_capture "$wbackend" "$w" 40 "$wlabel" \
        && ! window_is_busy "$w" "$WATCHER_CAPTURE"; then
        mate_h=
        hash_pane_into mate_h "$WATCHER_CAPTURE"
        provider_failover_check "$w" "$task" "$kind" "$WATCHER_CAPTURE" "$mate_h" || true
      fi
      live_status_refresh "$task" "$kind"
      continue
    fi
    window_backend_into wbackend "$w"
    window_label_into wlabel "$w" || wlabel=''
    watcher_capture "$wbackend" "$w" 40 "$wlabel" || { live_status_refresh "$task" "$kind"; continue; }
    tail40=$WATCHER_CAPTURE
    # The matcher is already defined in this shell. It reads the capture this
    # poll already takes, and a miss drops a name the away daemon saved.
    fm_composer_blocking_dialog_into dialog "$tail40" || dialog=
    [ -n "$dialog" ] || clear_dialog_suffix "$task"
    hash_pane_into h "$tail40"
    live_status_refresh "$task" "$kind" "$h" "$tail40"
    hf="$STATE/.hash-$key"
    cf="$STATE/.count-$key"
    sf="$STATE/.stale-$key"
    ssf="$STATE/.stale-since-$key"
    ewf="$STATE/.wedge-escalations-$key"
    pf="$STATE/.paused-$key"   # flag: this key's stale is using the bounded pause cadence
    watch_file_into prev "$hf" || true
    # Busy match: a backend's native semantic state when available (herdr, rex), else
    # the last 6 non-blank lines only (the TUI footer area, where every verified
    # harness renders its busy indicator) so busy-looking strings in displayed
    # content cannot suppress stale detection. Read once per window per poll and
    # reused below so a busy verdict is consistent within one cycle.
    if window_is_busy "$w" "$tail40"; then busy_now=0; else busy_now=1; fi
    hung_ladder_observe "$task" "$kind" "$((1 - busy_now))" "$dialog" "$tail40"
    if [ "$busy_now" -ne 0 ] && dismiss_pane_feedback_dialog "$w" "$tail40"; then
      echo "$h" > "$hf"
      echo 1 > "$cf"
      continue
    fi
    if [ "$kind" != secondmate ] && [ "$busy_now" -ne 0 ] && provider_failover_check "$w" "$task" "$kind" "$tail40" "$h"; then
      echo "$h" > "$hf"
      echo 1 > "$cf"
      printf '%s' "$h" > "$sf"
      continue
    fi
    if [ "$h" = "$prev" ]; then
      watch_file_into n "$cf" || n=0
      n=$(( n + 1 ))
      echo "$n" > "$cf"
      if [ "$n" -ge 2 ] && [ "$busy_now" -ne 0 ]; then
        # The pane is idle/stale at hash $h. Triage decides whether this wakes
        # firstmate. Detection itself is unchanged from above.
        if [ "$kind" = secondmate ]; then
          pause_state_class "$w" "$task"
          case "$PAUSE_CLASS" in
            paused) handle_paused_stale "$w" "$task" "$h" ;;
            *)      clear_pause_tracking "$key" ;;
          esac
        elif afk_present; then
          # Daemon owns triage: one-shot per distinct stale hash, as before,
          # except that a captain-held pane is never handed over while the
          # away-posture record exists (captain_held_silenced).
          # A `paused:` pane also takes the parked-gate notice, on its own
          # cadence rather than once per hash: the daemon classifies a declared
          # pause from the status log alone and so cannot see a run park behind
          # it, and the pane of a worker that already ended its turn never
          # changes hash again to earn a second handoff. It is the one
          # current-state read this posture spends, bounded by
          # parked_gate_away_read, and a wake it queued is handed over as it
          # stands.
          if captain_held_silenced "$last"; then
            printf '%s' "$h" > "$sf"
            triage_log "absorbed stale (captain-held, never rechecked while the away-posture record exists): $w"
          else
            PARKED_GATE_REASON=
            if status_is_paused "$last"; then
              parked_gate_away_read "$w" "$task"
            fi
            if [ -n "$PARKED_GATE_REASON" ]; then
              printf '%s' "$h" > "$sf"
              wake "$PARKED_GATE_REASON"
            elif ! watch_file_is "$sf" "$h"; then
              stale_reason=$(stale_reason_naming_dialog "stale: $w" "$dialog")
              stale_wake_append "$w" "$stale_reason" || exit 1
              printf '%s' "$h" > "$sf"
              _wedge_cap_markers_clear "$key"
              wake "$stale_reason"
            fi
          fi
        elif fm_pause_ceiling_enabled && [ -e "$STATE/.paused-overdue-$task" ]; then
          printf '%s' "$h" > "$sf"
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
          if ! watch_file_is "$sf" "$h"; then
            if crew_is_provably_working "$(window_to_task "$w" "$STATE")"; then
              printf '%s' "$h" > "$sf"
              # Pre-cap shape kept the count here (keep-count contract).
              wedge_episode_end "$key" 0 1
              fm_watch_now > "$ssf"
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
              # Pre-cap shape kept the count here (keep-count contract).
              wedge_episode_end "$key" 0 1
              clear_write_tracking "$key"
              triage_log "absorbed stale (open captain call already surfaced for this status): $w"
            elif [ -z "$STALE_WAIT_DECLARATION" ] && [ -z "$dialog" ] \
              && worker_blocker_stale_bound "$w" "$key" "$task"; then
              printf '%s' "$h" > "$sf"
              # Pre-cap shape kept the count here (keep-count contract).
              wedge_episode_end "$key" 0 1
              clear_write_tracking "$key"
              triage_log "absorbed stale (worker's open blocker already surfaced for this status): $w"
            else
              stale_reason=$(stale_reason_naming_dialog "stale: $w" "$dialog")
              stale_wake_append "$w" "$stale_reason" || exit 1
              stale_wait_record "$key"
              printf '%s' "$h" > "$sf"
              # Pre-cap shape kept the count here (keep-count contract).
              wedge_episode_end "$key" 0 1
              clear_write_tracking "$key"
              stale_status="$STATE/$(window_to_task "$w" "$STATE").status"
              stale_record=$(status_span_first_actionable_record "$stale_status" 0)
              case $? in
                0|1) stale_end=${stale_record%%$'\t'*}; stale_rest=${stale_record#*$'\t'}; stale_ident=${stale_rest%%$'\t'*} ;;
                *) stale_end=''; stale_ident='' ;;
              esac
              mark_surfaced "$stale_status" "$stale_end" "$stale_ident"
              wake "$stale_reason"
            fi
          elif [ -e "$ssf" ] \
            || { [ "$FM_WEDGE_MAX_ESCALATIONS" -gt 0 ] && [ -e "$STATE/.wedge-permanent-$key" ]; }; then
            # This exact hash was already overridden as provably-working - keep
            # treating it that way without re-reading the crew state every poll,
            # and without letting the still-captain-relevant log line re-surface
            # it. A fired cap is the other way this hash belongs on the ladder:
            # the cap fire ends the episode and so drops this wedge timer, but
            # it keeps the window silent, so the marker it left standing is the
            # record that this hash is still the ladder's. Re-entering through it
            # is what keeps the dead-record probe consulted for the rest of the
            # horizon, on this route as on the three that reach the ladder
            # unconditionally. The gate asks whether that marker is there, not
            # how old it is: the horizon belongs to the ladder, which reads the
            # marker itself, so an elapsed horizon hands the window back to the
            # ordinary escalation ladder through this same gate. The cap being
            # configured is what keeps a leftover marker from holding a window
            # here once the operator has turned the cap back off.
            wedge_timer_check "$w" "$ssf" "stale (overridden terminal status)" "$ewf" "$task" "$h" "$dialog"
          fi
          # else: already surfaced as genuinely terminal on a prior poll of
          # this same hash - nothing left to do (matches the original,
          # unmodified terminal-status behavior).
        else
          # Non-terminal stale: a crew gone quiet without a captain-relevant status.
          # Decided once per distinct stale hash (the costly state reads run only
          # on first sight, never every poll) via pause_gate_class, which leaves:
          #   - gate: the read found this worker's own run parked on an ask-user
          #     finding behind its `paused:` line, and parked_gate_notice already
          #     queued the wake that says so; report that one;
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
          if ! watch_file_is "$sf" "$h"; then
            window_to_task_into task "$w" "$STATE"
            pause_gate_class "$w" "$task"
            case "$PAUSE_CLASS" in
              gate)
                surface_nonterminal_stale "$w" "$h" "" "$PARKED_GATE_REASON"
                ;;
              working)
                clear_pause_tracking "$key"
                printf '%s' "$h" > "$sf"
                # The pre-cap shape reset the count here too, through
                # clear_pause_tracking, so this route is not a keep-count site.
                wedge_episode_end "$key"
                fm_watch_now > "$ssf"
                triage_log "absorbed non-terminal stale (provably working): $w"
                ;;
              paused)
                handle_paused_stale "$w" "$task" "$h"
                ;;
              *)
                surface_nonterminal_stale "$w" "$h" "$dialog"
                ;;
            esac
          else
            window_to_task_into task "$w" "$STATE"
            if [ -e "$pf" ] || watch_in_declared_wait "$STATE/$task.status"; then
              pause_gate_class "$w" "$task"
              case "$PAUSE_CLASS" in
                gate)    surface_nonterminal_stale "$w" "$h" "" "$PARKED_GATE_REASON" ;;
                paused)  handle_paused_stale "$w" "$task" "$h" ;;
                working) clear_pause_state "$key"
                         printf '%s' "$h" > "$sf"
                         wedge_timer_check "$w" "$ssf" "non-terminal stale (provably working after a declared pause)" "$ewf" "$task" "$h" "$dialog"
                         triage_log "absorbed non-terminal stale (provably working): $w" ;;
                # A confidently dead `paused:` crew (PAUSE_AGENT_ALIVE=dead)
                # is not held to the pause cadence on this already-seen hash
                # either: it re-enters the ordinary stale surface, whose own
                # declaration throttle bounds its repeats. A live or
                # ambiguously read paused crew keeps the cadence fallback.
                *)       if [ "$PAUSE_AGENT_ALIVE" = dead ] \
                           && status_is_paused "$(status_declared_wait_line "$STATE/$task.status")"; then
                           surface_nonterminal_stale "$w" "$h" "$dialog"
                         else
                           handle_paused_stale "$w" "$task" "$h"
                         fi ;;
              esac
            else
              wedge_timer_check "$w" "$ssf" "non-terminal stale" "$ewf" "$task" "$h" "$dialog"
            fi
          fi
        fi
      else
        # Pane busy or not yet stably stale: reset pending escalation bookkeeping,
        # unless a genuinely busy pane has gone too long with no completed turn -
        # then route it through busy_turn_bound_check, which hands the crossed
        # bound to the same wedge timer unless the task has a declared wait.
        # A pane that leaves the stale path ends the wedge episode it was in, so
        # the cap that episode fired goes with the rest of its bookkeeping.
        paused_bound=1
        [ "$busy_now" -ne 0 ] || clear_worker_blocker_throttle "$key"
        if [ "$busy_now" -eq 0 ] && busy_turn_over_age "$task"; then
          busy_turn_bound_check "$w" "$task" "$h" "$ssf" "$ewf" "$dialog" && paused_bound=0
        else
          wedge_episode_end "$key"
          clear_write_tracking "$key"
        fi
        # A busy pane normally means real work resumed, so stale pause bookkeeping
        # is cleared - but not in the same poll the declared-pause cadence just
        # recorded it, or the re-surface throttle it depends on would be erased and
        # the pause would re-surface every poll instead of once per long cadence.
        busy_task=
        if [ "$paused_bound" -ne 0 ] && [ -e "$pf" ] && { [ "$n" -ge 2 ] || { window_to_task_into busy_task "$w" "$STATE"; ! watch_in_declared_wait "$STATE/$busy_task.status"; }; }; then
          clear_pause_tracking "$key"
        fi
      fi
    else
      printf '%s' "$h" > "$hf"
      echo 0 > "$cf"
      paused_bound=1
      [ "$busy_now" -ne 0 ] || ledger_task_activity "$task"
      [ "$busy_now" -ne 0 ] || clear_worker_blocker_throttle "$key"
      if [ "$busy_now" -eq 0 ] && busy_turn_over_age "$task"; then
        busy_turn_bound_check "$w" "$task" "$h" "$ssf" "$ewf" "$dialog" && paused_bound=0
      else
        wedge_episode_end "$key"
        clear_write_tracking "$key"
      fi
      window_to_task_into task "$w" "$STATE"
      if ! afk_present && [ "$busy_now" -ne 0 ] && watch_in_declared_wait "$STATE/$task.status"; then
        pause_gate_class "$w" "$task"
        case "$PAUSE_CLASS" in
          gate)   surface_nonterminal_stale "$w" "$h" "" "$PARKED_GATE_REASON" ;;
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
  hung_ladder_prune
  dispatch_record_hourly_check
  watch_record_progress_beat
  parked_gate_scan_end

  # Heartbeat: the watcher runs a cheap fleet-scan at a regular cadence no matter
  # what. Time-based via .last-heartbeat mtime; interval doubles per consecutive
  # no-change heartbeat (idle fleet) up to HEARTBEAT_MAX, and resets on any
  # surfaced non-heartbeat wake or actionable heartbeat backstop. Attended open
  # work caps the interval below 15 minutes, bounds the terminal wait, and
  # surfaces a heartbeat the absorb branch would otherwise swallow.
  # An empty read (a writer mid-truncate) counts as no streak, as the shift did.
  watch_file_into streak "$STATE/.heartbeat-streak" && [ -n "$streak" ] || streak=0
  [ "$streak" -gt 12 ] && streak=12
  hb=$(( HEARTBEAT * (1 << streak) ))
  [ "$hb" -gt "$HEARTBEAT_MAX" ] && hb=$HEARTBEAT_MAX
  open_work=0
  WATCH_WAIT_BUDGET=$POLL
  if ! afk_present && heartbeat_open_work; then
    open_work=1
    [ "$hb" -le 885 ] || hb=885
    heartbeat_age=0
    age_of_into heartbeat_age "$STATE/.last-heartbeat"
    remaining=$((hb - heartbeat_age))
    if [ "$remaining" -gt 0 ] && [ "$POLL_CEILING" -gt "$remaining" ]; then
      WATCH_WAIT_BUDGET=$remaining
    fi
  fi
  if age_at_least "$STATE/.last-heartbeat" "$hb"; then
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
      wake "heartbeat" actionable
    else
      if ! mark_all_captain_relevant_surfaced || [ "$open_work" -eq 1 ]; then
        fm_wake_append heartbeat heartbeat heartbeat || exit 1
        touch "$STATE/.last-heartbeat"
        wake "heartbeat"
      fi
      touch "$STATE/.last-heartbeat"
      echo $(( $(cat "$STATE/.heartbeat-streak" 2>/dev/null || echo 0) + 1 )) > "$STATE/.heartbeat-streak"
      triage_log "absorbed heartbeat (no captain-relevant change)"
    fi
  fi

  # Poll decisions have returned. watch_record_cycle owns the test boundary.
  watch_record_cycle

  # Terminal wait: a bounded native-event wait for push-capable homes (herdr, rex),
  # else the blind poll sleep. See event_wait_or_sleep.
  [ "${FM_WATCH_ONCE:-0}" = 1 ] && break
  event_wait_or_sleep
done
