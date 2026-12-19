#!/usr/bin/env bash
# Hermes process identity, shared by detection, liveness and the tmux composer.
# Match only argv[0], a Node TUI script argument, Python's exact -m module, or
# the exact bootstrap program Hermes 0.23 and later pass to `python -I -c`;
# never a later prompt argument or a working-directory path. Linux argv fields
# preserve spaces; the ps fallback conservatively rejects ambiguous paths.
# The `-c` arm exists because the 0.23 launcher stopped running a module path
# and now hands the interpreter one long bootstrap program, so a matcher that
# refused every `-c` lost structural identity on every backend.
# It is a conjunction decided from exact argv boundaries: the argument after
# `-c` must itself open with one of the launcher's bootstrap programs and
# contain a Hermes import clause. A payload that does not open with the launcher
# program, and a name carried only by a later argument, both fail. A Hermes name
# embedded as printed or assigned text inside a payload that does open with the
# launcher program still matches. Boundaries come from procfs, from the pid's
# cmdline through FM_PROC_ROOT_OVERRIDE, or on macOS - where there is no procfs
# and `ps` flattens argv so a smuggled later argument is byte-identical to one
# program - from the bundle's own KERN_PROCARGS2 reader (bin/fm-procinfo.py).
# Without boundaries the `-c` arm fails closed rather than guessing: a flattened
# line cannot tell which argument supplied the clause, so no later argument can
# confer identity. Process argv is structural identity, not an adversarial
# proof: any process can set its own argv.
_FM_HERMES_PROCESS_LIB_DIR=${BASH_SOURCE[0]%/*}
[ "$_FM_HERMES_PROCESS_LIB_DIR" != "${BASH_SOURCE[0]}" ] || _FM_HERMES_PROCESS_LIB_DIR=.

# Print pid $1's exact argv as NUL-separated elements, or return 1 when this
# platform and caller cannot supply boundaries. This is the macOS counterpart of
# the procfs cmdline the matcher reads directly on Linux; both routes report the
# same fact (the kernel's per-process argv region), which is what keeps one
# process from getting two identity verdicts. The provider runs when a caller
# supplies a pid and procfs is absent: for an interpreter `-c` line, where the
# flattened form cannot separate the payload from a later argument, and for a
# pid-only lookup with no flattened line at all (the tmux foreground-pid loop and
# Rex's process-kind classifier), where there is nothing else to read. An
# ordinary flattened line that is not an interpreter `-c` launch is decided from
# the line itself, so the provider is not spawned for every process in a walk. A
# caller that pins a proc root owns its argv entirely, so the real provider is
# never reached there.
fm_hermes_exact_argv_nul() {  # <pid>
  local pid=$1
  [ -n "$pid" ] || return 1
  [ -z "${FM_PROC_ROOT_OVERRIDE:-}" ] || return 1
  case "$(uname -s 2>/dev/null)" in
    Darwin) ;;
    *) return 1 ;;
  esac
  command -v python3 >/dev/null 2>&1 || return 1
  python3 "$_FM_HERMES_PROCESS_LIB_DIR/fm-procinfo.py" --argv-nul "$pid" 2>/dev/null
}

# True when argv in $1... leads with a Python interpreter and carries a `-c`,
# i.e. the only shape whose verdict needs exact boundaries. Used to decide
# whether a flattened line is worth re-reading exactly, so the provider is not
# spawned for every process in a walk.
fm_hermes_argv_needs_boundaries() {  # <word...>
  local first=1 w
  for w in "$@"; do
    if [ "$first" = 1 ]; then
      first=0
      case "${w##*/}" in
        python|python[0-9]*|Python|Python[0-9]*) ;;
        *) return 1 ;;
      esac
      continue
    fi
    [ "$w" = -c ] && return 0
  done
  return 1
}

fm_hermes_process_matches() {  # <args> [pid]
  local args=${1:-} pid=${2:-} word first=1 interpreter='' module=0 payload=0 exact=0
  local words=() proc_root=${FM_PROC_ROOT_OVERRIDE:-/proc}
  if [ -n "$pid" ] && [ -r "$proc_root/$pid/cmdline" ]; then
    exact=1
    while IFS= read -r -d '' word; do words+=("$word"); done < "$proc_root/$pid/cmdline"
  else
    read -r -a words <<< "$args"
    # A flattened line cannot separate the argument after `-c` from a later one,
    # and a pid-only caller (the tmux foreground-pid loop, Rex's process-kind
    # classifier) supplies no line at all. Where the caller supplied a pid and
    # procfs is absent, re-read exact argv through the provider so the argument
    # after `-c` alone decides. Ordinary flattened lines that are not an
    # interpreter `-c` launch are decided from the line itself, so the provider
    # is not spawned for every process in a walk.
    if [ -n "$pid" ] \
      && { [ "${#words[@]}" -eq 0 ] || fm_hermes_argv_needs_boundaries ${words[@]+"${words[@]}"}; }; then
      words=()
      while IFS= read -r -d '' word; do words+=("$word"); done < <(fm_hermes_exact_argv_nul "$pid")
      [ "${#words[@]}" -gt 0 ] && exact=1
    fi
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
      # keeps an unrelated payload from claiming identity. This is the argument
      # after `-c` alone: a later argument can never supply the clause, because
      # without exact boundaries (exact=0) no `-c` payload is accepted at all.
      [ "$exact" = 1 ] || return 1
      case "$word" in
        'import os, re, sys'*|'import sys, runpy;'*)
          case "$word" in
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
