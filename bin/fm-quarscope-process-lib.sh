#!/usr/bin/env bash
# QuarScope Harness process identity shared by detection and liveness.
# QuarScope sets process.title to `quarscope` on POSIX, exports
# QUARSCOPE_HARNESS=1 to tool children, and ships as a Node CLI whose entry is
# quarscope-harness/src/index.js (or an npm bin shim named quarscope-harness).
# Match only that comm/argv0 or a node interpreter running that entry; never a
# later prompt argument or an arbitrary project path.
fm_quarscope_process_matches() {  # <comm> [argv0] [args] [pid]
  local comm=${1:-} argv0=${2:-} args=${3:-} pid=${4:-} word first=1 interpreter=''
  local words=()
  case "${comm##*/}" in
    quarscope|quarscope-harness) return 0 ;;
  esac
  case "${argv0##*/}" in
    quarscope|quarscope-harness) return 0 ;;
  esac
  if [ -n "$pid" ] && [ -r "/proc/$pid/cmdline" ]; then
    while IFS= read -r -d '' word; do words+=("$word"); done < "/proc/$pid/cmdline"
  else
    read -r -a words <<< "$args"
  fi
  for word in ${words[@]+"${words[@]}"}; do
    if [ "$first" = 1 ]; then
      first=0
      case "${word##*/}" in
        quarscope|quarscope-harness) return 0 ;;
        node|node-*|node[0-9]*|MainThread) interpreter=node ;;
        *) return 1 ;;
      esac
      continue
    fi
    case "$word" in
      -*) continue ;;
    esac
    case "$interpreter:$word" in
      node:*/quarscope-harness/src/index.js|node:*/quarscope-harness/bin/quarscope-harness|node:*/quarscope-harness/bin/quarscope) return 0 ;;
      node:*/bin/quarscope-harness|node:*/bin/quarscope) return 0 ;;
    esac
    break
  done
  if [ "$interpreter" = node ]; then
    # macOS ps flattens argv and an install path may contain spaces, so fall
    # back to the identifying suffix only after the first word proved node.
    case "$args" in
      *"/quarscope-harness/src/index.js"*|*"/bin/quarscope-harness"*|*"/bin/quarscope"*) return 0 ;;
    esac
  fi
  return 1
}
