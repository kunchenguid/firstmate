#!/usr/bin/env bash
# PreToolUse guard that refuses a pattern kill before it runs.
#
# `pkill -f` matches its pattern against every process's full command line, so
# one broad pattern stops any lane, home, or captain whose arguments contain it.
# BSD pkill and killall also stop option parsing at the first pattern, so in
# `pkill -f 'server.js' -U 501` the `-U` and `501` become two more patterns:
# every tmux-launched Codex carries the socket path /private/tmp/tmux-501/ in
# its arguments and is killed by that command.
# This guard denies a pkill or killall invocation that passes -f or --full, or
# that puts any option after its first pattern. It finds the command in command
# position - after assignments and wrappers such as sudo, env, xargs or timeout -
# and also inside sh -c, bash -c, eval, $( ) and backticks, so a word that only
# mentions pkill, as in echo or grep, is not an invocation. It never executes, sources, evaluates, or
# expands the command; it only reads it.
#
# Usage:
#   <PreToolUse JSON on stdin> | bin/fm-kill-pretool-check.sh [--claude]
#   bin/fm-kill-pretool-check.sh --command '<cmd>' [--claude]
#
# Stdin mode reads .tool_input.command (Claude, Codex).
#
# Exit/output contract (the shape bin/fm-cd-pretool-check.sh uses):
#   ALLOW - exit 0 and no output.
#   DENY - exit 2 and a Claude-shaped deny object on stderr. Claude requires
#          stdout to stay empty on deny; Codex blocks on exit 2 and shows stderr.
#   FAIL OPEN - empty or malformed stdin, or missing jq or python3: exit 0.
set -u

SCRIPT_DIR=$(dirname "${BASH_SOURCE[0]}")
# shellcheck source=bin/fm-bash-compat-lib.sh
. "$SCRIPT_DIR/fm-bash-compat-lib.sh"

CMD=""
CMD_SET=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --command)
      [ "$#" -gt 1 ] || { echo "error: --command requires a value" >&2; exit 2; }
      CMD=$2; CMD_SET=1; shift 2 ;;
    --claude) shift ;;
    -h|--help) sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "error: unknown argument: $1" >&2; exit 2 ;;
  esac
done

if [ "$CMD_SET" -eq 0 ]; then
  command -v jq >/dev/null 2>&1 || exit 0
  CMD=$(jq -r '.tool_input.command // empty' 2>/dev/null) || exit 0
fi
[ -n "$CMD" ] || exit 0
command -v python3 >/dev/null 2>&1 || exit 0

REASON=$(python3 -I "$SCRIPT_DIR/fm-kill-pretool-check.py" "$CMD") || exit 0
[ -n "$REASON" ] || exit 0

DETAIL="[pattern-kill] $REASON; stop only a process you started, by its exact pid (kill <pid>)"
ESCAPED=$(printf '%s' "$DETAIL" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr '\n' ' ')
printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny"},"systemMessage":"%s"}\n' "$ESCAPED" >&2
exit 2
