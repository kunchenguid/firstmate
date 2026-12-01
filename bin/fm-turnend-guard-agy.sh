#!/usr/bin/env bash
# Antigravity (agy) Stop-parked primary supervision hook (.agents/hooks.json).
#
# Antigravity evaluates project-local .agents/hooks.json (Stop event) at the
# end of every agent turn and awaits the hook synchronously. Like Cursor,
# Antigravity does not expose an asynchronous background rewake channel on
# Stop, so this hook parks the turn boundary on a tracked child, modeled on
# bin/fm-turnend-guard-cursor.sh:
#   - bin/fm-watch-arm.sh, or bin/fm-supervision-host.sh park when the home
#     runs the supervision host (fm_supervision_host_enabled ... agy).
#   - The child is polled every FM_AGY_PARK_POLL seconds (default 2) and the
#     park waits on it under the 28800s hooks.json timeout, so an idle cycle
#     spends no model turn. Only when FM_AGY_PARK_TIMEOUT is set to a positive
#     number of seconds, and that total wait across every attempt passes with
#     the child still running, is the child stopped and
#     {"decision":"continue","reason":"[supervision-park] ..."} returned so the
#     next turn boundary parks again.
#   - An actionable close (a signal:/stale:/check:/heartbeat line, or a
#     supervision-host: line in host mode) resets state/.turnend-blocks and
#     returns {"decision":"continue","reason":"<wake>"} on stdout.
#   - A non-actionable close beside a verified healthy watcher, or a host that
#     stood down, ends the turn with {}.
#   - When the park cannot establish supervision after bounded attempts, the
#     shared bin/fm-turnend-guard.sh --agy owns the bounded repair nag.
#
# Guard rails before parking:
#   - Stand down in crewmate/scout linked worktrees (fm_primary_scope_matches).
#   - Pass through non-normal terminationReason values (anything non-empty
#     other than NO_TOOL_CALL) with {} without parking.
#   - Verify session-lock ownership via bin/fm-session-lock-lib.sh so a
#     read-only or foreign session never steals supervision.
#   - At executionNum == the loop ceiling (default 180, overridable via
#     FM_AGY_TURNEND_LOOP_CEILING) with supervision still needed, return one
#     loud ceiling notice; past the ceiling, pass through with {}.
#   - Record a unique claim in state/.agy-park-owner before parking and yield
#     cleanly with {} if a newer Stop hook superseded this park while waiting.
#   - Yield cleanly with {} when the captain submits a prompt while Stop is
#     parked. Unlike Cursor, Antigravity queues mid-park user input behind the
#     running synchronous Stop hook without firing a concurrent turn or
#     overwriting state/.agy-park-owner, and holds transcript flushes until
#     Stop exits; while parked, poll both the running agy process's CLI log
#     (three independent conversationId-scoped user-message markers verified on
#     agy 1.5.20) and transcriptPath (new USER_INPUT lines for future builds)
#     from byte offsets snapshotted before arm launch so any queued captain
#     input stops the park child and yields within FM_AGY_PARK_POLL seconds.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
GRACE=${FM_GUARD_GRACE:-300}
WATCH="$SCRIPT_DIR/fm-watch.sh"
ARM_ATTEMPTS=2

POLL=${FM_AGY_PARK_POLL:-2}
PARK_TIMEOUT=${FM_AGY_PARK_TIMEOUT:-0}
LOOP_CEILING=${FM_AGY_TURNEND_LOOP_CEILING:-180}
case "$POLL" in ''|*[!0-9]*|0) POLL=2 ;; esac
case "$PARK_TIMEOUT" in ''|*[!0-9]*) PARK_TIMEOUT=0 ;; esac
case "$LOOP_CEILING" in ''|*[!0-9]*|0) LOOP_CEILING=180 ;; esac

allow_stop() {
  printf '{}\n'
  exit 0
}

continue_turn() {  # <reason>
  jq -cn --arg r "$1" '{decision:"continue",reason:$r}'
  exit 0
}

# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
# shellcheck source=bin/fm-supervision-lib.sh
. "$SCRIPT_DIR/fm-supervision-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-supervision-engine-lib.sh
. "$SCRIPT_DIR/fm-supervision-engine-lib.sh"

PAYLOAD=$(cat 2>/dev/null || true)
[ -n "$PAYLOAD" ] || allow_stop
command -v jq >/dev/null 2>&1 || allow_stop

fm_primary_scope_matches "$FM_ROOT" "$STATE" || allow_stop

TERM_REASON=$(printf '%s' "$PAYLOAD" | jq -r '.terminationReason // empty' 2>/dev/null || true)
if [ -n "$TERM_REASON" ] && [ "$TERM_REASON" != "NO_TOOL_CALL" ]; then
  allow_stop
fi

EXEC_NUM=$(printf '%s' "$PAYLOAD" | jq -r 'if (.executionNum | type) == "number" then (.executionNum | floor | tostring) else "" end' 2>/dev/null || true)
CONVERSATION_ID=$(printf '%s' "$PAYLOAD" | jq -r '.conversationId // empty' 2>/dev/null || true)
case "$CONVERSATION_ID" in ''|*[!A-Za-z0-9._-]*) CONVERSATION_ID= ;; esac
TRANSCRIPT_PATH=$(printf '%s' "$PAYLOAD" | jq -r '.transcriptPath // empty' 2>/dev/null || true)
ARTIFACT_DIR=$(printf '%s' "$PAYLOAD" | jq -r '.artifactDirectoryPath // empty' 2>/dev/null || true)

# Snapshot the agy log and transcript offsets first, before any setup that can
# take time (lock acquisition, supervision checks), so a captain prompt queued
# while this Stop hook is still starting is not mistaken for old input.
file_byte_size() {  # <path>
  local sz
  [ -n "$1" ] && [ -f "$1" ] && [ -r "$1" ] || { printf '0\n'; return 0; }
  sz=$(wc -c < "$1" 2>/dev/null || printf '0')
  sz=${sz//[[:space:]]/}
  case "$sz" in ''|*[!0-9]*) sz=0 ;; esac
  printf '%s\n' "$sz"
}

resolve_agy_app_data_dir() {
  local d
  if [ -n "$ARTIFACT_DIR" ]; then
    d=$(dirname "$ARTIFACT_DIR")
    if [ "$(basename "$d")" = "brain" ]; then
      dirname "$d"
      return 0
    fi
  fi
  if [ -n "$TRANSCRIPT_PATH" ]; then
    case "$TRANSCRIPT_PATH" in
      */brain/*/.system_generated/logs/*)
        printf '%s\n' "${TRANSCRIPT_PATH%%/brain/*}"
        return 0
        ;;
    esac
  fi
  return 1
}

resolve_agy_log_file() {
  local agy_pid='' pid comm fd target best f
  # Use the innermost agy ancestor (first matching pid from fm_harness_ancestry_pids),
  # not fm_harness_ancestry_pid (which returns the outermost harness when nested).
  while IFS= read -r pid; do
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    comm=$(fm_ps_comm "$pid" 2>/dev/null || true)
    comm=${comm##*/}
    comm=${comm%.exe}
    if [ "$comm" = "agy" ]; then
      agy_pid=$pid
      break
    fi
  done < <(fm_harness_ancestry_pids 2>/dev/null || true)
  if [ -n "$agy_pid" ]; then
    for fd in 2 1; do
      if [ -L "/proc/$agy_pid/fd/$fd" ]; then
        target=$(readlink "/proc/$agy_pid/fd/$fd" 2>/dev/null || true)
        case "$target" in
          *.log)
            if [ -f "$target" ] && [ -r "$target" ]; then
              printf '%s\n' "$target"
              return 0
            fi
            ;;
        esac
      fi
    done
    if [ ! -d "/proc/$agy_pid/fd" ] && command -v lsof >/dev/null 2>&1; then
      while IFS= read -r target; do
        case "$target" in
          *.log)
            if [ -f "$target" ] && [ -r "$target" ]; then
              printf '%s\n' "$target"
              return 0
            fi
            ;;
        esac
      done < <(lsof -a -p "$agy_pid" -d 1,2 -Fn 2>/dev/null | sed -n 's/^n//p')
    fi
  fi
  [ -n "$APP_DATA_DIR" ] || return 1
  if [ -n "$CONVERSATION_ID" ] && [ -d "$APP_DATA_DIR/log" ]; then
    best=
    for f in "$APP_DATA_DIR"/log/cli-*.log; do
      [ -f "$f" ] && [ -r "$f" ] || continue
      grep -Fq -- "$CONVERSATION_ID" "$f" 2>/dev/null || continue
      if [ -z "$best" ] || [ "$f" -nt "$best" ]; then
        best=$f
      fi
    done
    if [ -n "$best" ]; then
      printf '%s\n' "$best"
      return 0
    fi
  fi
  if [ -f "$APP_DATA_DIR/cli.log" ] && [ -r "$APP_DATA_DIR/cli.log" ]; then
    printf '%s\n' "$APP_DATA_DIR/cli.log"
    return 0
  fi
  return 1
}

APP_DATA_DIR=$(resolve_agy_app_data_dir 2>/dev/null || true)
AGY_LOG_FILE=$(resolve_agy_log_file 2>/dev/null || true)
AGY_LOG_OFFSET=$(file_byte_size "$AGY_LOG_FILE")
TRANSCRIPT_OFFSET=$(file_byte_size "$TRANSCRIPT_PATH")

# Read bytes appended to <file> since <offset>, keeping only complete lines: sets
# NEW_LINES to the text through the last newline and NEW_OFFSET just past it, so
# a record still being written is re-read whole on a later poll. The trailing
# x keeps command substitution from stripping newlines before byte counting.
read_new_lines() {  # <file> <offset>
  local raw partial total
  raw=$(tail -c "+$(($2 + 1))" "$1" 2>/dev/null; printf x)
  raw=${raw%x}
  partial=${raw##*$'\n'}
  NEW_LINES=${raw%"$partial"}
  total=$(printf '%s' "$NEW_LINES" | wc -c)
  total=${total//[[:space:]]/}
  NEW_OFFSET=$(($2 + total))
}

captain_input_queued() {
  local cur tcur
  # Signal 1: agy CLI log (verified live on agy 1.5.20). A prompt submitted
  # while Stop is parked logs three independent conversationId-scoped lines
  # immediately before Stop exits; any one of them triggers a clean yield.
  if [ -n "$CONVERSATION_ID" ] && [ -n "$AGY_LOG_FILE" ] && [ -f "$AGY_LOG_FILE" ] && [ -r "$AGY_LOG_FILE" ]; then
    cur=$(file_byte_size "$AGY_LOG_FILE")
    if [ "$cur" -lt "$AGY_LOG_OFFSET" ]; then
      AGY_LOG_OFFSET=0
    fi
    if [ "$cur" -gt "$AGY_LOG_OFFSET" ]; then
      read_new_lines "$AGY_LOG_FILE" "$AGY_LOG_OFFSET"
      AGY_LOG_OFFSET=$NEW_OFFSET
      if printf '%s' "$NEW_LINES" | grep -F -- "$CONVERSATION_ID" 2>/dev/null \
        | grep -Eq 'Forwarding mid-turn user message|Sending user message to conversation |SEND_USER_CASCADE_MESSAGE_LATENCY'; then
        return 0
      fi
    fi
  fi
  # Signal 2: structural transcript signal for builds that flush queued
  # USER_INPUT records to transcriptPath while Stop is still running.
  if [ -n "$TRANSCRIPT_PATH" ] && [ -f "$TRANSCRIPT_PATH" ] && [ -r "$TRANSCRIPT_PATH" ]; then
    tcur=$(file_byte_size "$TRANSCRIPT_PATH")
    if [ "$tcur" -lt "$TRANSCRIPT_OFFSET" ]; then
      TRANSCRIPT_OFFSET=0
    fi
    if [ "$tcur" -gt "$TRANSCRIPT_OFFSET" ]; then
      read_new_lines "$TRANSCRIPT_PATH" "$TRANSCRIPT_OFFSET"
      TRANSCRIPT_OFFSET=$NEW_OFFSET
      if printf '%s' "$NEW_LINES" | jq -R -s -e 'split("\n") | any(fromjson? | type == "object" and .type == "USER_INPUT")' >/dev/null 2>&1; then
        return 0
      fi
    fi
  fi
  return 1
}

if ! fm_session_lock_owned_by_self "$STATE"; then
  LOCK_PID=$(cat "$STATE/.lock" 2>/dev/null || true)
  fm_session_pid_valid "$LOCK_PID" || allow_stop
  fm_harness_pid_alive "$LOCK_PID" && allow_stop
  "$SCRIPT_DIR/fm-lock.sh" >/dev/null 2>&1 || allow_stop
  fm_session_lock_owned_by_self "$STATE" || allow_stop
fi

# Away mode owns the watcher and its own triage; never park and never wake.
[ -e "$STATE/.afk" ] && allow_stop

# The ceiling bounds hook-driven turns. Reaching it while supervision is still
# needed is told once, loudly, instead of supervision going quiet unannounced.
if [ -n "$EXEC_NUM" ] && [ "$EXEC_NUM" -ge "$LOOP_CEILING" ]; then
  [ "$EXEC_NUM" -eq "$LOOP_CEILING" ] || allow_stop
  fm_supervision_needed "$STATE" "$GRACE" || allow_stop
  continue_turn "FIRSTMATE SUPERVISION FOLLOW-UP CEILING REACHED - this session has taken $EXEC_NUM consecutive hook-driven turns, so automatic wake delivery stops here to bound the loop. Queued wakes stay durable: run bin/fm-wake-drain.sh, handle them, and run its exact WAKE_ACK_REQUIRED command. Supervision resumes automatically at the next turn end after the captain's next message."
fi

if ! fm_supervision_needed "$STATE" "$GRACE"; then
  rm -f "$STATE/.turnend-blocks" 2>/dev/null || true
  allow_stop
fi

mkdir -p "$STATE" 2>/dev/null || true
PARK_OWNER_FILE="$STATE/.agy-park-owner"
PARK_OWNER="$$:$(date +%s):${RANDOM:-0}"
printf '%s\n' "$PARK_OWNER" > "$PARK_OWNER_FILE"

park_still_ours() {
  [ "$(cat "$PARK_OWNER_FILE" 2>/dev/null || true)" = "$PARK_OWNER" ]
}

ARM_OUT=
ARM_PID=
ACTIONABLE=0
HEALTHY=0
HOST_MODE=0
ACTIONABLE_RE='^(signal:|stale:|check:|heartbeat($|:))'
if fm_supervision_host_enabled "$CONFIG" agy; then
  HOST_MODE=1
  ACTIONABLE_RE='^(signal:|stale:|check:|heartbeat($|:)|supervision-host:)'
fi

# shellcheck disable=SC2317,SC2329 # Invoked by EXIT trap and yield paths.
stop_arm_child() {
  local i=0
  [ -n "$ARM_PID" ] || return 0
  kill "$ARM_PID" 2>/dev/null || true
  while kill -0 "$ARM_PID" 2>/dev/null && [ "$i" -lt 20 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  if ! kill -0 "$ARM_PID" 2>/dev/null; then
    wait "$ARM_PID" 2>/dev/null || true
  fi
  ARM_PID=
}

# Never leave a park child or its capture file behind, on any exit path.
trap 'stop_arm_child; [ -n "$ARM_OUT" ] && rm -f "$ARM_OUT" 2>/dev/null; :' EXIT

waited=0
attempt=0
while [ "$attempt" -lt "$ARM_ATTEMPTS" ]; do
  [ "$PARK_TIMEOUT" -eq 0 ] || [ "$waited" -lt "$PARK_TIMEOUT" ] || break
  attempt=$((attempt + 1))
  # A prompt queued during setup or a prior attempt yields before any arm starts.
  captain_input_queued && allow_stop
  ARM_OUT=$(mktemp "$STATE/.agy-park-output.XXXXXX") || { ARM_OUT=; break; }
  if [ "$HOST_MODE" -eq 1 ]; then
    FM_SUPERVISION_HOST_PRIMARY=agy "$SCRIPT_DIR/fm-supervision-host.sh" park >"$ARM_OUT" 2>&1 &
  else
    "$SCRIPT_DIR/fm-watch-arm.sh" >"$ARM_OUT" 2>&1 &
  fi
  ARM_PID=$!
  while kill -0 "$ARM_PID" 2>/dev/null; do
    # Stand down when a newer Stop claimed the baton, the session lock moved,
    # away mode started, or the captain queued a prompt behind this Stop hook.
    if ! park_still_ours || ! fm_session_lock_owned_by_self "$STATE" || [ -e "$STATE/.afk" ] || captain_input_queued; then
      stop_arm_child
      allow_stop
    fi
    if [ "$PARK_TIMEOUT" -gt 0 ] && [ "$waited" -ge "$PARK_TIMEOUT" ]; then
      stop_arm_child
      continue_turn "[supervision-park] No actionable wake arrived within ${PARK_TIMEOUT}s while supervision is still needed. End your turn briefly so the Antigravity Stop hook can re-park on the next turn boundary."
    fi
    sleep "$POLL"
    waited=$((waited + POLL))
  done
  HOST_RC=0
  wait "$ARM_PID" 2>/dev/null || HOST_RC=$?
  ARM_PID=

  park_still_ours || allow_stop
  [ -e "$STATE/.afk" ] && allow_stop
  captain_input_queued && allow_stop

  if grep -Eq "$ACTIONABLE_RE" "$ARM_OUT" 2>/dev/null; then
    ACTIONABLE=1
    break
  fi

  if [ "$HOST_MODE" -eq 1 ]; then
    # The host stood down because this session no longer owns supervision.
    grep -q '^supervision-host stood down:' "$ARM_OUT" 2>/dev/null && allow_stop
    # A host that died without a close is retried so the next host can stop
    # what it left and own a fresh cycle.
    if [ "$HOST_RC" -gt 128 ] || [ ! -s "$ARM_OUT" ]; then
      rm -f "$ARM_OUT" 2>/dev/null
      ARM_OUT=
      continue
    fi
  fi

  # A non-actionable close is benign when another verified watcher already owns
  # this home and is still beating inside the shared grace window.
  if fm_watcher_healthy "$STATE" "$WATCH" "$GRACE" "$FM_HOME"; then
    HEALTHY=1
    break
  fi
  [ "$attempt" -lt "$ARM_ATTEMPTS" ] || break
  rm -f "$ARM_OUT" 2>/dev/null
  ARM_OUT=
done

if [ "$ACTIONABLE" -eq 1 ]; then
  if [ "$HOST_MODE" -eq 1 ]; then
    WAKE=$(awk '/^supervision-host:/ { print; next } /^(signal:|stale:|check:|heartbeat)/ && shown++ < 8' "$ARM_OUT" 2>/dev/null)
  else
    WAKE=$(grep -E '^(signal:|stale:|check:|heartbeat)' "$ARM_OUT" 2>/dev/null | head -8)
  fi
  rm -f "$STATE/.turnend-blocks" 2>/dev/null || true
  continue_turn "firstmate watcher wake - one supervision event needs a handling turn now.
$WAKE

Run bin/fm-wake-drain.sh first, handle the wake, then run its exact WAKE_ACK_REQUIRED --ack-through command. Until that post-handling acknowledgement, interruption leaves the wake durable for idempotent re-handling. This Stop hook owns watcher continuity: when the handling turn ends, the next needed cycle parks automatically - do NOT run bin/fm-watch-arm.sh after an ordinary wake."
fi

# The need may have vanished while parked: nothing left to supervise.
if ! fm_supervision_needed "$STATE" "$GRACE"; then
  rm -f "$STATE/.turnend-blocks" 2>/dev/null || true
  allow_stop
fi

if [ "$HEALTHY" -eq 1 ]; then
  rm -f "$STATE/.turnend-blocks" 2>/dev/null || true
  allow_stop
fi

# The park could not establish supervision: the shared guard owns the bounded
# repair nag and its {} fail-open.
printf '%s' "$PAYLOAD" | "$SCRIPT_DIR/fm-turnend-guard.sh" --agy
exit 0
