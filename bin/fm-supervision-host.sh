#!/usr/bin/env bash
# fm-supervision-host.sh - the supervision host: watcher-cycle ownership plus a
# headless engine session that runs the supervision branch's contract beside a
# non-Pi primary (docs/supervision-host.md owns the design).
#
# Usage:
#   fm-supervision-host.sh park [--restart]
#
# A primary's arm owner runs this in place of bin/fm-watch-arm.sh when the home
# runs the host (by default on Claude, by config/supervision-host elsewhere,
# never with config/supervision-host-off; docs/configuration.md "Supervision
# host"): the Claude Stop auto-arm
# (bin/fm-claude-stop-autoarm.sh), the Cursor stop-hook park
# (bin/fm-turnend-guard-cursor.sh), the OpenCode TUI plugin
# (.opencode/plugins/fm-primary-watch-arm.js), the omp watch extension
# (.omp/extensions/fm-primary-omp-watch.ts), Grok's model-owned background arm
# (docs/supervision-protocols/grok.md), Codex's opt-in native Stop park
# (bin/fm-codex-stop-park.sh), and Codex's foreground checkpoint
# (bin/fm-watch-checkpoint.sh). To that owner it IS an arm: it prints the
# arm's own lines and exits only when main is needed, and stays parked across
# every close it handled itself. Each owner passes its harness as
# FM_SUPERVISION_HOST_PRIMARY, which the engine carries as the primary pin.
#
# OUTPUT, the contract every owner reads. The first cycle's status line
# ("watcher: started ..." or "watcher: attached ...") is printed as soon as the
# arm prints it, so an owner that waits for arm readiness sees it at once;
# everything else is printed in one write when the host exits: the close as
# the arm printed it (without that status line), then any "supervision-host:"
# lines. A "supervision-host:" line is a wake in its own right (the park
# boundary prints nothing else); "supervision-host stood down: ..." means this
# session or generation no longer owns supervision and the owner stands down
# silently; an exit status above 128, or no output at all, means the host
# itself died and the owner retries it. Any other close is judged exactly as
# the arm's. --restart starts the first cycle with fm-watch-arm.sh --restart,
# and an FM_WATCH_PREDECESSOR_ARM_PID the owner passes reaches that first
# cycle only, for owners that start their own successor after every close
# (OpenCode, omp).
#
# THE LOOP. It owns watcher cycles through bin/fm-watch-arm.sh. The posture is
# the away-posture record state/.afk-contract, read at every close and again
# when a turn starts: only an away record is away, and no record or quiet
# mode's record (fm_afk_contract_away_present, bin/fm-afk-contract.sh AWAY OR
# QUIET) is a present captain. On each actionable close:
#   - attended (no away record): the close reaches main exactly as the arm printed
#     it, as without the host, unless the supervision session may take it: the
#     home names a usable engine, its turns have every tool they need, this
#     primary has a verified dialog mirror (bin/fm-host-mirror.sh verified;
#     fm_supervision_host_attended_ready owns the list), the main session's
#     lock holder can be identified, the session is not cooling down after
#     engine errors, and the Pi branch's offer rule
#     (bin/fm-branch-dispatch.mjs offer) says the branch may take this close,
#     so main-only classes (check triggers, decision-owned triggers, a scan
#     that is unsafe or holds nothing for the branch) stay main's. That
#     pass-through starts the successor watcher cycle and leaves it running
#     before the close is printed, so supervision continues when the session
#     drops the handoff. It confirms no handling handoff and republishes the
#     recovery marker as downtime, even over handling an earlier engine turn
#     left, so the re-arm owner delivers the close to main; a failed publish
#     prints a watcher FAILED line instead of the close. The host records that successor's arm before relinquishing it
#     (detach_successor owns the persistence check and failure path). The
#     session's next park without --restart requests a take-over of its cycle
#     rather than an ordinary attach; bin/fm-watch-arm.sh's --take-over header owns the
#     conditions under which that restores a single owner and the fallback;
#   - away (an away record exists): every close goes to the engine.
# Every turn that starts attended meets that rule again at its start, so a
# close accepted away whose turn starts attended (the captain returned in
# between) or an attended close whose task turned main-only while the
# successor started reaches main exactly as the arm printed it, and that
# successor cycle stays running.
# A close the engine takes is handled in one order: it starts and verifies the
# successor watcher cycle and confirms the handling handoff (the order
# docs/watcher-continuity.md owns), computes the rows the branch may claim in
# the turn's posture with the dispatch owner, publishes that grant
# (bin/fm-wake-grant.sh), runs one bounded headless engine turn
# (bin/fm-supervision-engine-lib.sh) with the generated branch prompt
# (bin/fm-branch-prompt.sh), the dialog-mirror feed (bin/fm-host-mirror.sh)
# at the head of an attended wake and the away tail instead when away,
# releases the branch's leases and grant, and counts the wake handled only
# when that turn exited cleanly, recorded a durable report
# (bin/fm-branch-report.sh), and left none of its granted rows in the wake
# queue. Before parking after a handled turn, it settles the successor handoff;
# docs/watcher-continuity.md "Durable queue and turn-end backstop" owns how
# that transition makes rows still queued for main recoverable. A handled wake
# with only routine outcomes never wakes main, and neither does any handled
# wake while away: captain outcomes wait in
# the outcome store for the return drain's BRANCH OUTCOMES section. A handled
# attended wake that recorded a captain outcome exits with one "supervision-host: branch-outcome:"
# line naming its store rows, without the close it handled; main drains, where
# the BRANCH OUTCOMES section (bin/fm-wake-drain.sh) presents every
# unprocessed captain outcome until main acknowledges it. Otherwise the host
# parks on the successor.
# Every other outcome exits with the close's own reason line plus one
# "supervision-host:" line saying why main has this wake, after stopping the
# successor cycle so main's next turn end starts from the same state as
# without the host. Whenever the captain returned during an away engine turn
# that recorded visible outcomes, handled or not, the return brief was rendered
# before they existed, so the host exits with the close, one "supervision-host:"
# line naming them, and one line per visible outcome, for main to relay. The
# default host injects nothing and has no delivery path of its own; the owner's
# existing wake path delivers it, unless ACKNOWLEDGED HAND-BACK below adds
# retries through its detached owner. The default fallback is
# always to exit with the close's own reason line. That handoff is only a
# prompt: each non-silent outcome recorded after the return is already a
# durable queued wake
# (bin/fm-branch-report.sh), so it still reaches main when the host dies at the
# turn's end or its owner drops the handoff, as a superseded Cursor park does.
#
# ACKNOWLEDGED HAND-BACK (Claude only, config/supervision-handoff-ack).
# With that opt-in, every main hand-back first queues a token-bound check and
# verifies a detached bin/fm-supervision-handoff.sh owner. That owner keeps
# replacing closed arms until main acknowledges the check, and leaves its
# verified arm for the next park to take over. Its header owns retry delivery
# and limits. Without the flag all hand-back paths below are unchanged.
#
# MID-TURN SWEEP (Claude only, config/supervision-midturn-sweep). With that
# opt-in and without the acknowledged hand-back, a main-only pass-through,
# before the engine turn or after handle_wake finds the close main-only, leaves
# the same detached owner in --sweep mode in place of its one-shot
# successor: it replaces each closed cycle while main's turn lasts, queues and
# delivers nothing of its own, and the next park takes it over as above.
# Without the flag the pass-through is unchanged.
#
# PROMPT REFRESH (config/supervision-host-prompt-refresh). With that opt-in, a
# changed branch prompt opens a new engine conversation; see choose_conversation.
# Without the flag a resumed conversation keeps the prompt it was opened on.
#
# THE LATCH. An opted-in host persists engine health across short-lived
# parks; docs/supervision-host.md "The broken-session latch" owns the policy.
#
# THE PARK BOUNDARY. Claude drops the exit 2 of a Stop hook it terminated at
# the hook's configured timeout (docs/verification/supervision.md), Cursor's
# stop hook carries the same tracked 28800-second registration, and a host
# that handles its own wakes is not shortened by them, so the host ends its
# own park before that timeout: after FM_SUPERVISION_HOST_PARK_SECONDS (default
# 27000, under the tracked 28800-second registration) it stops this home's
# watcher and exits with one "supervision-host: cycle boundary" line, which the
# owner delivers as an ordinary wake; main drains, acknowledges, and ends its
# turn, and that turn end starts the next park. The verified Codex asynchronous owner sets
# FM_CODEX_MODEL_FREE_PARK=1: its boundary resets the quiet timer while keeping
# the watcher and recovery generation alive, with no output to the model.
# All other owners keep the bounded lifecycle. The boundary is checked on
# every loop pass, however many closes are already waiting, and an away close
# whose engine turn could still be running at the turn limit (the turn bound
# plus the engine grace), judged when the close arrives and again just before
# the turn starts, is not handled: the host exits through the same boundary
# with that close printed ahead of the line. The turn limit is the boundary
# itself unless the owner sets FM_SUPERVISION_HOST_PARK_LIMIT later: Codex's
# checkpoint, whose bound is the park itself rather than a harness timeout,
# lets a turn that starts before the boundary finish after it.
#
# OWNERSHIP. Before activation, every successor cycle, and every engine turn
# the host proves this session still holds the fleet lock
# (bin/fm-session-lock-lib.sh) and, when launched by the auto-arm, that the
# auto-arm generation it serves (FM_SUPERVISION_HOST_AUTOARM_GEN owned by
# FM_SUPERVISION_HOST_OWNER_PID) is still current; otherwise it stands down
# with a "supervision-host:" line and leaves the decision to its owner; a
# host that stands down before activation leaves the owner's host record,
# processes, arms, and leases alone. The engine runs with
# FM_SUPERVISION_ACTOR=branch, the session-lock holder as FM_LEASE_HOLDER_PID,
# the primary's harness pin, and this turn's report id, so every guarded
# script applies the same partition, leases, and away relocation it applies to
# the Pi branch. At activation the host stops anything a crashed predecessor
# left running (recorded with identities, never by name), including the
# engine descendants its turn recorded, removes that turn's files, and
# releases the branch actor's leases; it releases them again after every
# engine turn. It also reads the record of a successor a pass-through left for
# main: while that arm still runs under its recorded identity, the first cycle
# without --restart requests a take-over rather than an ordinary attach.
# Activation removes the
# record only once that identity is no longer alive, so a later host retries a
# take-over that left it running.
#
# STATE (all under state/, owned here): .supervision-host (this host's pid and
# the processes it runs), .supervision-host-engine (the engine conversation:
# engine, model, session id, main-session key, turn count, running cost, and
# the prompt digest under prompt refresh),
# .supervision-host-turn and .supervision-host-receipts (the current turn's
# report scope and the reports it recorded), .supervision-host-prompt and
# .supervision-host-wake (the prompt and wake text of the current turn),
# .supervision-host-mirror (the dialog-mirror feed while an attended wake is
# rendered), .supervision-host-left (the pid and identity of the successor arm a
# pass-through or the acknowledged hand-back owner left running for main, until
# that arm is gone),
# .supervision-host-health (the latch: errors, cooldown, and probe time, keyed
# to the main session, engine, and model), and .supervision-host.log (a bounded
# ledger of where every close went, with each engine turn's usage and
# outcome).
#
# Tunables (environment): FM_SUPERVISION_HOST_PARK_SECONDS (27000; a positive
# integer below the 28800-second registration, any other value is the default),
# FM_SUPERVISION_HOST_PARK_LIMIT (the park boundary; a later value below the
# registration lets turns run past the boundary up to it, any other value is
# the boundary), FM_SUPERVISION_HOST_TURN_TIMEOUT (1200), FM_SUPERVISION_HOST_ROTATE_TURNS (20:
# a new engine conversation after this many turns; every main session start
# also opens a new one), FM_SUPERVISION_HOST_READY_TIMEOUT (25: how long a
# successor cycle may take to verify), FM_SUPERVISION_HOST_POLL (1).
# Park duration uses Bash's process-relative SECONDS counter (including Bash
# 3.2), while durable timestamps still use epoch time. This is not a portable
# monotonic-clock guarantee. Arm exit probes wait 0.5 seconds at a time
# (probe_interval: no child process on Bash 4.1 and later, a child sleep on
# Bash 3.2) within the unchanged POLL-cadence maintenance and boundary checks;
# close observation and a shell-only caught signal may wait that interval plus
# work/scheduling time. A stop still exits 128 plus the signal number, after the
# same bounded cleanup.
# FM_TEST_SUPERVISION_HOST_CLOCK names a file holding the park's elapsed
# seconds, which the park and turn boundary checks read in place of SECONDS
# only when FM_TEST_SEAM=1; tests/lib.sh arms the marker for isolated suites.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-supervision-engine-lib.sh
. "$SCRIPT_DIR/fm-supervision-engine-lib.sh"
# shellcheck source=bin/fm-afk-contract.sh
. "$SCRIPT_DIR/fm-afk-contract.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-supervisor-target-lib.sh
. "$SCRIPT_DIR/fm-supervisor-target-lib.sh"
# shellcheck source=bin/fm-warm-compact-lib.sh
. "$SCRIPT_DIR/fm-warm-compact-lib.sh"

FIRST_ARM_RESTART=0
case "${1:-}" in
  park)
    case "$#:${2:-}" in
      1:) ;;
      2:--restart) FIRST_ARM_RESTART=1 ;;
      *) echo "usage: fm-supervision-host.sh park [--restart]" >&2; exit 2 ;;
    esac
    ;;
  -h|--help) sed -n '2,/^set -u/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) echo "usage: fm-supervision-host.sh park [--restart]" >&2; exit 2 ;;
esac

numeric_or() {  # <value> <default>
  case "$1" in ''|0*|*[!0-9]*) printf '%s\n' "$2" ;; *) printf '%s\n' "$1" ;; esac
}

GRACE=${FM_GUARD_GRACE:-$(fm_poll_derived_grace)}
ENGINE_GRACE=$(numeric_or "${FM_SUPERVISION_ENGINE_GRACE:-}" 30)
PARK_SECONDS=$(numeric_or "${FM_SUPERVISION_HOST_PARK_SECONDS:-}" 27000)
[ "$PARK_SECONDS" -lt 28800 ] 2>/dev/null || PARK_SECONDS=27000
PARK_LIMIT=$(numeric_or "${FM_SUPERVISION_HOST_PARK_LIMIT:-}" "$PARK_SECONDS")
{ [ "$PARK_LIMIT" -lt 28800 ] && [ "$PARK_LIMIT" -ge "$PARK_SECONDS" ]; } 2>/dev/null || PARK_LIMIT=$PARK_SECONDS
TURN_TIMEOUT=$(numeric_or "${FM_SUPERVISION_HOST_TURN_TIMEOUT:-}" 1200)
ROTATE_TURNS=$(numeric_or "${FM_SUPERVISION_HOST_ROTATE_TURNS:-}" 20)
READY_TIMEOUT=$(numeric_or "${FM_SUPERVISION_HOST_READY_TIMEOUT:-}" 25)
POLL=$(numeric_or "${FM_SUPERVISION_HOST_POLL:-}" 1)
WARM_COMPACT_TICK=$(numeric_or "${FM_WARM_COMPACT_TICK:-}" 60)
COOLDOWN=$FM_SUPERVISION_HOST_COOLDOWN
COOLDOWN_MAX=3600
AUTOARM_GEN=${FM_SUPERVISION_HOST_AUTOARM_GEN:-}
AUTOARM_OWNER=${FM_SUPERVISION_HOST_OWNER_PID:-}
PRIMARY=${FM_SUPERVISION_HOST_PRIMARY:-}
[ -n "$PRIMARY" ] || PRIMARY=$(fm_supervision_host_primary)
# The owner's predecessor arm belongs to the first cycle only.
OWNER_PREDECESSOR=${FM_WATCH_PREDECESSOR_ARM_PID:-}
case "$OWNER_PREDECESSOR" in *[!0-9]*) OWNER_PREDECESSOR= ;; esac
unset FM_WATCH_PREDECESSOR_ARM_PID FM_SUPERVISION_ACTOR FM_BRANCH_REPORT_TURN
# The agy rewaker's verified lock owner and its fd-8 delegate secret reach this
# host only, never the arms, handoff owner, or engine session it starts.
fm_session_lock_agy_delegate_adopt
export -n FM_AGY_SESSION_OWNER_PID FM_AGY_SESSION_OWNER_IDENTITY 2>/dev/null || true

HOST_RECORD="$STATE/.supervision-host"
ENGINE_RECORD="$STATE/.supervision-host-engine"
TURN_FILE="$STATE/.supervision-host-turn"
RECEIPTS="$STATE/.supervision-host-receipts"
PROMPT_FILE="$STATE/.supervision-host-prompt"
PROMPT_DIGEST=
WAKE_FILE="$STATE/.supervision-host-wake"
HOST_LOG="$STATE/.supervision-host.log"
ENGINE_PID_FILE="$STATE/.supervision-host.engine-pid"
HEALTH_FILE="$STATE/.supervision-host-health"
MIRROR_FEED="$STATE/.supervision-host-mirror"
LEFT_RECORD="$STATE/.supervision-host-left"

HOST_PID=$$
HOST_STARTED_SECONDS=$SECONDS
HOST_STARTED=$(date +%s)
GEN="host-$HOST_PID-$HOST_STARTED"
TURN_SEQ=0
LAST_TURN=
TURN_POSTURE=
ENGINE_ERROR=0
HEALTH_NOTE=
GRANT_ACTIVE=0
ARM_PID=
ARM_OUT=
ARM_TEXT=
CLOSED_ARM_PID=
HANDLE_WHY=
HANDLE_RC=0
ENGINE_SUBSHELL=
SUCCESSOR_PID=
SUCCESSOR_OUT=
SUCCESSOR_WATCHER=
SUCCESSOR_GENERATION=
ENGINE_RUNNING=0
# The successor arm a predecessor's pass-through left for main, which the
# first cycle takes over.
LEFT_ARM=
# The running turn's result and diagnostics files, removed by the cleanup when
# the host is stopped mid-turn.
TURN_RESULT=
TURN_ERRORS=
# The first cycle's status line, printed as soon as the arm prints it
# (header, OUTPUT) and left out of that cycle's close.
READY_PENDING=1
READY_LINE=

log_line() {  # <text>
  local tmp
  printf '%s\t%s\n' "$(date +%s)" "$1" >> "$HOST_LOG" 2>/dev/null || return 0
  if [ "$(wc -l < "$HOST_LOG" 2>/dev/null | tr -d ' ')" -gt 600 ] 2>/dev/null; then
    tmp=$(mktemp "$HOST_LOG.tmp.XXXXXX" 2>/dev/null) || return 0
    tail -n 400 "$HOST_LOG" > "$tmp" 2>/dev/null && mv -f "$tmp" "$HOST_LOG" 2>/dev/null
    rm -f "$tmp" 2>/dev/null || true
  fi
}

identity_of() {  # <pid>
  _fm_engine_identity "$1" || true
}

# Record one process this host runs, so a successor host can stop exactly it.
record_process() {  # <role> <pid>
  printf '%s\t%s\t%s\n' "$1" "$2" "$(identity_of "$2")" >> "$HOST_RECORD" 2>/dev/null || true
}

# Re-record a process under its current identity. Safe only for this host's
# own unreaped child, whose pid cannot be recycled: its first identity may have
# been read between its fork and its exec. Returns 0 when the record now
# matches the identity just read, 1 when it could not be read or rewritten.
refresh_process() {  # <pid>
  local pid=$1 identity tmp rc=1
  [ -n "$pid" ] && [ -f "$HOST_RECORD" ] || return 1
  identity=$(identity_of "$pid")
  [ -n "$identity" ] || return 1
  awk -F '\t' -v pid="$pid" -v id="$identity" '$2 == pid && $3 != id { found = 1 } END { exit !found }' "$HOST_RECORD" 2>/dev/null
  case $? in 0) ;; 1) return 0 ;; *) return 1 ;; esac
  tmp=$(mktemp "$HOST_RECORD.tmp.XXXXXX" 2>/dev/null) || return 1
  awk -F '\t' -v OFS='\t' -v pid="$pid" -v id="$identity" '$2 == pid { $3 = id } { print }' "$HOST_RECORD" > "$tmp" 2>/dev/null \
    && mv -f "$tmp" "$HOST_RECORD" 2>/dev/null && rc=0
  rm -f "$tmp" 2>/dev/null || true
  return "$rc"
}

forget_process() {  # <pid>
  local tmp
  [ -f "$HOST_RECORD" ] || return 0
  tmp=$(mktemp "$HOST_RECORD.tmp.XXXXXX" 2>/dev/null) || return 0
  awk -F '\t' -v pid="$1" '$2 != pid' "$HOST_RECORD" > "$tmp" 2>/dev/null && mv -f "$tmp" "$HOST_RECORD" 2>/dev/null
  rm -f "$tmp" 2>/dev/null || true
}

# Stop a recorded process only while it still answers to its recorded
# identity: TERM, then KILL once <seconds> pass.
stop_recorded() {  # <pid> <identity> <seconds>
  local pid=$1 identity=$2 limit=$(( ${3:-10} * 10 )) i
  fm_pid_alive "$pid" || return 0
  [ -n "$identity" ] && [ "$(identity_of "$pid")" = "$identity" ] || return 0
  kill -TERM "$pid" 2>/dev/null || return 0
  i=0
  while [ "$i" -lt "$limit" ] && fm_pid_alive "$pid"; do
    sleep 0.1
    i=$((i + 1))
  done
  if fm_pid_alive "$pid" && [ "$(identity_of "$pid")" = "$identity" ]; then
    kill -KILL "$pid" 2>/dev/null || true
  fi
}

branch_env() {  # <command...>: run with the branch actor identity
  FM_SUPERVISION_ACTOR=branch "$@"
}

release_branch_leases() {
  branch_env "$SCRIPT_DIR/fm-lease.sh" release-actor --actor branch >/dev/null 2>&1 || true
}

# Stop whatever a predecessor host left running, then take the record. The
# auto-arm admits one generation at a time, so a predecessor still alive here
# was superseded (its owner died or went stale) or crashed mid-cleanup.
activate() {
  local role pid identity
  mkdir -p "$STATE" || return 1
  if [ -f "$HOST_RECORD" ]; then
    # The predecessor host first, with room for its own cleanup (which stops
    # its engine and arms), before anything it left is stopped individually.
    while IFS="$(printf '\t')" read -r role pid identity; do
      [ "$role" = host ] || continue
      [ "$pid" != "$HOST_PID" ] || continue
      stop_recorded "$pid" "$identity" $((ENGINE_GRACE + 20))
    done < "$HOST_RECORD"
  fi
  if [ -f "$STATE/.supervision-handoff-owner" ]; then
    IFS="$(printf '\t')" read -r pid identity < "$STATE/.supervision-handoff-owner" || return 1
    stop_recorded "$pid" "$identity" 10
    fm_pid_alive "$pid" && [ "$(identity_of "$pid")" = "$identity" ] && return 1
  fi
  if [ -f "$ENGINE_PID_FILE" ]; then
    IFS="$(printf '\t')" read -r pid identity < "$ENGINE_PID_FILE" || true
    stop_recorded "${pid:-}" "${identity:-}" $((ENGINE_GRACE + 5))
    rm -f "$ENGINE_PID_FILE"
  fi
  if [ -f "$HOST_RECORD" ]; then
    while IFS="$(printf '\t')" read -r role pid identity; do
      [ "$role" = arm ] && stop_recorded "$pid" "$identity" 10
    done < "$HOST_RECORD"
  fi
  # A predecessor killed outright ran no cleanup: reap the engine descendants
  # its turn recorded, then drop that turn's files.
  local ledger
  for ledger in "$STATE"/.supervision-host-descendants.*; do
    case "$ledger" in *.pids|*.next) continue ;; esac
    [ -f "$ledger" ] && _fm_engine_reap "$ledger"
  done
  rm -f "$STATE"/.supervision-host-arm.* "$STATE"/.supervision-host-warm.* "$STATE"/.supervision-host-descendants.* "$STATE"/.supervision-host-result.* \
    "$STATE"/.supervision-host-errors.* "$STATE"/.supervision-host-readback.* "$TURN_FILE" "$MIRROR_FEED" 2>/dev/null || true
  # The successor a pass-through left for main: the first cycle takes it over
  # while it still answers to its recorded identity, and its record goes only
  # once it does not.
  if [ -f "$LEFT_RECORD" ]; then
    pid='' identity=''
    IFS="$(printf '\t')" read -r pid identity < "$LEFT_RECORD" || true
    if fm_pid_alive "$pid" && [ -n "$identity" ] && [ "$(identity_of "$pid")" = "$identity" ]; then
      LEFT_ARM=$pid
    else
      rm -f "$LEFT_RECORD"
    fi
  fi
  printf 'host\t%s\t%s\n' "$HOST_PID" "$(identity_of "$HOST_PID")" > "$HOST_RECORD" || return 1
  release_branch_leases
}

# Stop a running engine turn: TERM the bounded process, whose watchdog passes
# it on and KILLs after its grace, then let the turn's own poller reap the
# engine's descendants before giving up on it.
stop_engine_turn() {
  local pid='' identity='' i limit
  [ -f "$ENGINE_PID_FILE" ] && IFS="$(printf '\t')" read -r pid identity < "$ENGINE_PID_FILE"
  if [ -n "$pid" ] && fm_pid_alive "$pid" && [ "$(identity_of "$pid")" = "$identity" ]; then
    kill -TERM "$pid" 2>/dev/null || true
  fi
  limit=$(( (ENGINE_GRACE + 10) * 10 ))
  i=0
  while [ -n "$ENGINE_SUBSHELL" ] && fm_pid_alive "$ENGINE_SUBSHELL" && [ "$i" -lt "$limit" ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -z "$ENGINE_SUBSHELL" ] || kill -KILL "$ENGINE_SUBSHELL" 2>/dev/null || true
}

# shellcheck disable=SC2329 # Invoked by the EXIT trap.
cleanup() {
  local rc=$? f
  trap - EXIT HUP TERM INT
  # A signal can land inside the handled-turn settle, which holds the queue and
  # marker locks; the grant release below needs the queue lock, so drop any of
  # them this process still owns first (fm_lock_release ignores foreign owners).
  fm_lock_release "$STATE/.watcher-down.lock" 2>/dev/null || true
  fm_lock_release "$FM_WAKE_QUEUE_LOCK" 2>/dev/null || true
  if [ "$ENGINE_RUNNING" -eq 1 ]; then
    stop_engine_turn
  fi
  retire_arm "$SUCCESSOR_PID" "$SUCCESSOR_OUT"
  retire_arm "$ARM_PID" "$ARM_OUT"
  if [ "$GRANT_ACTIVE" -eq 1 ]; then
    "$SCRIPT_DIR/fm-wake-grant.sh" release "$GEN" --cleanup >/dev/null 2>&1 || true
    "$SCRIPT_DIR/fm-wake-grant.sh" deactivate "$HOST_PID" "$GEN" --cleanup >/dev/null 2>&1 || true
  fi
  release_branch_leases
  rm -f "$TURN_FILE" "$ENGINE_PID_FILE" 2>/dev/null || true
  for f in "$TURN_RESULT" "$TURN_ERRORS"; do
    case "$f" in "$STATE"/.supervision-host-*) rm -f "$f" 2>/dev/null || true ;; esac
  done
  if [ -f "$HOST_RECORD" ] && [ "$(awk -F '\t' '$1 == "host" { print $2; exit }' "$HOST_RECORD" 2>/dev/null)" = "$HOST_PID" ]; then
    rm -f "$HOST_RECORD" 2>/dev/null || true
  fi
  exit "$rc"
}
# Stop one arm this host started (its TERM handler stops the watcher it owns)
# and drop its output file.
retire_arm() {  # <pid> <output-file>
  local pid=${1:-} out=${2:-} i
  if [ -n "$pid" ] && fm_pid_alive "$pid"; then
    kill -TERM "$pid" 2>/dev/null || true
    i=0
    while [ "$i" -lt 100 ] && fm_pid_alive "$pid"; do
      sleep 0.1
      i=$((i + 1))
    done
    fm_pid_alive "$pid" && kill -KILL "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null || true
  fi
  [ -z "$pid" ] || forget_process "$pid"
  [ -z "$out" ] || rm -f "$out" 2>/dev/null || true
}

host_still_owner() {
  fm_session_lock_owned_by_self "$STATE" || return 1
  [ -n "$AUTOARM_GEN" ] || return 0
  fm_autoarm_ledger_read "$STATE" || return 1
  [ "$FM_AUTOARM_GEN" = "$AUTOARM_GEN" ] && [ "$FM_AUTOARM_OWNER" = "$AUTOARM_OWNER" ] \
    && [ "$FM_AUTOARM_OUTCOME" = arming ]
}

start_arm() {  # <predecessor-arm-pid or empty> [--restart]; sets the started pid/output
  local predecessor=$1 out pid
  shift
  out=$(mktemp "$STATE/.supervision-host-arm.XXXXXX") || return 1
  # An arm left for main outlives this host, and Claude tears the hook's
  # process group down after the exit-2 rewake, so it gets a group of its own
  # (the shape start_handling_successor in bin/fm-claude-stop-autoarm.sh uses).
  [ "${ARM_OWN_GROUP:-0}" -ne 1 ] || set -m 2>/dev/null || true
  if [ -n "$predecessor" ]; then
    FM_WATCH_PREDECESSOR_ARM_PID=$predecessor FM_GUARD_GRACE="$GRACE" "$SCRIPT_DIR/fm-watch-arm.sh" "$@" >"$out" 2>&1 </dev/null &
  else
    FM_GUARD_GRACE="$GRACE" "$SCRIPT_DIR/fm-watch-arm.sh" "$@" >"$out" 2>&1 </dev/null &
  fi
  pid=$!
  [ "${ARM_OWN_GROUP:-0}" -ne 1 ] || set +m 2>/dev/null || true
  record_process arm "$pid"
  STARTED_ARM_PID=$pid
  STARTED_ARM_OUT=$out
}

park_elapsed() {  # Sets PARK_ELAPSED without a production clock/helper fork.
  if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_TEST_SUPERVISION_HOST_CLOCK:-}" ]; then
    PARK_ELAPSED=$(numeric_or "$(cat "$FM_TEST_SUPERVISION_HOST_CLOCK" 2>/dev/null)" 0)
    return
  fi
  PARK_ELAPSED=$((SECONDS - HOST_STARTED_SECONDS))
}

boundary_reached() {
  park_elapsed
  # The verified Codex async owner has no short hook deadline. Its quiet
  # checkpoint keeps the same watcher alive; stopping it would create a real
  # downtime generation and force an otherwise empty model turn.
  if [ "$PRIMARY" = codex ] && [ "${FM_CODEX_MODEL_FREE_PARK:-0}" = 1 ] \
    && [ "$PARK_ELAPSED" -ge "$PARK_SECONDS" ]; then
    log_line "quiet-boundary\tafter ${PARK_ELAPSED}s; watcher retained"
    HOST_STARTED_SECONDS=$SECONDS
    PARK_ELAPSED=0
    WARM_COMPACT_LAST_TICK=-1
    return 1
  fi
  [ "$PARK_ELAPSED" -ge "$PARK_SECONDS" ]
}

# True when an engine turn started now could still be running at the turn
# limit (the boundary unless the owner set a later one).
turn_crosses_boundary() {
  if [ "$PRIMARY" = codex ] && [ "${FM_CODEX_MODEL_FREE_PARK:-0}" = 1 ]; then return 1; fi
  park_elapsed
  [ $((PARK_ELAPSED + TURN_TIMEOUT + ENGINE_GRACE)) -ge "$PARK_LIMIT" ]
}

# End the park at the boundary: stop the current and successor arms and this
# home's watcher, print any close already read so main drains it, then the
# boundary line.
boundary_exit() {
  park_elapsed
  log_line "boundary	after ${PARK_ELAPSED}s"
  acknowledged_handback 'supervision-host: cycle boundary - the host ended its park at its bound; drain, acknowledge, and end the turn'
  retire_arm "$ARM_PID" "$ARM_OUT"
  retire_arm "$SUCCESSOR_PID" "$SUCCESSOR_OUT"
  ARM_PID=
  ARM_OUT=
  SUCCESSOR_PID=
  SUCCESSOR_OUT=
  "$SCRIPT_DIR/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
  emit 'supervision-host: cycle boundary - the host ended its park at its bound; drain, acknowledge, and end the turn, and the next park starts on its own'
  exit 0
}

# Print the first cycle's status line once the arm has written it in full.
stream_ready_line() {
  local complete line
  complete=$(wc -l < "$ARM_OUT" 2>/dev/null | tr -d ' ')
  case "$complete" in ''|0|*[!0-9]*) return 0 ;; esac
  line=$(head -n "$complete" "$ARM_OUT" 2>/dev/null | grep -E -m 1 '^watcher: (started|attached) ' || true)
  [ -n "$line" ] || return 0
  printf '%s\n' "$line"
  READY_LINE=$line
  READY_PENDING=0
}

# Warm-cache compaction (bin/fm-warm-compact-lib.sh owns the gate and the
# guards). The park is the primary's idle episode: the owner starts the host at
# the primary's turn end and the host exits when main is needed. The engine
# conversation's episode is the time since its last handled turn. Each is
# compacted at most once per episode, and neither result reaches the close.
WARM_COMPACT_LAST_TICK=-1
WARM_COMPACT_PRIMARY_DONE=0
WARM_COMPACT_VERDICT=

warm_compact_tick() {
  local backend target verdict ended compacted
  [ -f "$CONFIG/warm-compact" ] || return 0
  park_elapsed
  if [ "$WARM_COMPACT_LAST_TICK" -ge 0 ] && [ $((PARK_ELAPSED - WARM_COMPACT_LAST_TICK)) -lt "$WARM_COMPACT_TICK" ]; then
    return 0
  fi
  WARM_COMPACT_LAST_TICK=$PARK_ELAPSED
  turn_crosses_boundary && return 0
  if [ "$PRIMARY" = claude ] && [ "$WARM_COMPACT_PRIMARY_DONE" -eq 0 ] && [ -n "${FM_WARM_COMPACT_TRANSCRIPT:-}" ] \
    && target=$(discover_supervisor_target) && backend=$(discover_supervisor_backend); then
    verdict=$(fm_warm_compact_primary "$CONFIG" "$backend" "$target" "$PARK_ELAPSED" "$FM_WARM_COMPACT_TRANSCRIPT" 0)
    case "$verdict" in sent | failed) WARM_COMPACT_PRIMARY_DONE=1; log_line "warm-compact	primary	$verdict" ;; esac
  fi
  if fm_supervision_host_config "$CONFIG" "$PRIMARY" && [ -n "$FM_SUPERVISION_ENGINE" ] && engine_record_resumable; then
    ended=$(numeric_or "$(sed -n 's/^ended=//p' "$ENGINE_RECORD" 2>/dev/null | head -n 1)" 0)
    [ "$ended" -gt 0 ] || return 0
    compacted=0
    [ "$(sed -n 's/^compacted=//p' "$ENGINE_RECORD" 2>/dev/null | head -n 1)" != "$ended" ] || compacted=1
    run_warm_compact_engine $(($(date +%s) - ended)) "$RECORD_SESSION" "$compacted"
    case "$WARM_COMPACT_VERDICT" in
      compacted | failed)
        mark_engine_compacted "$ended"
        log_line "warm-compact	engine	$WARM_COMPACT_VERDICT"
        ;;
    esac
  fi
}

# Run the engine compaction as a bounded background turn the cleanup can stop,
# and abandon it the moment the arm closes or the park boundary arrives, so a
# real wake never waits behind it. Sets WARM_COMPACT_VERDICT, empty when abandoned.
run_warm_compact_engine() {  # <idle-seconds> <session> <compacted 0|1>
  local verdict_file abandoned=0
  WARM_COMPACT_VERDICT=
  verdict_file=$(mktemp "$STATE/.supervision-host-warm.verdict.XXXXXX") || return 0
  ENGINE_RUNNING=1
  (
    export FM_HOME STATE
    [ -z "${FM_STATE_OVERRIDE:-}" ] || export FM_STATE_OVERRIDE
    [ -z "${FM_CONFIG_OVERRIDE:-}" ] || export FM_CONFIG_OVERRIDE
    fm_warm_compact_engine "$CONFIG" "$1" "$2" "$FM_SUPERVISION_ENGINE" "$FM_SUPERVISION_ENGINE_MODEL" \
      "$PROMPT_FILE" "$3" "$ENGINE_PID_FILE" > "$verdict_file"
  ) &
  ENGINE_SUBSHELL=$!
  while fm_pid_alive "$ENGINE_SUBSHELL"; do
    if ! fm_pid_alive "$ARM_PID" || boundary_reached; then
      abandoned=1
      stop_engine_turn
      break
    fi
    sleep 0.5
  done
  wait "$ENGINE_SUBSHELL" 2>/dev/null || true
  ENGINE_SUBSHELL=
  ENGINE_RUNNING=0
  rm -f "$ENGINE_PID_FILE"
  [ "$abandoned" -eq 1 ] || WARM_COMPACT_VERDICT=$(cat "$verdict_file" 2>/dev/null || true)
  rm -f "$verdict_file"
}

mark_engine_compacted() {  # <ended>
  local tmp
  tmp=$(mktemp "$ENGINE_RECORD.tmp.XXXXXX") || return 0
  if { grep -v '^compacted=' "$ENGINE_RECORD"; printf 'compacted=%s\n' "$1"; } > "$tmp" 2>/dev/null; then
    mv -f "$tmp" "$ENGINE_RECORD" || rm -f "$tmp"
  else
    rm -f "$tmp"
  fi
}

# Half-second waits for the arm-exit probe. On Bash 4.1 and later a read with a
# fractional timeout waits on a FIFO that nothing writes, opened read-write so
# the open never blocks and the read never sees end of file, and starts no
# process. Bash 3.2 has only whole-second read timeouts and keeps the child
# sleep, as does any read that returns before its timeout, so the probe never
# spins.
# Bash aborts in a later command substitution when a trap exits from inside a
# timed read, which cuts the cleanup short, so a stop caught there waits for
# the read to return.
PROBE_FD=
PROBE_OPENED=0
PROBE_READING=0
STOP_RC=
probe_interval() {
  local rc
  if [ "$PROBE_OPENED" -eq 0 ]; then
    PROBE_OPENED=1
    open_probe_fd
  fi
  if [ -n "$PROBE_FD" ]; then
    PROBE_READING=1
    read -r -t 0.5 -u "$PROBE_FD" _ 2>/dev/null
    rc=$?
    PROBE_READING=0
    [ -z "$STOP_RC" ] || exit "$STOP_RC"
    [ "$rc" -le 128 ] || return 0
  fi
  sleep 0.5
}

# shellcheck disable=SC2329 # Invoked by the HUP, TERM, and INT traps.
stop_on_signal() {  # <exit-code>
  STOP_RC=$1
  [ "$PROBE_READING" -eq 1 ] || exit "$STOP_RC"
}

open_probe_fd() {
  local dir
  [ "${BASH_VERSINFO[0]}" -gt 4 ] || { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -ge 1 ]; } || return 0
  dir=$(mktemp -d "${TMPDIR:-/tmp}/fm-supervision-host-probe.XXXXXX" 2>/dev/null) || return 0
  if mkfifo "$dir/probe" 2>/dev/null; then
    { exec {PROBE_FD}<>"$dir/probe"; } 2>/dev/null || PROBE_FD=
  fi
  rm -f "$dir/probe" 2>/dev/null
  rmdir "$dir" 2>/dev/null || true
}

# Wait for the current arm to close. Returns 0 with ARM_TEXT set,
# or 1 when the park boundary arrives first.
await_close() {
  local i settled=0
  while fm_pid_alive "$ARM_PID"; do
    # The arm's identity changes only when it execs, and its first output comes
    # after its last exec (a failed exec prints and exits), so the first refresh
    # that succeeds once output exists is the last one that could change the
    # record.
    if [ "$settled" -eq 0 ]; then
      if [ -s "$ARM_OUT" ]; then
        refresh_process "$ARM_PID" && settled=1
      else
        refresh_process "$ARM_PID"
      fi
    fi
    [ "$READY_PENDING" -eq 0 ] || stream_ready_line
    boundary_reached && return 1
    warm_compact_tick
    # Probe the arm's exit twice a second between POLL-cadence checks, without
    # changing the outer readiness or boundary cadence.
    i=$((POLL * 2))
    while [ "$i" -gt 0 ] && fm_pid_alive "$ARM_PID"; do
      probe_interval
      i=$((i - 1))
    done
  done
  wait "$ARM_PID" 2>/dev/null || true
  ARM_TEXT=$(cat "$ARM_OUT" 2>/dev/null || true)
  if [ -n "$READY_LINE" ]; then
    # Already printed: drop its first occurrence from this first close.
    ARM_TEXT=$(printf '%s\n' "$ARM_TEXT" | awk -v line="$READY_LINE" '!dropped && $0 == line { dropped = 1; next } { print }')
    READY_LINE=
  fi
  READY_PENDING=0
  forget_process "$ARM_PID"
  rm -f "$ARM_OUT" 2>/dev/null || true
  CLOSED_ARM_PID=$ARM_PID
  ARM_PID=
  ARM_OUT=
  return 0
}

# Print the close read so far, then the given lines, in one write (header,
# OUTPUT), so an owner reading a stream sees the whole exit at once.
emit() {  # [line...]
  local text=$ARM_TEXT line
  for line in "$@"; do
    [ -n "$line" ] || continue
    text=${text:+$text$'\n'}$line
  done
  [ -z "$text" ] || printf '%s\n' "$text"
}

# Stop the successor cycle: the state main's own turn end starts from without
# the host.
retire_successor() {
  [ -n "$SUCCESSOR_PID" ] || return 0
  retire_arm "$SUCCESSOR_PID" "$SUCCESSOR_OUT"
  SUCCESSOR_PID=
  SUCCESSOR_OUT=
  "$SCRIPT_DIR/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
}

# Hand the close to main: stop the successor cycle, print the close, why, and
# any further "supervision-host:" lines, and exit.
exit_to_main() {  # <why> [further lines]
  acknowledged_handback "supervision-host: $1" "${2:-}"
  local lines=${2:-} rc=0
  retire_successor
  if [ -n "$SUCCESSOR_GENERATION" ] \
    && ! fm_recovery_marker_publish "$STATE/.watcher-down" downtime >/dev/null 2>&1; then
    log_line "to-main	downtime-unrestored	$1"
    lines=${lines:+$lines$'\n'}"supervision-host: watcher downtime could not be restored for the main hand-back"
    rc=1
  fi
  log_line "to-main	$1"
  emit "supervision-host: $1" "$lines"
  exit "$rc"
}

# The opt-in path never changes the default hand-back paths. It must verify
# protection before emitting the close, not assume a detached process started.
acknowledged_handback() {  # [extra output lines]; returns only when disabled
  [ "$PRIMARY" = claude ] && [ -e "$CONFIG/supervision-handoff-ack" ] || return 1
  host_still_owner || stand_down "this session no longer owns supervision"
  local predecessor=${SUCCESSOR_PID:-${ARM_PID:-${CLOSED_ARM_PID:-$HOST_PID}}} tmp
  retire_arm "$ARM_PID" "$ARM_OUT"
  ARM_PID=''
  ARM_OUT=''
  retire_successor
  tmp=$(mktemp "$STATE/.supervision-handoff-pending.XXXXXX") || exit 1
  printf '%s\n' "$GEN" > "$tmp" && mv -f "$tmp" "$STATE/.supervision-handoff-pending" || exit 1
  if ! fm_wake_append check "supervision-handoff:$GEN" \
    "check: supervision-handoff - the host handed supervision to main; drain, handle, and acknowledge this hand-back" \
    || ! fm_recovery_marker_publish "$STATE/.watcher-down" downtime >/dev/null; then
    emit "$@" 'supervision-host: the acknowledged hand-back could not be recorded'
    exit 1
  fi
  start_detached_owner "$GEN" "$predecessor" "handoff	$GEN" \
    'supervision-host: the acknowledged hand-back successor could not be verified' "$@"
}

# The opt-in mid-turn sweep (config/supervision-midturn-sweep): a main-only
# pass-through leaves a detached owner that keeps replacing the closed one-shot
# successor until the next park takes it over, so check sweeps keep running
# while main's turn lasts. It queues nothing and delivers nothing. Before the
# engine turn it publishes downtime as leave_successor_for_main does; after a
# confirmed handling handoff it hands the downtime back as already announced.
# Returns only when disabled.
midturn_sweep() {  # <publish|handback>
  [ "$PRIMARY" = claude ] && [ -e "$CONFIG/supervision-midturn-sweep" ] || return 1
  host_still_owner || stand_down "this session no longer owns supervision"
  local predecessor=${SUCCESSOR_PID:-${ARM_PID:-${CLOSED_ARM_PID:-$HOST_PID}}}
  retire_arm "$ARM_PID" "$ARM_OUT"
  ARM_PID=''
  ARM_OUT=''
  retire_successor
  if [ "$1" = handback ]; then
    [ -z "$SUCCESSOR_GENERATION" ] || fm_recovery_marker_handback "$STATE/.watcher-down" >/dev/null 2>&1
  else
    fm_recovery_marker_publish "$STATE/.watcher-down" downtime >/dev/null 2>&1
  fi || {
    log_line "pass-through	downtime-unrestored	$(printf '%s\n' "$REASON" | head -n 1)"
    printf 'watcher: FAILED - the main-only hand-back could not restore watcher downtime\n'
    exit 1
  }
  start_detached_owner --sweep "$predecessor" "pass-through	midturn-sweep" \
    'supervision-host: the mid-turn sweep successor could not be verified'
}

# Start bin/fm-supervision-handoff.sh and verify its watcher before emitting
# the close; exits either way.
start_detached_owner() {  # <token|--sweep> <predecessor> <log line> <failure line> [extra output lines]
  local arg=$1 predecessor=$2 logged=$3 failed=$4 pid out deadline
  shift 4
  out=$(mktemp "$STATE/.supervision-handoff-start.XXXXXX") || exit 1
  set -m
  FM_SUPERVISION_HOST_READY_TIMEOUT="$READY_TIMEOUT" \
    nohup "$SCRIPT_DIR/fm-supervision-handoff.sh" "$arg" "$predecessor" > "$out" 2>&1 </dev/null &
  pid=$!
  set +m
  record_process handoff "$pid"
  deadline=$((SECONDS + READY_TIMEOUT))
  while fm_pid_alive "$pid" && [ "$SECONDS" -lt "$deadline" ]; do
    if grep -Eq '^watcher: (started|attached) pid=[0-9]+' "$out" \
      && fm_watcher_healthy "$STATE" "$SCRIPT_DIR/fm-watch.sh" "$GRACE" "$FM_HOME"; then
      disown "$pid" 2>/dev/null || true
      forget_process "$pid"
      rm -f "$out"
      log_line "$logged"
      emit "$@"
      exit 0
    fi
    sleep 0.2
  done
  kill -TERM "$pid" 2>/dev/null || true
  rm -f "$out"
  emit "$@" "$failed"
  exit 1
}

# The outcome store (bin/fm-branch-outcome.sh) owns and validates these rows.
# True when the captain returned during this close's engine turn and that turn
# recorded visible outcomes; sets RETURNED_ROWS and RETURNED_SEQS. A lookup
# failure is distinct from a valid turn with no visible outcomes.
TURN_RECEIPT_SEQS=
RETURNED_ROWS=
RETURNED_SEQS=
RETURNED_LOOKUP_FAILED=0
returned_during_turn() {
  TURN_RECEIPT_SEQS=
  RETURNED_ROWS=
  RETURNED_SEQS=
  RETURNED_LOOKUP_FAILED=0
  [ -n "$LAST_TURN" ] && [ "$TURN_POSTURE" = away ] && ! fm_afk_contract_away_present "$STATE" || return 1
  if ! TURN_RECEIPT_SEQS=$(awk -F '\t' -v turn="$LAST_TURN" \
    '$1 == turn { printf "%s%s", sep, $2; sep = "," }' "$RECEIPTS" 2>/dev/null); then
    RETURNED_LOOKUP_FAILED=1
    return 1
  fi
  [ -n "$TURN_RECEIPT_SEQS" ] || return 1
  if ! RETURNED_ROWS=$("$SCRIPT_DIR/fm-branch-outcome.sh" lookup --seqs "$TURN_RECEIPT_SEQS" 2>/dev/null); then
    RETURNED_LOOKUP_FAILED=1
    return 1
  fi
  if ! RETURNED_SEQS=$(printf '%s\n' "$RETURNED_ROWS" \
    | jq -rs 'map(select(.silent != true) | .seq | tostring) | join(", ")'); then
    RETURNED_LOOKUP_FAILED=1
    return 1
  fi
  [ -n "$RETURNED_SEQS" ]
}

# One "supervision-host:" line per visible outcome selected above.
turn_outcome_lines() {
  [ -n "$RETURNED_ROWS" ] || return 0
  printf '%s\n' "$RETURNED_ROWS" \
    | jq -r 'select(.silent != true)
        | "supervision-host: outcome \(.seq) for \(.task) [\(.verdict)]: \(.summary | gsub("[\\x00-\\x1f\\x7f]"; " "))"'
}

turn_outcome_lookup_warning() {
  printf 'supervision-host: outcome lookup failed for turn receipt rows %s; visible outcomes may require manual review' \
    "${TURN_RECEIPT_SEQS:-unknown}"
}

stand_down() {  # <why>
  log_line "stand-down	$1"
  emit "supervision-host stood down: $1"
  exit 0
}

# Start the successor cycle and wait until it proves a live watcher. Sets
# SUCCESSOR_WATCHER and SUCCESSOR_GENERATION (empty when the arm attached).
start_successor() {  # <predecessor-arm-pid>
  local deadline line
  SUCCESSOR_WATCHER=
  SUCCESSOR_GENERATION=
  start_arm "$1" || return 1
  SUCCESSOR_PID=$STARTED_ARM_PID
  SUCCESSOR_OUT=$STARTED_ARM_OUT
  deadline=$(( $(date +%s) + READY_TIMEOUT ))
  while :; do
    line=$(grep -E '^watcher: (started|attached) pid=[0-9]+' "$SUCCESSOR_OUT" 2>/dev/null | head -n 1)
    if [ -n "$line" ]; then
      SUCCESSOR_WATCHER=$(printf '%s\n' "$line" | sed -E 's/^watcher: (started|attached) pid=([0-9]+).*/\2/')
      case "$line" in
        *' recovery-generation='*) SUCCESSOR_GENERATION=${line##* recovery-generation=} ;;
      esac
      refresh_process "$SUCCESSOR_PID"
      return 0
    fi
    fm_pid_alive "$SUCCESSOR_PID" || return 1
    [ "$(date +%s)" -lt "$deadline" ] || return 1
    sleep 0.2
  done
}

# Record the successor for the next host to take over, then drop it from this
# host's cleanup without stopping it. A successor whose record does not read
# back as a regular file holding exactly its pid and identity stays tracked,
# so the cleanup stops it and main's next turn end arms a fresh cycle; that
# returns 1. The shell signals background jobs when it exits, and this arm's
# handler would then stop the watcher, so disown it first. The capture file
# stays tracked so the EXIT trap unlinks it; the arm already holds that
# descriptor and keeps waiting on the watcher.
detach_successor() {
  local identity tmp=
  [ -n "${SUCCESSOR_PID:-}" ] || return 0
  identity=$(identity_of "$SUCCESSOR_PID")
  if [ -z "$identity" ] || ! tmp=$(mktemp "$LEFT_RECORD.tmp.XXXXXX" 2>/dev/null) \
    || ! printf '%s\t%s\n' "$SUCCESSOR_PID" "$identity" > "$tmp" 2>/dev/null \
    || ! mv -f "$tmp" "$LEFT_RECORD" 2>/dev/null \
    || [ -L "$LEFT_RECORD" ] || [ ! -f "$LEFT_RECORD" ] \
    || [ "$(cat "$LEFT_RECORD" 2>/dev/null)" != "$SUCCESSOR_PID"$'\t'"$identity" ]; then
    [ -z "$tmp" ] || rm -f "$tmp" "$LEFT_RECORD/${tmp##*/}" 2>/dev/null || true
    log_line "pass-through	successor-unrecorded	$(printf '%s\n' "$REASON" | head -n 1)"
    return 1
  fi
  disown "$SUCCESSOR_PID" 2>/dev/null || true
  forget_process "$SUCCESSOR_PID"
  SUCCESSOR_PID=
}

# Main receives this close only on downtime, even when a preceding engine
# turn left handling behind (autoarm_commit in bin/fm-claude-stop-autoarm.sh)
# Return 1 on successor failure, 2 on an undeliverable recovery marker
leave_successor_for_main() {
  if ! ARM_OWN_GROUP=1 start_successor "$CLOSED_ARM_PID"; then
    log_line "pass-through	successor-unverified	$(printf '%s\n' "$REASON" | head -n 1)"
    return 1
  fi
  if [ -n "$SUCCESSOR_GENERATION" ] \
    && ! fm_recovery_marker_publish "$STATE/.watcher-down" downtime >/dev/null 2>&1; then
    log_line "pass-through	downtime-unrestored	$(printf '%s\n' "$REASON" | head -n 1)"
    return 2
  fi
  detach_successor
}

# The engine conversation for this turn: the recorded one while it belongs to
# this main session and has turns left, otherwise a new one. Sets ENGINE_SESSION
# and ENGINE_MODE (new|resume).
# Succeed, setting RECORD_KEY, RECORD_SESSION and RECORD_TURNS, when the
# recorded conversation is one the next turn resumes.
engine_record_resumable() {
  local key recorded_engine recorded_model
  key=$(fm_supervision_host_main_key "$STATE") || key=
  RECORD_KEY=$key
  RECORD_SESSION=$(sed -n 's/^session=//p' "$ENGINE_RECORD" 2>/dev/null | head -n 1)
  recorded_engine=$(sed -n 's/^engine=//p' "$ENGINE_RECORD" 2>/dev/null | head -n 1)
  recorded_model=$(sed -n 's/^model=//p' "$ENGINE_RECORD" 2>/dev/null | head -n 1)
  RECORD_TURNS=$(numeric_or "$(sed -n 's/^turns=//p' "$ENGINE_RECORD" 2>/dev/null | head -n 1)" 0)
  [ -n "$key" ] && [ -n "$RECORD_SESSION" ] \
    && [ "$(sed -n 's/^key=//p' "$ENGINE_RECORD" 2>/dev/null | head -n 1)" = "$key" ] \
    && [ "$recorded_engine" = "$FM_SUPERVISION_ENGINE" ] \
    && [ "$recorded_model" = "$FM_SUPERVISION_ENGINE_MODEL" ] \
    && [ "$RECORD_TURNS" -lt "$ROTATE_TURNS" ] && [ -s "$PROMPT_FILE" ]
}

# Generate the current branch prompt into PROMPT_FILE. With the prompt-refresh
# setting, also set PROMPT_DIGEST to its digest.
generate_branch_prompt() {
  local tmp
  tmp=$(mktemp "$PROMPT_FILE.tmp.XXXXXX") || return 1
  if ! "$SCRIPT_DIR/fm-branch-prompt.sh" > "$tmp" 2>/dev/null \
    || [ "$(wc -c < "$tmp" | tr -d ' ')" -lt 1024 ]; then
    rm -f "$tmp"
    return 1
  fi
  if [ -e "$CONFIG/supervision-host-prompt-refresh" ]; then
    if command -v shasum >/dev/null 2>&1; then
      PROMPT_DIGEST=$(shasum -a 256 "$tmp" | awk '{print $1}')
    elif command -v sha256sum >/dev/null 2>&1; then
      PROMPT_DIGEST=$(sha256sum "$tmp" | awk '{print $1}')
    else
      PROMPT_DIGEST=$(cksum < "$tmp" | awk '{print $1 "-" $2}')
    fi
  fi
  mv -f "$tmp" "$PROMPT_FILE" || return 1
}

# With config/supervision-host-prompt-refresh the prompt is generated before
# every turn, and the recorded conversation is resumed only if it was opened on
# that same prompt. A failed generation is never read as proof it is current.
choose_conversation() {
  local refresh=0
  PROMPT_DIGEST=
  if [ -e "$CONFIG/supervision-host-prompt-refresh" ]; then
    refresh=1
    if ! generate_branch_prompt; then
      log_line "prompt-generation-failed	fm-branch-prompt.sh produced no usable prompt; the saved conversation is not resumed"
      return 1
    fi
  fi
  if engine_record_resumable \
    && { [ "$refresh" -eq 0 ] \
      || [ "$(sed -n 's/^prompt_digest=//p' "$ENGINE_RECORD" 2>/dev/null | head -n 1)" = "$PROMPT_DIGEST" ]; }; then
    ENGINE_SESSION=$RECORD_SESSION
    ENGINE_MODE=resume
    ENGINE_TURNS=$RECORD_TURNS
    ENGINE_COST=$(sed -n 's/^conversation_cost=//p' "$ENGINE_RECORD" 2>/dev/null | head -n 1)
    ENGINE_KEY=$RECORD_KEY
    return 0
  fi
  ENGINE_SESSION=$(uuidgen 2>/dev/null | tr '[:upper:]' '[:lower:]')
  case "$ENGINE_SESSION" in
    ????????-????-????-????-????????????) ;;
    *) ENGINE_SESSION=$(node -e 'process.stdout.write(require("node:crypto").randomUUID())' 2>/dev/null) || return 1 ;;
  esac
  ENGINE_MODE=new
  ENGINE_TURNS=0
  ENGINE_COST=0
  ENGINE_KEY=$RECORD_KEY
  [ "$refresh" -eq 1 ] || generate_branch_prompt || return 1
}

write_engine_record() {  # <turns> <conversation-cost>
  local tmp
  tmp=$(mktemp "$ENGINE_RECORD.tmp.XXXXXX") || return 1
  {
    printf 'engine=%s\nmodel=%s\nsession=%s\nkey=%s\nturns=%s\nconversation_cost=%s\nended=%s\n' \
      "$FM_SUPERVISION_ENGINE" "$FM_SUPERVISION_ENGINE_MODEL" "$ENGINE_SESSION" "$ENGINE_KEY" "$1" "$2" "$(date +%s)" \
      && { [ -z "$PROMPT_DIGEST" ] || printf 'prompt_digest=%s\n' "$PROMPT_DIGEST"; }
  } > "$tmp" && mv -f "$tmp" "$ENGINE_RECORD"
}

# Persist health between host parks; the main-session key prevents a recycled
# lock pid from inheriting another session's conversation or latch.
# docs/supervision-host.md "The broken-session latch" owns the policy.
health_key() {
  fm_supervision_host_health_key "$STATE"
}

# Sets HEALTH_ERRORS, HEALTH_COOLDOWN, and HEALTH_RETRY for the current key.
health_load() {
  local key
  HEALTH_ERRORS=0
  HEALTH_COOLDOWN=0
  HEALTH_RETRY=0
  key=$(health_key) || return 0
  [ "$(sed -n 's/^key=//p' "$HEALTH_FILE" 2>/dev/null | head -n 1)" = "$key" ] || return 0
  HEALTH_ERRORS=$(numeric_or "$(sed -n 's/^errors=//p' "$HEALTH_FILE" 2>/dev/null | head -n 1)" 0)
  HEALTH_COOLDOWN=$(numeric_or "$(sed -n 's/^cooldown=//p' "$HEALTH_FILE" 2>/dev/null | head -n 1)" 0)
  HEALTH_RETRY=$(numeric_or "$(sed -n 's/^retry_after=//p' "$HEALTH_FILE" 2>/dev/null | head -n 1)" 0)
}

health_save() {
  local key tmp
  key=$(health_key) || return 0
  tmp=$(mktemp "$HEALTH_FILE.tmp.XXXXXX" 2>/dev/null) || return 0
  printf 'key=%s\nerrors=%s\ncooldown=%s\nretry_after=%s\n' \
    "$key" "$HEALTH_ERRORS" "$HEALTH_COOLDOWN" "$HEALTH_RETRY" > "$tmp" 2>/dev/null \
    && mv -f "$tmp" "$HEALTH_FILE" 2>/dev/null
  rm -f "$tmp" 2>/dev/null || true
}

# True while the latch holds main to every wake. Needs the engine config.
health_cooling() {
  local retry
  health_load
  retry=$(fm_supervision_host_paused_until "$STATE") && [ "$(date +%s)" -lt "$retry" ]
}

# Fold one finished turn into the latch. Sets HEALTH_NOTE to the one line main
# is owed when the latch trips for the first time.
health_record() {  # <engine-error 0|1> <reports>
  local now
  now=$(date +%s)
  HEALTH_NOTE=
  health_load
  if [ "$1" -eq 1 ]; then
    HEALTH_ERRORS=$((HEALTH_ERRORS + 1))
    if [ "$HEALTH_ERRORS" -ge 2 ] || [ "$HEALTH_COOLDOWN" -gt 0 ]; then
      if [ "$HEALTH_COOLDOWN" -eq 0 ]; then
        HEALTH_COOLDOWN=$COOLDOWN
        HEALTH_NOTE="supervision-host: the supervision session is paused after repeated engine errors; every wake reaches you for the next $((COOLDOWN / 60)) minutes, then one wake probes it again"
      else
        HEALTH_COOLDOWN=$((HEALTH_COOLDOWN * 2))
        [ "$HEALTH_COOLDOWN" -le "$COOLDOWN_MAX" ] || HEALTH_COOLDOWN=$COOLDOWN_MAX
      fi
      HEALTH_RETRY=$((now + HEALTH_COOLDOWN))
      log_line "latch	errors=$HEALTH_ERRORS	cooldown=${HEALTH_COOLDOWN}s"
    fi
  elif [ "$2" -gt 0 ]; then
    [ "$HEALTH_COOLDOWN" -eq 0 ] || log_line "recovered	after a successful probe"
    HEALTH_ERRORS=0
    HEALTH_COOLDOWN=0
    HEALTH_RETRY=0
  elif [ "$HEALTH_COOLDOWN" -gt 0 ] && [ "$HEALTH_RETRY" -le "$now" ]; then
    HEALTH_RETRY=$((now + HEALTH_COOLDOWN))
  fi
  health_save
}

# Handle one close on the engine, in the posture the record gives when the
# turn starts (TURN_POSTURE). Returns 0 when the wake is handled (or held
# nothing the branch may claim), 2 with ATTENDED_WHY set when the turn starts
# attended and the supervision session may not take the close
# (attended_acceptor, whose offer scan is the turn's scope), else sets HANDLE_WHY and returns 1; sets ENGINE_ERROR
# when the turn failed on the engine itself. Runs in the host's own shell,
# never a subshell, because it advances the host's grant and turn state.
handle_wake() {  # <reason-lines>
  local reason=$1 first scope status corrupted rows tasks unscoped rc turn readback
  local receipts usage result errors unacked mirror
  LAST_TURN=
  ENGINE_ERROR=0
  HEALTH_NOTE=
  TURN_POSTURE=attended
  ! fm_afk_contract_away_present "$STATE" || TURN_POSTURE=away
  first=$(printf '%s\n' "$reason" | head -n 1)
  if [ "$TURN_POSTURE" = attended ]; then
    attended_acceptor "$first" || return 2
    scope=$ATTENDED_OFFER
  else
    set --
    case "$first" in heartbeat*) set -- --heartbeat ;; esac
    if ! scope=$(node "$SCRIPT_DIR/fm-branch-dispatch.mjs" scope "$@" --afk 2>/dev/null); then
      HANDLE_WHY="branch eligibility could not be computed"
      return 1
    fi
  fi
  status=$(printf '%s\n' "$scope" | sed -n 's/^status=//p')
  corrupted=$(printf '%s\n' "$scope" | sed -n 's/^corrupted=//p')
  rows=$(printf '%s\n' "$scope" | sed -n 's/^rows=//p')
  tasks=$(printf '%s\n' "$scope" | sed -n 's/^tasks=//p')
  unscoped=$(printf '%s\n' "$scope" | sed -n 's/^unscoped=//p')
  if [ "$corrupted" = 1 ]; then
    HANDLE_WHY="a queued wake could not be read or resolved to a task record, so its scope is unknown"
    return 1
  fi
  if [ "$status" = empty ] || [ -z "$rows" ]; then
    log_line "no-op	nothing for the branch to claim	$first"
    return 0
  fi
  if [ "$GRANT_ACTIVE" -eq 0 ]; then
    if ! "$SCRIPT_DIR/fm-wake-grant.sh" activate "$HOST_PID" "$GEN" >/dev/null 2>&1; then
      HANDLE_WHY="the branch grant could not be activated"
      return 1
    fi
    GRANT_ACTIVE=1
  fi
  # shellcheck disable=SC2086 # rows is a space-separated list of sequence numbers.
  "$SCRIPT_DIR/fm-wake-grant.sh" publish "$GEN" $rows >/dev/null 2>&1
  rc=$?
  case "$rc" in
    0) ;;
    3) HANDLE_WHY="main already claimed these wake rows"; return 1 ;;
    *) HANDLE_WHY="the branch grant could not be published"; return 1 ;;
  esac
  if ! host_still_owner; then
    "$SCRIPT_DIR/fm-wake-grant.sh" release "$GEN" >/dev/null 2>&1 || true
    HANDLE_WHY="this session no longer owns supervision"
    return 1
  fi
  if ! choose_conversation; then
    "$SCRIPT_DIR/fm-wake-grant.sh" release "$GEN" >/dev/null 2>&1 || true
    HANDLE_WHY="the branch prompt or engine conversation could not be prepared"
    return 1
  fi
  TURN_SEQ=$((TURN_SEQ + 1))
  turn="$GEN.$TURN_SEQ"
  LAST_TURN=$turn
  : > "$RECEIPTS"
  printf 'turn=%s\nrows=%s\ntasks=%s\nunscoped=%s\nwake=%s\nposture=%s\n' \
    "$turn" "$rows" "$tasks" "${unscoped:-0}" "$first" "$TURN_POSTURE" > "$TURN_FILE"
  readback=
  if [ "$TURN_POSTURE" = away ]; then
    readback=$(mktemp "$STATE/.supervision-host-readback.XXXXXX") || readback=
    if [ -n "$readback" ]; then
      FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-afk-contract.sh" readback > "$readback" 2>/dev/null || : > "$readback"
    fi
  fi
  # The dialog mirror (bin/fm-host-mirror.sh) rides at the head of an
  # attended wake. The engine never judges without the captain's words, so a
  # feed that cannot be read hands the wake to main. Away needs none, so an
  # away wake never reads the mirror or moves its cursor.
  mirror=$MIRROR_FEED
  rm -f "$mirror"
  if [ "$TURN_POSTURE" = attended ] \
    && ! (umask 077; exec "$SCRIPT_DIR/fm-host-mirror.sh" feed "$ENGINE_SESSION" "$ENGINE_MODE" > "$mirror" 2>/dev/null); then
    rm -f "$TURN_FILE" "$mirror"
    "$SCRIPT_DIR/fm-wake-grant.sh" release "$GEN" >/dev/null 2>&1 || true
    HANDLE_WHY="the dialog mirror could not be read"
    return 1
  fi
  set -- --report "the bin/fm-branch-report.sh command"
  if [ "$TURN_POSTURE" = away ]; then
    set -- "$@" --away ${readback:+--readback-file "$readback"}
  else
    set -- "$@" --mirror-file "$mirror"
  fi
  rm -f "$WAKE_FILE"
  rc=0
  printf '%s\n' "$reason" \
    | (umask 077; exec node "$SCRIPT_DIR/fm-branch-dispatch.mjs" wake-prompt "$@" > "$WAKE_FILE" 2>/dev/null) || rc=$?
  if [ "$rc" -ne 0 ]; then
    [ -z "$readback" ] || rm -f "$readback"
    rm -f "$TURN_FILE" "$mirror"
    "$SCRIPT_DIR/fm-wake-grant.sh" release "$GEN" >/dev/null 2>&1 || true
    HANDLE_WHY="the wake prompt could not be rendered"
    [ "$rc" -ne 3 ] || HANDLE_WHY="the dialog mirror could not be read"
    return 1
  fi
  [ -z "$readback" ] || rm -f "$readback"
  rm -f "$mirror"
  if turn_crosses_boundary; then
    rm -f "$TURN_FILE"
    "$SCRIPT_DIR/fm-wake-grant.sh" release "$GEN" >/dev/null 2>&1 || true
    boundary_exit
  fi
  result=$(mktemp "$STATE/.supervision-host-result.XXXXXX") || result=/dev/null
  errors=$(mktemp "$STATE/.supervision-host-errors.XXXXXX") || errors=/dev/null
  TURN_RESULT=$result
  TURN_ERRORS=$errors
  ENGINE_RUNNING=1
  # Backgrounded and waited, so a signal to the host is handled at once
  # instead of after the whole turn; the cleanup stops the engine.
  (
    export FM_HOME STATE
    [ -z "${FM_STATE_OVERRIDE:-}" ] || export FM_STATE_OVERRIDE
    [ -z "${FM_CONFIG_OVERRIDE:-}" ] || export FM_CONFIG_OVERRIDE
    export FM_SUPERVISION_ACTOR=branch
    FM_LEASE_HOLDER_PID=$(sed -n '1p' "$STATE/.lock" 2>/dev/null)
    export FM_LEASE_HOLDER_PID
    export FM_SUPERVISION_PRIMARY_HARNESS="$PRIMARY"
    export FM_BRANCH_REPORT_TURN="$turn"
    fm_supervision_engine_turn "$FM_SUPERVISION_ENGINE" "$FM_SUPERVISION_ENGINE_MODEL" \
      "$PROMPT_FILE" "$WAKE_FILE" "$ENGINE_SESSION" "$ENGINE_MODE" "$TURN_TIMEOUT" \
      "$result" "$errors" "$ENGINE_PID_FILE"
  ) &
  ENGINE_SUBSHELL=$!
  wait "$ENGINE_SUBSHELL"
  rc=$?
  ENGINE_SUBSHELL=
  ENGINE_RUNNING=0
  release_branch_leases
  # shellcheck disable=SC2086 # rows is a space-separated list of sequence numbers.
  unacked=$(fm_wake_rows_queued $rows) || unacked=$rows
  unacked=$(printf '%s\n' "$unacked" | awk 'NF { printf "%s%s", sep, $1; sep = " " }')
  "$SCRIPT_DIR/fm-wake-grant.sh" release "$GEN" >/dev/null 2>&1 || true
  rm -f "$TURN_FILE"
  receipts=$(awk -F '\t' -v turn="$turn" '$1 == turn { n++ } END { print n + 0 }' "$RECEIPTS" 2>/dev/null)
  usage=$(fm_supervision_engine_result "$FM_SUPERVISION_ENGINE" "$result" "${ENGINE_COST:-0}" 2>/dev/null || true)
  [ "$result" = /dev/null ] || rm -f "$result"
  TURN_RESULT=
  if [ "$rc" -ne 0 ] || [ -z "$usage" ] || [ "${usage#error=0}" = "$usage" ]; then
    ENGINE_ERROR=1
  fi
  health_record "$ENGINE_ERROR" "${receipts:-0}"
  if [ "$ENGINE_ERROR" -eq 0 ] && [ "${receipts:-0}" -gt 0 ] && [ -z "$unacked" ]; then
    write_engine_record $((ENGINE_TURNS + 1)) "$(printf '%s\n' "$usage" | sed -n 's/.* conversation_cost=\([^ ]*\).*/\1/p')" \
      || rm -f "$ENGINE_RECORD"
    [ "$TURN_POSTURE" != attended ] || "$SCRIPT_DIR/fm-host-mirror.sh" commit >/dev/null 2>&1 || true
    [ "$errors" = /dev/null ] || rm -f "$errors"
    TURN_ERRORS=
    log_line "handled	turn=$turn	posture=$TURN_POSTURE	rc=$rc	reports=$receipts	$usage	$first"
    return 0
  fi
  # A turn that did not handle its wake starts the next one on a new
  # conversation, so whatever went wrong in this one is not carried forward.
  rm -f "$ENGINE_RECORD"
  log_line "failed	turn=$turn	posture=$TURN_POSTURE	rc=$rc	reports=${receipts:-0}	unacked=${unacked:-none}	${usage:-no-result}	$(head -c 300 "$errors" 2>/dev/null | tr '\t\n' '  ')	$first"
  [ "$errors" = /dev/null ] || rm -f "$errors"
  TURN_ERRORS=
  if fm_timed_out "$rc"; then
    HANDLE_WHY="the engine turn hit its ${TURN_TIMEOUT}s bound"
  elif [ "$rc" -eq 127 ]; then
    HANDLE_WHY="the $FM_SUPERVISION_ENGINE engine could not run"
  elif [ "$rc" -ne 0 ]; then
    HANDLE_WHY="the engine turn failed (exit $rc)"
  elif [ "${usage#error=0}" = "$usage" ]; then
    HANDLE_WHY="the engine turn ended with an error or an incomplete result"
  elif [ "${receipts:-0}" -eq 0 ]; then
    HANDLE_WHY="the engine turn recorded no outcome for its wake"
  else
    HANDLE_WHY="the engine turn left its granted wake rows $unacked unacknowledged"
  fi
  return 1
}

# The captain outcomes one turn recorded, as store rows.
turn_captain_seqs() {  # <turn>
  awk -F '\t' -v turn="$1" '$1 == turn && $3 == "captain" { printf "%s%s", sep, $2; sep = ", " }' "$RECEIPTS" 2>/dev/null
}

# Why an attended close stays with main exactly as the plain arm delivers it,
# or nothing when the supervision session may take it. Sets ATTENDED_WHY, and
# ATTENDED_OFFER to the offer's verdict and the scope it judged.
attended_acceptor() {  # <first-reason-line>
  local offer=
  ATTENDED_WHY=
  ATTENDED_OFFER=
  if ! fm_supervision_host_attended_ready "$CONFIG" "$PRIMARY"; then
    ATTENDED_WHY=$FM_SUPERVISION_HOST_UNREADY
  elif ! fm_supervision_host_main_key "$STATE" >/dev/null; then
    ATTENDED_WHY="the main session could not be identified"
  elif health_cooling; then
    ATTENDED_WHY="the supervision session is cooling down after engine errors"
  elif ! offer=$(printf '%s\n' "$1" | node "$SCRIPT_DIR/fm-branch-dispatch.mjs" offer 2>/dev/null); then
    ATTENDED_WHY="branch eligibility could not be computed"
  elif [ "$(printf '%s\n' "$offer" | sed -n 's/^eligible=//p')" != 1 ]; then
    ATTENDED_WHY="main-only"
  fi
  ATTENDED_OFFER=$offer
  [ -z "$ATTENDED_WHY" ]
}

# Ownership first: a host that does not own supervision leaves the owner's
# host, processes, arms, and leases alone.
if ! host_still_owner; then
  stand_down "this session does not own supervision"
fi
trap cleanup EXIT
trap 'stop_on_signal 129' HUP
trap 'stop_on_signal 143' TERM
trap 'stop_on_signal 130' INT
activate || { echo "supervision-host stood down: the host record could not be written"; exit 0; }
log_line "start	gen=$GEN	primary=$PRIMARY"

# The first cycle.
if [ "$FIRST_ARM_RESTART" -eq 1 ]; then
  start_arm "$OWNER_PREDECESSOR" --restart
elif [ -n "$LEFT_ARM" ]; then
  log_line "take-over	arm=$LEFT_ARM"
  start_arm "$OWNER_PREDECESSOR" --take-over "$LEFT_ARM"
else
  start_arm "$OWNER_PREDECESSOR"
fi || { echo "watcher: FAILED - the supervision host could not start a watcher cycle"; exit 1; }
ARM_PID=$STARTED_ARM_PID
ARM_OUT=$STARTED_ARM_OUT

while :; do
  boundary_reached && boundary_exit
  await_close || boundary_exit
  REASON=$(printf '%s\n' "$ARM_TEXT" | grep -E '^(signal:|stale:|check:|heartbeat($|:))' || true)

  # The away daemon owns triage while its flag exists; the owner stands down.
  # A close with no wake is the arm's own failure or attach result, which the
  # owner judges exactly as it judges the arm's. Exit status 0 in both: a
  # status above 128 tells the owner the host itself died.
  if [ -z "$REASON" ]; then
    log_line "pass-through	a close without a wake"
    emit
    exit 0
  fi
  if [ -e "$STATE/.afk" ]; then
    log_line "pass-through	the away daemon's flag exists	$(printf '%s\n' "$REASON" | head -n 1)"
    emit
    exit 0
  fi
  # Attended: the close reaches main exactly as the plain arm delivers it,
  # unless the supervision session may take it (attended_acceptor).
  if ! fm_afk_contract_away_present "$STATE"; then
    if ! attended_acceptor "$(printf '%s\n' "$REASON" | head -n 1)"; then
      log_line "pass-through	attended	$ATTENDED_WHY	$(printf '%s\n' "$REASON" | head -n 1)"
      acknowledged_handback
      if [ "$ATTENDED_WHY" = main-only ]; then
        midturn_sweep publish
        leave_successor_for_main
        PASS_THROUGH_RC=$?
        if [ "$PASS_THROUGH_RC" -eq 2 ]; then
          # An actionable banner cannot commit while the marker is handling
          printf 'watcher: FAILED - the main-only hand-back could not restore watcher downtime\n'
          exit 1
        fi
      fi
      emit
      exit 0
    fi
    host_still_owner || stand_down "this session no longer owns supervision"
  else
    if ! host_still_owner; then
      stand_down "this session no longer owns supervision"
    fi
    if ! fm_supervision_host_config "$CONFIG" "$PRIMARY"; then
      exit_to_main "the home no longer runs the supervision host"
    fi
    if [ -z "$FM_SUPERVISION_ENGINE" ]; then
      exit_to_main "no supervision engine runs here: $FM_SUPERVISION_ENGINE_PROBLEM; this wake is yours"
    fi
    if ! command -v node >/dev/null 2>&1; then
      exit_to_main "node is required to compute branch eligibility; this wake is yours"
    fi
    if health_cooling; then
      exit_to_main "the away session is paused after repeated engine errors until $(fm_supervision_host_clock "$HEALTH_RETRY"); this wake is yours"
    fi
  fi

  # A turn that could outlive the boundary would outlive the hook registration.
  turn_crosses_boundary && boundary_exit
  if ! ARM_OWN_GROUP=1 start_successor "$CLOSED_ARM_PID"; then
    exit_to_main "the successor watcher cycle could not be verified before handling; this wake is yours"
  fi
  if [ -n "$SUCCESSOR_GENERATION" ]; then
    if ! "$SCRIPT_DIR/fm-watch-arm.sh" --handling-delivered "$SUCCESSOR_GENERATION" --watcher-pid "$SUCCESSOR_WATCHER" >/dev/null 2>&1; then
      exit_to_main "the handling handoff to the successor watcher could not be confirmed; this wake is yours"
    fi
  fi

  # The captain returned during that turn: the return brief was rendered
  # before its visible outcomes existed, so main relays them now, handled or not.
  handle_wake "$REASON"
  HANDLE_RC=$?
  if [ "$HANDLE_RC" -eq 2 ]; then
    log_line "pass-through	attended	$ATTENDED_WHY	$(printf '%s\n' "$REASON" | head -n 1)"
    acknowledged_handback
    [ "$ATTENDED_WHY" != main-only ] || midturn_sweep handback
    # The successor this turn already started and confirmed stays up. Retiring
    # it is what left no watcher after a close that became main-only.
    detach_successor
    # Main handles this close after all, so hand back the downtime the handoff
    # above consumed: the re-arm owner delivers the close only while the
    # recovery marker reads downtime (leave_successor_for_main). It is handed
    # back as already announced, so the successor left running does not
    # resurface the episode this very close delivers.
    if [ -n "$SUCCESSOR_GENERATION" ] \
      && ! fm_recovery_marker_handback "$STATE/.watcher-down" >/dev/null 2>&1; then
      log_line "pass-through	downtime-unrestored	$(printf '%s\n' "$REASON" | head -n 1)"
      exit 1
    fi
    emit
    exit 0
  fi
  if [ "$HANDLE_RC" -ne 0 ]; then
    if returned_during_turn; then
      exit_to_main "the away session could not take this wake: $HANDLE_WHY; this wake is yours, and the captain returned during its turn, so relay the visible outcomes it recorded (store rows $RETURNED_SEQS, listed next and in bin/fm-branch-outcome.sh list) to the captain" \
        "$(turn_outcome_lines)${HEALTH_NOTE:+$'\n'$HEALTH_NOTE}"
    elif [ "$RETURNED_LOOKUP_FAILED" -eq 1 ]; then
      exit_to_main "the away session could not take this wake: $HANDLE_WHY; this wake is yours, and the captain returned during its turn, but the recorded outcomes could not be verified" \
        "$(turn_outcome_lookup_warning)${HEALTH_NOTE:+$'\n'$HEALTH_NOTE}"
    fi
    if [ "$TURN_POSTURE" = away ]; then
      exit_to_main "the away session could not take this wake: $HANDLE_WHY; this wake is yours" "$HEALTH_NOTE"
    fi
    exit_to_main "the supervision session could not take this wake: $HANDLE_WHY; this wake is yours" "$HEALTH_NOTE"
  fi
  if returned_during_turn; then
    exit_to_main "the captain returned while the away session was handling this wake, which it finished after the return brief was rendered; relay its visible outcomes (store rows $RETURNED_SEQS, listed next and in bin/fm-branch-outcome.sh list) to the captain" \
      "$(turn_outcome_lines)"
  elif [ "$RETURNED_LOOKUP_FAILED" -eq 1 ]; then
    exit_to_main "the captain returned while the away session was handling this wake, but the recorded outcomes could not be verified; main must review them" \
      "$(turn_outcome_lookup_warning)"
  fi
  # Attended captain outcomes are main's to process; away they wait for the
  # return, including when the captain left while this turn ran. The close
  # itself was handled, so only the host's lines reach main.
  if [ -n "$LAST_TURN" ] && ! fm_afk_contract_away_present "$STATE"; then
    CAPTAIN_SEQS=$(turn_captain_seqs "$LAST_TURN")
    if [ -n "$CAPTAIN_SEQS" ]; then
      ARM_TEXT=
      exit_to_main "branch-outcome: the supervision session handled this wake and recorded captain outcomes for you (store rows $CAPTAIN_SEQS); run bin/fm-wake-drain.sh, act on its BRANCH OUTCOMES section, and acknowledge them as it prints" \
        "$HEALTH_NOTE"
    fi
  fi

  # Handled: park on the successor.
  if ! fm_recovery_marker_handling_settled "$STATE/.watcher-down"; then
    log_line "handling-settle-failed	turn=$LAST_TURN	successor=$SUCCESSOR_PID"
  fi
  ARM_PID=$SUCCESSOR_PID
  ARM_OUT=$SUCCESSOR_OUT
  SUCCESSOR_PID=
  SUCCESSOR_OUT=
  ARM_TEXT=
done
