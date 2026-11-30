#!/usr/bin/env bash

fm_task_scratch_within() {
  local path=$1 boundary=$2
  while :; do
    if [ "$path" = "$boundary" ] || [ "$path" -ef "$boundary" ]; then
      return 0
    fi
    case "$path" in /|.) return 1 ;; esac
    fm_dirname_to path "$path"
  done
}

fm_task_scratch_path() {
  local path=$1 project=$2 worktree=$3 parent leaf physical protected boundary ancestor
  case "$path" in /*) ;; *) return 1 ;; esac
  case "$path/" in *$'\n'*|*/../*|*/./*) return 1 ;; esac
  fm_dirname_to parent "$path"
  fm_basename_to leaf "$path"
  [ "$leaf" != / ] || return 1
  ancestor=$(CDPATH='' cd -P -- "$parent" 2>/dev/null && pwd -P) || return 1
  [ "$parent" -ef "$ancestor" ] || return 1
  physical="${ancestor%/}/$leaf"
  [ ! -L "$physical" ] || return 1
  if [ -e "$physical" ]; then
    ancestor=$(CDPATH='' cd -P -- "$physical" 2>/dev/null && pwd -P) || return 1
    [ "$physical" -ef "$ancestor" ] || return 1
    physical=$ancestor
  fi
  case "$physical" in *$'\n'*) return 1 ;; esac
  [ ! "$physical" -ef /tmp ] && [ ! "$physical" -ef /work ] || return 1
  for protected in "$FM_HOME" "$STATE"; do
    for boundary in "$protected" "$(CDPATH='' cd -P -- "$protected" 2>/dev/null && pwd -P)"; do
      [ -n "$boundary" ] || continue
      if fm_task_scratch_within "$boundary" "$physical"; then
        return 1
      fi
    done
  done
  for protected in "$FM_HOME/data" "$DATA" "$FM_HOME/config" "$CONFIG" \
    "$FM_HOME/projects" "${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}" "$project" "$worktree"; do
    [ -n "$protected" ] || continue
    for boundary in "$protected" "$(CDPATH='' cd -P -- "$protected" 2>/dev/null && pwd -P)"; do
      [ -n "$boundary" ] || continue
      if fm_task_scratch_within "$physical" "$boundary" || fm_task_scratch_within "$boundary" "$physical"; then
        return 1
      fi
    done
  done
  ancestor=$physical
  while :; do
    if [ -e "${ancestor%/}/.git" ] || [ -L "${ancestor%/}/.git" ]; then
      [ "$ancestor" -ef "$FM_HOME" ] && [ ! -L "$STATE/scratch" ] &&
        fm_task_scratch_within "$physical" "$STATE/scratch" || return 1
      break
    fi
    [ "$ancestor" != / ] || break
    fm_dirname_to ancestor "$ancestor"
  done
  printf '%s\n' "$physical"
}
