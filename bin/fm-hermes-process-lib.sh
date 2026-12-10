#!/usr/bin/env bash
# Hermes process identity, shared by detection, liveness and the tmux composer.
# Match only argv[0], a Node TUI script argument, Python's exact -m module, or
# the exact bootstrap program Hermes 0.23 and later pass to `python -I -c`;
# never a later prompt argument or a working-directory path. Linux argv fields
# preserve spaces; the ps fallback conservatively rejects ambiguous paths.
# The `-c` arm exists because the 0.23 launcher stopped running a module path
# and now hands the interpreter one long bootstrap program, so a matcher that
# refused every `-c` lost structural identity on every backend.
# It stays a conjunction, twice over: the payload must BEGIN with an import and
# carry a Hermes import token, and the ps fallback - which cannot see argument
# boundaries - additionally requires the interpreter's own `-c import` prefix.
# A quoted string that merely spells the import, and a name that appears only in
# a later argument, both fail. Process argv is structural identity, not an
# adversarial proof: any process can set its own argv.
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
        # macOS re-execs a detached interpreter as the framework binary
        # `Python`, capital P, so the launcher's own argv[0] keeps that casing.
        python|python[0-9]*|Python|Python[0-9]*) interpreter=python ;;
        *) return 1 ;;
      esac
      continue
    fi
    if [ "$payload" = 1 ]; then
      payload=0
      case "$word" in
        'import '*|'from '*)
          case "$word" in
            *hermes_bootstrap*|*'hermes_cli.main'*) return 0 ;;
          esac ;;
      esac
      # ps loses argument boundaries, so require the launcher's exact opening
      # statement as well as a Hermes import token. A name carried only by a
      # later argument cannot satisfy both. Hermes' venv-sync relaunch wrapper
      # replaces the steady-state opening with its own `import sys, runpy;`
      # preamble, so both launcher-generated openings are accepted.
      case "$args" in
        *'-c import os, re, sys'*|*'-c import sys, runpy;'*)
          case "$args" in
            *hermes_bootstrap*|*'hermes_cli.main'*) return 0 ;;
          esac ;;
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
