#!/usr/bin/env bash
# fm-project-write-pretool-check.sh - PreToolUse deny for a primary firstmate
# session's file-tool writes into a project clone.
#
# AGENTS.md hard rule 1: the first mate reads projects and crewmates change
# them. This seatbelt denies a file-writing tool call (Write, Edit, MultiEdit,
# NotebookEdit) whose target resolves inside the home's projects/ directory,
# before it runs. Its threat model is an agent mistake, the same as the cd-guard
# (docs/cd-guard.md): a shell command that writes through a redirect, `tee`,
# `sed -i`, or any other program is NOT parsed here, the same gap a Claude Code
# Write/Edit-only guard has. The cd-guard keeps the shell itself out of a
# project, and docs/verification/abacusai-primary.md records the limit.
#
# Usage: <Claude-shaped PreToolUse JSON on stdin> | fm-project-write-pretool-check.sh
#
# Input: .tool_name and the target path from .tool_input.file_path, .path, or
# .notebook_path. A relative path resolves against the payload's .cwd when it
# is absolute, else against this checkout. A leading `~/` is the caller's HOME.
# The target counts as inside projects/ when its lexical form or its physical
# form (the longest existing ancestor resolved with `cd -P`, then a final
# symlink followed to its target, even a file or a not-yet-existing one) equals
# or sits under either form of "${FM_HOME:-<checkout>}/projects", so neither
# `..` nor a directory or file symlink into a clone slips past.
#
# Scope: a genuine primary root only (fm_primary_root_matches in
# bin/fm-primary-scope-lib.sh: a plain checkout or a marked secondmate home);
# a task worker (FM_TASK_ID) and a linked task worktree stand down, so a
# crewmate working on firstmate itself is never denied.
#
# Escape hatch: FM_ALLOW_PROJECT_WRITE=1 in the session environment allows the
# call, for a project operation the captain approved concretely (AGENTS.md hard
# rule 1). It must be present when the harness launches, so no tool call can
# set it for the call that follows (the docs/subagent-guard.md rationale). Every
# other value, including empty, keeps the guard on.
#
# Exit/output contract:
#   ALLOW - exit 0 and no output.
#   DENY  - exit 2, stdout empty, and a Claude-shaped deny object on stderr:
#           {"hookSpecificOutput":{"hookEventName":"PreToolUse",
#            "permissionDecision":"deny"},"systemMessage":"[project-write] ..."}
#           The Abacus AI CLI primary consumes exit 2 plus stderr
#           (docs/verification/abacusai-primary.md).
#   FAIL OPEN - empty or malformed stdin, missing jq, a tool this guard does
#           not cover, or no target path: a broken hook must never deny every
#           file write.
set -u

case "${1:-}" in
  -h|--help)
    sed -n '2,/^set -u/{ /^#/s/^# \{0,1\}//p; }' "$0"
    exit 0
    ;;
  '') ;;
  *)
    echo "usage: fm-project-write-pretool-check.sh < payload.json" >&2
    exit 2
    ;;
esac

[ "${FM_ALLOW_PROJECT_WRITE:-}" = 1 ] && exit 0

PAYLOAD=$(cat 2>/dev/null || true)
[ -n "$PAYLOAD" ] || exit 0
command -v jq >/dev/null 2>&1 || exit 0

TOOL=$(jq -r 'if type == "object" then (.tool_name // empty) else empty end' <<<"$PAYLOAD" 2>/dev/null) || exit 0
case "$TOOL" in
  Write|Edit|MultiEdit|NotebookEdit) ;;
  *) exit 0 ;;
esac
TARGET=$(jq -r '(.tool_input.file_path // .tool_input.path // .tool_input.notebook_path // empty) | strings' <<<"$PAYLOAD" 2>/dev/null) || exit 0
[ -n "$TARGET" ] || exit 0
CWD=$(jq -r '(.cwd // empty) | strings' <<<"$PAYLOAD" 2>/dev/null) || CWD=

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P) || exit 0
FM_ROOT=${FM_ROOT_OVERRIDE:-$(CDPATH='' cd -- "$SCRIPT_DIR/.." 2>/dev/null && pwd -P)} || exit 0
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
fm_primary_root_matches "$FM_ROOT" || exit 0
HOME_DIR=${FM_HOME:-$FM_ROOT}

# Collapse `.`, `..`, and repeated slashes in absolute path $1, lexically.
normalize() {  # <absolute-path>
  local part out=''
  local IFS=/
  set -f
  # shellcheck disable=SC2086  # deliberate split on /
  for part in $1; do
    case "$part" in
      ''|.) ;;
      ..) out=${out%/*} ;;
      *) out="$out/$part" ;;
    esac
  done
  set +f
  printf '%s' "${out:-/}"
}

# Resolve absolute path $1 physically: the longest existing ancestor through
# `cd -P`, then the remaining components unchanged.
physical() {  # <normalized-absolute-path>
  local head=$1 tail='' resolved
  while [ "$head" != / ] && [ ! -d "$head" ]; do
    tail="/${head##*/}$tail"
    head=${head%/*}
    [ -n "$head" ] || head=/
  done
  resolved=$(CDPATH='' cd -P -- "$head" 2>/dev/null && pwd -P) || resolved=$head
  [ "$resolved" = / ] && resolved=''
  printf '%s' "${resolved}${tail:-}"
}

# Resolve $1 physically, then follow a final-component symlink chain (bounded
# against a loop): `cd -P` resolves only directories, so a link whose target is
# a file, or does not exist yet, would otherwise be checked where it sits.
follow() {  # <normalized-absolute-path>
  local path link hops=0
  path=$(physical "$1")
  while [ -L "$path" ] && [ "$hops" -lt 40 ]; do
    link=$(readlink -- "$path") || break
    case "$link" in
      /*) ;;
      *) link="${path%/*}/$link" ;;
    esac
    path=$(physical "$(normalize "$link")")
    hops=$((hops + 1))
  done
  printf '%s' "$path"
}

absolute() {  # <path> <base>
  # shellcheck disable=SC2088  # matching a literal leading ~ in the payload
  case "$1" in
    /*) printf '%s' "$1" ;;
    '~') printf '%s' "${HOME:-/}" ;;
    '~/'*) printf '%s/%s' "${HOME:-}" "${1#\~/}" ;;
    *) printf '%s/%s' "$2" "$1" ;;
  esac
}

case "$CWD" in
  /*) BASE=$CWD ;;
  *) BASE=$FM_ROOT ;;
esac
case "$HOME_DIR" in
  /*) ;;
  *) HOME_DIR="$FM_ROOT/$HOME_DIR" ;;
esac

TARGET_LOGICAL=$(normalize "$(absolute "$TARGET" "$BASE")")
TARGET_PHYSICAL=$(follow "$TARGET_LOGICAL")
PROJECTS_LOGICAL=$(normalize "$HOME_DIR/projects")
PROJECTS_PHYSICAL=$(physical "$PROJECTS_LOGICAL")

inside() {  # <path> <dir>
  [ -n "$2" ] && [ "$2" != / ] || return 1
  case "$1" in
    "$2"|"$2"/*) return 0 ;;
  esac
  return 1
}

hit=0
for target in "$TARGET_LOGICAL" "$TARGET_PHYSICAL"; do
  for projects in "$PROJECTS_LOGICAL" "$PROJECTS_PHYSICAL"; do
    if inside "$target" "$projects"; then
      hit=1
      break 2
    fi
  done
done
[ "$hit" -eq 1 ] || exit 0

REASON="[project-write] the first mate reads projects but never changes them (AGENTS.md hard rule 1): $TOOL on $TARGET resolves inside $PROJECTS_LOGICAL. Delegate the change to a crewmate through bin/fm-brief.sh and bin/fm-spawn.sh. A project operation the captain approved concretely needs a session launched with FM_ALLOW_PROJECT_WRITE=1."
jq -cn --arg r "$REASON" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny"},systemMessage:$r}' >&2
exit 2
