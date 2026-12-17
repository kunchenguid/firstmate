#!/usr/bin/env bash
# Stable PreToolUse transport for the cd-guard command policy.
#
# A stray persistent top-level `cd projects/<clone>` in the PRIMARY firstmate
# shell silently relocates the shell, so a later firstmate-owned command (a
# backlog write, an fm-* lifecycle call, tasks-axi) runs inside a project clone
# instead of the home. This seatbelt denies such a command before it runs.
# bin/fm-cd-command-policy.mjs is the sole owner of the block/allow decision; it
# reuses the shell classifier owned by bin/fm-arm-command-policy.mjs. This
# wrapper only scopes the guard to the real primary checkout, acquires the
# harness payload, invokes that policy, and renders the established harness
# responses. It never executes, sources, evaluates, or expands the command.
# See docs/cd-guard.md for the complete contract and validation record.
#
# Usage:
#   <PreToolUse JSON on stdin> | bin/fm-cd-pretool-check.sh
#   bin/fm-cd-pretool-check.sh --command '<cmd>'
#
# Stdin mode extracts .toolInput.command for Grok or .tool_input.command for
# Claude, Codex, and Cursor. CLI mode is used by OpenCode and Pi after their
# adapters extract the exact command string. --cursor selects Cursor's own deny
# rendering and marks this invocation as the Cursor registration rather than the
# Claude-settings duplicate Cursor also loads.
#
# Exit/output contract (identical shape to bin/fm-arm-pretool-check.sh):
#   ALLOW - exit 0 and no output.
#   DENY - exit 2, a Claude-shaped deny object on stderr, and a Grok-shaped
#          deny object on stdout unless --claude was supplied.
#   DENY, --cursor - exit 0 and Cursor's own decision object on stdout. Cursor
#          reads the returned object rather than the exit status.
#   INERT - not the real primary checkout (a pane FM_TASK_ID marks as a task
#           worker, a crewmate/scout task worktree, or a non-firstmate repo):
#           exit 0 with no output, exactly like ALLOW, in every harness mode.
#   FAIL OPEN - malformed or empty stdin, missing jq for stdin transport,
#               missing Node or policy owner, or an invalid policy response.
#
# Claude requires stdout to remain empty on deny.
# Codex blocks on exit 2 and displays stderr.
# Grok consumes the stdout decision object.
# OpenCode and Pi consume exit 2 plus stderr.
# Cursor consumes the stdout decision object.
# Antigravity (agy) consumes the stdout decision object.
set -u

CMD=""
CMD_SET=0
CLAUDE_MODE=0
CURSOR_MODE=0
AGY_MODE=0

usage() {
  cat <<'EOF'
Usage: fm-cd-pretool-check.sh [--command <cmd>] [--claude|--cursor|--agy]

With no --command, reads a PreToolUse-style JSON payload on stdin (Grok
toolInput.command, Antigravity toolCall.args.CommandLine/command, or
Claude/Codex tool_input.command).
Fires only in the real primary firstmate checkout; it is a silent no-op in a
crewmate/scout task worktree or any non-firstmate repo.
Exits 0 to allow and 2 to deny a persistent top-level cwd change.
A cd whose single literal absolute target resolves to this checkout itself is
allowed, because it cannot move the shell out of the home.
The deny reason is written to stderr, with a Grok decision object on stdout
unless --claude is supplied.
With --cursor, a deny is Cursor's own decision object on stdout and exit 0,
because Cursor reads the returned object rather than the exit status.
With --agy, a deny is Antigravity's decision object on stdout and exit 0.
Malformed transport and an unavailable classifier runtime fail open.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --command)
      [ "$#" -gt 1 ] || { echo "error: --command requires a value" >&2; exit 2; }
      CMD=$2
      CMD_SET=1
      shift 2
      ;;
    --command=*)
      CMD=${1#--command=}
      CMD_SET=1
      shift
      ;;
    --claude)
      CLAUDE_MODE=1
      shift
      ;;
    --cursor)
      CURSOR_MODE=1
      shift
      ;;
    --agy)
      AGY_MODE=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

[ -z "${FM_TASK_ID:-}" ] || exit 0

# Strict-superset prefilter (transport only; owns zero classification
# semantics). The classifier joins quoted, escaped, and line-continued fragments
# within a shell word, so the cd/pushd/popd search lets backslashes, quotes,
# newlines, and carriage returns sit between the letters, and ordinary quoted or
# escaped fragments cannot hide a deniable cwd change from the policy owner. A
# quoting-decoder marker - a $ immediately followed by a single quote (ANSI-C
# $'...') or a double quote (bash locale $"...") - delegates too, because the
# classifier decodes those and can reconstruct cd from bytes this search cannot
# see. This marker set is COUPLED to the classifier's decoder set in
# bin/fm-arm-command-policy.mjs: adding any new quote/expansion form the
# classifier decodes REQUIRES extending it here in the same change, or the
# prefilter stops being a strict superset. Deliberate deeper obfuscation is out
# of scope by the same agent-mistake threat model the policy uses.
# Every search is a byte-wise regex, so the common path forks nothing and stays
# linear in the command length.

# Return 0 when $1 holds cd, pushd, or popd with only bytes from gap class $2
# between the letters.
has_cd_letters() {  # <text> <gap-class>
  local LC_ALL=C gap="$2*" re
  re="c${gap}d|p${gap}u${gap}s${gap}h${gap}d|p${gap}o${gap}p${gap}d"
  [[ $1 =~ $re ]]
}

# Return 0 unless raw JSON payload $1 provably extracts to a command the
# prefilter below would fast-allow. A JSON string carries each command byte
# literally or as an escape, and every escape this search does not model starts
# with \u, which delegates, as do a quoting-decoder marker and any control byte
# (raw text jq could re-render with inserted escapes). Otherwise each decoded
# byte the prefilter strips is a quote, a backslash, or the letter n or r after
# an escaping backslash in the raw text, so the same search with n and r added
# to the gap is a strict superset of that prefilter over the whole payload.
raw_may_hold_cd() {  # <payload>
  local LC_ALL=C
  case "$1" in
    *'\u'*|*"\$'"*|*'$"'*|*'$\"'*|*[[:cntrl:]]*) return 0 ;;
  esac
  has_cd_letters "$1" "[\\\"'nr]"
}

case ${BASH_SOURCE[0]} in
  */*) SELF_DIR=${BASH_SOURCE[0]%/*}; SELF_DIR=${SELF_DIR:-/} ;;
  *) SELF_DIR=. ;;
esac

if [ "$CMD_SET" -eq 0 ]; then
  PAYLOAD=$(cat 2>/dev/null || true)
  [ -n "$PAYLOAD" ] || exit 0
  # Raw-payload fast path, decided before any jq fork.
  raw_may_hold_cd "$PAYLOAD" || exit 0
  command -v jq >/dev/null 2>&1 || exit 0
  # shellcheck source=bin/fm-hook-host-lib.sh
  . "$(cd -- "$SELF_DIR" && pwd)/fm-hook-host-lib.sh"
  # Cursor's own registration passes --cursor. Without it a Cursor-delivered
  # payload is the Claude-settings duplicate Cursor also loads, already
  # evaluated by that registration, so this copy allows without re-classifying.
  if [ "$CURSOR_MODE" -eq 0 ] && [ "$AGY_MODE" -eq 0 ] && fm_hook_payload_is_foreign_host "$PAYLOAD"; then
    exit 0
  fi
  CMD=$(jq -r '(.toolCall.args.CommandLine // .toolCall.args.command // .toolInput.command // .tool_input.command // empty)' <<<"$PAYLOAD" 2>/dev/null) || exit 0
fi

[ -n "$CMD" ] || exit 0

case "$CMD" in
  *"\$'"*|*'$"'*) ;;
  *)
    has_cd_letters "$CMD" "[\\\"'"$'\n\r'"]" || exit 0
    ;;
esac

SCRIPT_DIR=$(CDPATH='' cd -- "$SELF_DIR" 2>/dev/null && pwd -P) || exit 0
FM_ROOT=${FM_ROOT_OVERRIDE:-$(CDPATH='' cd -- "$SCRIPT_DIR/.." 2>/dev/null && pwd -P)} || exit 0

# Scope to a plain, non-worktree firstmate checkout, where git-dir equals
# git-common-dir. A crewmate/scout task worktree - the shape bin/fm-spawn.sh
# always hands out - is a linked git worktree where the two differ. This guard
# does not inspect .fm-secondmate-home, so it applies in a git-cloned secondmate
# home but remains inert when the secondmate home is itself a treehouse-leased
# linked worktree. docs/cd-guard.md owns this scope; docs/turnend-guard.md owns
# the turn-end guard's separate marker-aware scope. Any failure to confirm the
# checkout is inert (exit 0), never a block, so a broken environment never
# denies a shell command.
[ -f "$FM_ROOT/AGENTS.md" ] || exit 0
[ -d "$FM_ROOT/bin" ] || exit 0
command -v git >/dev/null 2>&1 || exit 0
# One rev-parse prints git-dir then git-common-dir, one per line, so the two
# are equal exactly when the output is one value, a newline, and that value.
GIT_DIRS=$(git -C "$FM_ROOT" rev-parse --git-dir --git-common-dir 2>/dev/null) || exit 0
HALF=$(( (${#GIT_DIRS} - 1) / 2 ))
[ "$GIT_DIRS" = "${GIT_DIRS:0:HALF}"$'\n'"${GIT_DIRS:0:HALF}" ] || exit 0

POLICY="$FM_ROOT/bin/fm-cd-command-policy.mjs"
command -v node >/dev/null 2>&1 || exit 0
[ -f "$POLICY" ] || exit 0

POLICY_OUTPUT=$(node "$POLICY" --home "$FM_ROOT" --command "$CMD" 2>/dev/null) || exit 0
[ -n "$POLICY_OUTPUT" ] || exit 0

TAB=$(printf '\t')
DECISION=${POLICY_OUTPUT%%"$TAB"*}
[ "$DECISION" = "deny" ] || exit 0
REST=${POLICY_OUTPUT#*"$TAB"}
[ "$REST" != "$POLICY_OUTPUT" ] || exit 0
CODE=${REST%%"$TAB"*}
REASON=${REST#*"$TAB"}
[ -n "$CODE" ] && [ -n "$REASON" ] && [ "$REASON" != "$REST" ] || exit 0

json_escape() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr '\n' ' '
}

DETAIL="[$CODE] $REASON"
ESCAPED=$(json_escape "$DETAIL")
if [ "$CURSOR_MODE" -eq 1 ]; then
  printf '{"permission":"deny","user_message":"%s"}\n' "$ESCAPED"
  exit 0
fi
if [ "$AGY_MODE" -eq 1 ]; then
  if command -v jq >/dev/null 2>&1; then
    jq -cn --arg r "$DETAIL" '{decision:"deny",reason:$r}'
  else
    printf '{"decision":"deny","reason":"%s"}\n' "$ESCAPED"
  fi
  exit 0
fi
printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny"},"systemMessage":"%s"}\n' "$ESCAPED" >&2
[ "$CLAUDE_MODE" -eq 1 ] || printf '{"decision":"deny","reason":"%s"}\n' "$ESCAPED"
exit 2
