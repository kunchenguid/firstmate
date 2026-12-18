#!/usr/bin/env bash
# Execute one tracked Firstmate command in a configured remote secondmate home.
#
# Usage:
#   fm-on.sh [--stdin] <secondmate-id|unambiguous-ssh-alias> <fm-command> [args...]
#
# Routes come only from remote records in data/secondmates.md. A record names an
# SSH config alias, remote Firstmate code root, and remote FM_HOME. A host alias
# may be used directly only when exactly one record selects it; an ambiguous
# alias is refused. The command must be a genuine executable in this checkout's
# bin/fm-*.sh namespace. No per-command table exists.
#
# argv is encoded as one NUL-delimited stream and passed through the fixed
# fm-remote-entrypoint.sh. The remote command's stdin is /dev/null by default,
# because remote staging captures stdin to EOF and an open caller stream would
# block staging indefinitely; a payload caller passes --stdin to forward its
# own stream as the job's bounded input. Parent-accounted supervisor launch or
# relaunch input is the matching dispatched holder read from the seat owner,
# instead of caller stdin. stdout and stderr remain separate, and
# ssh's exit status is returned unchanged. OpenSSH never receives an auto-retry
# instruction here. Exit 255 therefore means unavailable transport or unknown
# remote completion and must be reconciled by the semantic caller, never
# blindly repeated by this layer.
#
# The SSH alias keeps normal public-key and strict host-key policy in ~/.ssh.
# This command explicitly disables agent forwarding, forwarding setup, and
# configured SendEnv patterns. The shared fm-remote-job-lib.sh header owns
# the remote command's child environment contract.
#
# ServerAliveInterval/ServerAliveCountMax arm dead-peer detection so a vanished
# peer (a reboot, a dropped link) becomes a bounded ssh failure (exit 255)
# instead of an indefinite hang on a half-open TCP connection. The remote
# sshd answers keepalive probes independently of whatever the remote command
# is doing, so a legitimately long-but-alive remote command is never falsely
# killed. FM_SSH_ALIVE_INTERVAL and FM_SSH_ALIVE_COUNT_MAX override the
# defaults (15 seconds and 3, respectively); the worst-case detection window
# is roughly interval * count.
# ConnectTimeout (default 15 s, overridden by FM_SSH_CONNECT_TIMEOUT) bounds
# TCP connect and banner exchange so an unreachable or offline host fails fast.
# Nonempty overrides must be positive integers; unset or empty values use the
# defaults.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
REG="$DATA/secondmates.md"
PROTOCOL=1

# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"

die() { printf 'error: %s\n' "$1" >&2; exit 1; }
usage() { sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

encode_base64() {
  base64 | tr -d '\n'
}

STDIN_MODE=closed
if [ "${1:-}" = --stdin ]; then
  STDIN_MODE=caller
  shift
fi
[ "$#" -ge 2 ] || usage
ROUTE=$1
COMMAND=$2
shift 2

case "$ROUTE" in ''|-*|*[!A-Za-z0-9._-]*) die "remote route must be a safe secondmate id or SSH alias: $ROUTE" ;; esac
case "$COMMAND" in
  fm-*.sh) ;;
  *) die "remote command must be a basename in the fm-*.sh namespace: $COMMAND" ;;
esac
case "$COMMAND" in */*|*..*) die "remote command must not contain a path or traversal: $COMMAND" ;; esac
LOCAL_COMMAND="$FM_ROOT/bin/$COMMAND"
[ -f "$LOCAL_COMMAND" ] && [ ! -L "$LOCAL_COMMAND" ] && [ -x "$LOCAL_COMMAND" ] \
  || die "remote command is not a genuine tracked executable in this Firstmate checkout: $COMMAND"
git -C "$FM_ROOT" ls-files --error-unmatch "bin/$COMMAND" >/dev/null 2>&1 \
  || die "remote command is not tracked by this Firstmate checkout: $COMMAND"
[ -f "$REG" ] && [ ! -L "$REG" ] || die "no safe secondmate registry at $REG"

MATCHES=0
HOST=
ROOT=
HOME_PATH=
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in '- '*) ;; *) continue ;; esac
  secondmate_registry_parse_line "$line" || die "malformed secondmate registry entry: $line"
  [ "$SECONDMATE_REGISTRY_REMOTE" -eq 1 ] || continue
  if [ "$SECONDMATE_REGISTRY_ID" = "$ROUTE" ] || [ "$SECONDMATE_REGISTRY_HOST" = "$ROUTE" ]; then
    MATCHES=$((MATCHES + 1))
    HOST=$SECONDMATE_REGISTRY_HOST
    ROOT=$SECONDMATE_REGISTRY_ROOT
    HOME_PATH=$SECONDMATE_REGISTRY_HOME
  fi
done < "$REG"
[ "$MATCHES" -gt 0 ] || die "no remote secondmate or SSH alias matches '$ROUTE'"
[ "$MATCHES" -eq 1 ] || die "remote route '$ROUTE' is ambiguous across $MATCHES configured secondmates; use a secondmate id"
case "$HOST" in ''|-*|*[!A-Za-z0-9._-]*) die "configured SSH alias is unsafe: $HOST" ;; esac
case "$ROOT" in /*) ;; *) die "configured remote root is not absolute: $ROOT" ;; esac
case "$HOME_PATH" in /*) ;; *) die "configured remote home is not absolute: $HOME_PATH" ;; esac
case "$ROOT$HOME_PATH" in *$'\n'*|*$'\r'*|*$'\t'*) die "configured remote root or home contains control characters" ;; esac
for configured_path in "$ROOT" "$HOME_PATH"; do
  case "/$configured_path/" in */../*|*/./*) die "configured remote root or home contains traversal components" ;; esac
  case "$configured_path" in *'//'*) die "configured remote root or home contains an empty path component" ;; esac
done

ROOT_B64=$(printf '%s' "$ROOT" | encode_base64)
HOME_B64=$(printf '%s' "$HOME_PATH" | encode_base64)
ARGV_B64=$(printf '%s\0' "$COMMAND" "$@" | encode_base64)
# A parent-accounted launch carries the authoritative holder, not a caller's
# assertion that a nonempty token was reserved. Host control validates this
# generation-bound record before opening its operation receipt.
SEAT_RECORD=
if [ "$COMMAND" = fm-remote-secondmate-control.sh ]; then
  case "${1:-}" in
    launch|relaunch)
      SEAT_OPERATION=
      SEAT_TASK=${2:-}
      SEAT_PREVIOUS=-
      SEAT_ARG_PREVIOUS=
      for SEAT_ARG in "$@"; do
        case "$SEAT_ARG_PREVIOUS" in
          --operation) SEAT_OPERATION=$SEAT_ARG ;;
          --previous) SEAT_PREVIOUS=$SEAT_ARG ;;
        esac
        SEAT_ARG_PREVIOUS=$SEAT_ARG
      done
      if [ -n "$SEAT_OPERATION" ]; then
        [ "$STDIN_MODE" = closed ] || die "a seat operation owns the remote command input"
        SEAT_RECORD=$("$SCRIPT_DIR/fm-fleet-seats.sh" show "$SEAT_TASK") \
          || die "cannot read the parent seat operation for $SEAT_TASK"
        SEAT_RECORD=$(printf '%s\n' "$SEAT_RECORD" \
          | jq -c --arg g "$SEAT_OPERATION" '{schema, task, incarnations: [.incarnations[] | select(.generation == $g)]}') \
          || die "cannot select the parent seat operation for $SEAT_TASK"
        [ -n "$SEAT_RECORD" ] || die "operation $SEAT_OPERATION is not a dispatched parent reservation for $SEAT_TASK"
        printf '%s\n' "$SEAT_RECORD" | jq -e --arg g "$SEAT_OPERATION" --arg p "$SEAT_PREVIOUS" \
          --arg t "$SEAT_TASK" --arg h "$HOST" --arg r "$ROOT" --arg home "$HOME_PATH" --arg m "${4:-}" '
          .schema == "fm-fleet-seat-holder.v2" and .task == $t and
          (.incarnations | type == "array" and length == 1) and
          any(.incarnations[]; .generation == $g and .kind == "secondmate"
            and .lifecycle == "reserved" and .launch_phase == "dispatching"
            and .model == (if $m == "-" or $m == "default" or $m == "" then null else $m end)
            and (.previous_generation // "-") == $p
            and .route.placement == "remote" and .route.operation == $g
            and .route.host == $h and .route.remote_root == $r and .route.home == $home)
        ' >/dev/null || die "operation $SEAT_OPERATION is not a dispatched parent reservation for $SEAT_TASK"
      fi
      ;;
  esac
fi
SSH_BIN=${FM_SSH_BIN:-ssh}
CONNECT_TIMEOUT=${FM_SSH_CONNECT_TIMEOUT:-15}
ALIVE_INTERVAL=${FM_SSH_ALIVE_INTERVAL:-15}
ALIVE_COUNT_MAX=${FM_SSH_ALIVE_COUNT_MAX:-3}
case "$CONNECT_TIMEOUT" in ''|*[!0-9]*) die "FM_SSH_CONNECT_TIMEOUT must be a positive integer: $CONNECT_TIMEOUT" ;; esac
case "$ALIVE_INTERVAL" in ''|*[!0-9]*) die "FM_SSH_ALIVE_INTERVAL must be a positive integer: $ALIVE_INTERVAL" ;; esac
case "$ALIVE_COUNT_MAX" in ''|*[!0-9]*) die "FM_SSH_ALIVE_COUNT_MAX must be a positive integer: $ALIVE_COUNT_MAX" ;; esac
[ "$CONNECT_TIMEOUT" -gt 0 ] || die "FM_SSH_CONNECT_TIMEOUT must be a positive integer: $CONNECT_TIMEOUT"
[ "$ALIVE_INTERVAL" -gt 0 ] || die "FM_SSH_ALIVE_INTERVAL must be a positive integer: $ALIVE_INTERVAL"
[ "$ALIVE_COUNT_MAX" -gt 0 ] || die "FM_SSH_ALIVE_COUNT_MAX must be a positive integer: $ALIVE_COUNT_MAX"

SSH_ARGS=(
  -o ForwardAgent=no
  -o ClearAllForwardings=yes
  -o 'SendEnv=-*'
  -o "ConnectTimeout=$CONNECT_TIMEOUT"
  -o "ServerAliveInterval=$ALIVE_INTERVAL"
  -o "ServerAliveCountMax=$ALIVE_COUNT_MAX"
  -- "$HOST" fm-remote-entrypoint.sh "$PROTOCOL" "$ROOT_B64" "$HOME_B64" "$ARGV_B64"
)
if [ "$STDIN_MODE" = caller ]; then
  exec "$SSH_BIN" "${SSH_ARGS[@]}"
fi
if [ -n "$SEAT_RECORD" ]; then
  "$SSH_BIN" "${SSH_ARGS[@]}" <<< "$SEAT_RECORD"
  exit $?
fi
exec "$SSH_BIN" "${SSH_ARGS[@]}" < /dev/null
