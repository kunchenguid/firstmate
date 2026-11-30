#!/usr/bin/env bash
# Antigravity (agy) asynchronous supervision rewake for a primary session.
#
# Antigravity runs every hook synchronously, so the original Stop-parked design
# (bin/fm-turnend-guard-agy.sh holding the turn boundary open on a watcher
# cycle) keeps the CLI showing "Working" and queues every captain message until
# the park ends. This helper moves the watcher cycle out of the turn instead,
# the way Claude's asyncRewake hook does: the Stop hook returns at once, a
# detached rewaker owns one home-scoped watcher cycle, and an actionable close
# is delivered back into the same conversation through Antigravity's own
# `agentapi send-message` channel, which wakes an idle session.
#
# Usage:
#   fm-agy-rewake.sh register
#       Run by the agy model from its own tool shell. Antigravity exposes the
#       language-server address and CSRF token only to tool commands (never to
#       hooks), so this records them for this conversation in
#       state/.agy-rewake-channel (mode 0600) after verifying that this session
#       holds the home's session lock.
#   fm-agy-rewake.sh ensure <conversation-id>
#       Called by the Stop hook. Exit 0 when a matching channel exists and one
#       rewaker for this lock owner and conversation is running (starting it
#       when needed). Exit 3 when the channel is missing or stale, so the hook
#       can ask the model to register. Any other non-zero exit means the async
#       path is unavailable and the hook falls back to the synchronous park.
#   fm-agy-rewake.sh run <lock-pid> <conversation-id>
#       Internal: the detached rewaker loop started by ensure.
#
# The rewaker stands down, stopping only its own tracked arm child, as soon as
# the recorded lock owner changes or dies, away mode starts, the supervision
# need vanishes, the channel moves to another conversation, or a newer rewaker
# claims state/.agy-rewake.pid. It releases that pidfile before delivering its
# one wake and then exits, so the handling turn's Stop starts the next cycle,
# exactly like the parked design. In host mode the supervision host receives
# the verified lock owner (fm_session_lock_agy_delegate), because this detached
# rewaker runs outside agy's process ancestry.
# Opt out per home with config/agy-park to keep the synchronous park.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
GRACE=${FM_GUARD_GRACE:-300}
WATCH="$SCRIPT_DIR/fm-watch.sh"
CHANNEL="$STATE/.agy-rewake-channel"
PIDFILE="$STATE/.agy-rewake.pid"
LOG="$STATE/.agy-rewake.log"
POLL=${FM_AGY_REWAKE_POLL:-2}
case "$POLL" in ''|*[!0-9]*|0) POLL=2 ;; esac

# shellcheck source=bin/fm-supervision-lib.sh
. "$SCRIPT_DIR/fm-supervision-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-supervision-engine-lib.sh
. "$SCRIPT_DIR/fm-supervision-engine-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

usage() {
  sed -n '2,/^set -u/p' "${BASH_SOURCE[0]}" | sed -e '/^set -u/d' -e 's/^# \{0,1\}//'
}

log() {
  printf '%s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "$*" >>"$LOG" 2>/dev/null || true
}

channel_get() {  # <key>
  [ -f "$CHANNEL" ] && [ ! -L "$CHANNEL" ] || return 1
  awk -F= -v k="$1" '$1 == k { sub(/^[^=]*=/, ""); print; found=1; exit } END { exit !found }' "$CHANNEL"
}

lock_pid_now() {
  cat "$STATE/.lock" 2>/dev/null || true
}

valid_id() {
  case "${1:-}" in
    ''|*[!A-Za-z0-9_-]*) return 1 ;;
  esac
  return 0
}

# --- register -----------------------------------------------------------------

cmd_register() {
  local conv=${ANTIGRAVITY_CONVERSATION_ID:-} addr=${ANTIGRAVITY_LS_ADDRESS:-}
  local token=${ANTIGRAVITY_CSRF_TOKEN:-} exe=${ANTIGRAVITY_AGENTAPI_EXE:-}
  local lock_pid tmp
  if [ -z "$conv" ] || [ -z "$addr" ] || [ -z "$token" ]; then
    echo "agy rewake: not registered - run this from an Antigravity tool command in the primary session" >&2
    return 1
  fi
  valid_id "$conv" || { echo "agy rewake: not registered - unexpected conversation id" >&2; return 1; }
  [ -n "$exe" ] || exe=$(command -v agy 2>/dev/null || true)
  [ -n "$exe" ] && [ -x "$exe" ] || { echo "agy rewake: not registered - agy executable not found" >&2; return 1; }
  [ -d "$STATE" ] || { echo "agy rewake: not registered - state directory missing" >&2; return 1; }
  if ! fm_session_lock_owned_by_self "$STATE"; then
    echo "agy rewake: not registered - this session does not hold the home's session lock" >&2
    return 1
  fi
  lock_pid=$(lock_pid_now)
  tmp=$(umask 077; mktemp "$STATE/.agy-rewake-channel.XXXXXX") || return 1
  {
    printf 'conversation=%s\n' "$conv"
    printf 'lock_pid=%s\n' "$lock_pid"
    printf 'address=%s\n' "$addr"
    printf 'token=%s\n' "$token"
    printf 'exe=%s\n' "$exe"
  } >"$tmp" || { rm -f "$tmp"; return 1; }
  chmod 0600 "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$CHANNEL" || { rm -f "$tmp"; return 1; }
  rm -f "$STATE/.agy-rewake-asked" 2>/dev/null || true
  log "registered local wake channel"
  echo "agy rewake: registered - end your turn now; supervision continues in the background"
}

# --- ensure -------------------------------------------------------------------

channel_matches() {  # <conversation-id>
  local exe
  [ "$(channel_get conversation 2>/dev/null)" = "$1" ] || return 1
  [ "$(channel_get lock_pid 2>/dev/null)" = "$(lock_pid_now)" ] || return 1
  exe=$(channel_get exe 2>/dev/null) || return 1
  [ -x "$exe" ] || return 1
  [ -n "$(channel_get address 2>/dev/null)" ] && [ -n "$(channel_get token 2>/dev/null)" ]
}

rewaker_running() {  # <lock-pid> <conversation-id>
  local pid lpid conv
  [ -f "$PIDFILE" ] || return 1
  read -r pid lpid conv <"$PIDFILE" 2>/dev/null || return 1
  [ "$lpid" = "$1" ] && [ "$conv" = "$2" ] || return 1
  fm_pid_alive "$pid" || return 1
  ps -o command= -p "$pid" 2>/dev/null | grep -q 'fm-agy-rewake.sh run' || return 1
}

cmd_ensure() {
  local conv=${1:-} lock_pid i
  valid_id "$conv" || return 2
  channel_matches "$conv" || return 3
  lock_pid=$(lock_pid_now)
  rewaker_running "$lock_pid" "$conv" && return 0
  set -m 2>/dev/null || true
  nohup "$SCRIPT_DIR/fm-agy-rewake.sh" run "$lock_pid" "$conv" >>"$LOG" 2>&1 </dev/null &
  set +m 2>/dev/null || true
  for i in 1 2 3 4 5 6 7 8 9 10; do
    rewaker_running "$lock_pid" "$conv" && return 0
    sleep 0.5
    : "$i"
  done
  log "ensure: rewaker did not start"
  return 4
}

# --- run ----------------------------------------------------------------------

RUN_LOCK_PID=
RUN_LOCK_IDENTITY=
RUN_CONV=
ARM_PID=
ARM_OUT=

session_still_ours() {
  [ "$(lock_pid_now)" = "$RUN_LOCK_PID" ] || return 1
  fm_session_pid_alive "$RUN_LOCK_PID" || return 1
  [ "$(fm_session_pid_identity "$RUN_LOCK_PID" 2>/dev/null)" = "$RUN_LOCK_IDENTITY" ] || return 1
  [ ! -e "$STATE/.afk" ] || return 1
  [ ! -e "$CONFIG/agy-park" ] || return 1
  [ "$(channel_get conversation 2>/dev/null)" = "$RUN_CONV" ] || return 1
  fm_supervision_needed "$STATE" "$GRACE" || return 1
}

still_ours() {
  local pid
  read -r pid _ _ <"$PIDFILE" 2>/dev/null || return 1
  [ "$pid" = "$$" ] || return 1
  session_still_ours
}

release_pidfile() {
  local pid
  read -r pid _ _ <"$PIDFILE" 2>/dev/null || return 0
  [ "$pid" != "$$" ] || rm -f "$PIDFILE" 2>/dev/null
  :
}

run_cleanup() {
  [ -n "$ARM_PID" ] && kill "$ARM_PID" 2>/dev/null
  [ -n "$ARM_OUT" ] && rm -f "$ARM_OUT" 2>/dev/null
  release_pidfile
}

deliver() {  # <text>
  local addr token exe
  addr=$(channel_get address) || return 1
  token=$(channel_get token) || return 1
  exe=$(channel_get exe) || return 1
  still_ours || return 1
  release_pidfile
  ANTIGRAVITY_LS_ADDRESS=$addr ANTIGRAVITY_CSRF_TOKEN=$token ANTIGRAVITY_CONVERSATION_ID=$RUN_CONV \
    fm_run_timed 15 "$exe" agentapi send-message --title="firstmate watcher wake" "$RUN_CONV" "$1" >/dev/null 2>&1
}

cmd_run() {
  local actionable_re out wake fails=0 host_mode=0 rc tmp
  RUN_LOCK_PID=${1:-}
  RUN_CONV=${2:-}
  valid_id "$RUN_CONV" || exit 2
  fm_session_pid_valid "$RUN_LOCK_PID" || exit 2
  RUN_LOCK_IDENTITY=$(fm_session_pid_identity "$RUN_LOCK_PID" 2>/dev/null) || exit 2
  [ -n "$RUN_LOCK_IDENTITY" ] || exit 2
  trap run_cleanup EXIT
  trap 'exit 0' HUP INT TERM
  tmp=$(umask 077; mktemp "$STATE/.agy-rewake.pid.XXXXXX") || exit 1
  printf '%s %s %s\n' "$$" "$RUN_LOCK_PID" "$RUN_CONV" >"$tmp"
  mv -f "$tmp" "$PIDFILE" || exit 1
  log "run: started pid=$$ lock_pid=$RUN_LOCK_PID"

  actionable_re='^(signal:|stale:|check:|heartbeat($|:))'
  if fm_supervision_host_enabled "$CONFIG" agy; then
    host_mode=1
    actionable_re='^(signal:|stale:|check:|heartbeat($|:)|supervision-host:)'
  fi

  while still_ours; do
    ARM_OUT=$(mktemp "$STATE/.agy-rewake-output.XXXXXX") || exit 1
    if [ "$host_mode" -eq 1 ]; then
      FM_SUPERVISION_HOST_PRIMARY=agy FM_AGY_SESSION_OWNER_PID="$RUN_LOCK_PID" \
        FM_AGY_SESSION_OWNER_IDENTITY="$RUN_LOCK_IDENTITY" \
        "$SCRIPT_DIR/fm-supervision-host.sh" park >"$ARM_OUT" 2>&1 &
    else
      "$SCRIPT_DIR/fm-watch-arm.sh" >"$ARM_OUT" 2>&1 &
    fi
    ARM_PID=$!
    while kill -0 "$ARM_PID" 2>/dev/null; do
      if ! still_ours; then
        log "run: standing down pid=$$"
        exit 0
      fi
      sleep "$POLL"
    done
    rc=0
    wait "$ARM_PID" 2>/dev/null || rc=$?
    ARM_PID=
    out=$(cat "$ARM_OUT" 2>/dev/null || true)
    rm -f "$ARM_OUT" 2>/dev/null
    ARM_OUT=

    still_ours || exit 0

    if printf '%s\n' "$out" | grep -Eq "$actionable_re"; then
      if [ "$host_mode" -eq 1 ]; then
        wake=$(printf '%s\n' "$out" | awk '/^supervision-host:/ { print; next } /^(signal:|stale:|check:|heartbeat)/ && shown++ < 8')
      else
        wake=$(printf '%s\n' "$out" | grep -E '^(signal:|stale:|check:|heartbeat)' | head -8)
      fi
      if deliver "firstmate watcher wake - one supervision event needs a handling turn now.
$wake

Run bin/fm-wake-drain.sh first, handle the wake, then run its exact WAKE_ACK_REQUIRED --ack-through command. Until that post-handling acknowledgement, interruption leaves the wake durable for idempotent re-handling. The Stop hook owns watcher continuity: when the handling turn ends, the next cycle starts automatically in the background - do NOT run bin/fm-watch-arm.sh after an ordinary wake."; then
        log "run: delivered wake pid=$$"
      else
        # The wake stays durable in the queue; force re-registration so the
        # next turn end rebuilds a working channel.
        log "run: wake delivery failed pid=$$; channel cleared"
        if session_still_ours; then rm -f "$CHANNEL" 2>/dev/null; fi
      fi
      exit 0
    fi

    if [ "$host_mode" -eq 1 ] && printf '%s\n' "$out" | grep -q '^supervision-host stood down:'; then
      exit 0
    fi
    if fm_watcher_healthy "$STATE" "$WATCH" "$GRACE" "$FM_HOME"; then
      fails=0
      sleep 5
      continue
    fi
    fails=$((fails + 1))
    log "run: arm closed without a wake (rc=$rc, failure $fails): $(printf '%s' "$out" | tail -1)"
    if [ "$fails" -ge 3 ]; then
      deliver "firstmate turn-end-guard - background supervision could not establish a live watcher after 3 attempts (last: $(printf '%s' "$out" | tail -1)). Inspect the watcher startup path with bin/fm-watch-arm.sh output and docs/turnend-guard.md; the next turn end retries automatically." || true
      exit 0
    fi
    sleep 5
  done
  exit 0
}

case "${1:-}" in
  register) shift; cmd_register "$@" ;;
  ensure) shift; cmd_ensure "$@" ;;
  run) shift; cmd_run "$@" ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
