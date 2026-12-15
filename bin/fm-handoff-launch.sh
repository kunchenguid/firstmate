#!/usr/bin/env bash
# fm-handoff-launch.sh [options] <handoff-file> - verified primary handoff.
# Only the current lock owner can prepare a claim. Launches via Orca agent
# argv, tmux's direct argv execution, or a new tab in the current Herdr pane's
# workspace. Herdr resolves the successor executable from the login PATH.
# Options, each optional, choose the successor runtime without touching any
# account pin:
#   --harness claude|codex|agy  successor runtime (default: this session's)
#   --model <id>                successor model (default: the runtime's own)
#   --account <entry>           a config/claude-accounts entry for a claude
#                               successor; tmux only, because Orca agent launch
#                               cannot select a Claude account. The entry must
#                               already be signed in (claude auth status); no
#                               sign-in is opened.
#   --reason <token>            why this runtime was chosen (default: handoff)
# First, `bin/fm-order.sh covers --doc <handoff-file>` must find every open
# captain order named in the document. A handoff that omits one, or coverage
# that cannot be read, is refused with exit 4 and a diagnostic before any
# preflight, claim, or record, so no order is dropped across the session
# boundary and this session keeps the lock and its gate unchanged.
# Before any claim, a quota preflight (bin/fm-supervisor-failover-lib.sh)
# reads the successor's own quota. A successor whose pool is exhausted_now or
# at 0% is refused with exit 3 before anything launches; an unmeasured pool is
# disclosed and does not block. The choice and verdict are appended to
# state/supervisor-failover.log and kept in the pending claim and in
# state/.handoff-successor as successor=.
# codex follows config/codex-approval-mode and config/codex-permission-mode on
# tmux and Herdr, and starts through bin/fm-codex-launch.sh like fm-spawn.
# On Orca, Orca owns the agent's posture, so a non-bypass setting refuses.
# agy launches on tmux only, and only into a home agy already trusts.
# A tmux pane does not inherit this session's environment, so without
# --account a claude successor gets this session's CLAUDE_CONFIG_DIR when set,
# and a codex successor gets its CODEX_HOME, or has it cleared when unset.
# Two fresh terminals share a total 600-second deadline. After acquiring the
# initial claim lock, the first gets half the remaining time, up to 300 seconds,
# and the retry gets the rest.
# Setup and cleanup add to that budget, so a foreground tool timeout of 600
# seconds cannot cover it. Run in the background and collect the exit status
# and output before reporting readiness.
# A successor must read the document and call fm-handoff-ack.sh with its nonce
# and digest. fm-lock.sh validates that ack before moving the live lock.
# The launch prompt names the handoff by path and never includes its text.
# bin/fm-handoff-lib.sh owns the warning when that document is longer than 60 lines.
# Each claim records the predecessor's own endpoint from state/.lock-session.
# The predecessor exits itself: once this launcher has recorded a committed
# verified transfer in state/.handoff-successor and released its locks, it
# starts bin/fm-handoff-close.sh in its own session, hangup ignored,
# and exits 0, also when a signal arrives after that record; a predecessor
# already dead, as after a stale takeover, starts none. That close ends this
# predecessor's session by closing only its recorded endpoint, once it proves
# the endpoint still hosts this predecessor;
# its header owns the proof and the one event it records. The successor never
# closes or signals the predecessor. A failed, expired, or unresolved handoff
# starts no predecessor close. On Orca, once the launcher holds .lock.acquire
# and confirms state/.lock still belongs to this predecessor, it closes only
# the specific unacknowledged successor terminal handle returned by this
# attempt's launch (never the predecessor's terminal, never an unresolved or
# transferred handle). If closing a spawned handle fails, cleanup still finishes
# normally and records the uncleaned handle(s) in state/.handoff-cleanup-failed
# so bin/fm-handoff-trigger.sh surfaces them before letting the primary idle.
# A failed attempt's nonce expires and cannot take ownership.
# Every unfinished exit after handoff_started emits one handoff_failed event,
# unless the lock already moved to a successor with a valid ack: that exit
# records completion instead. Completion and failure are decided only while
# holding .lock.acquire, so an uncommitted transfer is never reported. An exit
# waits for that lock until 10 seconds past the claim deadline. If the lock is
# still busy then, a successor transaction may yet commit, so the exit emits
# handoff_failed reason=unresolved: not final, settled by a later handoff_ack
# reason=lock_transferred for the same nonce.
# Each handoff_failed also rewrites state/.handoff-launch-failed, as does an
# unfinished exit once clearing an earlier record has begun, and a launch
# removes it once it holds the launch lock; bin/fm-handoff-lib.sh owns the record and
# how it releases a planned fresh start's Stop gate for the surviving session.
# At the start of its budget, a launch runs bin/fm-handoff-reconcile.sh --apply,
# which ends a late successor of an earlier failed attempt, and tries for a
# few seconds to stage the reset audit's snapshot when bin/fm-ledger.sh handoff
# did not or its snapshot would go stale before this launch's budget ends; a
# verified transfer records the handoff with bin/fm-reset-audit.sh begin: it
# claims a fresh staged snapshot under the claim lock, or else takes its own
# snapshot after the launch releases its locks. Those scripts
# own the rules; the calls never fail a launch, and their time counts against
# its budget, so they never extend the launch past its total deadline.
# Outputs only the versioned events owned by fm-handoff-lib.sh. Other errors
# go to stderr. state/.handoff-successor is written only after lock verification.
# Test-only: FM_TEST_SEAM=1 enables FM_HANDOFF_TEST_HARNESS and
# FM_HANDOFF_SUCCESSOR_TIMEOUT_SECS (total budget, minimum 4 seconds).
# Usage: fm-handoff-launch.sh [--harness <h>] [--model <id>] [--account <entry>]
#        [--reason <token>] <handoff-file> | --help
set -eu
umask 077
case "${1:-}" in
  -h|--help) sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
esac
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
die() { printf 'error: %s\n' "$1" >&2; exit 1; }
SUCC_HARNESS='' SUCC_MODEL='' SUCC_ACCOUNT='' SUCC_REASON=handoff
while [ $# -gt 1 ]; do
  case "$1" in
    --harness|--model|--account|--reason)
      [ -n "${2:-}" ] || die "$1 requires a value"
      case "$1" in
        --harness) SUCC_HARNESS=$2 ;;
        --model) SUCC_MODEL=$2 ;;
        --account) SUCC_ACCOUNT=$2 ;;
        --reason) SUCC_REASON=$2 ;;
      esac
      shift 2
      ;;
    *) break ;;
  esac
done
[ $# -eq 1 ] && [ -r "$1" ] && [ -f "$1" ] || die 'supply a readable handoff document'
HANDOFF=$1
case "$HANDOFF" in /*) ;; *) HANDOFF="$(pwd -P)/$HANDOFF" ;; esac
case "$HANDOFF" in *$'\n'*|*$'\r'*) die 'handoff path must be one line' ;; esac
case "$SUCC_MODEL" in
  default) SUCC_MODEL= ;;
  -*|*[!A-Za-z0-9._/:-]*) die '--model must be one model id' ;;
esac
case "$SUCC_REASON" in *[!A-Za-z0-9_.:-]*) die '--reason must be one token of letters, digits, _ . : -' ;; esac
case "$SUCC_ACCOUNT" in *[[:cntrl:]]*) die '--account must name one config/claude-accounts entry exactly' ;; esac
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
fm_root_is_secondmate_home "$FM_HOME" && die 'a second mate asks its parent to relaunch it: run bin/fm-handoff-relaunch.sh request <handoff-file>'
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-handoff-lib.sh
. "$SCRIPT_DIR/fm-handoff-lib.sh"
fm_handoff_warn_line_cap "$HANDOFF"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-orca-cli-cache.sh
. "$SCRIPT_DIR/fm-orca-cli-cache.sh"
# shellcheck source=bin/fm-quota-axi-lib.sh
. "$SCRIPT_DIR/fm-quota-axi-lib.sh"
# shellcheck source=bin/fm-worker-account-lib.sh
. "$SCRIPT_DIR/fm-worker-account-lib.sh"
# shellcheck source=bin/fm-supervisor-failover-lib.sh
. "$SCRIPT_DIR/fm-supervisor-failover-lib.sh"
fm_session_lock_handoff_actor_authorized "$STATE" "$FM_HOME" "$SCRIPT_DIR/fm-watch.sh" || die 'only the current session lock owner or its watcher can launch its successor'
# Open-order coverage: a handoff that omits an open captain order would drop it
# across the session boundary, so refuse before any preflight, claim, or record.
cover_rc=0
COVER_OUT=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-order.sh" covers --doc "$HANDOFF" 2>&1) || cover_rc=$?
if [ "$cover_rc" -ne 0 ]; then
  if [ "$cover_rc" -eq 3 ]; then
    printf 'error: the handoff does not list every open captain order, so no successor is launched and this session keeps the lock; rewrite it with bin/fm-ledger.sh handoff or bin/fm-order.sh handoff --doc, then launch again: %s\n' "$(printf '%s' "$COVER_OUT" | tr '\n' ' ')" >&2
  else
    printf 'error: cannot verify that the handoff lists every open captain order, so no successor is launched and this session keeps the lock: %s\n' "$(printf '%s' "$COVER_OUT" | tr '\n' ' ')" >&2
  fi
  exit 4
fi
PRED_PID=$(cat "$STATE/.lock")
case "$PRED_PID" in ''|*[!0-9]*) die 'verified successor launch currently requires a POSIX process anchor' ;; esac
PRED_START=$(fm_session_process_start "$PRED_PID") || die 'cannot identify predecessor instance'
HARNESS=$("$SCRIPT_DIR/fm-harness.sh" 2>/dev/null) || HARNESS=
if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_HANDOFF_TEST_HARNESS:-}" ]; then HARNESS=$FM_HANDOFF_TEST_HARNESS; fi
[ -n "$SUCC_HARNESS" ] || SUCC_HARNESS=$HARNESS
case "$SUCC_HARNESS" in
  claude|codex|agy) ;;
  *) die "successor launcher serves claude, codex, and agy, resolved '$SUCC_HARNESS'" ;;
esac
BACKEND=$(fm_backend_name) || die 'cannot determine backend'
case "$BACKEND" in
  orca|tmux|herdr) command -v "$BACKEND" >/dev/null || die "missing backend $BACKEND" ;;
  *) die "no successor launcher for backend '$BACKEND'" ;;
esac
if [ "$BACKEND" = tmux ]; then
  command -v "$SUCC_HARNESS" >/dev/null || die "missing successor runtime $SUCC_HARNESS"
fi
MODEL_ARGS=()
[ -z "$SUCC_MODEL" ] || MODEL_ARGS=(--model "$SUCC_MODEL")
# Foreign primary markers would let bin/fm-harness.sh read a non-Claude
# successor as Claude; fm-spawn clears the same set for agy workers.
MARKER_ENV=(env -u CLAUDECODE -u PI_CODING_AGENT -u GROK_AGENT -u FM_PI_HARNESS)
LAUNCH_ENV=()
read_mode() { # <file> <default>
  if [ -e "$1" ]; then tr -d '[:space:]' < "$1"; else printf '%s' "$2"; fi
}
case "$SUCC_HARNESS" in
  claude)
    PERMISSION_MODE=$(read_mode "$CONFIG/claude-permission-mode" bypass)
    case "$PERMISSION_MODE" in
      bypass) PERM_ARGS=(--dangerously-skip-permissions) ;;
      auto) PERM_ARGS=(--permission-mode auto) ;;
      *) die 'invalid config/claude-permission-mode' ;;
    esac
    # Orca owns its agent permission configuration; do not substitute a terminal
    # shell command to carry permission flags that agent launch does not expose.
    if [ "$BACKEND" = orca ] && [ "$PERMISSION_MODE" != bypass ]; then
      die 'Orca agent launch owns permission posture; explicit auto mode needs an Orca agent configured for auto before handoff'
    fi
    ;;
  codex)
    CODEX_APPROVAL=$(read_mode "$CONFIG/codex-approval-mode" bypass)
    CODEX_PERMISSION=$(read_mode "$CONFIG/codex-permission-mode" bypass)
    case "$CODEX_APPROVAL" in
      bypass) PERM_ARGS=(--dangerously-bypass-approvals-and-sandbox) ;;
      approve-for-me) PERM_ARGS=(--approve-for-me) ;;
      *) die 'invalid config/codex-approval-mode' ;;
    esac
    case "$CODEX_PERMISSION" in
      bypass) ;;
      restricted) PERM_ARGS=(--sandbox workspace-write --ask-for-approval on-request) ;;
      *) die 'invalid config/codex-permission-mode' ;;
    esac
    if [ "$BACKEND" = orca ] && { [ "$CODEX_APPROVAL" != bypass ] || [ "$CODEX_PERMISSION" != bypass ]; }; then
      die 'Orca agent launch owns permission posture; a non-bypass Codex setting needs an Orca agent configured for it before handoff'
    fi
    ;;
  agy)
    [ "$BACKEND" = tmux ] || die "agy successor launch readiness is verified on tmux only, not $BACKEND"
    fm_failover_agy_trusted "$FM_HOME" \
      || die "agy does not trust $FM_HOME yet, and its folder-trust dialog would park the successor; trust the home in agy first"
    PERM_ARGS=(--dangerously-skip-permissions)
    ;;
esac
HERDR_SUCC_BIN=
if [ "$BACKEND" = herdr ]; then
  fm_backend_source herdr || die 'cannot load the Herdr backend'
  HERDR_SUCC_BIN=$(fm_run_timed 10 "${SHELL:-/bin/bash}" -lc "command -v $SUCC_HARNESS") \
    || die "missing successor runtime $SUCC_HARNESS on the login PATH"
  case "$HERDR_SUCC_BIN" in
    *$'\n'*|*$'\r'*) die "ambiguous login PATH result for $SUCC_HARNESS" ;;
    /*) [ -f "$HERDR_SUCC_BIN" ] && [ -x "$HERDR_SUCC_BIN" ] || die "login PATH did not resolve an executable $SUCC_HARNESS" ;;
    *) die "login PATH did not resolve an absolute executable path for $SUCC_HARNESS" ;;
  esac
fi
ACCOUNT_ROOT=
if [ -n "$SUCC_ACCOUNT" ]; then
  [ "$SUCC_HARNESS" = claude ] || die '--account names a Claude account and applies to a claude successor only'
  [ "$BACKEND" = tmux ] || die 'Orca agent launch cannot select a Claude account, so --account needs the tmux backend'
  listed=$(fm_worker_account_list claude "$CONFIG") || exit 1
  printf '%s\n' "$listed" | grep -Fxq -- "$SUCC_ACCOUNT" \
    || die "account '$SUCC_ACCOUNT' is not declared in config/claude-accounts"
  root=$SUCC_ACCOUNT
  [ "$root" != ordinary ] || root=
  if [ -n "$root" ] && { [ ! -d "$root" ] || [ ! -r "$root" ] || [ ! -x "$root" ]; }; then
    die "config/claude-accounts entry is not a readable, searchable directory: $root"
  fi
  fm_worker_account_check claude "$SUCC_ACCOUNT" "$root" "$(command -v claude)" '' config/claude-accounts || exit 1
  read -r -a LAUNCH_ENV <<< "$(fm_worker_account_claude_shed)"
  if [ -n "$root" ]; then
    LAUNCH_ENV+=("CLAUDE_CONFIG_DIR=$root")
    ACCOUNT_ROOT=$root
  else
    LAUNCH_ENV+=(-u CLAUDE_CONFIG_DIR)
    ACCOUNT_ROOT="${HOME:?HOME is required to measure the ordinary account}/.claude"
  fi
else
  case "$SUCC_HARNESS" in
    claude) [ -z "${CLAUDE_CONFIG_DIR:-}" ] || LAUNCH_ENV=(env "CLAUDE_CONFIG_DIR=$CLAUDE_CONFIG_DIR") ;;
    codex)
      if [ -n "${CODEX_HOME:-}" ]; then LAUNCH_ENV=("CODEX_HOME=$CODEX_HOME"); else LAUNCH_ENV=(-u CODEX_HOME); fi
      ;;
  esac
fi
quota_rc=0
QUOTA_LINE=$(fm_failover_quota_check "$SUCC_HARNESS" "${SUCC_MODEL:-default}" "$ACCOUNT_ROOT") || quota_rc=$?
SUCC_RECORD="harness=$SUCC_HARNESS model=$(fm_failover_token "${SUCC_MODEL:-default}") account=$(fm_failover_token "${SUCC_ACCOUNT:-ambient}") reason=$SUCC_REASON $QUOTA_LINE"
if [ "$quota_rc" -eq 1 ]; then
  fm_failover_log "event=successor_vetoed $SUCC_RECORD"
  printf 'error: successor quota is exhausted (%s); choose another account or runtime, for example with bin/fm-supervisor-failover.sh\n' "$SUCC_RECORD" >&2
  exit 3
fi
fm_failover_log "event=successor_preflight $SUCC_RECORD"
printf 'successor: %s\n' "$SUCC_RECORD" >&2
TIMEOUT=600
if [ "${FM_TEST_SEAM:-}" = 1 ]; then
  case "${FM_HANDOFF_SUCCESSOR_TIMEOUT_SECS:-}" in
    ''|*[!0-9]*) ;; *) TIMEOUT=$FM_HANDOFF_SUCCESSOR_TIMEOUT_SECS ;;
  esac
fi
[ "$TIMEOUT" -ge 4 ] || die 'handoff budget must be at least four seconds'
SHA256=$(fm_handoff_hash "$HANDOFF") || die 'cannot hash handoff'
mkdir -p "$FM_HOME/data"
fm_lock_try_acquire "$STATE/.handoff-launch.lock" || die 'a handoff launcher already owns this home'
NONCE=
CLAIM_HELD=0
HANDOFF_STARTED=0
FAILED_RECORD_CLEARED=0
HANDOFF_COMPLETE=0
AUDIT_SNAPSHOT_NEEDED=0
HANDOFF_FAIL_REQUESTED=0
HANDOFF_FAILURE_REASON=error
ATTEMPT_SPAWNED_HANDLE=
FAILED_CLEANUP_HANDLES=
FAILED_CLEANUP_REASON=
attempt=0
# A signal may arrive inside a call whose stdout is redirected to the backend
# receipt. Keep the event stream on its original descriptor, out of that receipt.
exec 9>&1
# Keep the existing hard-bound timeout mechanism. The constant exec wrapper
# closes our event descriptor in the backend process; all launch data stays argv.
# shellcheck disable=SC2016 # Expansion belongs to the fixed child wrapper.
BACKEND_EXEC=(bash -c 'exec 9>&-; exec "$@"' handoff-launch)
cleanup() {
  local rc=$? wait=10
  trap - EXIT
  trap '' HUP INT TERM
  set +e
  if [ -n "$NONCE" ] && [ "$CLAIM_HELD" != 1 ]; then
    [ $(( ${CLAIM_DEADLINE:-0} - $(date +%s) + 10 )) -le "$wait" ] || wait=$(( CLAIM_DEADLINE - $(date +%s) + 10 ))
    if fm_lock_acquire_wait_max "$STATE/.lock.acquire" "$wait"; then
      CLAIM_HELD=1
    else
      HANDOFF_FAILURE_REASON=unresolved
    fi
  fi
  if [ "$HANDOFF_COMPLETE" -eq 0 ] && [ "$CLAIM_HELD" = 1 ] && [ -n "$NONCE" ] \
    && transfer_committed && record_completion; then
    rc=0
  fi
  # A recorded completion is a success even when a signal ended this launch
  # after the record, so the self-exit below still starts.
  [ "$HANDOFF_COMPLETE" != 1 ] || rc=0
  if [ "$CLAIM_HELD" = 1 ] && [ -n "$NONCE" ] \
    && [ "$(jq -r '.nonce // ""' "$STATE/.handoff-pending" 2>/dev/null)" = "$NONCE" ]; then
    rm -f "$STATE/.handoff-pending"
  fi
  if [ "$HANDOFF_COMPLETE" -eq 0 ] && [ -n "$ATTEMPT_SPAWNED_HANDLE" ]; then
    cleanup_failed_successor "$ATTEMPT_SPAWNED_HANDLE" || true
    ATTEMPT_SPAWNED_HANDLE=
  fi
  if [ "$HANDOFF_COMPLETE" -eq 0 ] && [ -n "$FAILED_CLEANUP_HANDLES" ]; then
    local cf_nonce=${NONCE:-none} cf_reason=${FAILED_CLEANUP_REASON:-close_failed} cf_tmp
    case "$cf_nonce" in ''|*[!a-f0-9]*) cf_nonce=none ;; esac
    case "$cf_reason" in ''|*[!A-Za-z0-9_.:-]*) cf_reason=close_failed ;; esac
    cf_tmp=$(mktemp "$STATE/.handoff-cleanup-failed.XXXXXX") || cf_tmp=
    if [ -n "$cf_tmp" ] \
      && printf 'at=%s pid=%s nonce=%s backend=%s handles=%s reason=%s\n' \
        "$(date +%s)" "$PRED_PID" "$cf_nonce" "$BACKEND" "$FAILED_CLEANUP_HANDLES" "$cf_reason" > "$cf_tmp" \
      && mv -f "$cf_tmp" "$STATE/.handoff-cleanup-failed"; then
      :
    else
      [ -z "$cf_tmp" ] || rm -f "$cf_tmp"
      printf 'error: cannot record uncleaned successor handles in state/.handoff-cleanup-failed\n' >&2
    fi
  else
    rm -f "$STATE/.handoff-cleanup-failed"
  fi
  if [ "$HANDOFF_COMPLETE" -eq 0 ] \
    && { [ "$HANDOFF_STARTED" -eq 1 ] || [ "$HANDOFF_FAIL_REQUESTED" -eq 1 ]; }; then
    fm_handoff_event handoff_failed "$NONCE" "$attempt" "$PRED_PID" none "$HANDOFF_FAILURE_REASON" >&9
    fm_handoff_record_launch_failed "$PRED_PID" "$NONCE" "$attempt" "$HANDOFF_FAILURE_REASON" \
      || printf 'error: cannot record the failed launch in state/.handoff-launch-failed\n' >&2
  elif [ "$HANDOFF_COMPLETE" -eq 0 ] && [ "$rc" -ne 0 ] && [ "$FAILED_RECORD_CLEARED" = 1 ]; then
    # This launch removed an earlier failure record but stopped before any
    # attempt started, so the session still holds the lock: record that too.
    fm_handoff_record_launch_failed "$PRED_PID" "$NONCE" "${attempt:-0}" "$HANDOFF_FAILURE_REASON" \
      || printf 'error: cannot record the failed launch in state/.handoff-launch-failed\n' >&2
  fi
  if [ "$CLAIM_HELD" = 1 ]; then fm_lock_release "$STATE/.lock.acquire"; fi
  fm_lock_release "$STATE/.handoff-launch.lock"
  if [ "$HANDOFF_COMPLETE" -eq 1 ] && [ "$AUDIT_SNAPSHOT_NEEDED" -eq 1 ]; then
    FM_HOME="$FM_HOME" bash "$SCRIPT_DIR/fm-reset-audit.sh" begin --kind handoff >/dev/null 2>&1
  fi
  exec 9>&-
  # The predecessor's self-exit, only after a recorded committed transfer from
  # this still-live predecessor; a stale takeover of a dead one ends nothing.
  if [ "$HANDOFF_COMPLETE" = 1 ] && [ "$rc" = 0 ] && fm_harness_pid_alive "$PRED_PID" \
    && [ "$(fm_session_process_start "$PRED_PID" 2>/dev/null)" = "$PRED_START" ]; then
    # In its own session, so neither this terminal's hangup, which the close
    # itself delivers, nor a reap of this process group can reach it.
    local close_cmd=(bash "$SCRIPT_DIR/fm-handoff-close.sh" "$NONCE")
    if command -v perl >/dev/null 2>&1; then
      close_cmd=(perl -MPOSIX=setsid -e 'setsid(); exec @ARGV or exit 127' "${close_cmd[@]}")
    fi
    (trap - INT TERM; trap '' HUP
      FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" exec "${close_cmd[@]}" \
        </dev/null >/dev/null 2>&1) &
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'HANDOFF_FAILURE_REASON=interrupted; exit 1' HUP INT TERM
# Mark the record cleared before removing it, so a signal during the removal
# still leaves this launch's own failure record for the surviving session.
FAILED_RECORD_CLEARED=1
rm -f "$STATE/.handoff-successor" "$STATE/.handoff-launch-failed" "$STATE/.handoff-cleanup-failed"
DEADLINE=$(( $(date +%s) + TIMEOUT ))
MONO_DEADLINE=$((SECONDS + TIMEOUT))
# Inside the budget: end a late successor of an earlier failed attempt
# (bin/fm-handoff-reconcile.sh), and try briefly to stage this handoff's
# "before" snapshot (bin/fm-reset-audit.sh). Neither fails the launch; when
# nothing fresh is staged, the verified transfer takes its own snapshot.
fm_run_timed 8 env FM_HOME="$FM_HOME" bash "$SCRIPT_DIR/fm-handoff-reconcile.sh" --apply >/dev/null 2>&1 || true
fm_run_timed 4 env FM_HOME="$FM_HOME" bash "$SCRIPT_DIR/fm-reset-audit.sh" stage --if-absent --for "$TIMEOUT" >/dev/null 2>&1 || true

fail_handoff() {
  HANDOFF_FAILURE_REASON=$1
  HANDOFF_FAIL_REQUESTED=1
  exit 1
}

take_claim() {
  local left=$((MONO_DEADLINE - SECONDS))
  if [ "$left" -gt 0 ]; then
    fm_lock_acquire_wait_max "$STATE/.lock.acquire" "$left" || return 1
  else
    fm_lock_try_acquire "$STATE/.lock.acquire" || return 1
  fi
  CLAIM_HELD=1
}

transfer_committed() {
  local pid
  pid=$(cat "$STATE/.lock" 2>/dev/null) || return 1
  [ "$pid" != "$PRED_PID" ] && fm_handoff_ack_valid "$NONCE" "$HANDOFF" "$SHA256" "$pid" \
    && fm_session_lock_anchor_instance_matches "$STATE"
}

record_completion() {
  local record_tmp
  record_tmp=$(mktemp "$STATE/.handoff-successor.XXXXXX")
  printf 'pid=%s\nnonce=%s\nhandoff=%s\nsha256=%s\nsuccessor=%s\n' "$(cat "$STATE/.lock")" "$NONCE" "$HANDOFF" "$SHA256" "$SUCC_RECORD" > "$record_tmp"
  if ! fm_handoff_completed "$record_tmp"; then rm -f "$record_tmp"; return 1; fi
  mv "$record_tmp" "$STATE/.handoff-successor" || return 1
  HANDOFF_COMPLETE=1
  fm_failover_log "event=successor_ready pid=$(cat "$STATE/.lock") $SUCC_RECORD" || true
  # The transfer is verified: this handoff is a reset the audit must settle.
  # Under the claim lock, only claim a fresh staged snapshot; when none was
  # claimed, cleanup snapshots after releasing the lock. The successor's own
  # begin --if-staged then finds nothing fresh, so the reset is recorded once.
  AUDIT_SNAPSHOT_NEEDED=1
  if [ -e "$FM_HOME/state/reset-audit-staged.json" ]; then
    FM_HOME="$FM_HOME" bash "$SCRIPT_DIR/fm-reset-audit.sh" begin --kind handoff --if-staged --for "$TIMEOUT" >/dev/null 2>&1 || true
    [ -e "$FM_HOME/state/reset-audit-staged.json" ] || AUDIT_SNAPSHOT_NEEDED=0
  fi
}

# The predecessor's own endpoint, for its self-exit after a committed
# transfer. Read under the claim lock from the sidecar fm-lock.sh wrote for
# this exact instance in this home; anything less concrete records none.
predecessor_endpoint() {
  local session="$STATE/.lock-session" backend terminal
  PRED_BACKEND='' PRED_TERMINAL=''
  [ -f "$session" ] && [ ! -L "$session" ] || return 0
  [ "$(sed -n 's/^anchor_pid=//p' "$session")" = "$PRED_PID" ] \
    && [ "$(sed -n 's/^anchor_start=//p' "$session")" = "$PRED_START" ] \
    && [ "$(sed -n 's/^worktree=//p' "$session")" = "${FM_HOME%/}" ] || return 0
  backend=$(sed -n 's/^backend=//p' "$session")
  terminal=$(sed -n 's/^terminal=//p' "$session")
  case "$backend" in ''|unknown|*[!A-Za-z0-9_-]*) return 0 ;; esac
  case "$terminal" in ''|unknown|*[!A-Za-z0-9_.:%-]*) return 0 ;; esac
  PRED_BACKEND=$backend PRED_TERMINAL=$terminal
}

# 0 when <pid> is <root> or descends from it.
pred_descends_from() { # <pid> <root>
  local p=$1 i=0
  while [ "$i" -lt 64 ]; do
    [ "$p" = "$2" ] && return 0
    case "$p" in ''|0|1|*[!0-9]*) return 1 ;; esac
    p=$(fm_ps_ppid "$p") || return 1
    i=$((i + 1))
  done
  return 1
}

record_failed_cleanup_handle() { # <handle> <reason>
  local h=$1 reason=${2:-close_failed}
  case ",$FAILED_CLEANUP_HANDLES," in
    *",$h,"*) ;;
    *) FAILED_CLEANUP_HANDLES="${FAILED_CLEANUP_HANDLES:+$FAILED_CLEANUP_HANDLES,}$h" ;;
  esac
  FAILED_CLEANUP_REASON=$reason
}

# Close only the specific unacknowledged Orca terminal handle created by THIS
# attempt, only while holding .lock.acquire with state/.lock still on PRED_PID.
# Fails closed: requires Orca terminal show + diagnostics memory to confirm the
# handle belongs to this local worktree and does not host PRED_PID or this
# launcher before closing. Degrades gracefully on verify or close failure.
cleanup_failed_successor() { # <handle>
  local handle=$1 lock_terminal='' self_handle show_rc show_out show_state wtpath host pty wt_phys home_phys mem_rc mem_out mem_pids root_pid close_rc close_out
  [ "$BACKEND" = orca ] || return 0
  case "$handle" in
    ''|-*|none|unknown|*[!A-Za-z0-9_.:%-]*) return 0 ;;
  esac
  if [ "$HANDOFF_COMPLETE" -ne 0 ] || [ "$CLAIM_HELD" != 1 ] \
    || [ "$(cat "$STATE/.lock" 2>/dev/null)" != "$PRED_PID" ]; then
    return 0
  fi
  if [ -f "$STATE/.lock-session" ] && [ ! -L "$STATE/.lock-session" ]; then
    lock_terminal=$(sed -n 's/^terminal=//p' "$STATE/.lock-session" 2>/dev/null)
  fi
  self_handle=$(fm_handoff_endpoint_handle 2>/dev/null) || self_handle=
  if { [ -n "${PRED_TERMINAL:-}" ] && [ "$handle" = "$PRED_TERMINAL" ]; } \
    || { [ -n "$lock_terminal" ] && [ "$handle" = "$lock_terminal" ]; } \
    || { [ -n "${ORCA_TERMINAL_HANDLE:-}" ] && [ "$handle" = "$ORCA_TERMINAL_HANDLE" ]; } \
    || { [ -n "$self_handle" ] && [ "$handle" = "$self_handle" ]; }; then
    printf 'warning: refusing to close failed successor handle %s because it matches the lock owner terminal\n' "$handle" >&2
    return 0
  fi
  show_rc=0
  show_out=$(FM_ORCA_CLI_CACHE=0 fm_run_timed 3 "${BACKEND_EXEC[@]}" orca terminal show --terminal "$handle" --json 2>/dev/null) || show_rc=$?
  if [ -n "$show_out" ] \
    && printf '%s' "$show_out" | jq -e '.ok == false and ((.error.code // "") == "terminal_handle_stale" or (.error.code // "") == "selector_not_found")' >/dev/null 2>&1; then
    return 0
  fi
  if [ "$show_rc" -ne 0 ] || [ -z "$show_out" ]; then
    record_failed_cleanup_handle "$handle" verify_failed
    printf 'warning: cannot verify unacknowledged successor terminal %s before close (show_rc=%s); leaving it open for manual close\n' "$handle" "$show_rc" >&2
    return 1
  fi
  show_state=$(printf '%s' "$show_out" | jq -er --arg h "$handle" '
    select(.ok != false) | (.result.terminal // .terminal // .) |
    select(type == "object") |
    if .handle != $h then "mismatch"
    elif .connected == false and .writable == false then "closed"
    else "open" end' 2>/dev/null) || show_state=
  case "$show_state" in
    closed) return 0 ;;
    mismatch)
      printf 'warning: refusing to close failed successor handle %s because Orca terminal show returned a different handle\n' "$handle" >&2
      return 0
      ;;
    open) ;;
    *)
      record_failed_cleanup_handle "$handle" verify_failed
      printf 'warning: cannot verify unacknowledged successor terminal %s state before close; leaving it open for manual close\n' "$handle" >&2
      return 1
      ;;
  esac
  wtpath=$(printf '%s' "$show_out" | jq -r '(.result.terminal // .terminal // .) | .worktreePath // ""' 2>/dev/null) || wtpath=
  host=$(printf '%s' "$show_out" | jq -r '(.result.terminal // .terminal // .) | .executionHostId // ""' 2>/dev/null) || host=
  pty=$(printf '%s' "$show_out" | jq -r '(.result.terminal // .terminal // .) | .ptyId // ""' 2>/dev/null) || pty=
  if [ -n "$host" ] && [ "$host" != local ]; then
    printf 'warning: refusing to close failed successor handle %s because it is on a non-local execution host (%s)\n' "$handle" "$host" >&2
    return 0
  fi
  wt_phys=''
  home_phys=''
  if [ -n "$wtpath" ]; then
    wt_phys=$(CDPATH='' cd -P -- "$wtpath" 2>/dev/null && pwd -P) || wt_phys=
  fi
  home_phys=$(CDPATH='' cd -P -- "$FM_HOME" 2>/dev/null && pwd -P) || home_phys=
  if [ -z "$wt_phys" ] || [ -z "$home_phys" ]; then
    record_failed_cleanup_handle "$handle" verify_failed
    printf 'warning: cannot verify worktree for unacknowledged successor terminal %s before close; leaving it open for manual close\n' "$handle" >&2
    return 1
  fi
  if [ "$wt_phys" != "$home_phys" ]; then
    printf 'warning: refusing to close failed successor handle %s because it belongs to another worktree\n' "$handle" >&2
    return 0
  fi
  if [ -z "$pty" ]; then
    record_failed_cleanup_handle "$handle" verify_failed
    printf 'warning: cannot verify pty session for unacknowledged successor terminal %s before close; leaving it open for manual close\n' "$handle" >&2
    return 1
  fi
  mem_rc=0
  mem_out=$(FM_ORCA_CLI_CACHE=0 fm_run_timed 3 "${BACKEND_EXEC[@]}" orca diagnostics memory --json 2>/dev/null) || mem_rc=$?
  if [ "$mem_rc" -ne 0 ] || [ -z "$mem_out" ] \
    || ! printf '%s' "$mem_out" | jq -e 'type == "object" and .ok != false' >/dev/null 2>&1; then
    record_failed_cleanup_handle "$handle" verify_failed
    printf 'warning: cannot verify process ownership for unacknowledged successor terminal %s before close (mem_rc=%s); leaving it open for manual close\n' "$handle" "$mem_rc" >&2
    return 1
  fi
  mem_pids=$(printf '%s' "$mem_out" | jq -r --arg pty "$pty" '
    [(.result.worktrees // [])[]?.sessions[]? | select(.sessionId == $pty) | .pid | select(type == "number")] | .[]' 2>/dev/null) || mem_pids=
  for root_pid in $mem_pids; do
    case "$root_pid" in ''|0|1|*[!0-9]*) continue ;; esac
    if pred_descends_from "$PRED_PID" "$root_pid" || pred_descends_from "$$" "$root_pid"; then
      printf 'warning: refusing to close failed successor handle %s because it hosts the lock owner process\n' "$handle" >&2
      return 0
    fi
  done
  close_rc=0
  close_out=$(fm_orca_cli_mutation fm_run_timed 5 "${BACKEND_EXEC[@]}" orca terminal close --terminal "$handle" --json 2>/dev/null) || close_rc=$?
  if [ -n "$close_out" ] && printf '%s' "$close_out" | jq -e '.ok == false and ((.error.code // "") == "terminal_handle_stale" or (.error.code // "") == "selector_not_found")' >/dev/null 2>&1; then
    return 0
  fi
  if [ "$close_rc" -eq 0 ]; then
    if [ -z "$close_out" ] || printf '%s' "$close_out" | jq -e 'type == "object" and .ok != false' >/dev/null 2>&1; then
      return 0
    fi
  fi
  record_failed_cleanup_handle "$handle" close_failed
  printf 'warning: failed to close unacknowledged successor terminal %s (rc=%s); close it manually so it does not stall read-only against this session lock\n' "$handle" "$close_rc" >&2
  return 1
}

# The successor's argv for this attempt's prompt; launch data stays argv.
successor_argv() {
  case "$SUCC_HARNESS" in
    claude) SUCC_ARGV=(${LAUNCH_ENV[@]+"${LAUNCH_ENV[@]}"} "${HERDR_SUCC_BIN:-claude}" "${PERM_ARGS[@]}" ${MODEL_ARGS[@]+"${MODEL_ARGS[@]}"} "$PROMPT") ;;
    codex) SUCC_ARGV=("${MARKER_ENV[@]}" "${LAUNCH_ENV[@]}" "FM_CODEX_BIN=$HERDR_SUCC_BIN" "$SCRIPT_DIR/fm-codex-launch.sh" ${MODEL_ARGS[@]+"${MODEL_ARGS[@]}"} "${PERM_ARGS[@]}" "$PROMPT") ;;
    agy) SUCC_ARGV=("${MARKER_ENV[@]}" agy --prompt-interactive "$PROMPT" ${MODEL_ARGS[@]+"${MODEL_ARGS[@]}"} "${PERM_ARGS[@]}") ;;
  esac
}

# shellcheck disable=SC2329 # Invoked by fm_run_timed_fn.
herdr_launch_successor() {
  local session ids tab pane launch_text
  exec 9>&-
  session=$(fm_backend_herdr_session)
  fm_backend_herdr_launcher_identity "$session" || {
    printf 'error: cannot verify the Herdr workspace holding the launching pane\n' >&2
    return 1
  }
  # Validate the identity on every attempt. Use the adapter's same tab
  # creation path as fm-spawn.sh, with no seeded tab to prune.
  ids=$(fm_backend_herdr_create_task "$session:$FM_BACKEND_HERDR_LAUNCHER_WORKSPACE_ID" "firstmate-handoff-$NONCE" "$FM_HOME" '') || return 1
  read -r tab pane <<< "$ids"
  [ -n "$tab" ] && [ -n "$pane" ] && [ "$pane" != "$FM_BACKEND_HERDR_LAUNCHER_PANE_ID" ] || return 1
  successor_argv
  launch_text=$(jq -nr '$ARGS.positional | @sh' --args -- env "FM_HOME=$FM_HOME" "${SUCC_ARGV[@]}") || return 1
  # This is an already verified live session. Submit through its adapter
  # without asking it to start a server if the session has since gone away.
  fm_backend_herdr_cli "$session" pane run "$pane" "$launch_text"
}

for attempt in 1 2; do
  ATTEMPT_SPAWNED_HANDLE=
  if ! take_claim; then
    fail_handoff claim_busy
  fi
  if [ "$(cat "$STATE/.lock")" != "$PRED_PID" ] || ! fm_session_lock_handoff_actor_authorized "$STATE" "$FM_HOME" "$SCRIPT_DIR/fm-watch.sh"; then
    die 'predecessor no longer owns the lock'
  fi
  predecessor_endpoint
  NONCE=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
  remaining=$((MONO_DEADLINE - SECONDS))
  [ "$remaining" -gt 0 ] || fail_handoff deadline
  ATTEMPT_END=$((SECONDS + remaining / 2))
  [ "$attempt" = 1 ] || ATTEMPT_END=$MONO_DEADLINE
  [ "$ATTEMPT_END" -le "$MONO_DEADLINE" ] || ATTEMPT_END=$MONO_DEADLINE
  CLAIM_DEADLINE=$(( $(date +%s) + ATTEMPT_END - SECONDS ))
  [ "$CLAIM_DEADLINE" -le "$DEADLINE" ] || CLAIM_DEADLINE=$DEADLINE
  tmp=$(mktemp "$STATE/.handoff-pending.XXXXXX")
  jq -n --arg nonce "$NONCE" --arg doc "$HANDOFF" --arg sha "$SHA256" \
    --arg backend "$BACKEND" --arg harness "$SUCC_HARNESS" \
    --arg start "$PRED_START" --argjson pid "$PRED_PID" --argjson deadline "$CLAIM_DEADLINE" --arg successor "$SUCC_RECORD" \
    --arg pbackend "$PRED_BACKEND" --arg pterminal "$PRED_TERMINAL" \
    '{version:1,nonce:$nonce,handoff:$doc,sha256:$sha,predecessor_pid:$pid,predecessor_start:$start,deadline:$deadline,successor:$successor,
      successor_backend:$backend,successor_harness:$harness,
      predecessor_backend:($pbackend | if . == "" then null else . end),
      predecessor_terminal:($pterminal | if . == "" then null else . end)}' > "$tmp"
  mv "$tmp" "$STATE/.handoff-pending"
  if [ "$BACKEND:$SUCC_HARNESS" != orca:codex ]; then
    fm_lock_release "$STATE/.lock.acquire"
    CLAIM_HELD=0
  fi
  event=handoff_started
  [ "$attempt" = 1 ] || event=handoff_retry
  printf -v ACK_CMD 'FM_HOME=%q bash %q %q %q' "$FM_HOME" "$SCRIPT_DIR/fm-handoff-ack.sh" "$NONCE" "$SHA256"
  printf -v START_CMD 'FM_HOME=%q bash %q' "$FM_HOME" "$SCRIPT_DIR/fm-session-start.sh"
  PROMPT=$(fm_handoff_successor_prompt "$HANDOFF" "$SHA256" "$ACK_CMD" "$START_CMD" "$NONCE")
  remaining=$((ATTEMPT_END - SECONDS))
  if [ "$remaining" -gt 0 ]; then
    case "$BACKEND" in
      orca)
        HANDOFF_STARTED=1
        fm_handoff_event "$event" "$NONCE" "$attempt" "$PRED_PID" "$(fm_handoff_endpoint_handle || true)" awaiting_ack
        launch_rc=0
        : > "$STATE/.handoff-launch-result"
        fm_orca_cli_mutation fm_run_timed "$remaining" "${BACKEND_EXEC[@]}" orca agent launch --agent "$SUCC_HARNESS" --worktree "path:$FM_HOME" \
          --surface terminal ${MODEL_ARGS[@]+"${MODEL_ARGS[@]}"} --prompt "$PROMPT" --json > "$STATE/.handoff-launch-result" 2>&1 || launch_rc=$?
        ATTEMPT_SPAWNED_HANDLE=$(jq -er 'select(.ok != false) | (.result.launch // .result // .).outcome |
          select(.kind == "terminal") | (.handle // .terminal.handle) |
          select(type == "string" and test("^[A-Za-z0-9_.:%][A-Za-z0-9_.:%-]*$"))' "$STATE/.handoff-launch-result" 2>/dev/null) || ATTEMPT_SPAWNED_HANDLE=
        if [ "$SUCC_HARNESS" = codex ]; then
          [ "$launch_rc" -eq 0 ] || fail_handoff launch_failed
          terminal=$ATTEMPT_SPAWNED_HANDLE
          [ -n "$terminal" ] || fail_handoff invalid_launch
          fm_backend_source orca || fail_handoff invalid_launch
          endpoint=$(fm_backend_orca_handoff_terminal "$terminal" "$FM_HOME") || fail_handoff invalid_launch
          tmp=$(mktemp "$STATE/.handoff-pending.XXXXXX")
          if jq --arg nonce "$NONCE" --argjson endpoint "$endpoint" \
            'if .nonce == $nonce then .successor_endpoint=$endpoint else error("stale nonce") end' \
            "$STATE/.handoff-pending" > "$tmp" \
            && mv "$tmp" "$STATE/.handoff-pending"; then
            :
          else
            fail_handoff invalid_launch
          fi
          fm_lock_release "$STATE/.lock.acquire"
          CLAIM_HELD=0
        fi
        ;;
      tmux)
        SESS=
        if [ -n "${TMUX:-}" ]; then
          SESS=$(fm_run_timed "$remaining" "${BACKEND_EXEC[@]}" tmux display-message -p '#{session_name}' 2>/dev/null) || SESS=
        fi
        SESS=${SESS:-firstmate-$(basename "$FM_HOME")}
        TMUX_TARGET=(new-session -d -s "$SESS")
        remaining=$((ATTEMPT_END - SECONDS))
        if [ "$remaining" -gt 0 ] && fm_run_timed "$remaining" "${BACKEND_EXEC[@]}" tmux has-session -t "=$SESS" >/dev/null 2>&1; then
          TMUX_TARGET=(new-window -d -t "=$SESS:")
        fi
        remaining=$((ATTEMPT_END - SECONDS))
        if [ "$remaining" -gt 0 ]; then
          HANDOFF_STARTED=1
          fm_handoff_event "$event" "$NONCE" "$attempt" "$PRED_PID" "$(fm_handoff_endpoint_handle || true)" awaiting_ack
          successor_argv
          fm_run_timed "$remaining" "${BACKEND_EXEC[@]}" tmux "${TMUX_TARGET[@]}" -c "$FM_HOME" -n firstmate "${SUCC_ARGV[@]}" > "$STATE/.handoff-launch-result" 2>&1 || true
        fi
        ;;
      herdr)
        HANDOFF_STARTED=1
        fm_handoff_event "$event" "$NONCE" "$attempt" "$PRED_PID" "$(fm_handoff_endpoint_handle || true)" awaiting_ack
        fm_run_timed_fn "$remaining" herdr_launch_successor > "$STATE/.handoff-launch-result" 2>&1 || true
        ;;
    esac
  else
    fail_handoff deadline
  fi
  while :; do
    # Check success before the deadline: a transfer that committed just before
    # expiry must be accepted even if the parent was scheduled after expiry.
    if transfer_committed; then
      take_claim || fail_handoff claim_busy
      if transfer_committed && record_completion; then exit 0; fi
      fm_lock_release "$STATE/.lock.acquire"
      CLAIM_HELD=0
    fi
    [ "$SECONDS" -lt "$ATTEMPT_END" ] || break
    sleep 0.2
  done
  # Revoke the attempt under the very same lock the successor uses for CAS.
  if ! take_claim; then
    fail_handoff claim_busy
  fi
  if [ "$(cat "$STATE/.lock")" != "$PRED_PID" ]; then
    # A transfer may have raced the final inspection; do not launch another.
    if record_completion; then exit 0; fi
    fail_handoff ownership_changed
  fi
  rm -f "$STATE/.handoff-pending"
  if [ -n "$ATTEMPT_SPAWNED_HANDLE" ]; then
    cleanup_failed_successor "$ATTEMPT_SPAWNED_HANDLE" || true
    ATTEMPT_SPAWNED_HANDLE=
  fi
  fm_lock_release "$STATE/.lock.acquire"
  CLAIM_HELD=0
done
fail_handoff deadline
