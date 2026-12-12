#!/usr/bin/env bash
# Hermes process identity, shared by detection, liveness and the tmux composer.
# Match only argv[0], a Node TUI script argument, Python's exact -m module, or
# the exact bootstrap program Hermes 0.23 and later pass to `python -I -c`;
# never a later prompt argument or a working-directory path. Linux argv fields
# preserve spaces; the ps fallback conservatively rejects ambiguous paths.
# The `-c` arm exists because the 0.23 launcher stopped running a module path
# and now hands the interpreter one long bootstrap program, so a matcher that
# refused every `-c` lost structural identity on every backend.
# It stays a conjunction where argv boundaries are readable (procfs, or the
# pid's cmdline through FM_PROC_ROOT_OVERRIDE): the argument after `-c` must
# itself open with one of the launcher's bootstrap programs and contain a Hermes
# import clause. A payload that does not open with the launcher program, and a
# name carried only by a later argument, both fail there; a Hermes name embedded
# as printed or assigned text inside a payload that does open with the launcher
# program still matches. Exact argv from procfs is never widened by the flattened
# ps line. Where only the flattened ps line is available the argument boundary is
# gone, so that fallback requires the interpreter's own `-c import` opening as
# well as a Hermes import clause anywhere in the line; it cannot separate an
# import clause carried by a later argument, so it is positive evidence only and
# every caller that holds a pid passes it so the exact branch above decides
# instead. Process argv is structural identity, not an adversarial proof: any
# process can set its own argv.
fm_hermes_process_matches() {  # <args> [pid]
  local args=${1:-} pid=${2:-} word first=1 interpreter='' module=0 payload=0 exact=0
  local words=() proc_root=${FM_PROC_ROOT_OVERRIDE:-/proc}
  if [ -n "$pid" ] && [ -r "$proc_root/$pid/cmdline" ]; then
    exact=1
    while IFS= read -r -d '' word; do words+=("$word"); done < "$proc_root/$pid/cmdline"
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
      # Hermes' venv-sync relaunch wrapper replaces the steady-state opening
      # with its own `import sys, runpy;` preamble, so both launcher-generated
      # openings are accepted; nothing else is, and the payload must contain a
      # Hermes import clause. The clause is a substring test, so embedded text
      # such as a print or string literal also satisfies it; the opening is what
      # keeps an unrelated payload from claiming identity.
      case "$word" in
        'import os, re, sys'*|'import sys, runpy;'*)
          case "$word" in
            *'from hermes_bootstrap'*|*'hermes_cli.main'*) return 0 ;;
          esac ;;
      esac
      # procfs preserved argument boundaries, so the payload alone decides:
      # a later argument must not be able to supply Hermes identity.
      [ "$exact" = 0 ] || return 1
      # ps flattens argv, so require the launcher's exact opening statement as
      # well as a Hermes import clause. Both may be found anywhere in the line:
      # the flattened fallback cannot tell which argument supplied the clause,
      # so it stays positive evidence and pid-carrying callers never reach it.
      case "$args" in
        *'-c import os, re, sys'*|*'-c import sys, runpy;'*)
          case "$args" in
            *'from hermes_bootstrap'*|*'hermes_cli.main'*) return 0 ;;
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
