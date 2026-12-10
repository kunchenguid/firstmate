#!/usr/bin/env bash
# fm-supervision-handoff.sh <token|--sweep> <predecessor-arm-pid>
# Private Claude host hand-back owner, enabled by config/supervision-handoff-ack.
# --sweep, enabled by config/supervision-midturn-sweep, is the same arm
# replacement with no pending token and no delivery: the host starts it at a
# main-only pass-through so check sweeps keep running while main's turn lasts,
# their results stay in the durable wake queue, and the next host stops it and
# takes over its recorded arm exactly as below.
# The host queues check: supervision-handoff:<token> and starts this detached
# child before returning its close. Only main's sequence-bound wake-drain ack
# removes .supervision-handoff-pending. Until then this owner replaces each
# closed one-shot arm and retries a record-backed watcher doorbell every 300s
# (FM_SUPERVISION_HANDOFF_RETRY_SECONDS). A retry never consumes queued work.
# .supervision-handoff-owner records this process's pid and identity. The next
# host stops it before taking over the arm recorded in .supervision-host-left.
# Ack and TERM both leave that verified arm for the next park, not a second arm.
#
# Automatic delivery is restricted to the inherited terminal on Claude, proven
# through the transport the terminal itself declares: TMUX_PANE for tmux,
# HERDR_ENV+HERDR_PANE_ID+HERDR_SESSION for herdr (a named session's pane,
# including the fm-remote session remote homes run under), or
# HC_SESSION+HC_TERMINAL_ID+HC_TERMINAL_SOCKET for hc. On tmux the pane's
# pid must be an ancestor of the pinned session-lock pid and that session must
# still be in the terminal's foreground group; on herdr the pane's own
# process-info must show the same ancestor-or-self and foreground-group facts
# for the pinned pid, and the pane's registered agent identity must be claude.
# On hc the inherited socket must be the live socket of the named core, and
# the pinned Claude process must share the reported foreground process group.
# The agent must be idle (hc reports idle or done) and the composer must be
# positively empty. All other endpoints retain the queued wake and keep
# watching but need a normal turn or human message to resume main. No terminal
# text proves acknowledgement. Busy, unknown, or pending input defers the
# send. The hc adapter rechecks the native state and never retries Enter after
# an unconfirmed hand-back submission.
# Removing the opt-in, losing the pinned session, or entering daemon-backed
# away mode stops retries and leaves the current arm for its next owner.
set -u
umask 077
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:?}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-operational-input.sh
. "$SCRIPT_DIR/fm-operational-input.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-supervision-engine-lib.sh
. "$SCRIPT_DIR/fm-supervision-engine-lib.sh"
fm_backend_source tmux || exit 1
# Delivery transport: only the pane identity the pane runtime injected is
# trusted, following bin/fm-supervisor-target-lib.sh's nesting order. An
# explicit target variable is deliberately NOT honored - the handoff must
# never deliver to a pane another home or a stray environment configured.
TRANSPORT=
HERDR_TARGET=
HC_TARGET=
if [ -n "${TMUX_PANE:-}" ]; then
  TRANSPORT=tmux
elif [ "${HERDR_ENV:-}" = 1 ] && [ -n "${HERDR_PANE_ID:-}" ]; then
  if [ -n "${HERDR_SESSION:-}" ]; then
    fm_backend_source herdr || exit 1
    TRANSPORT=herdr
    HERDR_TARGET="$HERDR_SESSION:$HERDR_PANE_ID"
  fi
elif [ "${TERM_PROGRAM:-}" = rex ] && [ -n "${REX_BLOCK:-}" ]; then
  : # Rex may itself be nested inside an hc terminal.
elif [ -n "${HC_SESSION:-}" ] && [ -n "${HC_TERMINAL_ID:-}" ] && [ -n "${HC_TERMINAL_SOCKET:-}" ]; then
  fm_backend_source hc || exit 1
  TRANSPORT=hc
  HC_TARGET="$HC_SESSION:$HC_TERMINAL_ID"
fi
TOKEN=${1:-}
PREDECESSOR=${2:-}
FLAG=supervision-handoff-ack
SWEEP=0
if [ "$TOKEN" = --sweep ]; then
  FLAG=supervision-midturn-sweep
  SWEEP=1
fi
case "$TOKEN" in ''|*[!A-Za-z0-9._-]*) exit 2 ;; esac
case "$PREDECESSOR" in ''|*[!0-9]*) exit 2 ;; esac
PENDING="$STATE/.supervision-handoff-pending"
OWNER="$STATE/.supervision-handoff-owner"
LEFT="$STATE/.supervision-host-left"
LOG="$STATE/.supervision-handoff.log"
GRACE=${FM_GUARD_GRACE:-$(fm_poll_derived_grace)}
RETRY=${FM_SUPERVISION_HANDOFF_RETRY_SECONDS:-300}
case "$RETRY" in ''|0*|*[!0-9]*) RETRY=300 ;; esac
fm_session_lock_owned_by_self "$STATE" || exit 1
[ "$SWEEP" -eq 1 ] || [ "$(cat "$PENDING" 2>/dev/null)" = "$TOKEN" ] || exit 1
SESSION=$(cat "$STATE/.lock" 2>/dev/null) || exit 1
SESSION_ID=$(fm_pid_identity "$SESSION") || exit 1
[ -n "$SESSION_ID" ] || exit 1
ARM=
OUT=
ARM_RECORDED=0
READY_PRINTED=0
IDENTITY=$(fm_pid_identity "$$") || exit 1
tmp=$(mktemp "$OWNER.XXXXXX") || exit 1
printf '%s\t%s\n' "$$" "$IDENTITY" > "$tmp" && mv -f "$tmp" "$OWNER" || exit 1

# shellcheck disable=SC2329 # EXIT trap.
cleanup() {
  if [ -n "$ARM" ]; then
    if [ "$ARM_RECORDED" -eq 1 ]; then
      disown "$ARM" 2>/dev/null || true
    else
      kill -TERM "$ARM" 2>/dev/null || true
      wait "$ARM" 2>/dev/null || true
    fi
  fi
  [ -z "$OUT" ] || rm -f "$OUT"
  [ "$(cut -f1 "$OWNER" 2>/dev/null)" != "$$" ] || rm -f "$OWNER"
}
trap cleanup EXIT
trap 'exit 0' TERM INT

session_owned() {
  [ "$(cat "$STATE/.lock" 2>/dev/null)" = "$SESSION" ] \
    && fm_pid_alive "$SESSION" \
    && [ "$(fm_pid_identity "$SESSION" 2>/dev/null)" = "$SESSION_ID" ]
}

hc_delivery_ready() {  # <target> -> native settled status, against the pinned $SESSION
  local target=$1 record fields native foreground pgid tpgid fg_pgid
  fm_harness_pid_alive "$SESSION" && [ "$FM_HARNESS_IS_CLAUDE" -eq 1 ] || return 1
  record=$(fm_backend_hc_get "$target") || return 1
  fields=$(jq -er --arg address "${target#*:}" '
    select(.address == $address and .state == "live")
    | [(.status.state | strings), (.foreground.pid | select(type == "number" and . > 0 and floor == .))]
    | select(length == 2) | @tsv
  ' <<< "$record" 2>/dev/null) || return 1
  IFS=$'\t' read -r native foreground <<< "$fields"
  [ "$(fm_backend_hc_classify_status "$native")" = idle ] || return 1
  read -r pgid tpgid < <(LC_ALL=C ps -o pgid=,tpgid= -p "$SESSION" 2>/dev/null) || return 1
  read -r fg_pgid < <(LC_ALL=C ps -o pgid= -p "$foreground" 2>/dev/null) || return 1
  [ "$pgid" -gt 0 ] 2>/dev/null && [ "$pgid" = "$tpgid" ] && [ "$pgid" = "$fg_pgid" ] || return 1
  [ "$(fm_backend_hc_composer_state "$target" 2>/dev/null)" = empty ] || return 1
  printf '%s' "$native"
}

retry_delivery() {
  local pane_pid ancestor message verdict=deferred tmp pgid tpgid
  local target proven=0 agent_out h_session h_pane hc_socket hc_status
  # No fallback target: a guessed pane can belong to another home.
  if session_owned; then
    case "$TRANSPORT" in
      tmux)
        target=$TMUX_PANE
        pane_pid=$(tmux display-message -p -t "$TMUX_PANE" '#{pane_pid}' 2>/dev/null) || pane_pid=
        ancestor=$SESSION
        case "$pane_pid" in ''|*[!0-9]*) ancestor= ;; esac
        while [ -n "$ancestor" ] && [ "$ancestor" != 1 ] && [ "$ancestor" != "$pane_pid" ]; do
          ancestor=$(ps -o ppid= -p "$ancestor" 2>/dev/null | tr -d ' ')
        done
        read -r pgid tpgid < <(ps -o pgid=,tpgid= -p "$SESSION" 2>/dev/null) || pgid=
        if [ -n "$ancestor" ] && [ "$ancestor" = "$pane_pid" ] \
          && [ -n "$pgid" ] && [ "$pgid" = "$tpgid" ] && [ "$pgid" -gt 0 ] 2>/dev/null \
          && fm_harness_pid_alive "$SESSION" \
          && [ "$(fm_pane_busy_state "$TMUX_PANE" claude 2>/dev/null)" = idle ] \
          && [ "$(fm_backend_composer_state tmux "$TMUX_PANE" 2>/dev/null)" = empty ]; then
          proven=1
        fi
        ;;
      herdr)
        target=$HERDR_TARGET
        if fm_backend_herdr_parse_target "$target" \
          && [ "$(fm_backend_herdr_server_running_state "$FM_BACKEND_HERDR_SESSION")" = running ]; then
          h_session=$FM_BACKEND_HERDR_SESSION
          h_pane=$FM_BACKEND_HERDR_PANE
          # One read carries both halves of the registered-identity proof: the
          # pane's agent must be claude, and any session binding it carries
          # must be claude's own - a foreign label or binding never delivers.
          agent_out=$(fm_backend_herdr_cli "$h_session" agent get "$h_pane" 2>/dev/null) || agent_out=
          if fm_backend_herdr_pane_owns_session "$h_session" "$h_pane" "$SESSION" \
            && [ "$(printf '%s' "$agent_out" | jq -r '.result.agent.agent // empty' 2>/dev/null)" = claude ] \
            && printf '%s' "$agent_out" | jq -er '(.result.agent.agent_session.agent // "claude") == "claude"' >/dev/null 2>&1 \
            && fm_harness_pid_alive "$SESSION" \
            && [ "$(fm_backend_herdr_busy_state "$target" 2>/dev/null)" = idle ] \
            && [ "$(fm_backend_herdr_rendered_busy_state "$target" claude 2>/dev/null)" = idle ] \
            && [ "$(fm_backend_composer_state herdr "$target" 2>/dev/null)" = empty ]; then
            proven=1
          fi
        fi
        ;;
      hc)
        target=$HC_TARGET
        # The same address can name different terminals on different cores.
        # Check routing before the first CLI call, then pin the verified socket
        # for all reads and the send, including any reads inside the adapter.
        if fm_backend_hc_parse_target "$target"; then
          hc_socket=$(fm_backend_detect_hc_core_sock)
          if [[ "$HC_TERMINAL_SOCKET" = /* && "$HC_TERMINAL_SOCKET" -ef "$hc_socket" ]]; then
            if hc_status=$(FM_HC_SOCKET="$HC_TERMINAL_SOCKET" FM_BACKEND_HC_LIVE_ONLY=1 hc_delivery_ready "$target"); then
              proven=1
            fi
          fi
        fi
        ;;
    esac
  fi
  if [ "$proven" -eq 1 ] \
    && session_owned && [ "$(cat "$PENDING" 2>/dev/null)" = "$TOKEN" ]; then
    if fm_operational_record_write "$STATE" watcher \
      'check: supervision-handoff - the host hand-back is still unacknowledged. Run bin/fm-wake-drain.sh, handle its queued work, and run its exact WAKE_ACK_REQUIRED command. This is automatic supervision, not a captain return.' message; then
      if [ "$TRANSPORT" = hc ]; then
        verdict=$(FM_HC_SOCKET="$HC_TERMINAL_SOCKET" FM_BACKEND_HC_LIVE_ONLY=1 \
          fm_backend_hc_send_text_submit "$target" "$message" 1 0.2 0.2 "" "$hc_status" 2>/dev/null) || verdict=unconfirmed
      else
        verdict=$(fm_backend_send_text_submit "$TRANSPORT" "$target" "$message" 2 0.2 0.2 2>/dev/null) || verdict=unconfirmed
      fi
    fi
  fi
  printf '%s\tretry\t%s\t%s\n' "$(date +%s)" "$TOKEN" "$verdict" >> "$LOG"
  if [ "$(wc -l < "$LOG")" -gt 200 ]; then
    tmp=$(mktemp "$LOG.XXXXXX") || return 0
    tail -100 "$LOG" > "$tmp" && mv -f "$tmp" "$LOG"
  fi
}

keep_owning() {
  session_owned && [ -e "$CONFIG/$FLAG" ] && [ ! -e "$STATE/.afk" ] \
    && { [ "$SWEEP" -eq 0 ] || fm_supervision_host_enabled "$CONFIG" claude; }
}

NEXT_RETRY=$((SECONDS + RETRY))
while keep_owning; do
  OUT=$(mktemp "$STATE/.supervision-handoff-arm.XXXXXX") || exit 1
  # The arm must survive both this owner and the original hook's process group.
  set -m
  FM_WATCH_PREDECESSOR_ARM_PID="$PREDECESSOR" nohup "$SCRIPT_DIR/fm-watch-arm.sh" > "$OUT" 2>&1 </dev/null &
  ARM=$!
  ARM_RECORDED=0
  set +m
  deadline=$((SECONDS + ${FM_SUPERVISION_HOST_READY_TIMEOUT:-25}))
  while ! fm_watcher_healthy "$STATE" "$SCRIPT_DIR/fm-watch.sh" "$GRACE" "$FM_HOME" \
    || ! grep -Eq '^watcher: (started|attached) pid=[0-9]+' "$OUT"; do
    if ! fm_pid_alive "$ARM" || [ "$SECONDS" -ge "$deadline" ]; then
      kill -TERM "$ARM" 2>/dev/null || true
      wait "$ARM" 2>/dev/null || true
      exit 1
    fi
    sleep 0.2
  done
  identity=$(fm_pid_identity "$ARM") || exit 1
  tmp=$(mktemp "$LEFT.XXXXXX") || exit 1
  printf '%s\t%s\n' "$ARM" "$identity" > "$tmp" && mv -f "$tmp" "$LEFT" || exit 1
  [ -f "$LEFT" ] && [ ! -L "$LEFT" ] \
    && [ "$(cat "$LEFT")" = "$ARM"$'\t'"$identity" ] || exit 1
  ARM_RECORDED=1
  if [ "$READY_PRINTED" -eq 0 ]; then
    grep -E -m1 '^watcher: (started|attached) pid=[0-9]+' "$OUT"
    READY_PRINTED=1
  fi
  while fm_pid_alive "$ARM"; do
    # Hand-back checks its token only here, so an acknowledgement that lands
    # between arms still leaves the verified replacement running.
    [ "$SWEEP" -eq 1 ] || [ "$(cat "$PENDING" 2>/dev/null)" = "$TOKEN" ] || exit 0
    keep_owning || exit 0
    if [ "$SWEEP" -eq 0 ] && [ "$SECONDS" -ge "$NEXT_RETRY" ]; then
      retry_delivery
      NEXT_RETRY=$((SECONDS + RETRY))
    fi
    sleep 1
  done
  wait "$ARM" 2>/dev/null || true
  PREDECESSOR=$ARM
  ARM=
  rm -f "$OUT"
  OUT=
done
