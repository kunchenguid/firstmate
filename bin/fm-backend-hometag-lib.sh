#!/usr/bin/env bash
# bin/fm-backend-hometag-lib.sh - shared per-installation home-tag derivation
# for session-provider backends whose container has ONE namespace shared by
# every firstmate home on the machine, with no native per-home split (cmux's
# one app-global workspace list, zellij's one shared "firstmate" session's
# tab bar, tern's one window-global session list). Without a per-home
# discriminator embedded in the actual title/name, two firstmate homes (two
# secondmates, a primary plus a secondmate, or two independent primary
# installations) whose task ids
# happen to collide can send/peek/close each other's tabs - the gap a
# captain-directed no-mistakes review gate caught for cmux
# (docs/cmux-backend.md) and this same tag mechanism was later ported to
# zellij to close for the same reason (docs/zellij-backend.md "Home-scoped
# tab titles").
#
# fm_backend_hometag() derives a short, stable tag: a readable prefix
# ("firstmate" for the primary home, "2ndmate-<id>" for a secondmate home
# carrying .fm-secondmate-home) plus a short hash of the resolved FM_ROOT
# path, so distinct installations - including multiple primaries on one
# machine - never collide even though they share one backend-global
# namespace. Callers source this file AFTER resolving their own
# FM_HOME/FM_ROOT fallbacks (every adapter already does this for its own
# purposes before any other function runs).
#
# fm_backend_task_title() is the owner-aware title a task's tab shows to the
# captain, read from the same marker: "<task>" in a primary home, and
# "<mate-id> › <task>" in a secondmate home, where a task id that already
# begins "<mate-id>-" drops that repeat. A marker whose id is not plain
# [A-Za-z0-9._-] names no owner, so the title is the bare task id. It is
# display only and never a lookup key, and never option-shaped: one that would
# begin with "-" (a CLI would read it as a flag) keeps an "fm" prefix.
#
# Moving/relocating a firstmate installation changes its FM_ROOT path and
# therefore its tag; titles created under the old tag simply stop matching -
# an accepted limitation, no worse than the existing fact that a task's
# recorded absolute worktree path does not survive a move either.

FM_BACKEND_HOMETAG_SECONDMATE_MARKER=".fm-secondmate-home"

# fm_backend_secondmate_id: this home's own second-mate id from its marker,
# empty for a primary home.
fm_backend_secondmate_id() {
  local marker="$FM_HOME/$FM_BACKEND_HOMETAG_SECONDMATE_MARKER"
  [ -f "$marker" ] || return 0
  tr -d '[:space:]' < "$marker" 2>/dev/null
  return 0
}

fm_backend_task_title() { # <task-id>
  local mate title LC_ALL=C
  mate=$(fm_backend_secondmate_id)
  title=$1
  case "$mate" in *[!A-Za-z0-9._-]*) mate= ;; esac
  if [ -n "$mate" ]; then
    title=${1#"$mate"-}
    title="$mate › ${title:-$1}"
  fi
  case "$title" in -*) title="fm$title" ;; esac
  printf '%s' "$title"
}

fm_backend_hometag() {
  local id prefix root hash
  id=$(fm_backend_secondmate_id)
  prefix="firstmate"
  [ -z "$id" ] || prefix="2ndmate-$id"
  root=$(cd "$FM_ROOT" 2>/dev/null && pwd -P) || root=$FM_ROOT
  if command -v shasum >/dev/null 2>&1; then
    hash=$(printf '%s' "$root" | shasum -a 256 | awk '{print substr($1,1,8)}')
  elif command -v sha256sum >/dev/null 2>&1; then
    hash=$(printf '%s' "$root" | sha256sum | awk '{print substr($1,1,8)}')
  else
    hash=$(printf '%s' "$root" | cksum | awk '{printf "%08x", $1}')
  fi
  printf '%s-%s' "$prefix" "$hash"
}
