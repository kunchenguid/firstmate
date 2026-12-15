#!/usr/bin/env bash
# fm-control.sh - the CONTROL PLANE for a firstmate-owned agent: allowlisted
# lifecycle verbs addressed to an exact task id.
#
# Usage: fm-control.sh <task-id> interrupt
#        fm-control.sh <task-id> exit
#        fm-control.sh <task-id> relaunch [--harness <name>] [--model <name>]
#                                         [--effort <level>] [--account <entry>]
#                                         [--provider-failover]
#                                         (--note <text> | --note-file <path>)
#
# Why this exists, and how it differs from fm-send.sh. bin/fm-send.sh is the
# DATA plane: conversational text for the agent to read, always routing-marked
# for a kind=secondmate target so the reply returns through the status path.
# That marking is right for a message and wrong for a lifecycle command - a
# marked "/quit" arrives as ordinary chat the agent reasons ABOUT instead of
# executing. This script is the control plane: semantic process control with a
# closed verb list, per-harness mechanics owned by an executable adapter
# (bin/fm-control-lib.sh) rather than improvised in agent prose, and a verified
# postcondition for every action. There is deliberately NO arbitrary-text and
# NO generic raw-key entry point here; fm-send remains the only way to send an
# agent something to read.
#
#   interrupt  Deliver the harness's verified interrupt sequence. The agent
#              keeps running. Postcondition: delivery succeeded, the endpoint
#              still exists, and the agent is still alive where the backend can
#              classify that. Cancellation is confirmed only from an adapter-
#              owned acknowledgement and otherwise reported unconfirmed. Busy
#              state is never rewritten as proof of the action. A proven
#              usage-limit screen is refused. A failed viewport read on a
#              backend that has one is refused before any key; a backend
#              with no viewport keeps the no-dialog path. A pane-text
#              usage-limit picker queues until reset. A Grok weekly-limit
#              composer can be closed by relaunch. Devin
#              cancellation invalidates it to unknown because its native hooks
#              emit no cancellation close; this is not a success claim.
#              An adapter whose repeated interrupt key does something else on
#              an idle agent (Devin's revert picker) sends its later presses
#              only after the first press rendered a running turn, and
#              otherwise reports `cancel=not-running` having sent one press.
#   exit       Stop the agent, preserving its terminal endpoint, worktree, and
#              every uncommitted change. A ship or scout first records the stop
#              as deliberate in state/.crew-stopped-<id>, so the watcher's
#              automatic relaunch leaves it stopped until a later relaunch or
#              fresh spawn clears that marker; a refused exit removes it
#              again, so a later crash still relaunches. Interrupts first when the task reads
#              busy, then submits the harness's exit command. Postcondition:
#              the backend's recovery-grade classifier reports the agent gone.
#              Already-stopped is success (idempotent). A proven usage-limit
#              screen is refused. A failed viewport read on a backend that has
#              one is refused before any key; a backend with no viewport keeps
#              the no-dialog path. A pane-text usage-limit picker queues until
#              reset. A Grok weekly-limit composer can be closed by relaunch
#              instead of typing Enter into that picker. An endpoint that reads
#              `missing` (or, on Rex, `unreadable`, which is how a stopped Rex
#              server reads without starting it) is put through the control
#              plane's per-backend absence
#              proof (fm_control_endpoint_absence_verdict) before anything is
#              claimed about it, because `missing` also covers an endpoint that
#              is merely unreachable from this seat. Herdr proves absence by
#              reading the session the record names; REX proves it because its
#              never-reused ids answer a structured not-found from the server
#              the record names.
#              An Orca endpoint reading `unreadable` because its handle is stale
#              after a host reboot takes the same proof against the recorded
#              worktree; docs/orca-backend.md "Agent stop proof" owns the reboot
#              evidence requirements. A tmux spawn that records its server identity
#              is proven from that identity.
#              Proven gone reports `endpoint-gone` rather than
#              `already-stopped`, because the endpoint this verb normally
#              preserves did not survive; a pane that turns out to be there and
#              idle is the ordinary `already-stopped`; one whose agent is back
#              takes the ordinary interrupt-then-exit path. A tmux `missing`
#              always REFUSES: a task record carries no socket identity for its
#              endpoint, so this verb cannot tell a destroyed window from one on
#              a tmux server it cannot address, and it will not claim a stop it
#              cannot see.
#              Refused on t3code before anything is sent: T3's `/mcp` tools
#              have no session stop (bin/fm-control-lib.sh
#              fm_control_backend_exit_supported); interrupt ends its turn.
#   relaunch   Transactionally replace the running agent with a new one, in the
#              SAME worktree - and the same endpoint whenever that endpoint
#              still exists - on the same or a newly chosen
#              harness/model/effort - so switching harness is one ordinary use
#              of this verb. When the recorded endpoint is instead proven gone -
#              a Herdr pane or workspace destroyed in churn, or a Rex block or
#              session gone with its server - the launch owner re-creates one in
#              that worktree, in the herdr session the record names (Rex: the
#              recorded session while it survives, otherwise the ordinary Rex
#              placement; Orca: the recorded Orca worktree when a closed terminal
#              is proven), and the task's record rebinds to it; that is how a task
#              whose terminal was destroyed is reclaimed by the home that owns
#              it, rather than being stranded with a parked approval nobody can
#              answer. Reclaim covers HERDR and REX, a tmux record that carries its
#              server identity (re-created on that server only), and an Orca record
#              (re-created inside the recorded Orca worktree), each under the proof
#              `exit` describes above.
#              An explicit `default` model or effort clears that
#              axis for the replacement. Unnamed effort carries onto the
#              replacement, including across a harness change; if that harness
#              refuses it, the replacement launches at default and prints a
#              notice.
#              With no explicit axis, a secondmate
#              re-resolves its durable config/secondmate-harness pin (harness
#              plus its optional model and effort tokens) exactly as any other
#              respawn does, while a ship or scout keeps the exact adapter
#              already recorded for it.
#              A prefixed raw-command basename cannot reconstruct its launch
#              command, so relaunch requires an explicit --harness for it.
#              A replacement Claude or Pi profile must also pass this home's
#              worker account pin (bin/fm-worker-account-lib.sh) here, so a pin
#              that no longer resolves or is signed out refuses before the old
#              agent stops. Under a declared config/claude-accounts list, a
#              Claude ship or scout keeps the account its record names, and
#              only an explicit --account <entry> moves it to another
#              declared one, checked here the same way. A secondmate accepts
#              --account only with --provider-failover, for that launch only;
#              its pin file is never edited, so a later relaunch re-reads it.
#              A replacement omp secondmate likewise passes its per-secondmate
#              omp profile pin (bin/fm-omp-profile-lib.sh) before the old agent
#              stops.
#              The same pre-stop refusal applies to this home's worker tool
#              exclusions (bin/fm-exclude-tools-lib.sh): a malformed list, or a
#              replacement runtime that cannot hide the listed tools.
#              A Grok weekly-limit composer (dated live evidence) is closed by
#              destroying the endpoint without typing Enter, so the replacement
#              can rebind. A pane-text usage-limit verdict is refused; that
#              classifier is not live-verified, and the endpoint is not closed.
#              --provider-failover (bin/fm-failover.sh, with --harness or
#              --account) is the one exception: the task is leaving a provider
#              that refused it, so any usage-limit screen is closed the same
#              way, by destroying the endpoint without typing into the picker.
#              Moving a Claude task onto another harness is refused when
#              bin/fm-quota-reroute.sh claude-tooling reports a signal, and
#              when that check cannot complete; there is no override.
#              A backlog item that cannot take a replacement worker also
#              refuses before the old agent stops; a held In-flight item is
#              admitted and keeps its hold (bin/fm-backlog-transition-lib.sh
#              fm_backlog_row_relaunchable owns the rule).
#              Refused on t3code before anything is stopped: a T3 thread
#              keeps its conversation, so a new turn or a provider change on
#              it continues the same agent rather than a fresh one
#              (fm_control_backend_relaunch_supported).
#              --note is required for a ship or scout, whose replacement
#              inherits the local copy but none of the conversation; a
#              secondmate reconciles its own home's records at startup, so its
#              standing charter is never rewritten.
#              A live non-Droid agent on Orca is stopped by closing its
#              terminal rather than by Escape or a typed exit command, which
#              Orca cannot deliver to it or which can open a picker; the stop
#              holds only when Orca's absence proof then reads gone, so an
#              agent still working in the worktree refuses, and the
#              replacement rebinds a fresh terminal in the recorded Orca
#              worktree (docs/orca-backend.md "Agent stop proof").
#              A ship whose local copy has another branch under the recorded
#              branch's full task prefix checked out continues on the copy's branch,
#              while any other branch keeps the record: the record,
#              the instructions, and the progress note name it, and the
#              journal records `branch_correction=`.
#              Records a durable checkpoint and that note, exits the old agent,
#              then delegates the launch to its single owner,
#              bin/fm-spawn.sh --relaunch. A failure before publication keeps
#              the prior durable record in place and reports the concrete
#              state; it never leaves a half-transitioned task claiming to be
#              running.
#              A secondmate whose endpoint is gone once its agent is stopped
#              exits 4 with that prior record kept when this call named
#              neither --harness nor --model, because that replacement belongs
#              to the secondmate respawn path
#              (bin/fm-spawn.sh <id> --secondmate), which the caller runs next.
#              An explicit --harness or --model is a quota or operator replace
#              and rebinds through --relaunch.
#
# Every verb exits 5 when another lifecycle action already holds the task's
# lock, state/.control-<id>.lock, 6 when the supervision lease guard refuses
# (bin/fm-lease-lib.sh), and 7 when FM_CONTROL_REQUIRE_RECORD's token check
# fails; all three refusals come before anything reaches the agent, so a
# caller may treat them as proof that nothing was sent.
#
# Teardown and discard are NOT verbs here and never will be. `exit` stops an
# agent and preserves everything else; removing a worktree, killing an
# endpoint, or discarding work stays with bin/fm-teardown.sh, which owns the
# landed-work test.
#
# `resume` is not a verb: it is not deterministic across the verified adapters
# (bin/fm-control-lib.sh's header owns that reasoning). `relaunch` covers the
# same need where the backend can host a replacement because the brief on disk,
# not a harness-private session, is the durable instruction.
#
# Targeting is EXACT: only a bare task id with a state/<id>.meta record in
# THIS home is accepted, and the record must pass the shared endpoint-identity
# validation (bin/fm-backend.sh's fm_backend_validate_task_endpoint). A legacy
# fm-<id> label, an explicit session:window endpoint, and a bare window name
# are all refused - a lifecycle command delivered to the wrong endpoint is far
# worse than a loud refusal.
#
# A remotely placed secondmate is refused by name: its agent runs on another
# host, so no postcondition this plane verifies could be read for it here.
#
# Fail-closed boundaries:
#   - An unverified harness, or a harness whose control mechanics are unknown,
#     is refused rather than guessed at.
#   - A backend that cannot deliver the harness's interrupt key is refused;
#     Orca's raw Escape and Ctrl+U control is verified for Droid only, so
#     relaunch stops any other Orca agent by closing its terminal.
#   - `exit` and `relaunch` require a recovery-grade agent-state classifier
#     (tmux, herdr, orca, rex, or t3code) or Droid's shared absence proof on Orca
#     (fm_control_droid_agent_absent in bin/fm-control-lib.sh), because
#     without one the "the agent stopped" postcondition cannot be proven.
#     Relaunch also requires replacement support, which t3code lacks. zellij,
#     cmux, paseo, and tern combinations refuse unproven stops rather than
#     reporting them as successful blind.
#   - An ambiguous endpoint state refuses. An unreadable state refuses unless
#     Orca's absence proof above establishes that the endpoint is gone (a Rex
#     `unreadable` goes through the absence proof `exit` describes, and
#     refuses unless that proof settles it).
#   - A composer that visibly holds pending text refuses before an exit command
#     is typed, so existing text is preserved instead of being concatenated.
#
# Environment knobs (all bounded waits, seconds):
#   FM_CONTROL_POLL              poll interval for postcondition waits (0.5)
#   FM_CONTROL_SETTLE_WAIT       adapter acknowledgement wait after interrupt (5)
#   FM_CONTROL_ARM_WAIT          wait for an armed interrupt's rendered proof
#                                after the press gap (1.5)
#   FM_CONTROL_EXIT_WAIT         alive->dead wait after the exit command (30)
#   FM_CONTROL_EXPECT_SPAWN_GEN  Watcher-only expected generation (empty for legacy
#                               records); recheck generation and stop/clean-exit
#                               evidence under the lifecycle lock when set.
#   FM_CONTROL_LAUNCH_WAIT       dead->alive wait after a relaunch (90)
#   FM_CONTROL_EXIT_RETRIES      Enter retries for the exit command (3)
#   FM_CONTROL_EXPECTED_SPAWN_GEN  internal callers may require the task's
#                                recorded spawn_gen to still match this value;
#                                checked under the per-task lifecycle lock
#                                after the record is read, so a worker
#                                relaunched since the caller selected it is
#                                refused rather than acted on. Unset or empty
#                                does not change ordinary control calls.
#                                It applies to every verb (load relief binds
#                                interrupts with it); the relaunch-only
#                                FM_CONTROL_EXPECT_SPAWN_GEN above is separate.
#   FM_CONTROL_REQUIRE_RECORD, FM_CONTROL_REQUIRE_TOKEN  internal callers may
#                                require that file to still hold the line
#                                token=<FM_CONTROL_REQUIRE_TOKEN>, checked under
#                                the lifecycle lock; otherwise exit 7 before
#                                anything is sent. Load relief binds each
#                                interrupt to its own pause record this way, so
#                                an interrupt that outlived its pass cannot
#                                land after that record was resumed or replaced.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"

usage() {
  # The whole leading comment block, ending at the first non-comment line.
  sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

# shellcheck source=bin/fm-gate-refuse-lib.sh
. "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
# Fail closed before any fleet mutation: a no-mistakes gate agent must never
# drive a crewmate's lifecycle (see bin/fm-gate-refuse-lib.sh).
fm_refuse_if_gate_agent

if [ -z "${FM_HOME+x}" ] || [ -z "${FM_HOME:-}" ]; then
  echo "error: FM_HOME is not set; fm-control refuses to resolve a task without an explicit firstmate home" >&2
  exit 1
fi
[ -d "$FM_HOME" ] || {
  echo "error: FM_HOME '$FM_HOME' is not a directory" >&2
  exit 1
}
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
[ -d "$STATE" ] || {
  echo "error: state dir '$STATE' is missing; fm-control cannot resolve tasks for FM_HOME '$FM_HOME'" >&2
  exit 1
}

# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$SCRIPT_DIR/fm-control-lib.sh"
# shellcheck source=bin/fm-polytoken-lib.sh
. "$SCRIPT_DIR/fm-polytoken-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-worktree-allocator.sh
. "$SCRIPT_DIR/fm-worktree-allocator.sh"
# shellcheck source=bin/fm-worker-account-lib.sh
. "$SCRIPT_DIR/fm-worker-account-lib.sh"
# shellcheck source=bin/fm-omp-profile-lib.sh
. "$SCRIPT_DIR/fm-omp-profile-lib.sh"
# shellcheck source=bin/fm-exclude-tools-lib.sh
. "$SCRIPT_DIR/fm-exclude-tools-lib.sh"
# shellcheck source=bin/fm-watchdog-lib.sh
. "$SCRIPT_DIR/fm-watchdog-lib.sh"

POLL=${FM_CONTROL_POLL:-0.5}
SETTLE_WAIT=${FM_CONTROL_SETTLE_WAIT:-5}
ARM_WAIT=${FM_CONTROL_ARM_WAIT:-1.5}
EXIT_WAIT=${FM_CONTROL_EXIT_WAIT:-30}
LAUNCH_WAIT=${FM_CONTROL_LAUNCH_WAIT:-90}
EXIT_RETRIES=${FM_CONTROL_EXIT_RETRIES:-3}

die() {  # <message>
  echo "error: $1" >&2
  exit 1
}

CONTROL_LOCK=
CONTROL_LOCK_HELD=0
RELAUNCH_ACTIVE=0
CREW_STOP_MARKER_PENDING=
RELAUNCH_PHASE=start
RELAUNCH_META_LOCK=
RELAUNCH_META_LOCK_HELD=0

relaunch_meta_unlock() {
  [ "${RELAUNCH_META_LOCK_HELD:-0}" = 1 ] || return 0
  RELAUNCH_META_LOCK_HELD=0
  fm_lock_release "$RELAUNCH_META_LOCK" || true
}

relaunch_meta_lock() {
  RELAUNCH_META_LOCK=$(fm_meta_lock_path "$META") || return 1
  fm_lock_acquire_wait "$RELAUNCH_META_LOCK" || return 1
  RELAUNCH_META_LOCK_HELD=1
}

control_cleanup() {
  local status=$?
  # The metadata lock is not re-entrant. Drop a leftover hold before rollback
  # restore acquires the same lock.
  relaunch_meta_unlock
  if [ "$RELAUNCH_ACTIVE" = 1 ] \
     && declare -F relaunch_rollback >/dev/null 2>&1; then
    relaunch_rollback || true
  fi
  # Remove the dialog file while the lock is still held: once it is released,
  # the next lifecycle command for this task writes the same path.
  if [ -n "${FM_COMPOSER_DIALOG_SINK:-}" ]; then
    rm -f "$FM_COMPOSER_DIALOG_SINK"
  fi
  # An exit that ends here without stopping the agent was refused, so its
  # stop marker must not keep the watcher from reviving a later crash.
  if [ -n "$CREW_STOP_MARKER_PENDING" ]; then
    rm -f -- "$CREW_STOP_MARKER_PENDING" || true
  fi
  if [ "$CONTROL_LOCK_HELD" = 1 ]; then
    CONTROL_LOCK_HELD=0
    fm_lock_release "$CONTROL_LOCK" || true
  fi
  if declare -F fm_lease_guard_release >/dev/null 2>&1; then
    fm_lease_guard_release || true
  fi
  return "$status"
}

# --- argument parsing -------------------------------------------------------

RAW_ID=${1:-}
VERB=${2:-}
[ -n "$RAW_ID" ] && [ -n "$VERB" ] || { usage >&2; exit 2; }
shift 2

if ! fm_control_verb_allowed "$VERB"; then
  {
    if [ "$VERB" = resume ]; then
      echo "error: 'resume' is not a control verb: resuming an exited agent is not deterministic across the verified adapters (codex and grok need a session id printed at exit, opencode continues the most recent session for the cwd, and claude, pi, pi-signed, and kimi have no verified pane-resume contract). Use 'relaunch', which carries the brief plus a progress note into a fresh agent on any adapter."
    else
      echo "error: '$VERB' is not a control verb"
    fi
    echo "allowed verbs:"
    fm_control_verbs | sed 's/^/  /'
  } >&2
  exit 2
fi

NEW_HARNESS=
NEW_MODEL=
NEW_EFFORT=
NEW_ACCOUNT=
HARNESS_SET=0
MODEL_SET=0
EFFORT_SET=0
ACCOUNT_SET=0
NOTE=
NOTE_SET=0
PROVIDER_FAILOVER=0
control_want_value=
for control_arg in "$@"; do
  if [ -n "$control_want_value" ]; then
    case "$control_arg" in
      --*) die "--$control_want_value requires a value" ;;
    esac
    case "$control_want_value" in
      harness) NEW_HARNESS=$control_arg; HARNESS_SET=1 ;;
      model) NEW_MODEL=$control_arg; MODEL_SET=1 ;;
      effort) NEW_EFFORT=$control_arg; EFFORT_SET=1 ;;
      account) NEW_ACCOUNT=$control_arg; ACCOUNT_SET=1 ;;
      note) NOTE=$control_arg; NOTE_SET=1 ;;
      note_file)
        [ -f "$control_arg" ] || die "--note-file '$control_arg' is not a readable file"
        NOTE=$(cat "$control_arg")
        NOTE_SET=1
        ;;
    esac
    control_want_value=
    continue
  fi
  case "$control_arg" in
    --harness) control_want_value=harness ;;
    --harness=*) NEW_HARNESS=${control_arg#--harness=}; HARNESS_SET=1 ;;
    --model) control_want_value=model ;;
    --model=*) NEW_MODEL=${control_arg#--model=}; MODEL_SET=1 ;;
    --effort) control_want_value=effort ;;
    --effort=*) NEW_EFFORT=${control_arg#--effort=}; EFFORT_SET=1 ;;
    --account) control_want_value=account ;;
    --account=*) NEW_ACCOUNT=${control_arg#--account=}; ACCOUNT_SET=1 ;;
    --note) control_want_value=note ;;
    --note=*) NOTE=${control_arg#--note=}; NOTE_SET=1 ;;
    --note-file) control_want_value=note_file ;;
    --provider-failover) PROVIDER_FAILOVER=1 ;;
    --note-file=*)
      [ -f "${control_arg#--note-file=}" ] || die "--note-file '${control_arg#--note-file=}' is not a readable file"
      NOTE=$(cat "${control_arg#--note-file=}")
      NOTE_SET=1
      ;;
    *) die "unexpected argument '$control_arg'" ;;
  esac
done
if [ -n "$control_want_value" ]; then
  [ "$control_want_value" = note_file ] && die "--note-file requires a value"
  die "--$control_want_value requires a value"
fi

if [ "$VERB" != relaunch ]; then
  [ "$HARNESS_SET" = 0 ] && [ "$MODEL_SET" = 0 ] && [ "$EFFORT_SET" = 0 ] && [ "$ACCOUNT_SET" = 0 ] && [ "$NOTE_SET" = 0 ] \
    || die "--harness, --model, --effort, --account, and --note apply to 'relaunch' only"
  [ "$PROVIDER_FAILOVER" = 0 ] || die "--provider-failover applies to 'relaunch' only"
fi
[ "$PROVIDER_FAILOVER" = 0 ] || [ "$HARNESS_SET" = 1 ] || [ "$ACCOUNT_SET" = 1 ] \
  || die "--provider-failover needs --harness or --account, the runtime the task moves to"
[ "$ACCOUNT_SET" = 0 ] || [ -n "$NEW_ACCOUNT" ] || die "--account requires a non-empty value"
[ "$HARNESS_SET" = 0 ] || [ -n "$NEW_HARNESS" ] || die "--harness requires a non-empty value"
[ "$MODEL_SET" = 0 ] || [ -n "$NEW_MODEL" ] || die "--model requires a non-empty value"
[ "$EFFORT_SET" = 0 ] || [ -n "$NEW_EFFORT" ] || die "--effort requires a non-empty value"
case "$NEW_EFFORT" in
  ''|default|low|medium|high|xhigh|max|ultra) ;;
  *) die "--effort must be one of default, low, medium, high, xhigh, max, ultra" ;;
esac

# --- exact task-id resolution ----------------------------------------------

case "$RAW_ID" in
  *:*) die "'$RAW_ID' is an explicit backend endpoint; fm-control accepts an exact task id only, so a lifecycle command can never land on an endpoint this home does not own" ;;
esac
if ! fm_task_id_creation_valid "$RAW_ID"; then
  die "'$RAW_ID' is not a valid task id"
fi
ID=$RAW_ID
# Supervision lease guard: lifecycle control is overlap territory between the
# two Pi supervision actors; refuse while the OTHER actor holds this task's
# live lease (contract: bin/fm-lease-lib.sh; no-op in homes without leases).
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
fm_lease_guard "$ID" "lifecycle control (fm-control)"
CONTROL_LOCK="$STATE/.control-$ID.lock"
trap control_cleanup EXIT
fm_lock_try_acquire "$CONTROL_LOCK" \
  || { echo "error: another lifecycle action is already running for task $ID" >&2; exit 5; }
CONTROL_LOCK_HELD=1
# do_exit runs in a command substitution. That subshell does not run this
# EXIT trap, so the parent has to hold the path the trap removes. Set it
# only once the lock is held: a process that loses the lock runs the same
# trap, and would remove the file the lock holder is reading.
FM_COMPOSER_DIALOG_SINK=$STATE/$ID.composer-dialog
META="$STATE/$ID.meta"
if [ ! -f "$META" ]; then
  case "$RAW_ID" in
    fm-*)
      if [ -f "$STATE/${RAW_ID#fm-}.meta" ]; then
        die "'$RAW_ID' is a window label, not a task id; pass the exact task id '${RAW_ID#fm-}'"
      fi
      ;;
  esac
  die "no task '$ID' in $STATE (fm-control resolves an exact task id only)"
fi

# Watcher observations must still hold after acquiring the lifecycle lock.
if [ "$VERB" = relaunch ] && [ "${FM_CONTROL_EXPECT_SPAWN_GEN+x}" = x ]; then
  [ "$(fm_meta_get "$META" spawn_gen 2>/dev/null || true)" = "$FM_CONTROL_EXPECT_SPAWN_GEN" ] \
    || die "automatic relaunch cancelled: task $ID has a different worker generation"
  if [ -e "$STATE/.crew-stopped-$ID" ] || [ -L "$STATE/.crew-stopped-$ID" ]; then
    die "automatic relaunch cancelled: task $ID was stopped on purpose"
  fi
  if [ -n "$FM_CONTROL_EXPECT_SPAWN_GEN" ] \
    && [ "$(cat "$STATE/$ID.agent-exit" 2>/dev/null || true)" = "$FM_CONTROL_EXPECT_SPAWN_GEN"$'\t'0 ]; then
    die "automatic relaunch cancelled: task $ID exited cleanly with status 0"
  fi
fi

if [ -n "${FM_CONTROL_EXPECTED_SPAWN_GEN:-}" ] \
  && [ "$(fm_meta_get "$META" spawn_gen)" != "$FM_CONTROL_EXPECTED_SPAWN_GEN" ]; then
  die "task $ID's spawn_gen no longer matches the caller's expected generation; refusing to act on a relaunched worker"
fi
if [ -n "${FM_CONTROL_REQUIRE_RECORD:-}" ] \
  && ! grep -qxF -- "token=${FM_CONTROL_REQUIRE_TOKEN:-}" "$FM_CONTROL_REQUIRE_RECORD" 2>/dev/null; then
  echo "error: task $ID's caller record $FM_CONTROL_REQUIRE_RECORD no longer holds the caller's token; refusing to act for a record that was resumed or replaced" >&2
  exit 7
fi

# A remotely placed secondmate records its endpoint on ANOTHER host, so every
# postcondition this plane verifies - the agent-state classification, the busy
# verdict, the endpoint's existence - would be read here for an endpoint that
# does not live here. Endpoint validation already refuses such a record, since
# `window=remote:<id>` can never match a local backend's required shape, so
# nothing can be delivered to a wrong endpoint either way. What that refusal
# cannot say is WHY, and "malformed metadata" is the wrong thing to tell an
# operator about a correctly configured remote route. Name the placement
# instead, using the same `remote_host` signal bin/fm-send.sh routes on.
if [ -n "$(fm_meta_get "$META" remote_host)" ]; then
  die "task $ID is a remotely placed secondmate on $(fm_meta_get "$META" remote_host); its agent runs outside this home, so no lifecycle action here could verify that it interrupted, stopped, or came back. Drive its lifecycle on that host, and reconcile it through the secondmate recovery path rather than this plane"
fi

fm_backend_validate_task_endpoint "$META" "$ID" || exit 1
BACKEND=$FM_BACKEND_VALIDATED_BACKEND
T=$FM_BACKEND_VALIDATED_TARGET
# A tmux task is acted on only through the tmux server its record names: a
# same-named window on another server holds a different agent.
if [ "$BACKEND" = tmux ] && CONTROL_REC_SOCKET=$(fm_meta_get "$META" tmux_socket) && [ -n "$CONTROL_REC_SOCKET" ]; then
  fm_backend_source tmux >/dev/null 2>&1 || die "the tmux backend could not be loaded to check task $ID's recorded server"
  CONTROL_ADDR_SOCKET=$(fm_backend_tmux_addressed_socket)
  [ "$CONTROL_ADDR_SOCKET" = "$CONTROL_REC_SOCKET" ] \
    || die "task $ID's tmux endpoint was recorded on $CONTROL_REC_SOCKET, but this process addresses $CONTROL_ADDR_SOCKET; fm-control never acts on another tmux server's same-named window, so run it from a seat on the recorded one"
fi
LABEL="fm-$ID"
RECORDED_HARNESS=$(fm_meta_get "$META" harness)
KIND=$(fm_meta_get "$META" kind)
WT=$(fm_meta_get "$META" worktree)
[ -n "$KIND" ] || KIND=ship
# OpenCode's composer exit key changed between its 1.x and 2.x lines; the major
# spawn detected is recorded here so the exit command below matches the running
# agent. Absent (a legacy record or a non-opencode task) it stays empty.
OPENCODE_MAJOR=$(fm_meta_get "$META" opencode_version); OPENCODE_MAJOR=${OPENCODE_MAJOR%%.*}

HARNESS=$(fm_control_harness_family "$RECORDED_HARNESS") \
  || die "task $ID records harness '${RECORDED_HARNESS:-none}', which has no verified control mechanics; fm-control refuses to guess an interrupt key or exit command"
fm_control_harness_supported "$HARNESS" \
  || die "task $ID records harness '${RECORDED_HARNESS:-none}', which has no verified control mechanics; fm-control refuses to guess an interrupt key or exit command"
# The recorded harness scopes the kiro-only composer rules for every composer
# read this control action makes (fm_composer_kiro_scope in bin/fm-composer-lib.sh).
# shellcheck disable=SC2034
FM_COMPOSER_HARNESS=$HARNESS

fm_backend_validate "$BACKEND" || exit 1
if [ "$BACKEND" = t3code ]; then
  fm_backend_runtime_check t3code || exit 1
fi

# --- shared helpers ---------------------------------------------------------

droid_orca_agent_state() {
  local gen record pane verdict
  fm_backend_source orca >/dev/null 2>&1 || { printf 'unknown'; return 0; }
  gen=$(fm_meta_get "$META" busy_gen)
  [ -n "$gen" ] || { printf 'unknown'; return 0; }
  fm_control_droid_agent_absent "$STATE" "$ID" "$META" "$T" && { printf 'dead'; return 0; }
  record=$(fm_busy_record_read "$STATE" "$ID" 2>/dev/null) || record=
  case "$record" in
    "busy droid-hook "*|"idle droid-hook "*) ;;
    *) printf 'unknown'; return 0 ;;
  esac
  pane=$(fm_backend_visible_capture orca "$T" "$LABEL" 2>/dev/null) \
    || { printf 'unknown'; return 0; }
  verdict=$(fm_composer_droid_state "$pane" orca)
  case "$verdict" in
    empty|pending|pending-unproven) printf 'alive' ;;
    *) printf 'unknown' ;;
  esac
}

agent_state() {
  if [ "$BACKEND" = orca ] && [ "$HARNESS" = droid ]; then
    droid_orca_agent_state
  else
    fm_control_agent_state "$BACKEND" "$T"
  fi
}

busy_verdict() {
  fm_busy_classify_meta "$META" "$ID" "$STATE"
}

# wait_agent_state <wanted...> <timeout>: poll until agent_state prints one of
# the wanted values. Prints the final observed state; returns 0 on a match.
wait_agent_state() {  # <timeout> <wanted>...
  local timeout=$1 state want elapsed=0
  shift
  while :; do
    state=$(agent_state)
    for want in "$@"; do
      if [ "$state" = "$want" ]; then
        printf '%s' "$state"
        return 0
      fi
    done
    awk -v e="$elapsed" -v t="$timeout" 'BEGIN{exit !(e < t)}' || break
    sleep "$POLL"
    elapsed=$(awk -v e="$elapsed" -v p="$POLL" 'BEGIN{printf "%.3f", e + p}')
  done
  printf '%s' "$state"
  return 1
}

require_state_verified_backend() {  # <verb>
  fm_control_backend_state_verified "$BACKEND" && return 0
  if [ "$BACKEND" = orca ] && [ "$HARNESS" = droid ]; then
    return 0
  fi
  die "task $ID runs on the $BACKEND backend, which has no recovery-grade agent-state classifier, so '$1' cannot prove the agent actually stopped; refusing rather than reporting an unproven transition as done"
}

# refuse_blocking_prompt: the screen is a dialog a confirming Enter would
# answer. Name it and stop. Do not type Escape or an option: both dismiss
# or choose.
refuse_blocking_prompt() {  # <dialog-name>
  die "task $ID is blocked on a prompt: $1. Refusing to type Enter into it."
}

# usage_limit_dialog_name: the raw dialog name. The Grok weekly-limit composer
# keeps that name. Pane-text usage-limit stays `usage-limit`. Do not use
# fm_wd_observe_dialog here: it normalizes Grok to usage-limit and loses the
# provenance the relaunch close path needs.
usage_limit_dialog_name() {
  local screen dialog
  if [ -s "${FM_COMPOSER_DIALOG_SINK:-}" ]; then
    dialog=$(cat "$FM_COMPOSER_DIALOG_SINK")
    if fm_wd_usage_limit_kind "$dialog"; then
      printf '%s' "$dialog"
      return 0
    fi
  fi
  screen=$(fm_backend_visible_capture "$BACKEND" "$T" "$LABEL" 2>/dev/null) \
    || {
         if fm_backend_visible_capture_supported "$BACKEND"; then
           return 2
         fi
         if [ "$BACKEND" = orca ]; then
           fm_backend_source orca >/dev/null 2>&1 || return 1
           if fm_backend_orca_recorded_droid "$T" "$LABEL" 2>/dev/null; then
             return 2
           fi
         fi
         return 1
       }
  if declare -F fm_composer_blocking_dialog >/dev/null 2>&1; then
    dialog=$(fm_composer_blocking_dialog "$screen" 2>/dev/null) || dialog=
    if fm_wd_usage_limit_kind "$dialog"; then
      printf '%s' "$dialog"
      return 0
    fi
  fi
  dialog=$(fm_wd_pane_dialog "$screen" 2>/dev/null) || return 1
  [ -n "$dialog" ] || return 1
  printf '%s' "$dialog"
}

# Load the usage-limit dialog name in this shell. Capture failure must not run
# inside command substitution, or die would exit only that subshell and the
# caller could still send lifecycle input.
load_usage_limit_dialog() {
  local rc=0
  USAGE_LIMIT_DIALOG=$(usage_limit_dialog_name) || rc=$?
  if [ "$rc" -eq 2 ]; then
    die "task $ID's usage-limit check could not read the visible pane; refusing to send lifecycle input"
  fi
  [ "$rc" -eq 0 ] || USAGE_LIMIT_DIALOG=
}

# usage_limit_screen: a proven provider-limit picker, either the pane kind
# usage-limit or the Grok weekly-limit composer name. A conversation quote of
# the same words is not this screen.
usage_limit_screen() {
  load_usage_limit_dialog
  fm_wd_usage_limit_kind "$USAGE_LIMIT_DIALOG"
}

# Close the endpoint without typing Enter. Used during relaunch on a Grok
# weekly-limit composer, or on any usage-limit screen under
# --provider-failover, so the replacement can rebind.
usage_limit_relaunch_close() {
  fm_backend_kill "$BACKEND" "$T" \
    || die "task $ID is at a usage-limit screen and its endpoint could not be closed without typing Enter"
  printf 'endpoint-gone'
}

# orca_relaunch_close: relaunch's stop for a live non-Droid agent on Orca.
# Orca delivers Escape and Ctrl-U only to Droid, and a typed exit command can
# open a picker that this script never confirms, so relaunch closes the
# recorded terminal instead; closing it ends the terminal's whole process tree
# (docs/orca-backend.md "Agent stop proof"). The stop is claimed only once the
# shared absence proof reads `gone`: the terminal closed, Orca's sweep dropped
# its session, and no agent process works in the recorded worktree. The
# worktree and its uncommitted files are never touched, and fm-spawn's
# relaunch then rebinds a fresh terminal in the same Orca worktree.
orca_relaunch_close() {
  local absence elapsed=0
  fm_backend_kill "$BACKEND" "$T" \
    || die "task $ID's Orca terminal $T could not be closed to stop its agent"
  while :; do
    absence=$(fm_control_endpoint_absence_verdict "$BACKEND" "$T" "$WT" "$META")
    if [ "${absence%%$'\t'*}" = gone ]; then
      retire_busy_incarnation
      printf 'endpoint-gone'
      return 0
    fi
    awk -v e="$elapsed" -v t="$EXIT_WAIT" 'BEGIN{exit !(e < t)}' || break
    sleep "$POLL"
    elapsed=$(awk -v e="$elapsed" -v p="$POLL" 'BEGIN{printf "%.3f", e + p}')
  done
  die "task $ID's Orca terminal $T was closed to stop its agent, but within ${EXIT_WAIT}s the stop could not be proven: ${absence#*$'\t'}"
}

# relaunch_endpoint_path: the live pane cwd, used to refuse a replacement that
# would start outside the recorded worktree before the old agent stops. Empty
# means the endpoint is gone or this backend has no current-path helper.
relaunch_endpoint_path() {
  fm_backend_source "$BACKEND" || return 1
  case "$BACKEND" in
    tmux) fm_backend_tmux_current_path "$T" ;;
    herdr) fm_backend_herdr_current_path "$T" ;;
    zellij) fm_backend_zellij_current_path "$T" "$LABEL" ;;
    cmux) fm_backend_cmux_current_path "$T" "$LABEL" ;;
    paseo) fm_backend_paseo_current_path "$T" "$LABEL" ;;
    rex) fm_backend_rex_current_path "$T" "$LABEL" ;;
    tern) fm_backend_tern_current_path "$T" "$LABEL" ;;
    *) return 1 ;;
  esac
}

# rendered_matches <ere>: whether any row of the visible viewport matches.
# An unreadable viewport is a no, so every caller treats it as missing proof.
rendered_matches() {  # <ere>
  local screen
  screen=$(fm_backend_visible_capture "$BACKEND" "$T" "$LABEL" 2>/dev/null) || return 1
  printf '%s\n' "$screen" | grep -Eq -- "$1"
}

# wait_rendered <ere> <timeout>: poll the viewport until a row matches.
wait_rendered() {  # <ere> <timeout>
  local elapsed=0 step
  step=$(awk -v p="$POLL" 'BEGIN{printf "%s", (p < 0.1 ? p : 0.1)}')
  while :; do
    rendered_matches "$1" && return 0
    awk -v e="$elapsed" -v t="$2" 'BEGIN{exit !(e < t)}' || return 1
    sleep "$step"
    elapsed=$(awk -v e="$elapsed" -v p="$step" 'BEGIN{printf "%.3f", e + p}')
  done
}

# dismiss_interrupt_hazard <key> <ere>: after the presses, close a surface a
# mistimed press opened (Devin's revert picker) with one more key, before
# anything else can be typed into it. Sets INTERRUPT_HAZARD.
dismiss_interrupt_hazard() {  # <key> <ere>
  local key=$1 hazard=$2 gap
  gap=$(fm_control_interrupt_press_gap "$HARNESS")
  sleep "$gap"
  rendered_matches "$hazard" || return 0
  fm_backend_send_key "$BACKEND" "$T" "$key" "$LABEL" \
    || die "task $ID shows the $HARNESS revert picker after its interrupt, and the $key that closes it was not delivered; nothing else was typed. Close it with $key, never Enter, before any other action"
  sleep "$gap"
  ! rendered_matches "$hazard" \
    || die "task $ID still shows the $HARNESS revert picker after one $key; nothing else was typed. Close it with $key, never Enter, before any other action"
  INTERRUPT_HAZARD=dismissed
}

# send_interrupt_keys: deliver the harness's interrupt key the verified number
# of times, then the composer-clear key when the adapter needs one. Refuses
# before sending anything when the backend cannot deliver either key, because
# an interrupt that cancels the turn but leaves the restored prompt in the
# composer would make the next submitted line concatenate onto it. An adapter
# with an arm signal (fm_control_interrupt_arm_signal) gets each later press
# only after the viewport proves the first one armed a running turn, and never
# sooner than its press gap; without that proof INTERRUPT_ARMED=no and no
# further press is sent. Its hazard surface is then closed before returning.
send_interrupt_keys() {
  local key repeat clear arm hazard gap i=0
  if [ "$HARNESS" = hermes ] && [ "$(fm_backend_composer_state "$BACKEND" "$T")" != empty ]; then
    die 'Hermes double-Escape clears an unsent draft; interrupt requires a proven empty composer'
  fi
  key=$(fm_control_interrupt_key "$HARNESS")
  repeat=$(fm_control_interrupt_repeat "$HARNESS")
  clear=$(fm_control_interrupt_clear_key "$HARNESS")
  arm=$(fm_control_interrupt_arm_signal "$HARNESS")
  hazard=$(fm_control_interrupt_hazard_signal "$HARNESS")
  gap=$(fm_control_interrupt_press_gap "$HARNESS")
  fm_control_backend_supports_key "$BACKEND" "$key" "$HARNESS" \
    || die "harness $HARNESS interrupts with $key, which the $BACKEND backend cannot deliver; refusing to send a different key"
  [ -z "$clear" ] || fm_control_backend_supports_key "$BACKEND" "$clear" "$HARNESS" \
    || die "harness $HARNESS needs $clear to clear its composer after an interrupt, which the $BACKEND backend cannot deliver; refusing to leave the cancelled prompt where the next submitted line would concatenate onto it"
  [ -z "$arm$hazard" ] || fm_backend_visible_capture_supported "$BACKEND" \
    || die "harness $HARNESS must see its screen between interrupt presses, because a repeated $key on an idle agent opens its revert picker, and the $BACKEND backend has no verified viewport read; refusing to press blind"
  INTERRUPT_ARMED=yes
  INTERRUPT_HAZARD=none
  while [ "$i" -lt "$repeat" ]; do
    fm_backend_send_key "$BACKEND" "$T" "$key" "$LABEL" \
      || die "interrupt key $key was not delivered to task $ID on $BACKEND"
    i=$((i + 1))
    [ "$i" -lt "$repeat" ] || break
    sleep "$gap"
    if [ -n "$arm" ] && ! wait_rendered "$arm" "$ARM_WAIT"; then
      INTERRUPT_ARMED=no
      break
    fi
  done
  [ -z "$hazard" ] || dismiss_interrupt_hazard "$key" "$hazard"
  [ -z "$clear" ] || fm_backend_send_key "$BACKEND" "$T" "$clear" "$LABEL" \
    || die "interrupt key $key reached task $ID, but $clear did not, so its composer still holds the cancelled prompt; clear it before the next lifecycle action"
}

prepare_interrupt_ack() {
  INTERRUPT_ACK_SOURCE=$(fm_control_interrupt_ack_source "$HARNESS")
  INTERRUPT_ACK_LOG=
  INTERRUPT_ACK_RUN=
  case "$INTERRUPT_ACK_SOURCE" in
    muse-session-terminal)
      INTERRUPT_ACK_LOG=$(fm_busy_muse_session_log "$STATE" "$ID" 2>/dev/null || true)
      [ -n "$INTERRUPT_ACK_LOG" ] || return 0
      INTERRUPT_ACK_RUN=$(fm_busy_muse_active_run_id "$INTERRUPT_ACK_LOG" 2>/dev/null || true)
      ;;
  esac
}

interrupt_cancel_claim() {
  local elapsed=0 terminal=
  case "$INTERRUPT_ACK_SOURCE:$INTERRUPT_ACK_RUN" in
    muse-session-terminal:?*) ;;
    *) printf 'unconfirmed'; return 0 ;;
  esac
  while :; do
    terminal=$(fm_busy_muse_run_terminal "$INTERRUPT_ACK_LOG" "$INTERRUPT_ACK_RUN" 2>/dev/null || true)
    case "$terminal" in
      cancelled) printf 'confirmed'; return 0 ;;
      ?*) printf 'unconfirmed'; return 0 ;;
    esac
    awk -v e="$elapsed" -v t="$SETTLE_WAIT" 'BEGIN{exit !(e < t)}' || break
    sleep "$POLL"
    elapsed=$(awk -v e="$elapsed" -v p="$POLL" 'BEGIN{printf "%.3f", e + p}')
  done
  printf 'unconfirmed'
}

# deliver_interrupt: deliver and observe the strongest adapter-owned
# cancellation claim available after delivery. `not-running` means an armed
# adapter's first press rendered no running turn, so nothing was cancelled; a
# dismissed revert picker is reported beside the claim.
# The rest transport (polytoken) takes a typed branch before any key is read:
# the TUI has no interrupt chord at all (fm_control_interrupt_transport), so
# POST /turn/cancel on the session daemon is the one verified interrupt, with
# its typed acknowledgement (cancel_requested plus the turn settling) as the
# claim, and the busy close written here because a cancelled turn emits no
# stop hook (verified live).
deliver_interrupt() {
  local cancel devin_gen='' port cred token
  if [ "$(fm_control_interrupt_transport "$HARNESS")" = rest ]; then
    port=$(fm_meta_get "$META" polytoken_port)
    cred=$(fm_meta_get "$META" polytoken_credential)
    if [ -z "$port" ] || [ -z "$cred" ]; then
      die "task $ID records no polytoken session binding (port or credential absent from its record); the REST control verbs address the session's own daemon, so an interrupt cannot be delivered without it. The session has likely ended or was launched raw; reconcile the task or relaunch it"
    fi
    token=$(fm_polytoken_credential_token "$cred") || token=
    [ -n "$token" ] || die "task $ID's polytoken credential at $cred is missing or unreadable, so the session cannot be interrupted through its daemon; the session has likely ended. Reconcile the task or relaunch it"
    # A cancelled turn emits no stop hook (verified live), so the close the
    # hooks would have written lands with the cancel: the settled turn is the
    # typed proof this incarnation is no longer busy, unless a queued prompt
    # has reopened it (fm_polytoken_interrupt_task).
    cancel=$(fm_polytoken_interrupt_task "$SCRIPT_DIR" "$STATE" "$ID" "$port" "$token" "$SETTLE_WAIT") \
      || die "task $ID's polytoken turn cancel was not acknowledged on port $port within ${SETTLE_WAIT}s; the interrupt status is unknown, so no further control action is safe here"
    INTERRUPT_ARMED=yes
    INTERRUPT_HAZARD=none
    printf '%s' "$cancel"
    return 0
  fi
  # Devin does not emit Stop for cancellation. Capture this incarnation before
  # keys, then invalidate its state conservatively rather than claiming idle.
  if [ "$HARNESS" = devin ]; then
    devin_gen=$(fm_busy_current_gen "$STATE" "$ID" 2>/dev/null || true)
  fi
  # T3 Code has no keys: its native interrupt confirms the run's end itself.
  if [ "$BACKEND" = t3code ]; then
    cancel=$(fm_backend_t3code_native_interrupt "$T") \
      || die "interrupt was not delivered to task $ID on $BACKEND"
    printf '%s' "${cancel:-unconfirmed}"
    return 0
  fi
  prepare_interrupt_ack
  send_interrupt_keys
  if [ "$INTERRUPT_ARMED" = no ]; then
    cancel=not-running
  else
    cancel=$(interrupt_cancel_claim)
    if [ "$HARNESS" = devin ] && [ -n "$devin_gen" ]; then
      "$SCRIPT_DIR/fm-busy-event.sh" apply "$STATE" "$ID" unknown \
        --gen "$devin_gen" --source fm-interrupt --event interrupt >/dev/null 2>&1 || true
    fi
  fi
  [ "$INTERRUPT_HAZARD" = none ] || cancel="$cancel revert-picker=$INTERRUPT_HAZARD"
  printf '%s' "$cancel"
}

verify_interrupt_running() {
  local proof after
  fm_backend_target_exists "$BACKEND" "$T" "$LABEL" \
    || die "task $ID's endpoint disappeared while interrupting it; no further control action is safe"
  proof=endpoint
  if fm_control_backend_state_verified "$BACKEND" \
    || { [ "$BACKEND" = orca ] && [ "$HARNESS" = droid ]; }; then
    # An interrupt cancels a turn; it must never have stopped the agent. This
    # is the postcondition that separates a landed interrupt from an accident.
    after=$(agent_state)
    [ "$after" = alive ] \
      || die "task $ID's agent is '$after' after its interrupt key; an interrupt must leave the agent running"
    proof=agent-alive
  fi
  printf '%s' "$proof"
}

do_interrupt() {
  local proof cancel
  cancel=$(deliver_interrupt) || return $?
  proof=$(verify_interrupt_running) || return $?
  printf '%s cancel=%s' "$proof" "$cancel"
}

# Drop busy_gen from the task record when it still names <gen>.
# fm-busy-event.sh owns the sidecar and the record; fm_backlog_atomic_transition
# publish owns the task record. Clearing the line inside the busy writer would
# take the task-record lock that teardown and spawn already hold; the busy
# writer is their child process, so it would wait on a live holder that is
# itself waiting on the child, and neither would ever proceed.
clear_retired_meta_busy_gen() {  # <gen>
  local gen=$1 meta="$STATE/$ID.meta" lock tmp current line
  [ -n "$gen" ] || return 0
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 0
  if ! declare -F fm_backlog_atomic_transition >/dev/null 2>&1; then
    # shellcheck source=bin/fm-tasks-axi-lib.sh
    . "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
    # shellcheck source=bin/fm-backlog-transition-lib.sh
    . "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
  fi
  lock=$(fm_meta_lock_path "$meta") || return 1
  fm_lock_acquire_wait "$lock"
  current=$(fm_meta_get "$meta" busy_gen)
  if [ "$current" != "$gen" ]; then
    fm_lock_release "$lock"
    return 0
  fi
  tmp=$(mktemp "$STATE/.$ID.meta.retire.XXXXXX") || {
    fm_lock_release "$lock"
    return 1
  }
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      busy_gen=*) ;;
      *)
        printf '%s\n' "$line" >> "$tmp" || {
          rm -f "$tmp"
          fm_lock_release "$lock"
          return 1
        }
        ;;
    esac
  done < "$meta" || {
    rm -f "$tmp"
    fm_lock_release "$lock"
    return 1
  }
  if ! fm_backlog_atomic_transition publish "$tmp" "$meta" "task record" "$STATE"; then
    rm -f "$tmp"
    fm_lock_release "$lock"
    return 1
  fi
  fm_lock_release "$lock"
}

retire_busy_incarnation() {
  local gen=
  if [ "$BACKEND" = orca ] && [ "$HARNESS" = droid ]; then
    # Replacement admission still needs the stopped generation and its idle
    # record for fm_control_droid_agent_absent, even after a separate exit.
    # fm-spawn retires that wiring only after consuming the stop proof.
    return 0
  fi
  if [ -f "$STATE/$ID.busy-gen" ]; then
    gen=$(fm_busy_current_gen "$STATE" "$ID" 2>/dev/null || true)
    if [ -n "$gen" ] \
      && "$SCRIPT_DIR/fm-busy-event.sh" retire "$STATE" "$ID" --gen "$gen" >/dev/null 2>&1; then
      clear_retired_meta_busy_gen "$gen" || true
    fi
  fi
}

# do_exit: stop the running agent, preserving endpoint and worktree. Prints
# `already-stopped`, `endpoint-gone`, or `stopped`.
do_exit() {
  local state cmd hazard verdict composer_state cancel absence='' interrupt_result=not-needed dialog connected_gone
  require_state_verified_backend exit
  fm_control_backend_exit_supported "$BACKEND" \
    || die "task $ID runs on the $BACKEND backend, whose T3 Orchestrator V2 tools have no session stop, so 'exit' cannot stop its agent; 'interrupt' ends the running turn and teardown archives the thread"
  if [ "$BACKEND" = orca ] && [ "$HARNESS" = droid ]; then
    # A connected terminal whose session root exited takes the shared Droid
    # route (fm_control_droid_connected_gone); anything else keeps its
    # marker and owned-shell proofs below.
    connected_gone=0
    absence=$(fm_control_droid_connected_gone "$T" "$WT" "$META") || connected_gone=$?
    case "$connected_gone" in
      0) printf 'endpoint-gone'; return 0 ;;
      1) absence= ;;
      *) die "task $ID's endpoint $T is still connected but its session root exited, and ${absence#*$'\t'}; exit cannot prove the agent stopped" ;;
    esac
    if [ "$(fm_control_agent_state "$BACKEND" "$T")" = unreadable ]; then
      absence=$(fm_control_endpoint_absence_verdict "$BACKEND" "$T" "$WT" "$META")
      if [ "${absence%%$'\t'*}" = gone ]; then
        printf 'endpoint-gone'
        return 0
      fi
    fi
  fi
  state=$(agent_state)
  if [ "$state" = unknown ] && [ -n "$absence" ]; then
    die "task $ID's endpoint $T reads '$state', but ${absence#*$'\t'}; exit cannot prove the agent stopped"
  fi
  case "$state" in
    dead)
      printf 'already-stopped'
      return 0
      ;;
    alive) ;;
    *)
      if ! { [ "$state" = unreadable ] && [ "$BACKEND" = orca ]; }; then
        fm_control_absence_recheck_applies "$BACKEND" "$state" \
          || die "task $ID's endpoint reads '$state' rather than a positively classified state; refusing to send a lifecycle command into an unattributed endpoint"
      fi
      # `missing` on its own is not a finding about the endpoint: it conflates
      # "destroyed" with "unreachable from this seat". An Orca `unreadable`
      # can likewise be a handle the post-reboot runtime no longer
      # recognizes. Route both through the control plane's one absence proof
      # - the same one the relaunch gate uses - and report what that proof
      # actually established, never more. Other backends keep refusing an
      # unreadable endpoint outright.
      if [ "$BACKEND" = orca ]; then
        absence=$(fm_control_endpoint_absence_verdict "$BACKEND" "$T" "$WT" "$META")
      else
        absence=$(fm_control_endpoint_absence_verdict "$BACKEND" "$T" "$META")
      fi
      case "${absence%%$'\t'*}" in
        gone)
          # Proven gone, so the agent that lived in it went with it: exit's
          # postcondition already holds and there is nothing to send. Its own
          # outcome rather than `already-stopped`, because the endpoint this
          # verb normally preserves did not survive. The worktree and every
          # uncommitted change are untouched, and `relaunch` re-creates the
          # endpoint from here.
          printf 'endpoint-gone'
          return 0
          ;;
        dead)
          # The endpoint was only unreachable and is there after all, holding
          # no agent - a herdr pane whose session server was merely stopped is
          # the common case. Nothing is gone, so this is the ordinary
          # already-stopped outcome.
          printf 'already-stopped'
          return 0
          ;;
        alive)
          # The agent came back with its endpoint. Fall through to the ordinary
          # alive path: interrupt if busy, then the harness's exit command.
          ;;
        *)
          die "task $ID's endpoint $T reads '$state', but ${absence#*$'\t'}; exit will not claim an agent stopped at an address it cannot trust, nor send lifecycle input to one"
          ;;
      esac
      ;;
  esac
  : > "$FM_COMPOSER_DIALOG_SINK" \
    || die "task $ID's dialog check could not be recorded"
  composer_state=$(fm_backend_composer_state "$BACKEND" "$T" "$LABEL" 2>/dev/null) \
    || composer_state=unknown
  load_usage_limit_dialog
  dialog=$USAGE_LIMIT_DIALOG
  if fm_wd_usage_limit_kind "$dialog"; then
    if [ "$VERB" = relaunch ]; then
      if [ "$dialog" = 'Grok weekly-limit choice' ] || [ "$PROVIDER_FAILOVER" = 1 ]; then
        usage_limit_relaunch_close
        return 0
      fi
      die "task $ID is at a usage-limit screen that is not live-verified; refusing to close the endpoint or type Enter. Queue until reset."
    fi
    if [ "$dialog" = 'Grok weekly-limit choice' ] || [ "$PROVIDER_FAILOVER" = 1 ]; then
      die "task $ID is at a usage-limit screen; refusing to type Enter into it. Relaunch onto another runtime instead."
    fi
    die "task $ID is at a usage-limit screen; refusing to type Enter into it. Queue until reset."
  fi
  if [ "$VERB" = relaunch ] && [ "$BACKEND" = orca ] && [ "$HARNESS" != droid ]; then
    orca_relaunch_close
    return 0
  fi
  # A busy agent is interrupted first before the exit command is submitted.
  case "$(busy_verdict)" in
    busy*)
      cancel=$(deliver_interrupt) || return $?
      state=$(agent_state)
      case "$state" in
        dead)
          retire_busy_incarnation
          printf 'stopped'
          return 0
          ;;
        alive) interrupt_result="delivered verified=agent-alive cancel=$cancel" ;;
        missing) die "task $ID's recorded endpoint disappeared after interrupt delivery, so exit cannot prove whether the agent stopped" ;;
        *) die "task $ID's endpoint reads '$state' after interrupt delivery rather than a positively classified state; exit cannot prove whether the agent stopped" ;;
      esac
      ;;
  esac
  cmd=$(fm_control_exit_command "$HARNESS" "$OPENCODE_MAJOR")
  hazard=$(fm_control_interrupt_hazard_signal "$HARNESS")
  if [ -n "$hazard" ] && rendered_matches "$hazard"; then
    die "task $ID shows the $HARNESS revert picker, where typed text becomes a search and Enter reverts file changes; refusing to type the $cmd exit command. Close it with $(fm_control_interrupt_key "$HARNESS"), never Enter, then retry '$VERB'"
  fi
  : > "$FM_COMPOSER_DIALOG_SINK" \
    || die "task $ID's dialog check could not be recorded"
  composer_state=$(fm_backend_composer_state "$BACKEND" "$T" "$LABEL" 2>/dev/null) \
    || composer_state=unknown
  load_usage_limit_dialog
  dialog=$USAGE_LIMIT_DIALOG
  if fm_wd_usage_limit_kind "$dialog"; then
    if [ "$VERB" = relaunch ]; then
      if [ "$dialog" = 'Grok weekly-limit choice' ] || [ "$PROVIDER_FAILOVER" = 1 ]; then
        usage_limit_relaunch_close
        return 0
      fi
      die "task $ID is at a usage-limit screen that is not live-verified; refusing to close the endpoint or type Enter. Queue until reset."
    fi
    if [ "$dialog" = 'Grok weekly-limit choice' ] || [ "$PROVIDER_FAILOVER" = 1 ]; then
      die "task $ID is at a usage-limit screen; refusing to type Enter into it. Relaunch onto another runtime instead."
    fi
    die "task $ID is at a usage-limit screen; refusing to type Enter into it. Queue until reset."
  fi
  cmd=$(fm_control_exit_command "$HARNESS" "$OPENCODE_MAJOR")
  hazard=$(fm_control_interrupt_hazard_signal "$HARNESS")
  if [ -n "$hazard" ] && rendered_matches "$hazard"; then
    die "task $ID shows the $HARNESS revert picker, where typed text becomes a search and Enter reverts file changes; refusing to type the $cmd exit command. Close it with $(fm_control_interrupt_key "$HARNESS"), never Enter, then retry '$VERB'"
  fi
  # The classify that filled the sink ran in a subshell, so read the file
  # rather than a function that subshell sourced.
  if [ -s "${FM_COMPOSER_DIALOG_SINK:-}" ]; then
    dialog=$(cat "$FM_COMPOSER_DIALOG_SINK")
    refuse_blocking_prompt "$dialog"
  fi
  case "$composer_state" in
    empty) ;;
    pending)
      die "task $ID's composer visibly holds pending text; refusing to type the $cmd exit command because it would concatenate onto that text. Clear or submit the pending text, then retry '$VERB'"
      ;;
    *)
      die "task $ID's composer state is '$composer_state', not proven empty; refusing to type the $cmd exit command because it could concatenate onto existing text. Clear the composer, then retry '$VERB'"
      ;;
  esac
  # The submit verdict is NOT the postcondition here: a successful exit command
  # destroys the composer the verdict is read from, so a post-exit read can
  # legitimately report anything. Only a hard transport failure aborts; the
  # authoritative proof is the agent-state wait or Herdr absence proof below.
  # The retried Enter still matters: a slash command can open a completion
  # popup that swallows the first Enter on some TUIs. OpenCode 2 exits from an
  # empty composer on a single Ctrl-C (verified on 2.0.11, 2.0.21, and 2.0.22); typing /exit also
  # exits but opens a completion popup, so the raw key plane avoids that popup
  # interacting with the typed submit verification. A Ctrl-C over leftover
  # composer text only clears it, so Ctrl-U clears the composer first and one
  # more Ctrl-C follows if the agent is still alive.
  case "$cmd" in
    C-c)
      fm_backend_send_key "$BACKEND" "$T" C-u "$LABEL" \
        || die "the exit key could not be sent to task $ID on $BACKEND"
      fm_backend_send_key "$BACKEND" "$T" C-c "$LABEL" \
        || die "the exit key could not be sent to task $ID on $BACKEND"
      if ! wait_agent_state "$SETTLE_WAIT" dead >/dev/null; then
        fm_backend_send_key "$BACKEND" "$T" C-c "$LABEL" \
          || die "the exit key could not be sent to task $ID on $BACKEND"
      fi
      ;;
    *)
      verdict=$(fm_backend_send_text_submit "$BACKEND" "$T" "$cmd" "$EXIT_RETRIES" "$POLL" 1.2 "$LABEL") \
        || die "the exit command could not be sent to task $ID on $BACKEND"
      [ "$verdict" != send-failed ] \
        || die "the exit command could not be sent to task $ID on $BACKEND"
      # The submitting Enter can open the picker. The agent is still alive, and
      # another Enter would confirm the selected row. A dead agent may leave the
      # same text behind; that is not a prompt still waiting.
      if [ -s "${FM_COMPOSER_DIALOG_SINK:-}" ]; then
        dialog=$(cat "$FM_COMPOSER_DIALOG_SINK")
        if [ "$(agent_state)" != dead ]; then
          refuse_blocking_prompt "$dialog"
        fi
      fi
      ;;
  esac
  state=$(wait_agent_state "$EXIT_WAIT" dead) || {
    if [ "$BACKEND" = herdr ] && [ "$state" = missing ]; then
      absence=$(fm_control_endpoint_absence_verdict "$BACKEND" "$T" "$META")
      case "${absence%%$'\t'*}" in
        gone|dead)
          retire_busy_incarnation
          if [ "${absence%%$'\t'*}" = gone ]; then
            printf 'endpoint-gone'
          else
            printf 'stopped'
          fi
          return 0
          ;;
      esac
    fi
    # A submit can return before any read sees the picker: a native busy
    # verdict needs no composer read, and a cleared composer can be read
    # before the picker renders. Read the screen once more here.
    : > "$FM_COMPOSER_DIALOG_SINK" || true
    fm_backend_composer_state "$BACKEND" "$T" "$LABEL" >/dev/null 2>&1 || true
    if [ -s "$FM_COMPOSER_DIALOG_SINK" ]; then
      refuse_blocking_prompt "$(cat "$FM_COMPOSER_DIALOG_SINK")"
    fi
    if [ "$BACKEND" = herdr ] && [ "$state" = missing ] && [ -n "${absence#*$'\t'}" ]; then
      die "exit-delivered $ID interrupt=$interrupt_result exit-command=delivered agent-state=$state exit=unconfirmed; ${absence#*$'\t'}"
    fi
    die "exit-delivered $ID interrupt=$interrupt_result exit-command=delivered agent-state=$state exit=unconfirmed; the agent did not stop within ${EXIT_WAIT}s"
  }
  # The incarnation is over: retire its busy wiring so no stale record or
  # orphaned generation survives the agent that produced it.
  retire_busy_incarnation
  printf 'stopped'
}

# --- transactional relaunch -------------------------------------------------
#
# The transaction's durable record is state/<id>.control-relaunch, with the
# prior metadata and brief preserved beside it. Every failure path runs through
# relaunch_rollback (an EXIT trap, so a refusal raised deep inside a shared
# helper is covered too) and leaves either the pre-relaunch durable record or a
# concrete, named partial state - never a task whose record claims an agent
# that is not running.

JOURNAL="$STATE/$ID.control-relaunch"
META_PRIOR="$JOURNAL.meta-prior"
BRIEF_PRIOR="$JOURNAL.brief-prior"
NOTE_FILE="$JOURNAL.note"
RELAUNCH_META_PUBLISHED=0
RELAUNCH_AGENT_CONFIRMED=0
RELAUNCH_TX=
RELAUNCH_BRIEF=
PRIOR_HARNESS=$HARNESS
PRIOR_RECORDED_HARNESS=$RECORDED_HARNESS
CONFIG_HARNESS=
CONFIG_MODEL=
CONFIG_EFFORT=
PRIOR_MODEL=
PRIOR_EFFORT=
TARGET_HARNESS=$HARNESS
TARGET_MODEL=
TARGET_EFFORT=
TARGET_ACCOUNT=

# True when spawn rewrote the live record, not merely when this transaction
# stamped control_relaunch_tx onto it or stopping the old agent cleared its
# busy_gen before calling spawn. Cooperating writers (fm-x-link, budget) may
# change other keys without publishing a new incarnation.
relaunch_record_changed_beyond_tx() {
  local now was branch_line='^control_relaunch_tx='
  # The relaunch token step also writes a branch correction, so it is ours too.
  [ -z "$RELAUNCH_BRANCH_TO" ] || branch_line='^branch='
  now=$(grep -v -e '^control_relaunch_tx=' -e '^busy_gen=' -e '^orca_wake_incarnation=' -e '^orca_wake_process=' \
    -e "$branch_line" "$META" 2>/dev/null || true)
  was=$(grep -v -e '^control_relaunch_tx=' -e '^busy_gen=' -e '^orca_wake_incarnation=' -e '^orca_wake_process=' \
    -e "$branch_line" "$META_PRIOR" 2>/dev/null || true)
  [ "$now" != "$was" ]
}

# True when fm-spawn published a new incarnation. Each publish mints a new
# spawn_gen. A missing generation on both sides is not a publication.
relaunch_spawn_published() {
  local now was
  if [ "${FM_TEST_SEAM:-}" = 1 ] && [ "${FM_TEST_RELAUNCH_SPAWN_PUBLISHED_LOCK_FAIL:-}" = 1 ]; then
    return 1
  fi
  relaunch_meta_lock || return 1
  now=$(fm_meta_get "$META" spawn_gen)
  was=$(fm_meta_get "$META_PRIOR" spawn_gen)
  relaunch_meta_unlock
  [ -n "$now" ] && [ "$now" != "$was" ]
}

# Drop only this transaction's control_relaunch_tx. Other metadata stays.
clear_owned_relaunch_tx() {
  local token=${RELAUNCH_TX-}
  [ -n "$token" ] || return 0
  relaunch_meta_lock || return 1
  if [ "$(fm_meta_get "$META" control_relaunch_tx)" != "$token" ]; then
    relaunch_meta_unlock
    return 0
  fi
  cp -p "$META" "$META.tx" || {
    relaunch_meta_unlock
    return 1
  }
  {
    grep -v '^control_relaunch_tx=' "$META" || true
  } > "$META.tx" || {
    relaunch_meta_unlock
    return 1
  }
  mv "$META.tx" "$META" || {
    relaunch_meta_unlock
    return 1
  }
  relaunch_meta_unlock
}

# Put the checkpoint copy of the prior record back. A live record that changed
# beyond this transaction is a cooperating writer's and is left as found. A
# live record that is gone is not such an edit: nothing is there to keep, and a
# task with no record has no recovery identity, so the copy is restored.
restore_relaunch_prior_record() {
  [ -f "$META_PRIOR" ] || return 0
  relaunch_meta_lock || return 1
  if { [ -e "$META" ] || [ -L "$META" ]; } && relaunch_record_changed_beyond_tx; then
    relaunch_meta_unlock
    return 0
  fi
  if cp -p "$META_PRIOR" "$META"; then
    relaunch_meta_unlock
    return 0
  fi
  echo "error: could not restore task $ID's prior durable record" >&2
  relaunch_meta_unlock
  return 1
}

journal_write() {  # <phase> [extra-line]...
  local phase=$1
  shift
  if {
    echo "v1"
    echo "task=$ID"
    echo "phase=$phase"
    echo "ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "backend=$BACKEND"
    echo "endpoint=$T"
    echo "worktree=$WT"
    echo "kind=$KIND"
    echo "from_harness=$PRIOR_RECORDED_HARNESS"
    echo "from_model=$PRIOR_MODEL"
    echo "from_effort=$PRIOR_EFFORT"
    echo "to_harness=$TARGET_HARNESS"
    echo "to_model=$TARGET_MODEL"
    echo "to_effort=$TARGET_EFFORT"
    local line
    for line in "$@"; do
      echo "$line"
    done
  } > "$JOURNAL.tmp" && mv -f "$JOURNAL.tmp" "$JOURNAL"; then
    RELAUNCH_PHASE=$phase
    return 0
  fi
  return 1
}

relaunch_rollback() {
  local state
  [ "$RELAUNCH_ACTIVE" = 1 ] || return 0
  [ "$RELAUNCH_PHASE" != complete ] || return 0
  RELAUNCH_ACTIVE=0
  rm -f "$META.tx"
  case "$RELAUNCH_PHASE" in
    checkpoint|noted)
      # The old agent was never touched. Restore the instructions byte-exact so
      # a refused relaunch leaves nothing behind.
      if [ -n "$RELAUNCH_BRIEF" ] && [ -f "$BRIEF_PRIOR" ]; then
        cp -p "$BRIEF_PRIOR" "$RELAUNCH_BRIEF" 2>/dev/null || true
      fi
      journal_write "failed:$RELAUNCH_PHASE" "rollback=instructions-restored" || true
      echo "error: relaunch of $ID was refused before its agent was touched; nothing changed" >&2
      ;;
    stopping)
      state=$(agent_state 2>/dev/null || printf unknown)
      case "$state" in
        alive)
          if [ -n "$RELAUNCH_BRIEF" ] && [ -f "$BRIEF_PRIOR" ]; then
            cp -p "$BRIEF_PRIOR" "$RELAUNCH_BRIEF" 2>/dev/null || true
          fi
          journal_write "failed:$RELAUNCH_PHASE" "rollback=instructions-restored-agent-alive" || true
          echo "error: relaunch of $ID failed while stopping the old agent, which is still running; its original instructions were restored" >&2
          ;;
        dead)
          journal_write "failed:$RELAUNCH_PHASE" "rollback=prior-record-kept-agent-dead" || true
          echo "error: $ID's agent stopped but relaunch did not reach replacement launch; no agent is running, and its work plus progress note are preserved at $WT" >&2
          ;;
        *)
          # The old agent was NOT proven stopped, so no replacement is coming
          # and the agent that may still be reading these instructions is the
          # original one. The note exists to brief a replacement; leaving it in
          # a possibly-live agent's brief would be an unrequested edit to a
          # running task. Restore byte-exact, exactly as the alive case does.
          if [ -n "$RELAUNCH_BRIEF" ] && [ -f "$BRIEF_PRIOR" ]; then
            cp -p "$BRIEF_PRIOR" "$RELAUNCH_BRIEF" 2>/dev/null || true
          fi
          journal_write "failed:$RELAUNCH_PHASE" "rollback=instructions-restored-agent-state-$state" || true
          echo "error: relaunch of $ID failed while stopping the old agent and its state is '$state', so it was not proven stopped; its original instructions were restored and the durable record was retained for recovery" >&2
          ;;
      esac
      ;;
    exited|launching)
      if [ "$RELAUNCH_AGENT_CONFIRMED" = 1 ]; then
        journal_write "failed:$RELAUNCH_PHASE" "rollback=none-new-agent-confirmed" || true
        echo "error: $ID's replacement is running on $TARGET_HARNESS, but transaction completion could not be persisted; its published record was retained for reconciliation" >&2
      elif [ "$RELAUNCH_META_PUBLISHED" = 1 ] && [ -f "$META" ]; then
        # The launch owner published the new incarnation's record. Leaving it
        # in place is the honest state: the task is now recorded on the new
        # harness with no agent confirmed, which is exactly what recovery
        # reconciles. Rewriting it back to the old harness would be a second,
        # worse inaccuracy. Cooperating metadata edits are not a publication;
        # restore_relaunch_prior_record keeps those by skipping the checkpoint copy.
        journal_write "failed:$RELAUNCH_PHASE" "rollback=none-new-record-kept" || true
        echo "error: $ID was relaunched on $TARGET_HARNESS but no running agent could be confirmed; its work is preserved at $WT" >&2
      elif [ "$RELAUNCH_META_PUBLISHED" = 1 ]; then
        # The published record is gone, so there is no new record to keep. The
        # journal names what is on disk, read back, never what was published.
        if restore_relaunch_prior_record && [ -f "$META" ]; then
          journal_write "failed:$RELAUNCH_PHASE" "rollback=prior-record-restored-new-record-missing" || true
          echo "error: $ID was relaunched on $TARGET_HARNESS but its new durable record is gone and no running agent could be confirmed; the prior record was restored so the task can still be recovered, and its work is preserved at $WT" >&2
        else
          journal_write "failed:$RELAUNCH_PHASE" "rollback=prior-record-restore-failed" || true
          echo "error: $ID was relaunched on $TARGET_HARNESS but its new durable record is gone, no running agent could be confirmed, and the prior record could not be restored; its checkpoint copy is $META_PRIOR and its work is preserved at $WT" >&2
        fi
      else
        if restore_relaunch_prior_record && [ -f "$META" ]; then
          journal_write "failed:$RELAUNCH_PHASE" "rollback=prior-record-kept" || true
        else
          journal_write "failed:$RELAUNCH_PHASE" "rollback=prior-record-restore-failed" || true
        fi
        echo "error: $ID's agent was stopped but the replacement did not launch; no agent is running, and its work plus the recorded progress note are preserved at $WT" >&2
      fi
      ;;
  esac
  return 0
}

resolve_relaunch_profile() {
  PRIOR_HARNESS=$HARNESS
  PRIOR_RECORDED_HARNESS=$RECORDED_HARNESS
  PRIOR_MODEL=$(fm_meta_get "$META" model)
  PRIOR_EFFORT=$(fm_meta_get "$META" effort)
  [ -n "$PRIOR_MODEL" ] || PRIOR_MODEL=default
  [ -n "$PRIOR_EFFORT" ] || PRIOR_EFFORT=default
  if [ "$HARNESS_SET" = 0 ] \
     && [ "$PRIOR_RECORDED_HARNESS" != "$PRIOR_HARNESS" ]; then
    die "task $ID records harness '$PRIOR_RECORDED_HARNESS', whose original launch command cannot be reconstructed from its recorded basename; relaunching without --harness would substitute the canonical adapter '$PRIOR_HARNESS' for the command actually running. Pass an explicit --harness to choose the replacement runtime deliberately"
  fi
  CONFIG_HARNESS=
  CONFIG_MODEL=
  CONFIG_EFFORT=
  if [ "$KIND" = secondmate ] && [ "$HARNESS_SET" = 0 ]; then
    # A secondmate's harness, model, and effort are a durable configured pin
    # that every respawn re-resolves (the secondmate-provisioning contract), so
    # a relaunch with no explicit harness picks up a newly configured one
    # instead of freezing whatever this incarnation happens to run. The mate id
    # is passed so a per-mate override line is honored here too; a crewmate or
    # scout deliberately does NOT resolve config here: their harness comes
    # from firstmate's own dispatch-profile judgment at intake, and silently
    # re-resolving it would bypass that consultation.
    if ! CONFIG_HARNESS=$("$SCRIPT_DIR/fm-harness.sh" secondmate "$ID"); then
      die "the configured secondmate runtime pin for $ID cannot be read; fix config/secondmate-harness rather than relaunching onto an unresolved runtime"
    fi
    if ! CONFIG_MODEL=$("$SCRIPT_DIR/fm-harness.sh" secondmate-model "$ID"); then
      die "the configured secondmate model pin for $ID cannot be read; fix config/secondmate-harness rather than relaunching onto an unresolved model"
    fi
    if ! CONFIG_EFFORT=$("$SCRIPT_DIR/fm-harness.sh" secondmate-effort "$ID"); then
      die "the configured secondmate effort pin for $ID cannot be read; fix config/secondmate-harness rather than relaunching onto an unresolved effort"
    fi
    case "$CONFIG_EFFORT" in
      ''|low|medium|high|xhigh|max|ultra) ;;
      *)
        echo "warning: config/secondmate-harness effort token '$CONFIG_EFFORT' is not one of low, medium, high, xhigh, max, ultra; ignoring" >&2
        CONFIG_EFFORT=
        ;;
    esac
  fi
  if [ "$HARNESS_SET" = 1 ]; then
    fm_control_harness_supported "$NEW_HARNESS" \
      || die "'$NEW_HARNESS' is not a verified harness; fm-control refuses to relaunch onto an adapter with no verified control or launch mechanics"
    TARGET_HARNESS=$NEW_HARNESS
  elif [ "$HARNESS_SET" = 0 ] && [ -n "$CONFIG_HARNESS" ]; then
    fm_control_harness_supported "$CONFIG_HARNESS" \
      || die "the configured secondmate harness '$CONFIG_HARNESS' is not verified; fm-control refuses to relaunch onto an adapter with no verified control or launch mechanics"
    TARGET_HARNESS=$CONFIG_HARNESS
  else
    TARGET_HARNESS=$PRIOR_HARNESS
  fi
  # The launch owner refuses an adapter that cannot run this task's kind, but it
  # is only reached after the old agent has been stopped. Asking the same
  # capability table here keeps that refusal on the pre-stop side of the
  # transaction, where nothing has changed yet.
  fm_control_droid_secondmate_admit "$BACKEND" "$KIND" "$TARGET_HARNESS" "$(fm_meta_get "$META" home)" || exit 1
  fm_control_harness_supports_kind "$TARGET_HARNESS" "$KIND" \
    || die "'$TARGET_HARNESS' is not verified to run a $KIND task, so relaunching $ID onto it would stop the running agent for a launch that must be refused; choose an adapter verified for this kind"
  # Moving off Claude is refused when any Claude-specific tooling signal is
  # present, and when the check cannot complete (any exit other than 1).
  # Same check as bin/fm-quota-reroute.sh; no override flag.
  if [ "$PRIOR_HARNESS" = claude ] && [ "$TARGET_HARNESS" != claude ]; then
    local sig rc=0 reason helper
    local -a tooling
    if [ -z "$WT" ]; then
      die "Claude-specific tooling present (unresolvable worktree); refusing to move $ID off Claude"
    fi
    tooling=(claude-tooling --worktree "$WT")
    [ "$KIND" != secondmate ] || tooling+=(--mate "$ID")
    helper=$SCRIPT_DIR/fm-quota-reroute.sh
    if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_TEST_QUOTA_REROUTE:-}" ]; then
      helper=$FM_TEST_QUOTA_REROUTE
    fi
    sig=$("$helper" "${tooling[@]}" 2>&1) || rc=$?
    if [ "$rc" -ne 1 ]; then
      reason=${sig#error: }
      die "Claude-specific tooling present (${reason:-exit $rc}); refusing to move $ID off Claude"
    fi
  fi
  # A model chosen for the previous harness does not transfer to a different
  # one, so an explicit harness change resets model unless the caller names it.
  # Effort is kept unless --effort is named, including across a harness change.
  if [ "$MODEL_SET" = 1 ]; then
    TARGET_MODEL=$NEW_MODEL
  elif [ "$HARNESS_SET" = 0 ] && [ -n "$CONFIG_HARNESS" ]; then
    TARGET_MODEL=${CONFIG_MODEL:-default}
  elif [ "$TARGET_HARNESS" = "$PRIOR_HARNESS" ]; then
    TARGET_MODEL=$PRIOR_MODEL
  else
    TARGET_MODEL=default
  fi
  if [ "$EFFORT_SET" = 1 ]; then
    TARGET_EFFORT=$NEW_EFFORT
  elif [ "$HARNESS_SET" = 0 ] && [ -n "$CONFIG_HARNESS" ]; then
    TARGET_EFFORT=${CONFIG_EFFORT:-default}
  else
    # An explicit --harness without --effort keeps the running effort. A
    # harness change must not silently reset it to default.
    TARGET_EFFORT=$PRIOR_EFFORT
  fi
  # The launch owner applies this home's worker account pin too, but only after
  # the old agent has been stopped, so a pin that no longer resolves or is
  # signed out must refuse here, while nothing has changed yet.
  local account_model=$TARGET_MODEL account_mate='' effort_err=''
  [ "$account_model" != default ] || account_model=
  if ! effort_err=$("$SCRIPT_DIR/fm-harness.sh" validate-native-effort "$TARGET_HARNESS" "$account_model" "$TARGET_EFFORT" 2>&1); then
    if [ "$EFFORT_SET" != 1 ] && [ "$TARGET_HARNESS" != "$PRIOR_HARNESS" ]; then
      echo "notice: $TARGET_HARNESS refused effort $TARGET_EFFORT; launching at default" >&2
      TARGET_EFFORT=default
      "$SCRIPT_DIR/fm-harness.sh" validate-native-effort "$TARGET_HARNESS" "$account_model" "$TARGET_EFFORT" || return 1
    else
      [ -z "$effort_err" ] || printf '%s\n' "$effort_err" >&2
      return 1
    fi
  fi
  if [ "$TARGET_HARNESS" = hermes ]; then
    [ "$BACKEND" = tmux ] || die 'Hermes is verified on tmux only; refusing before the current worker stops'
    [ "$TARGET_MODEL" = default ] || die 'Hermes models are profile-owned; relaunch requires the default model axis'
    # shellcheck source=bin/fm-hermes-lib.sh
    . "$SCRIPT_DIR/fm-hermes-lib.sh"
    fm_hermes_managed_check || return 1
    local hermes_bin hermes_home hermes_profile
    hermes_bin=$(command -v hermes) || die 'hermes executable not found on PATH'
    hermes_profile=
    if [ "$PRIOR_HARNESS" = hermes ]; then
      hermes_home=$(fm_meta_get "$META" hermes_home)
      hermes_profile=$(fm_meta_get "$META" hermes_profile)
    else
      hermes_home=$(fm_hermes_profile_home "$hermes_bin" '') || return 1
    fi
    [ -n "$hermes_home" ] || die 'recorded Hermes profile home is missing; refusing an unbound replacement'
    fm_hermes_gateway_check "$hermes_home" "$hermes_profile" || return 1
  fi
  # Under a declared Claude account list, the replacement stays on the
  # account the task records unless --account explicitly moves it. A
  # secondmate runs on its own pin, so only a provider failover moves it to a
  # declared entry, for this launch only and without editing that pin.
  [ "$KIND" != secondmate ] || account_mate=$ID
  [ "$KIND" != secondmate ] || [ "$ACCOUNT_SET" = 0 ] || [ "$PROVIDER_FAILOVER" = 1 ] \
    || die "--account moves secondmate $ID off its own config/secondmate-accounts/$ID/claude-account pin only with --provider-failover"
  TARGET_ACCOUNT=$(fm_worker_account_relaunch_request "$TARGET_HARNESS" "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}" \
    "$PRIOR_HARNESS" "$(fm_meta_get "$META" account)" "$NEW_ACCOUNT" "$account_mate") || return 1
  fm_worker_account_select "$TARGET_HARNESS" "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}" \
    "$account_model" "$TARGET_HARNESS" "" "$account_mate" "$TARGET_ACCOUNT" >/dev/null || return 1
  fm_omp_profile_select "$TARGET_HARNESS" "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}" \
    "$account_mate" >/dev/null || return 1
  # Likewise polytoken's launch profile and wiring refusals
  # (bin/fm-polytoken-lib.sh owns them). The launch owner retires the prior
  # incarnation's own generated hook layer, so only one it did not generate
  # refuses here.
  if [ "$TARGET_HARNESS" = polytoken ]; then
    local polytoken_bin polytoken_state
    polytoken_bin=$(fm_polytoken_binary) || return 1
    fm_polytoken_launch_ref "$polytoken_bin" "$TARGET_MODEL" "$TARGET_EFFORT" >/dev/null || return 1
    polytoken_state=$(cd "$STATE" && pwd -P) || return 1
    fm_polytoken_require_handler_path "$(fm_polytoken_busy_script "$polytoken_state" "$ID")" || return 1
    fm_control_harness_wiring_paths "$PRIOR_HARNESS" "$WT" "$STATE" "$ID" "$KIND" \
        | grep -qxF "$(fm_polytoken_hooks_file "$WT")" \
      || fm_polytoken_require_hooks_free "$WT" || return 1
  fi
  # Likewise config/crew-exclude-tools: a malformed file, or a replacement
  # runtime that cannot hide the listed tools, refuses here, before the old
  # agent stops. Secondmate agents are not covered.
  if [ "$KIND" != secondmate ]; then
    fm_exclude_tools_check "$TARGET_HARNESS" 0 "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}" >/dev/null || return 1
  fi
}

# relaunch_branch_check: a ship relaunch continues on the branch its local copy
# has checked out. A worker that switched or stacked branches leaves the record
# naming another one, and fm-spawn's resync would refuse that mismatch only
# after the old agent stopped, so this runs while the agent is untouched. It
# keeps the record when HEAD is detached, unreadable, or already the recorded
# branch, and corrects the record only to a branch under the
# recorded branch's full task prefix (fm_ship_branch_prefix: `fm/` for
# `fm/<id>`, `team/ships/` for `team/ships/<id>`; a recorded branch that does
# not end with the task id has none and keeps the record), so the scaffolding branch
# a fresh Orca or pooled worktree starts on, before the worker switches to its
# ship branch, keeps the record. A correction sets RELAUNCH_BRANCH_FROM and
# RELAUNCH_BRANCH_TO. record_note writes it into the instructions and the
# progress note, and the relaunch token step writes it into the record.
RELAUNCH_BRANCH_FROM=
RELAUNCH_BRANCH_TO=
relaunch_branch_check() {
  local recorded copy prefix
  [ "$KIND" = ship ] || return 0
  recorded=$(fm_meta_get "$META" branch)
  [ -n "$recorded" ] || recorded="fm/$ID"
  copy=$(git -C "$WT" symbolic-ref -q --short HEAD 2>/dev/null) || return 0
  [ -n "$copy" ] && [ "$copy" != "$recorded" ] || return 0
  if ! declare -F fm_ship_branch_prefix >/dev/null 2>&1; then
    # shellcheck source=bin/fm-dod-lib.sh
    . "$SCRIPT_DIR/fm-dod-lib.sh"
  fi
  prefix=$(fm_ship_branch_prefix "$recorded" "$ID")
  [ -n "$prefix" ] || return 0
  case "$copy" in "$prefix"?*) ;; *) return 0 ;; esac
  RELAUNCH_BRANCH_FROM=$recorded
  RELAUNCH_BRANCH_TO=$copy
  echo "notice: task $ID records branch $recorded, but its local copy has $copy checked out; the relaunch continues on $copy and records the correction" >&2
}

# safe_checkpoint: prove, before anything is stopped, that the work a relaunch
# must preserve is actually there and recoverable afterwards. Fills
# CHECKPOINT_LINES with the journal lines describing what it proved, and
# refuses outright when any of it cannot be established.
CHECKPOINT_LINES=()
safe_checkpoint() {
  local wt_real wt_top wt_top_real head head_ref head_ref_status status_output dirty children marker child_meta
  CHECKPOINT_LINES=()
  [ -n "$WT" ] || die "task $ID has no recorded worktree; refusing to relaunch without a recorded local copy to preserve"
  [ -d "$WT" ] || die "task $ID's recorded worktree $WT is missing; refusing to relaunch and lose track of its work"
  if [ "$(fm_meta_get "$META" worktree_allocator)" = worktrunk ] ||
    fm_worktrunk_managed_path "$WT"; then
    local allocator_project
    allocator_project=$(fm_meta_get "$META" project)
    [ "$KIND" != secondmate ] || allocator_project=$FM_ROOT
    fm_worktrunk_require_owner "$allocator_project" "$WT" "$ID" "$FM_HOME" ||
      die "cannot verify Worktrunk ownership for $ID at $WT; refusing to relaunch"
  fi
  if [ "$KIND" != secondmate ] && { [ "$PRIOR_HARNESS" = agy ] || [ "$TARGET_HARNESS" = agy ]; } &&
    fm_treehouse_pool_slot "$(fm_meta_get "$META" project)" "$WT"; then
    fm_treehouse_require_agy_custody || exit 1
    fm_treehouse_slot_require_owner "$WT" "$ID" || exit 1
  fi
  wt_real=$(cd "$WT" 2>/dev/null && pwd -P) || die "task $ID's recorded worktree $WT cannot be resolved"
  wt_top=$(git -C "$WT" rev-parse --show-toplevel 2>/dev/null) \
    || die "task $ID's recorded worktree $WT is not a git worktree; refusing to relaunch without a checkout whose unlanded work can be accounted for"
  wt_top_real=$(cd "$wt_top" 2>/dev/null && pwd -P) || wt_top_real=$wt_top
  [ "$wt_real" = "$wt_top_real" ] \
    || die "task $ID's recorded worktree $WT is not a worktree root (root is $wt_top); refusing to relaunch against an ambiguous checkout"
  if head=$(git -C "$WT" rev-parse --verify HEAD 2>/dev/null); then
    :
  elif head_ref=$(git -C "$WT" symbolic-ref -q HEAD 2>/dev/null); then
    if git -C "$WT" show-ref --verify --quiet "$head_ref" 2>/dev/null; then
      die "task $ID's worktree HEAD exists but cannot be resolved; refusing to relaunch from an unreadable checkout"
    else
      head_ref_status=$?
      [ "$head_ref_status" -eq 1 ] \
        || die "task $ID's worktree HEAD cannot be inspected; refusing to relaunch from an unreadable checkout"
      head=unborn
    fi
  else
    die "task $ID's worktree HEAD cannot be inspected; refusing to relaunch from an unreadable checkout"
  fi
  status_output=$(git -C "$WT" status --porcelain 2>/dev/null) \
    || die "task $ID's worktree status cannot be inspected; refusing to relaunch without accounting for local changes"
  if [ -n "$status_output" ]; then
    dirty=yes
  else
    dirty=no
  fi
  CHECKPOINT_LINES+=("worktree_head=$head" "worktree_dirty=$dirty")
  if [ "$KIND" = secondmate ]; then
    # A secondmate's own crewmates outlive its relaunch: they run in their own
    # endpoints, and the relaunched secondmate reconciles them from its home's
    # durable records at startup. The checkpoint proves those records are
    # readable BEFORE the agent stops, so a relaunch can never strand child
    # work behind an unreadable home.
    marker=$(cat "$WT/.fm-secondmate-home" 2>/dev/null || true)
    [ "$marker" = "$ID" ] \
      || die "task $ID's home $WT is not marked as its own seeded secondmate home (marker: ${marker:-none}); refusing to relaunch"
    # Do not walk state/ with find(1): watcher scratch files can vanish
    # mid-scan and make find fail even when every child *.meta is readable.
    [ -d "$WT/state" ] && [ -r "$WT/state" ] && [ -x "$WT/state" ] \
      || die "secondmate $ID's home has no readable state directory, so its child work cannot be accounted for; refusing to relaunch"
    children=0
    for child_meta in "$WT/state"/*.meta; do
      if [ ! -e "$child_meta" ] && [ ! -L "$child_meta" ]; then
        continue
      fi
      if [ ! -f "$child_meta" ] || [ -L "$child_meta" ] \
         || ! cat "$child_meta" >/dev/null 2>&1; then
        die "secondmate $ID's child record $child_meta is not a readable regular file; refusing to relaunch"
      fi
      children=$((children + 1))
    done
    CHECKPOINT_LINES+=("children=$children")
  fi
}

# record_note: put the required progress note somewhere durable, and - for a
# ship or scout, whose only record of the interrupted reasoning is the
# conversation about to be discarded - into the instructions the replacement
# actually reads. A secondmate's charter is a durable standing document and is
# never rewritten: a secondmate reconciles its own home's records at startup,
# so the note stays parent-side audit evidence.
record_note() {
  local stamp inbox_q
  [ -n "$NOTE" ] || return 0
  stamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  printf '%s\n' "$NOTE" > "$NOTE_FILE"
  case "$KIND" in
    ship|scout)
      cp -p "$RELAUNCH_BRIEF" "$BRIEF_PRIOR" \
        || die "could not preserve task $ID's instructions before recording the progress note"
      if [ -n "$RELAUNCH_BRANCH_TO" ]; then
        # Rename only whole mentions of the recorded branch: a longer branch
        # name that starts with it, or one it ends, stays as written.
        # shellcheck disable=SC2016 # Perl, not the shell, expands $ENV.
        if ! FM_BRANCH_FROM=$RELAUNCH_BRANCH_FROM FM_BRANCH_TO=$RELAUNCH_BRANCH_TO perl -pe '
          s{(?<![A-Za-z0-9._/-])\Q$ENV{FM_BRANCH_FROM}\E(?![A-Za-z0-9_/-]|\.[A-Za-z0-9_/-])}{$ENV{FM_BRANCH_TO}}g
        ' "$BRIEF_PRIOR" > "$RELAUNCH_BRIEF.branch" \
          || ! mv -f "$RELAUNCH_BRIEF.branch" "$RELAUNCH_BRIEF"; then
          rm -f "$RELAUNCH_BRIEF.branch"
          die "could not record task $ID's branch correction in its instructions"
        fi
      fi
      {
        echo
        echo "## Progress note ($stamp)"
        echo
        echo "This task was relaunched. Continue from here; the local copy and every"
        echo "uncommitted change are exactly as the previous worker left them."
        echo
        inbox_q=$(printf '%s' "$STATE/$ID.inbox" | sed "s/'/'\\\\''/g")
        echo "First, check your instruction inbox: list it with"
        echo "\`find '$inbox_q' -maxdepth 1 -name '*.msg' 2>/dev/null | sort -V\`, act on"
        echo "each message in numeric order, then mv each handled file into"
        echo "'$inbox_q/handled/'. A steer sent before the relaunch survives there."
        echo
        if [ -n "$RELAUNCH_BRANCH_TO" ]; then
          echo "The recorded branch $RELAUNCH_BRANCH_FROM did not match the local copy, which has"
          echo "$RELAUNCH_BRANCH_TO checked out, so this relaunch continues on $RELAUNCH_BRANCH_TO and the"
          echo "task record and these instructions now name it."
          echo
        fi
        printf '%s\n' "$NOTE"
      } >> "$RELAUNCH_BRIEF" \
        || die "could not append the progress note to task $ID's instructions"
      ;;
  esac
}

do_relaunch() {
  local exit_result state note_line spawn_rc spawn_err spawn_msg
  local -a spawn_args

  if [ -e "$STATE/$ID.backlog-close" ] || [ -L "$STATE/$ID.backlog-close" ]; then
    die "task $ID has pending cleanup; rerun teardown before relaunching it"
  fi
  require_state_verified_backend relaunch
  fm_control_backend_relaunch_supported "$BACKEND" \
    || die "task $ID runs on the $BACKEND backend, where a thread keeps its conversation and a new turn or provider change continues the same agent, so no fresh replacement can be launched into its endpoint; 'interrupt' ends its turn, and a fresh task needs a teardown and a new dispatch"
  resolve_relaunch_profile
  # An Orca Droid replacement's start is confirmed through Droid's own hooks,
  # even when reboot evidence proved the old endpoint gone. Keep the
  # replacement on Droid so its start can still be confirmed. Other Orca
  # tasks may swap harness through the backend's recovery-grade classifier.
  if [ "$BACKEND" = orca ] && [ "$HARNESS" = droid ] && [ "$TARGET_HARNESS" != droid ]; then
    die "task $ID runs on the $BACKEND backend, where only Droid's start and stop can be verified; relaunching onto '$TARGET_HARNESS' would stop the running agent for a replacement that cannot be confirmed"
  fi
  # Command Code is verified on tmux and herdr only; fm-spawn would refuse it
  # on any other backend only after the old agent stopped, so refuse here
  # while the running agent is untouched.
  if [ "$TARGET_HARNESS" = commandcode ] && [ "$BACKEND" != tmux ] && [ "$BACKEND" != herdr ]; then
    die "task $ID runs on the $BACKEND backend, where commandcode is verified on the tmux and herdr backends only; relaunching onto 'commandcode' would stop the running agent for a launch that must be refused"
  fi
  # agy's launch readiness is likewise verified on tmux and herdr only.
  if [ "$TARGET_HARNESS" = agy ] && [ "$BACKEND" != tmux ] && [ "$BACKEND" != herdr ]; then
    die "task $ID runs on the $BACKEND backend, where agy launch readiness is verified on the tmux and herdr backends only; relaunching onto 'agy' would stop the running agent for a launch that must be refused"
  fi

  case "$KIND" in
    ship|scout)
      RELAUNCH_BRIEF="$DATA/$ID/brief.md"
      [ -f "$RELAUNCH_BRIEF" ] \
        || die "task $ID has no instructions at $RELAUNCH_BRIEF; refusing to relaunch a worker with nothing to work from"
      [ "$NOTE_SET" = 1 ] && [ -n "$NOTE" ] \
        || die "relaunch of a $KIND task requires --note (or --note-file): the replacement worker inherits the local copy but none of the conversation, so it must be told what happened"
      ;;
    secondmate)
      # The charter in the secondmate's own home is its instruction source and
      # stays untouched.
      RELAUNCH_BRIEF=
      ;;
    *)
      die "task $ID records kind '$KIND', which has no defined relaunch shape"
      ;;
  esac

  if [ -n "$NOTE" ]; then
    note_line="note_file=$NOTE_FILE"
  else
    note_line="note=none"
  fi
  # The launch owner re-checks the backlog row before it creates anything, but
  # only after the old agent has stopped. Read the same admission rule here,
  # while the running agent is untouched, so a row that cannot take a
  # replacement refuses without leaving the task with no agent.
  if ! declare -F fm_backlog_relaunch_admission >/dev/null 2>&1; then
    # shellcheck source=bin/fm-tasks-axi-lib.sh
    . "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
    # shellcheck source=bin/fm-backlog-transition-lib.sh
    . "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
  fi
  fm_backlog_relaunch_admission "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}" "$DATA" "$KIND" "$ID" \
    || die "$FM_BACKLOG_TRANSITION_ERROR; refusing to relaunch, and the running agent was not touched"
  # Refuse a live pane whose readable cwd is not the recorded worktree, before
  # the old agent stops. Skip when the path is empty or unreadable: that is a
  # gone endpoint or a backend with no current-path helper, and absence proof
  # owns those. Herdr and Rex can still be told to return after stop.
  if [ "$BACKEND" != orca ] && [ "$KIND" != secondmate ]; then
    local seen seen_real wt_real
    seen=$(relaunch_endpoint_path || true)
    wt_real=$(cd "$WT" 2>/dev/null && pwd -P) || wt_real=$WT
    if [ "$BACKEND" != herdr ] && [ "$BACKEND" != rex ] && [ -n "$seen" ]; then
      seen_real=$(cd "$seen" 2>/dev/null && pwd -P) || seen_real=
      if [ -n "$seen_real" ] && [ "$seen_real" != "$wt_real" ]; then
        die "task $ID's endpoint is in '$seen', not its recorded worktree '$WT'; refusing to relaunch an agent outside the copy holding its work"
      fi
    fi
  fi
  relaunch_branch_check
  safe_checkpoint
  [ -z "$RELAUNCH_BRANCH_TO" ] || CHECKPOINT_LINES+=("branch_correction=$RELAUNCH_BRANCH_FROM->$RELAUNCH_BRANCH_TO")
  cp -p "$META" "$META_PRIOR" || die "could not preserve task $ID's durable record before relaunching"
  RELAUNCH_ACTIVE=1
  journal_write checkpoint "${CHECKPOINT_LINES[@]}" "$note_line"

  record_note
  journal_write noted "${CHECKPOINT_LINES[@]}" "$note_line"

  journal_write stopping "${CHECKPOINT_LINES[@]}" "$note_line"
  exit_result=$(do_exit)
  journal_write exited "${CHECKPOINT_LINES[@]}" "$note_line" "exit_result=$exit_result"

  # The launch owner (fm-spawn --relaunch) clears the previous incarnation's
  # per-task harness wiring before arming the new one, so nothing to do here.
  RELAUNCH_TX="${BASHPID:-$$}.$(date -u +%Y%m%dT%H%M%SZ).$RANDOM"
  journal_write launching "${CHECKPOINT_LINES[@]}" "$note_line" "relaunch_tx=$RELAUNCH_TX"
  relaunch_meta_lock \
    || die "could not lock task $ID's durable record before recording relaunch token $RELAUNCH_TX"
  cp -p "$META" "$META.tx" || die "could not stage relaunch token $RELAUNCH_TX for task $ID"
  {
    # The stopped agent's Droid delivery binding cannot describe its replacement.
    if [ -n "$RELAUNCH_BRANCH_TO" ]; then
      grep -v -e '^control_relaunch_tx=' -e '^branch=' -e '^orca_wake_incarnation=' -e '^orca_wake_process=' "$META" || true
      printf 'branch=%s\n' "$RELAUNCH_BRANCH_TO"
    else
      grep -v -e '^control_relaunch_tx=' -e '^orca_wake_incarnation=' -e '^orca_wake_process=' "$META" || true
    fi
    printf 'control_relaunch_tx=%s\n' "$RELAUNCH_TX"
  } > "$META.tx" || die "could not stage relaunch token $RELAUNCH_TX for task $ID"
  mv "$META.tx" "$META" || die "could not record relaunch token $RELAUNCH_TX on task $ID before spawn"
  relaunch_meta_unlock
  spawn_args=("$ID" --relaunch --harness "$TARGET_HARNESS")
  [ "$TARGET_MODEL" = default ] || spawn_args+=(--model "$TARGET_MODEL")
  [ "$TARGET_EFFORT" = default ] || spawn_args+=(--effort "$TARGET_EFFORT")
  [ -z "$TARGET_ACCOUNT" ] || spawn_args+=(--account "$TARGET_ACCOUNT")
  [ "$PROVIDER_FAILOVER" = 0 ] || spawn_args+=(--provider-failover)
  spawn_err=$(mktemp "${TMPDIR:-/tmp}/fm-control-spawn.XXXXXX") || die "could not record spawn output for task $ID"
  spawn_rc=0
  # A same-pin secondmate relaunch (restart, liveness) must not mint a
  # replacement window through --relaunch. Quota, provider failover, and an
  # operator replace name --harness, --model, or --provider-failover, and only
  # those pass the token spawn requires.
  if [ "$KIND" = secondmate ] && [ "$HARNESS_SET" = 0 ] && [ "$MODEL_SET" = 0 ] && [ "$PROVIDER_FAILOVER" = 0 ]; then
    "$SCRIPT_DIR/fm-spawn.sh" "${spawn_args[@]}" >/dev/null 2>"$spawn_err" || spawn_rc=$?
  else
    FM_CONTROL_RELAUNCH_TX="$RELAUNCH_TX" \
      "$SCRIPT_DIR/fm-spawn.sh" "${spawn_args[@]}" >/dev/null 2>"$spawn_err" || spawn_rc=$?
  fi
  if [ "$spawn_rc" -eq 0 ]; then
    cat "$spawn_err" >&2
    rm -f "$spawn_err"
    RELAUNCH_META_PUBLISHED=1
    # $T was resolved from the record before the launch. When the recorded
    # endpoint was gone, the launch owner created a fresh one and republished
    # the record pointing at it, so every postcondition below must be read from
    # the endpoint the task now HAS, not the one it had. Re-resolving through
    # the same shared validation is what makes that safe: a record that no
    # longer passes it refuses here rather than leaving this transaction
    # polling an address nothing owns.
    # stdout is dropped (it is only the resolved target), but the refusal on
    # stderr names the exact row that failed - and in this one branch the record
    # was just rewritten by the launch owner, so that row is the whole
    # diagnostic. Let it through rather than dying with nothing to act on.
    if fm_backend_validate_task_endpoint "$META" "$ID" >/dev/null \
       && [ -n "$FM_BACKEND_VALIDATED_TARGET" ]; then
      T=$FM_BACKEND_VALIDATED_TARGET
    else
      die "the replacement agent for $ID was launched, but task $ID's republished record no longer passes endpoint validation (the refusal above names the row), so this transaction cannot say which endpoint to confirm it on; reconcile $META before any further control action"
    fi
  else
    if relaunch_spawn_published; then
      RELAUNCH_META_PUBLISHED=1
    fi
    spawn_msg=$(tr '\n' ' ' < "$spawn_err")
    rm -f "$spawn_err"
    # The launch owner's typed refusal for a secondmate whose endpoint is gone
    # (fm-spawn.sh header: --relaunch). Nothing was created, the agent is
    # stopped, and the prior record stands, so hand the mate to its respawn
    # owner with the same status instead of an untyped failure.
    if [ "$spawn_rc" -eq 4 ] && [ "$KIND" = secondmate ] && [ "$RELAUNCH_META_PUBLISHED" = 0 ]; then
      journal_write "failed:$RELAUNCH_PHASE" "rollback=prior-record-kept-endpoint-gone" "relaunch_tx=$RELAUNCH_TX" || true
      if ! clear_owned_relaunch_tx; then
        echo "error: could not clear task $ID's relaunch token after a gone-endpoint handoff" >&2
      fi
      RELAUNCH_ACTIVE=0
      echo "error: secondmate $ID's agent is stopped and its endpoint is gone, so no replacement can be launched into it; its record is kept for the secondmate respawn path (bin/fm-spawn.sh $ID --secondmate)" >&2
      exit 4
    fi
    die "the replacement agent for $ID could not be launched on $TARGET_HARNESS${spawn_msg:+: $spawn_msg}"
  fi

  state=$(wait_agent_state "$LAUNCH_WAIT" alive) || {
    die "the replacement agent for $ID did not come up within ${LAUNCH_WAIT}s (endpoint reads '$state')"
  }
  RELAUNCH_AGENT_CONFIRMED=1

  journal_write complete "${CHECKPOINT_LINES[@]}" "$note_line" "exit_result=$exit_result"
  RELAUNCH_ACTIVE=0
  # A confirmed second-mate relaunch is what an open handoff relaunch request
  # asked for (bin/fm-handoff-relaunch.sh owns the request and its close). A
  # close that cannot be written is reported by that script and never fails a
  # relaunch that already succeeded.
  [ "$KIND" != secondmate ] \
    || FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-handoff-relaunch.sh" close "$ID" 'bin/fm-control.sh relaunch' \
    || true
  echo "relaunched $ID harness=$TARGET_HARNESS from=$PRIOR_RECORDED_HARNESS model=$TARGET_MODEL effort=$TARGET_EFFORT backend=$BACKEND endpoint=$T worktree=$WT"
}

# --- verbs ------------------------------------------------------------------

case "$VERB" in
  interrupt)
    state=$(agent_state)
    case "$state" in
      alive) ;;
      unverified)
        # No recovery-grade classifier on this backend. Interrupt is
        # non-destructive and its endpoint-existence postcondition is still
        # real, so it proceeds - the printed proof names exactly what was
        # verified rather than implying more.
        ;;
      dead|missing) die "no agent is running at task $ID's recorded endpoint (state: $state); there is nothing to interrupt" ;;
      *) die "task $ID's endpoint reads '$state' rather than a positively classified state; refusing to send a lifecycle key into an unattributed endpoint" ;;
    esac
    : > "$FM_COMPOSER_DIALOG_SINK" || true
    fm_backend_composer_state "$BACKEND" "$T" "$LABEL" >/dev/null 2>&1 || true
    load_usage_limit_dialog
    dialog=$USAGE_LIMIT_DIALOG
    if fm_wd_usage_limit_kind "$dialog"; then
      if [ "$dialog" = 'Grok weekly-limit choice' ] || [ "$PROVIDER_FAILOVER" = 1 ]; then
        die "task $ID is at a usage-limit screen; refusing to send a lifecycle key into it. Relaunch onto another runtime instead."
      fi
      die "task $ID is at a usage-limit screen; refusing to send a lifecycle key into it. Queue until reset."
    fi
    proof=$(do_interrupt)
    echo "interrupt-delivered $ID harness=$HARNESS backend=$BACKEND verified=$proof"
    ;;
  exit)
    # Recorded before the stop is attempted, so the watcher can never read
    # the stopped agent as a crash and relaunch it in between. A refused stop
    # leaves the agent running, so control_cleanup removes the marker on any
    # exit before the stop succeeded. A marker an earlier deliberate stop left
    # is not this attempt's to remove, so it stays as it was.
    if { [ "$KIND" = ship ] || [ "$KIND" = scout ]; } \
       && [ ! -e "$STATE/.crew-stopped-$ID" ] && [ ! -L "$STATE/.crew-stopped-$ID" ]; then
      CREW_STOP_MARKER_PENDING=$STATE/.crew-stopped-$ID
      printf '%s\texit\n' "$(date +%s)" > "$CREW_STOP_MARKER_PENDING" \
        || die "could not record task $ID's intentional stop at $STATE/.crew-stopped-$ID; refusing to stop an agent the watcher could then relaunch"
    fi
    result=$(do_exit)
    CREW_STOP_MARKER_PENDING=
    echo "$result $ID harness=$HARNESS backend=$BACKEND endpoint=$T worktree=$WT"
    ;;
  relaunch)
    do_relaunch
    ;;
esac
