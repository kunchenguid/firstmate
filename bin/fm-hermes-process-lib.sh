#!/usr/bin/env bash
# Hermes process identity, shared by detection, liveness and the tmux composer.
# Match only argv[0], a Node TUI script argument, Python's exact -m module, or
# the exact bootstrap program Hermes 0.23 and later pass to `python -I -c`;
# never a later prompt argument or a working-directory path. Linux argv fields
# preserve spaces; the ps fallback conservatively rejects ambiguous paths.
# The `-c` arm exists because the 0.23 launcher stopped running a module path
# and now hands the interpreter one long bootstrap program, so a matcher that
# refuses every `-c` loses structural identity on every backend.
# It stays anchored: the payload must import Hermes's own bootstrap entry, so a
# generic `python3 -c` payload, a wrapper that merely mentions the name, or a
# working-directory path still never matches.
fm_hermes_process_matches() {  # <args> [pid]
  local args=${1:-} pid=${2:-} word first=1 interpreter='' module=0 payload=0
  local words=()
  if [ -n "$pid" ] && [ -r "/proc/$pid/cmdline" ]; then
    while IFS= read -r -d '' word; do words+=("$word"); done < "/proc/$pid/cmdline"
  else
    read -r -a words <<< "$args"
  fi
  for word in ${words[@]+"${words[@]}"}; do
    if [ "$first" = 1 ]; then
      first=0
      case "${word##*/}" in
        hermes) return 0 ;;
        node|node-*|node[0-9]*|MainThread) interpreter=node ;;
        python|python[0-9]*) interpreter=python ;;
        *) return 1 ;;
      esac
      continue
    fi
    if [ "$payload" = 1 ]; then
      payload=0
      case "$word" in
        *'from hermes_bootstrap import'*|*'import hermes_bootstrap'*|*'hermes_cli.main import main'*) return 0 ;;
      esac
      # A `ps`-sourced argv loses the argument boundaries, so the payload can
      # arrive split across words; test the whole recorded command line as well.
      case "$args" in
        *'from hermes_bootstrap import'*|*'import hermes_bootstrap'*|*'hermes_cli.main import main'*) return 0 ;;
      esac
      return 1
    fi
    if [ "$module" = 1 ]; then
      [ "$word" = tui_gateway.entry ] && return 0
      return 1
    fi
    case "$word" in
      -m) [ "$interpreter" = python ] || return 1; module=1; continue ;;
      -c) [ "$interpreter" = python ] || return 1; payload=1; continue ;;
      -e|--eval|--print) return 1 ;;
      -*) continue ;;
    esac
    case "$interpreter:$word" in
      node:*/ui-tui/dist/entry.js|node:*/hermes_cli/tui_dist/entry.js) return 0 ;;
      python:*/hermes|python:*/hermes_cli/main.py) return 0 ;;
    esac
    return 1
  done
  return 1
}
