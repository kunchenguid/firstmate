#!/usr/bin/env bash

fm_task_scratch_path() {
  local path=$1 project=$2 worktree=$3 parent leaf physical protected boundary
  case "$path" in /*) ;; *) return 1 ;; esac
  case "$path/" in *$'\n'*|*/../*|*/./*) return 1 ;; esac
  fm_dirname_to parent "$path"
  fm_basename_to leaf "$path"
  [ "$leaf" != / ] || return 1
  parent=$(CDPATH='' cd -P -- "$parent" 2>/dev/null && pwd -P) || return 1
  physical="${parent%/}/$leaf"
  case "$physical" in /tmp|/work|*$'\n'*) return 1 ;; esac
  [ ! -L "$physical" ] || return 1
  [ ! -e "$physical/.git" ] && [ ! -L "$physical/.git" ] || return 1
  for protected in "$FM_HOME" "$STATE"; do
    for boundary in "$protected" "$(CDPATH='' cd -P -- "$protected" 2>/dev/null && pwd -P)"; do
      case "$boundary" in "$physical"|"$physical"/*) return 1 ;; esac
    done
  done
  for protected in "$FM_HOME/data" "$DATA" "$FM_HOME/config" "$CONFIG" \
    "$FM_HOME/projects" "${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}" "$project" "$worktree"; do
    [ -n "$protected" ] || continue
    for boundary in "$protected" "$(CDPATH='' cd -P -- "$protected" 2>/dev/null && pwd -P)"; do
      case "$boundary" in '') continue ;; /|"$physical"|"$physical"/*) return 1 ;; esac
      case "$physical" in "$boundary"/*) return 1 ;; esac
    done
  done
  printf '%s\n' "$physical"
}
