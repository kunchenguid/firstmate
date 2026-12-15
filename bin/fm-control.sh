#!/usr/bin/env bash
# fm-control.sh - the CONTROL PLANE for a firstmate-owned agent: allowlisted
# lifecycle verbs addressed to an exact task id.
#
# Usage: fm-control.sh <task-id> interrupt
#        fm-control.sh <task-id> exit
#        fm-control.sh <task-id> stand-down
#        fm-control.sh <task-id> repair-worker-state
#        fm-control.sh <task-id> relaunch [--harness <name>] [--model <name>]
#                                         [--effort <level>] [--account <entry>]
#                                         (--note <text> | --note-file <path>)
#        --discard-composer (exit and relaunch) deletes text proven pending
#                           in the agent's composer before the exit command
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
#              state is never rewritten as proof of the action. Devin
#              cancellation invalidates it to unknown because its native hooks
#              emit no cancellation close; this is not a success claim.
#              abacusai emits no hook on an interrupt either, so after its
#              Escape the control plane reads the screen through the
#              version-pinned check in bin/fm-abacusai-lib.sh and closes the
#              record idle (source abacusai-screen) only when that reading
#              proves no turn is running on the recorded verified version;
#              otherwise it invalidates the record to unknown, as for Devin.
#              An adapter whose repeated interrupt key does something else on
#              an idle agent (Devin's revert picker) sends its later presses
#              only after the first press rendered a running turn, and
#              otherwise reports `cancel=not-running` having sent one press.
#   exit       Stop the agent, preserving its terminal endpoint, worktree, and
#              every uncommitted change. Interrupts first when the task reads
#              busy, then submits the harness's exit command. Postcondition:
#              the backend's recovery-grade classifier reports the agent gone.
#              Already-stopped is success (idempotent). An endpoint that reads
#              `missing` (or, on Rex, `unreadable`, which is how a stopped Rex
#              server reads without starting it) is put through the control
#              plane's per-backend absence
#              proof (fm_control_endpoint_absence_verdict) before anything is
#              claimed about it, because `missing` also covers an endpoint that
#              is merely unreachable from this seat. Herdr proves absence by
#              reading the session the record names; REX proves it because its
#              never-reused ids answer a structured not-found from the server
#              the record names.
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
#   stand-down Stop the agent for a deliberately held ship or scout task, then
#              atomically record that the task has no worker on purpose. The
#              record is published only after the recovery-grade classifier
#              proves the agent is gone, so a live worker never loses stale or
#              wedge detection. The record is cleared when `relaunch` starts a
#              replacement in the preserved
#              endpoint and worktree, and restored if that relaunch aborts
#              before the replacement is published. An interrupted transition
#              remains `standing-down`, which stays under ordinary supervision.
#              Refused while this task owns an in-flight no-mistakes run: that
#              run owns the branch and needs a worker at its gates, and
#              stand-down never cancels one for you. Refused too when that
#              question cannot be answered at all, naming the check that could
#              not answer, because the record it would publish suppresses
#              supervision. Refused as well while an unacknowledged steering
#              instruction is still waiting in the task's inbox, naming it: the
#              held task would have no worker to read it, so the worker handles
#              it or the operator withdraws it first. An agent that already
#              exited can be declared intentional only when the task's status
#              log already declares the hold (`paused:`/`captain-held:`), since
#              deadness alone is the ambiguity this record exists to resolve.
#   repair-worker-state
#              Reconcile a worker-state record against the endpoint's observed
#              reality, idempotently and without hand-editing. Reality wins,
#              and only toward supervision: an unprovable record, or a
#              declaration a live agent contradicts, is cleared and the
#              discrepancy is reported. A dead endpoint alone never declares
#              intent, so repair can never create a suppression.
#   relaunch   Transactionally replace the running agent with a new one, in the
#              SAME worktree - and the same endpoint whenever that endpoint
#              still exists - on the same or a newly chosen
#              harness/model/effort - so switching harness is one ordinary use
#              of this verb. When the recorded endpoint is instead proven gone -
#              a Herdr pane or workspace destroyed in churn, or a Rex block or
#              session gone with its server - the launch owner re-creates one in
#              that worktree, in the herdr session the record names (Rex: the
#              recorded session while it survives, otherwise the ordinary Rex
#              placement), and the task's record rebinds to it; that is how a task
#              whose terminal was destroyed is reclaimed by the home that owns
#              it, rather than being stranded with a parked approval nobody can
#              answer. Reclaim is HERDR- and REX-ONLY for the reason `exit` gives above:
#              a tmux `missing` cannot be proven absent from a task record, so
#              it refuses.
#              An explicit `default` model or effort clears that
#              axis for the replacement. With no explicit axis, a secondmate
#              re-resolves its durable config/secondmate-harness pin (harness
#              plus its optional model and effort tokens) exactly as any other
#              respawn does, while a ship or scout keeps the exact adapter
#              already recorded for it.
#              A prefixed raw-command basename cannot reconstruct its launch
#              command, so relaunch requires an explicit --harness for it.
#              A replacement Claude or Pi profile must also pass this home's
#              worker account pin (bin/fm-worker-account-lib.sh) here, so a pin
#              that no longer resolves or is signed out refuses before the old
#              agent stops. Under a declared config/claude-accounts or
#              config/codex-accounts list, a Claude or Codex ship or scout
#              keeps the account its record names, and
#              only an explicit --account <entry> moves it to another
#              declared one, checked here the same way.
#              A replacement omp secondmate likewise passes its per-secondmate
#              omp profile pin (bin/fm-omp-profile-lib.sh) before the old agent
#              stops.
#              The same pre-stop refusal applies to this home's worker tool
#              exclusions (bin/fm-exclude-tools-lib.sh): a malformed list, or a
#              replacement runtime that cannot hide the listed tools.
#              Refused on t3code before anything is stopped: a T3 thread
#              keeps its conversation, so a new turn or a provider change on
#              it continues the same agent rather than a fresh one
#              (fm_control_backend_relaunch_supported).
#              --note is required for a ship or scout, whose replacement
#              inherits the local copy but none of the conversation; a
#              secondmate reconciles its own home's records at startup, so its
#              standing charter is never rewritten.
#              Records a durable checkpoint and that note, exits the old agent,
#              then delegates the launch to its single owner,
#              bin/fm-spawn.sh --relaunch. A failure before publication keeps
#              the prior durable record in place and reports the concrete
#              state; it never leaves a half-transitioned task claiming to be
#              running.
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
#   - A backend that cannot deliver the harness's interrupt key is refused
#     (Orca's terminal API has no Escape).
#   - `exit` and `relaunch` require a backend with a recovery-grade agent-state
#     classifier (tmux, herdr, rex, or t3code), because without one the "the
#     agent stopped" postcondition cannot be proven. Relaunch also requires
#     replacement support, which t3code lacks. zellij, orca, cmux, paseo, and tern are
#     refused rather than reported as successful blind.
#     The worker-state verbs stand-down and repair-worker-state are supported
#     only on tmux.
#   - An ambiguous or unreadable endpoint state refuses; only a positively
#     classified state acts (a Rex `unreadable` first goes through the absence
#     proof `exit` describes, and refuses unless that proof settles it).
#   - A composer that visibly holds pending text refuses before an exit command
#     is typed, so existing text is preserved instead of being concatenated.
#     --discard-composer is the explicit way past that refusal, for text that is
#     not work (a session that died mid-typing, a leftover doorbell): it deletes
#     only text the composer read proves `pending`, with the adapter's verified
#     clear key (fm_control_composer_discard_key), names the discarded text on
#     stderr, and still requires the composer to read `empty` before typing.
#
# Environment knobs (all bounded waits, seconds):
#   FM_CONTROL_POLL              poll interval for postcondition waits (0.5)
#   FM_CONTROL_SETTLE_WAIT       adapter acknowledgement wait after interrupt (5)
#   FM_CONTROL_ARM_WAIT          wait for an armed interrupt's rendered proof
#                                after the press gap (1.5)
#   FM_CONTROL_EXIT_WAIT         alive->dead wait after the exit command (30)
#   FM_CONTROL_LAUNCH_WAIT       dead->alive wait after a relaunch (90)
#   FM_CONTROL_EXIT_RETRIES      Enter retries for the exit command (3)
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
# shellcheck source=bin/fm-worker-state-lib.sh
. "$SCRIPT_DIR/fm-worker-state-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-nm-run-lib.sh
. "$SCRIPT_DIR/fm-nm-run-lib.sh"
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$SCRIPT_DIR/fm-task-inbox-lib.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$SCRIPT_DIR/fm-control-lib.sh"
# shellcheck source=bin/fm-polytoken-lib.sh
. "$SCRIPT_DIR/fm-polytoken-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-worker-account-lib.sh
. "$SCRIPT_DIR/fm-worker-account-lib.sh"
# shellcheck source=bin/fm-omp-profile-lib.sh
. "$SCRIPT_DIR/fm-omp-profile-lib.sh"
# shellcheck source=bin/fm-exclude-tools-lib.sh
. "$SCRIPT_DIR/fm-exclude-tools-lib.sh"
# shellcheck source=bin/fm-abacusai-lib.sh
. "$SCRIPT_DIR/fm-abacusai-lib.sh"

POLL=${FM_CONTROL_POLL:-0.5}
SETTLE_WAIT=${FM_CONTROL_SETTLE_WAIT:-5}
ARM_WAIT=${FM_CONTROL_ARM_WAIT:-1.5}
EXIT_WAIT=${FM_CONTROL_EXIT_WAIT:-30}
LAUNCH_WAIT=${FM_CONTROL_LAUNCH_WAIT:-90}
EXIT_RETRIES=${FM_CONTROL_EXIT_RETRIES:-3}
# Bounded budget for the one read-only `axi status` question stand-down asks
# before it may declare a hold (bin/fm-nm-run-lib.sh owns the attribution).
NM_CONTROL_TIMEOUT=${FM_CONTROL_NM_TIMEOUT:-10}
case "$NM_CONTROL_TIMEOUT" in ''|*[!0-9]*) NM_CONTROL_TIMEOUT=10 ;; esac

die() {  # <message>
  echo "error: $1" >&2
  exit 1
}

CONTROL_LOCK=
CONTROL_LOCK_HELD=0
RELAUNCH_ACTIVE=0
RELAUNCH_PHASE=start

control_cleanup() {
  local status=$?
  if [ "$RELAUNCH_ACTIVE" = 1 ] \
     && declare -F relaunch_rollback >/dev/null 2>&1; then
    relaunch_rollback || true
  fi
  # Remove the dialog file while the lock is still held: once it is released,
  # the next lifecycle command for this task writes the same path.
  if [ -n "${FM_COMPOSER_DIALOG_SINK:-}" ]; then
    rm -f "$FM_COMPOSER_DIALOG_SINK"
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
DISCARD_COMPOSER=0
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
    --discard-composer) DISCARD_COMPOSER=1 ;;
    --note-file) control_want_value=note_file ;;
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
fi
[ "$ACCOUNT_SET" = 0 ] || [ -n "$NEW_ACCOUNT" ] || die "--account requires a non-empty value"
[ "$DISCARD_COMPOSER" = 0 ] || [ "$VERB" != interrupt ] \
  || die "--discard-composer applies to 'exit' and 'relaunch' only"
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
  || die "another lifecycle action is already running for task $ID"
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
# The recorded harness scopes the harness-only composer rules for every composer
# read this control action makes (fm_composer_kiro_scope in bin/fm-composer-lib.sh).
# shellcheck disable=SC2034
FM_COMPOSER_HARNESS=$HARNESS

fm_backend_validate "$BACKEND" || exit 1
if [ "$BACKEND" = t3code ]; then
  fm_backend_runtime_check t3code || exit 1
fi

# --- shared helpers ---------------------------------------------------------

agent_state() {
  fm_backend_agent_state "$BACKEND" "$T"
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
  die "task $ID runs on the $BACKEND backend, which has no recovery-grade agent-state classifier, so '$1' cannot prove the agent actually stopped; refusing rather than reporting an unproven transition as done"
}

require_worker_lifecycle_backend() {  # <verb>
  [ "$BACKEND" = tmux ] && return 0
  die "task $ID runs on the $BACKEND backend, where '$1' worker-lifecycle control is not supported; use the backend's authorised lifecycle path instead"
}

# refuse_blocking_prompt: the screen is a dialog a confirming Enter would
# answer. Name it and stop. Do not type Escape or an option: both dismiss
# or choose.
refuse_blocking_prompt() {  # <dialog-name>
  case "$1" in
    'Codex hook review picker'|'Codex hook browser')
      die "task $ID is blocked on a prompt: $1. Refusing further input. Resolve the dialog in Codex, then retry '$VERB'." ;;
    *) die "task $ID is blocked on a prompt: $1. Refusing to type Enter into it." ;;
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
  fm_control_backend_supports_key "$BACKEND" "$key" \
    || die "harness $HARNESS interrupts with $key, which the $BACKEND backend cannot deliver; refusing to send a different key"
  [ -z "$clear" ] || fm_control_backend_supports_key "$BACKEND" "$clear" \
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

# settle_abacusai_interrupt <gen> <seq> <prior-state>: after an abacusai
# interrupt, which fires no hook, settle the busy record from the screen. Only
# on the recorded verified version (abacusai_version= in the task record) is
# the reading trusted: the viewport is polled for up to SETTLE_WAIT until
# fm_abacusai_interrupt_screen_verdict reads idle, which closes the record
# idle. Any other outcome, or an unverified version, invalidates the record to
# unknown, except that a record already idle before the Escape (<prior-state>,
# closed by the agent's own Stop) is kept unless the screen shows a running
# turn or a prompt. The write carries --if-seq <seq>, so a hook that advanced
# the record after the Escape, even between this read and the write, keeps
# its newer event. When that newer event is busy and the screen had read idle,
# the close is retried once: the fresh seq is read first, the screen is read
# again against it, and idle is written with --if-seq <fresh seq> only when
# that second read is still idle, so a turn that started (a queued prompt's
# UserPromptSubmit, or a PostToolUse from work that kept running) keeps its
# busy record, and so does any event that lands after the fresh seq. A newer
# non-busy event always wins. Prints the outcome: idle, working,
# prompt, unknown, unverified-version, or superseded, with ` record=kept` when
# nothing was written for an already-idle record.
settle_abacusai_interrupt() {  # <gen> <seq> <prior-state>
  local gen=$1 seq=$2 prior=${3:-} version verdict=unknown elapsed=0 screen state=unknown rc=0 rec
  local -a if_seq=()
  # shellcheck source=bin/fm-composer-lib.sh
  declare -F fm_busy_lines_match >/dev/null 2>&1 || . "$SCRIPT_DIR/fm-composer-lib.sh"
  version=$(fm_meta_get "$META" abacusai_version)
  if [ "$version" != "$FM_ABACUSAI_SCREEN_VERSION" ]; then
    verdict=unverified-version
  else
    while :; do
      screen=$(fm_backend_visible_capture "$BACKEND" "$T" "$LABEL" 2>/dev/null) || screen=
      verdict=$(fm_abacusai_interrupt_screen_verdict "$screen")
      [ "$verdict" != idle ] || break
      awk -v e="$elapsed" -v t="$SETTLE_WAIT" 'BEGIN{exit !(e < t)}' || break
      sleep "$POLL"
      elapsed=$(awk -v e="$elapsed" -v p="$POLL" 'BEGIN{printf "%.3f", e + p}')
    done
  fi
  [ "$verdict" != idle ] || state=idle
  if [ "$prior" = idle ] && [ "$verdict" != working ] && [ "$verdict" != prompt ]; then
    printf '%s record=kept' "$verdict"
    return 0
  fi
  case "$seq" in ''|*[!0-9]*) ;; *) if_seq=(--if-seq "$seq") ;; esac
  "$SCRIPT_DIR/fm-busy-event.sh" apply "$STATE" "$ID" "$state" \
    --gen "$gen" --source abacusai-screen --event interrupt ${if_seq[@]+"${if_seq[@]}"} >/dev/null 2>&1 || rc=$?
  if [ "$rc" = 3 ] && [ "$state" = idle ]; then
    rec=$(fm_busy_record_read "$STATE" "$ID" 2>/dev/null) || rec=
    case "$rec" in
      'busy '*)
        screen=$(fm_backend_visible_capture "$BACKEND" "$T" "$LABEL" 2>/dev/null) || screen=
        if [ "$(fm_abacusai_interrupt_screen_verdict "$screen")" = idle ]; then
          rc=0
          "$SCRIPT_DIR/fm-busy-event.sh" apply "$STATE" "$ID" idle \
            --gen "$gen" --source abacusai-screen --event interrupt --if-seq "${rec##* }" >/dev/null 2>&1 || rc=$?
        fi
        ;;
    esac
  fi
  if [ "$rc" = 3 ]; then
    printf 'superseded'
    return 0
  fi
  printf '%s' "$verdict"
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
  local cancel devin_gen='' abacusai_gen='' abacusai_seq='' abacusai_prior='' rec port cred token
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
  # abacusai fires no hook for an interrupt (settle_abacusai_interrupt).
  if [ "$HARNESS" = abacusai ]; then
    abacusai_gen=$(fm_busy_current_gen "$STATE" "$ID" 2>/dev/null || true)
    rec=$(fm_busy_record_read "$STATE" "$ID" 2>/dev/null) || rec=
    abacusai_seq=${rec##* }
    abacusai_prior=${rec%% *}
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
    if [ "$HARNESS" = abacusai ] && [ -n "$abacusai_gen" ]; then
      cancel="$cancel screen=$(settle_abacusai_interrupt "$abacusai_gen" "$abacusai_seq" "$abacusai_prior")"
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
  if fm_control_backend_state_verified "$BACKEND"; then
    # An interrupt cancels a turn; it must never have stopped the agent. This
    # is the postcondition that separates a landed interrupt from an accident.
    after=$(agent_state)
    [ "$after" = alive ] \
      || die "task $ID's agent is '$after' after its interrupt key; an interrupt must leave the agent running"
    proof='agent-alive'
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
  if [ -f "$STATE/$ID.busy-gen" ]; then
    gen=$(fm_busy_current_gen "$STATE" "$ID" 2>/dev/null || true)
    if [ -n "$gen" ] \
      && "$SCRIPT_DIR/fm-busy-event.sh" retire "$STATE" "$ID" --gen "$gen" >/dev/null 2>&1; then
      clear_retired_meta_busy_gen "$gen" || true
    fi
  fi
}

# --discard-composer: delete text the composer read proved pending, one clear
# key per press until the composer reads empty. The text is captured and named
# on stderr before any key is sent, so the discard is on record; text that
# cannot be named is refused untouched. After each press the composer is
# polled for up to SETTLE_WAIT to redraw: `empty` succeeds, `pending` earns the
# next press once the settle runs out, and any other read refuses at once. A
# harness or backend with no verified clear, and a composer that stays
# non-empty, refuse with the agent left running.
DISCARD_PRESSES=${FM_CONTROL_DISCARD_PRESSES:-20}
discard_pending_composer() {
  local key cap held i=0 state elapsed
  key=$(fm_control_composer_discard_key "$HARNESS") \
    || die "task $ID's composer holds pending text, but no composer clear is verified for $HARNESS; refusing to discard it blind. Clear it by hand, then retry '$VERB'"
  fm_control_backend_supports_key "$BACKEND" "$key" \
    || die "task $ID's composer holds pending text, but the $BACKEND backend cannot deliver $key to clear it; clear it by hand, then retry '$VERB'"
  held=
  if fm_backend_source "$BACKEND" \
    && cap=$(fm_backend_capture "$BACKEND" "$T" "${FM_COMPOSER_CAPTURE_LINES:-20}" "$LABEL" 2>/dev/null); then
    held=$(fm_composer_extract_selected_content styled=0 "$cap" 2>/dev/null) || held=
  fi
  [ -n "$held" ] \
    || die "task $ID's composer holds pending text that could not be captured to name it; refusing to discard text off the record. Clear it by hand, then retry '$VERB'"
  echo "fm-control: discarding $ID's pending composer text: $held" >&2
  while [ "$i" -lt "$DISCARD_PRESSES" ]; do
    fm_backend_send_key "$BACKEND" "$T" "$key" "$LABEL" \
      || die "the composer clear key could not be sent to task $ID on $BACKEND"
    i=$((i + 1))
    elapsed=0
    while :; do
      state=$(fm_backend_composer_state "$BACKEND" "$T" "$LABEL" 2>/dev/null) || state=unknown
      case "$state" in
        empty) return 0 ;;
        pending) ;;
        *) die "task $ID's composer reads '$state' after $i press(es) of $key, so the clear cannot be proven; refusing to press again or type the exit command" ;;
      esac
      awk -v e="$elapsed" -v t="$SETTLE_WAIT" 'BEGIN{exit !(e < t)}' || break
      sleep "$POLL"
      elapsed=$(awk -v e="$elapsed" -v p="$POLL" 'BEGIN{printf "%.3f", e + p}')
    done
  done
  die "task $ID's composer still reads '$state' after $i presses of $key; refusing to type the exit command onto what remains"
}

# do_exit: stop the running agent, preserving endpoint and worktree. Prints
# `already-stopped`, `endpoint-gone`, or `stopped`.
do_exit() {
  local state cmd hazard verdict composer_state cancel absence interrupt_result=not-needed dialog
  require_state_verified_backend exit
  fm_control_backend_exit_supported "$BACKEND" \
    || die "task $ID runs on the $BACKEND backend, whose T3 Orchestrator V2 tools have no session stop, so 'exit' cannot stop its agent; 'interrupt' ends the running turn and teardown archives the thread"
  state=$(agent_state)
  case "$state" in
    dead)
      printf 'already-stopped'
      return 0
      ;;
    alive) ;;
    *)
      fm_control_absence_recheck_applies "$BACKEND" "$state" \
        || die "task $ID's endpoint reads '$state' rather than a positively classified state; refusing to send a lifecycle command into an unattributed endpoint"
      # `missing` on its own is not a finding about the endpoint: it conflates
      # "destroyed" with "unreachable from this seat". Route it through the
      # control plane's one absence proof - the same one the relaunch gate uses
      # - and report what that proof actually established, never more.
      absence=$(fm_control_endpoint_absence_verdict "$BACKEND" "$T" "$META")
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
  # The classify that filled the sink ran in a subshell, so read the file
  # rather than a function that subshell sourced.
  if [ -s "${FM_COMPOSER_DIALOG_SINK:-}" ]; then
    dialog=$(cat "$FM_COMPOSER_DIALOG_SINK")
    refuse_blocking_prompt "$dialog"
  fi
  case "$composer_state" in
    empty) ;;
    pending)
      [ "$DISCARD_COMPOSER" = 1 ] \
        || die "task $ID's composer visibly holds pending text; refusing to type the $cmd exit command because it would concatenate onto that text. Clear or submit the pending text, or pass --discard-composer to delete it, then retry '$VERB'"
      discard_pending_composer
      ;;
    *)
      die "task $ID's composer state is '$composer_state', not proven empty; refusing to type the $cmd exit command because it could concatenate onto existing text. Clear the composer, then retry '$VERB'"
      ;;
  esac
  # The submit verdict is NOT the postcondition here: a successful exit command
  # destroys the composer the verdict is read from, so a post-exit read can
  # legitimately report anything. Only a hard transport failure aborts; the
  # authoritative proof is the agent-state wait below. The retried Enter still
  # matters, because a slash command opens a completion popup on some TUIs that
  # swallows the first Enter. OpenCode 2 exits from an empty composer on a
  # single Ctrl-C (verified on 2.0.11, 2.0.21, and 2.0.22); typing /exit also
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
    # A submit can return before any read sees the picker: a native busy
    # verdict needs no composer read, and a cleared composer can be read
    # before the picker renders. Read the screen once more here.
    : > "$FM_COMPOSER_DIALOG_SINK" || true
    fm_backend_composer_state "$BACKEND" "$T" "$LABEL" >/dev/null 2>&1 || true
    if [ -s "$FM_COMPOSER_DIALOG_SINK" ]; then
      refuse_blocking_prompt "$(cat "$FM_COMPOSER_DIALOG_SINK")"
    fi
    die "exit-delivered $ID interrupt=$interrupt_result exit-command=delivered agent-state=$state exit=unconfirmed; the agent did not stop within ${EXIT_WAIT}s"
  }
  # The incarnation is over: retire its busy wiring so no stale record or
  # orphaned generation survives the agent that produced it.
  retire_busy_incarnation
  printf 'stopped'
}

# do_stand_down: turn a proven stopped agent into an explicit, intentional
# no-worker state. The transitional record is deliberately not a watcher
# exemption. That makes a crash or interruption between the requested stop and
# its proof visible instead of silently declaring a live or ambiguous task
# healthy.
#
# Three preconditions keep the declaration honest rather than inferred:
#   - No in-flight no-mistakes run may be attributed to this task. An active
#     run owns the branch and needs a worker to answer its gates, so a hold is
#     not the operator's to declare yet. Stand-down never cancels a run: the
#     operator finishes it or aborts it explicitly first.
#   - An agent that is ALREADY gone can be declared intentional only when the
#     task's own authoritative hold declaration says so (the status log's
#     paused/captain-held verb, the same declaration both supervisors already
#     honour, per bin/fm-classify-lib.sh). Deadness alone is exactly the
#     ambiguity this record exists to resolve, so it never proves intent, and
#     the hold is reversible by the ordinary next status append.
#   - No unacknowledged steering instruction may be waiting for this worker.
#     The held task would have no worker to read it, so a message nobody has
#     read yet must first be handled or explicitly withdrawn.
do_stand_down() {
  local lifecycle state result
  [ "$KIND" != secondmate ] \
    || die "task $ID is a secondmate home; stand-down is only for held ship or scout work because a stopped secondmate would leave its own fleet unsupervised"
  require_worker_lifecycle_backend stand-down
  require_state_verified_backend stand-down
  refuse_stand_down_during_active_run
  refuse_stand_down_with_pending_instruction
  lifecycle=$(fm_worker_state_status "$STATE" "$ID" "$T")
  case "$lifecycle" in
    invalid)
      die "task $ID has an invalid worker-state record; run 'fm-control $ID repair-worker-state' to reconcile it against the endpoint before declaring a hold"
      ;;
    stood-down)
      state=$(agent_state)
      case "$state" in
        dead) printf 'already-stood-down'; return 0 ;;
        alive) die "task $ID is recorded as stood down but its agent is alive; refusing to hide a live worker from wedge detection (repair it with 'fm-control $ID repair-worker-state')" ;;
        *) die "task $ID is recorded as stood down but its endpoint reads '$state'; inspect the endpoint before changing its worker state" ;;
      esac
      ;;
    active)
      state=$(agent_state)
      case "$state" in
        alive)
          fm_worker_state_write "$STATE" "$ID" "$T" standing-down \
            || die "could not record the stand-down transition for task $ID; its worker remains under ordinary supervision"
          ;;
        dead)
          task_is_declared_held \
            || die "task $ID's agent is already dead without a stand-down record; refusing to relabel a possible worker failure as intentional. Declare the hold first by appending a '$(fm_control_hold_verb): <reason>' line to $STATE/$ID.status, then re-run stand-down"
          ;;
        missing|ambiguous|unreadable|unverified|*)
          die "task $ID's endpoint reads '$state'; refusing to declare a worker-free hold without proof that the requested stop owns this state"
          ;;
      esac
      ;;
    standing-down)
      state=$(agent_state)
      case "$state" in
        dead) ;;
        alive)
          result=$(do_exit) || die "task $ID's stand-down retry exit failed; refusing to publish an intentional no-worker state"
          case "$result" in
            stopped|already-stopped) ;;
            *) die "task $ID's stand-down retry exit reported '$result'; refusing to publish an intentional no-worker state" ;;
          esac
          ;;
        *) die "task $ID's interrupted stand-down reads '$state'; it remains under ordinary supervision until the endpoint can be reconciled" ;;
      esac
      ;;
  esac
  if [ "$lifecycle" = active ] && [ "$state" = alive ]; then
    result=$(do_exit) || die "task $ID's stand-down exit failed; refusing to publish an intentional no-worker state"
    case "$result" in
      stopped|already-stopped) ;;
      *) die "task $ID's stand-down exit reported '$result'; refusing to publish an intentional no-worker state" ;;
    esac
  fi
  fm_worker_state_write "$STATE" "$ID" "$T" stood-down \
    || die "task $ID's agent is stopped but its intentional worker-state record could not be published; it remains under ordinary supervision"
  printf 'stood-down'
}

# The declared-hold verb an operator uses to make an ordinary prior exit
# intentional. Named from the classifier's own configurable vocabulary so the
# refusal message can never drift from the verb the check accepts.
fm_control_hold_verb() {
  printf '%s' "${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}"
}

# 0 when the task's authoritative current declaration is a deliberate hold.
task_is_declared_held() {
  status_is_paused_or_captain_held "$(last_status_line "$STATE/$ID.status")"
}

# Refuse a stand-down while this task owns an in-flight no-mistakes run. The
# run owns the branch and expects a worker at its gates, and stand-down must
# never cancel one on the operator's behalf.
#
# THE GOVERNING RULE HERE: IF IT CANNOT BE PROVEN SAFE, IT IS REFUSED, AND THE
# REFUSAL NAMES WHAT COULD NOT BE PROVEN. The record a stand-down publishes
# removes the task from the watcher's stale and wedge detection, so only a
# proven "no run is active here" may proceed. An absent or unreadable worktree,
# an unreadable branch-scoped status, and a live run the head rule could not
# place all refuse. When the branch-scoped status names another branch's
# active run, quiet also needs the repo-wide listing to show this branch's row
# or to complete below its limit; otherwise the listing cannot weaken a
# readable quiet branch result.
# fm_nm_branch_run_verdict carries the query half of the same rule and names
# the one condition that could not prove the branch quiet.
#
# Every kind stand-down accepts is checked the same way, ship and scout alike:
# a scout checked out on a branch can own a run exactly like a ship can, and an
# unchecked hold there would take that run out of supervision.
refuse_stand_down_during_active_run() {
  local branch
  [ -n "$WT" ] \
    || die "task $ID records no worktree, so whether it owns an active no-mistakes run cannot be checked; refusing to declare a hold that would take a possibly-live run out of supervision"
  [ -d "$WT" ] \
    || die "task $ID's worktree $WT is absent or unreadable, so whether it owns an active no-mistakes run cannot be checked; restore the preserved copy before declaring a hold"
  git -C "$WT" rev-parse --git-dir >/dev/null 2>&1 \
    || die "task $ID's worktree $WT is not a readable git worktree, so whether it owns an active no-mistakes run cannot be checked; repair it before declaring a hold"
  branch=$(git -C "$WT" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
  # A worktree with no branch owns no run: a run is keyed by branch, so there
  # is nothing for one to hold. That is the scout's ordinary scratch copy, and
  # equally a ship between spawn and its worker's first `git checkout -b`,
  # which is exactly when an early hold is most likely to be needed.
  [ -n "$branch" ] || return 0
  fm_nm_branch_run_verdict "$WT" "$branch" "$NM_CONTROL_TIMEOUT"
  case "$FM_NM_BRANCH_RUN_VERDICT" in
    active)
      die "task $ID owns an active no-mistakes run (${FM_NM_BRANCH_RUN_ID:-unknown}) that still needs a worker at its gates; finish it, or abort it explicitly with 'no-mistakes axi abort --run ${FM_NM_BRANCH_RUN_ID:-<id>}', before standing the worker down"
      ;;
    quiet) return 0 ;;
    unknown)
      die "task $ID cannot be stood down because ${FM_NM_BRANCH_RUN_REASON:-the branch-run verdict could not prove it quiet}; refusing to hide a possibly-live run from supervision. Re-run that check yourself, or finish or abort the run, and try again"
      ;;
    *) die "task $ID's branch-run verdict was invalid; refusing to hide a possibly-live run from supervision" ;;
  esac
}

# Refuse a stand-down while a durable steering instruction is still waiting for
# this task's worker, under the same governing rule: a message nobody has
# acknowledged is work a held worker cannot read, and `fm-send` refuses to add
# another while the endpoint remains deliberately worker-free.
# The instruction is either handled by the worker or explicitly withdrawn by
# the operator - the same acknowledgement move the worker itself makes - and
# neither is something stand-down may decide on the task's behalf.
refuse_stand_down_with_pending_instruction() {
  local pending
  pending=$(fm_task_inbox_oldest_unhandled "$STATE" "$ID" 2>/dev/null) || return 0
  [ -n "$pending" ] || return 0
  die "task $ID has an unacknowledged instruction waiting at $pending; let the worker handle it, or withdraw it explicitly with 'mv $pending $(fm_task_inbox_handled_dir "$STATE" "$ID")/', before standing the worker down"
}

# do_repair_worker_state: the one supported reconciliation of a worker-state
# record, so an operator never has to hand-remove one. A valid declaration is
# retained only for a proven dead endpoint. An unprovable record, a live agent,
# or an endpoint that cannot be proved dead clears toward ordinary supervision.
do_repair_worker_state() {
  local state outcome
  require_worker_lifecycle_backend repair-worker-state
  state=$(agent_state 2>/dev/null || true)
  [ -n "$state" ] || state=unreadable
  outcome=$(fm_worker_state_repair "$STATE" "$ID" "$T" "$state") \
    || die "task $ID's worker-state record could not be removed; check the permissions on $(fm_worker_state_path "$STATE" "$ID")"
  case "$outcome" in
    cleared-live-worker)
      echo "warning: task $ID declared no worker but its endpoint has a live agent; the declaration was cleared and the task is back under ordinary supervision" >&2
      ;;
    cleared-invalid)
      echo "warning: task $ID had a worker-state record that no longer describes this task and endpoint; it was cleared and the task is back under ordinary supervision" >&2
      ;;
    cleared-unproven-endpoint)
      echo "warning: task $ID declared no worker but its endpoint could not be proven dead; the declaration was cleared and the task is back under ordinary supervision" >&2
      ;;
  esac
  printf '%s agent-state=%s' "$outcome" "$state"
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
      elif [ "$RELAUNCH_META_PUBLISHED" = 1 ] \
         || { [ -n "$RELAUNCH_TX" ] \
              && [ "$(fm_meta_get "$META" control_relaunch_tx)" = "$RELAUNCH_TX" ]; }; then
        # The launch owner published the new incarnation's record. Leaving it
        # in place is the honest state: the task is now recorded on the new
        # harness with no agent confirmed, which is exactly what recovery
        # reconciles. Rewriting it back to the old harness would be a second,
        # worse inaccuracy.
        journal_write "failed:$RELAUNCH_PHASE" "rollback=none-new-record-kept" || true
        echo "error: $ID was relaunched on $TARGET_HARNESS but no running agent could be confirmed; its work is preserved at $WT" >&2
      else
        journal_write "failed:$RELAUNCH_PHASE" "rollback=prior-record-kept" || true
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
  fm_control_harness_supports_kind "$TARGET_HARNESS" "$KIND" \
    || die "'$TARGET_HARNESS' is not verified to run a $KIND task, so relaunching $ID onto it would stop the running agent for a launch that must be refused; choose an adapter verified for this kind"
  # A model or effort chosen for the previous harness does not transfer to a
  # different one, so an explicit harness change resets both axes unless the
  # caller names them too.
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
  elif [ "$TARGET_HARNESS" = "$PRIOR_HARNESS" ]; then
    TARGET_EFFORT=$PRIOR_EFFORT
  else
    TARGET_EFFORT=default
  fi
  if [ "$TARGET_EFFORT" = ultra ]; then
    "$SCRIPT_DIR/fm-harness.sh" validate-native-effort "$TARGET_HARNESS" "$TARGET_MODEL" "$TARGET_EFFORT" || return 1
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
  # The launch owner applies this home's worker account pin too, but only after
  # the old agent has been stopped, so a pin that no longer resolves or is
  # signed out must refuse here, while nothing has changed yet.
  # Under a declared Claude or Codex account list, the replacement stays on
  # the account the task records unless --account explicitly moves it.
  local account_model=$TARGET_MODEL account_mate=
  [ "$account_model" != default ] || account_model=
  [ "$KIND" != secondmate ] || account_mate=$ID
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
        printf '%s\n' "$NOTE"
      } >> "$RELAUNCH_BRIEF" \
        || die "could not append the progress note to task $ID's instructions"
      ;;
  esac
}

do_relaunch() {
  local exit_result state note_line worker_state
  local -a spawn_args

  require_state_verified_backend relaunch
  fm_control_backend_relaunch_supported "$BACKEND" \
    || die "task $ID runs on the $BACKEND backend, where a thread keeps its conversation and a new turn or provider change continues the same agent, so no fresh replacement can be launched into its endpoint; 'interrupt' ends its turn, and a fresh task needs a teardown and a new dispatch"
  resolve_relaunch_profile

  worker_state=$(fm_worker_state_status "$STATE" "$ID" "$T")
  [ "$worker_state" != invalid ] \
    || die "task $ID has an invalid worker-state record; refusing to relaunch until it is reconciled with 'fm-control $ID repair-worker-state'"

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
  safe_checkpoint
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
  spawn_args=("$ID" --relaunch --harness "$TARGET_HARNESS")
  [ "$TARGET_MODEL" = default ] || spawn_args+=(--model "$TARGET_MODEL")
  [ "$TARGET_EFFORT" = default ] || spawn_args+=(--effort "$TARGET_EFFORT")
  [ -z "$TARGET_ACCOUNT" ] || spawn_args+=(--account "$TARGET_ACCOUNT")
  if FM_CONTROL_RELAUNCH_TX="$RELAUNCH_TX" \
      "$SCRIPT_DIR/fm-spawn.sh" "${spawn_args[@]}" >/dev/null; then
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
    [ "$(fm_meta_get "$META" control_relaunch_tx)" != "$RELAUNCH_TX" ] \
      || RELAUNCH_META_PUBLISHED=1
    die "the replacement agent for $ID could not be launched on $TARGET_HARNESS"
  fi

  state=$(wait_agent_state "$LAUNCH_WAIT" alive) || {
    die "the replacement agent for $ID did not come up within ${LAUNCH_WAIT}s (endpoint reads '$state')"
  }
  RELAUNCH_AGENT_CONFIRMED=1

  journal_write complete "${CHECKPOINT_LINES[@]}" "$note_line" "exit_result=$exit_result"
  RELAUNCH_ACTIVE=0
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
    proof=$(do_interrupt)
    echo "interrupt-delivered $ID harness=$HARNESS backend=$BACKEND verified=$proof"
    ;;
  exit)
    result=$(do_exit)
    echo "$result $ID harness=$HARNESS backend=$BACKEND endpoint=$T worktree=$WT"
    ;;
  stand-down)
    result=$(do_stand_down)
    echo "$result $ID harness=$HARNESS backend=$BACKEND endpoint=$T worktree=$WT"
    ;;
  repair-worker-state)
    result=$(do_repair_worker_state)
    echo "$result $ID harness=$HARNESS backend=$BACKEND endpoint=$T worktree=$WT"
    ;;
  relaunch)
    do_relaunch
    ;;
esac
