#!/usr/bin/env bash
# Shared "is this git lock file provably abandoned?" decision procedure.
#
# ONE owner for the staleness proof fm-teardown.sh relies on for a worktree
# index.lock: a lock is provably stale iff ALL of the following hold -
#   1. the lock file still exists;
#   2. none of the caller's known processes (FM_LOCK_HOLDER_PIDS) holds the lock
#      file open, and none holds the companion directory (the worktree) open as
#      cwd or an fd - a live git process keeps its own lock open for the whole
#      operation. No whole-system lsof is ever run, so a caller with no known
#      process set can never prove a lock stale;
#   3. its mtime age is at least a caller-supplied threshold - a freshly created
#      lock might belong to a process lsof has not yet reflected.
# ANY uncertainty - no process set, lsof missing, an lsof error or timeout, an
# unreadable mtime - returns non-zero (NOT stale): fail safe, never remove a lock
# that cannot be proven dead.
# Diagnostics print to stderr prefixed by ${FM_LOCK_LOG_PREFIX:-fm-lock} so each
# caller's output stays recognizable.

# shellcheck source=bin/fm-timeout-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-timeout-lib.sh"

fm_lock_log() {
  echo "${FM_LOCK_LOG_PREFIX:-fm-lock}: $*" >&2
}

# Portable mtime in epoch seconds. Kept self-contained so this leaf lib drags in
# no wake-queue machinery when a caller only needs the staleness proof.
fm_lock_path_mtime() {
  if [ "$(uname)" = Darwin ]; then
    /usr/bin/stat -f %m "$1" 2>/dev/null
  else
    stat -c %Y "$1" 2>/dev/null
  fi
}

# fm_lock_has_live_holder <lock> <dir>: 0 if a live process holds $lock open or
# holds the companion $dir open (as cwd or an fd), OR if the answer is uncertain;
# 1 only when the holder is provably absent. Only the processes named in
# FM_LOCK_HOLDER_PIDS (comma-separated) are inspected, never the whole system:
# their open files are listed (lsof -b -w -a -p, under an 8s bound, so a stalled
# network volume can never hang the check) and compared with the canonical lock
# and dir paths. An unset or empty process set cannot account for the holder, so
# it is uncertain too, as is a missing lsof, an lsof error or timeout, or an
# empty answer while a named process is still alive.
fm_lock_has_live_holder() {
  local lock=$1 dir=$2 pids=${FM_LOCK_HOLDER_PIDS:-} canon_lock='' canon_dir='' out rc alive line
  pids=${pids%,}
  if [ -z "$pids" ]; then
    fm_lock_log "cannot prove git lock $lock has no live holder: no known process set accounts for it and no whole-system lsof is ever run; leaving it in place"
    return 0
  fi
  command -v lsof >/dev/null 2>&1 || return 0
  if [ -n "$lock" ]; then
    canon_lock=$(cd "$(dirname "$lock")" 2>/dev/null && pwd -P) || return 0
    canon_lock=$canon_lock/$(basename "$lock")
  fi
  if [ -n "$dir" ]; then
    canon_dir=$(cd "$dir" 2>/dev/null && pwd -P) || return 0
  fi
  out=$(fm_run_timed "${FM_LSOF_TIMEOUT_SECS:-8}" lsof -b -w -a -p "$pids" -Fn 2>/dev/null </dev/null)
  rc=$?
  case "$rc" in
    0) ;;
    1)
      if [ -z "$out" ]; then
        alive=$(ps -p "$pids" -o pid= 2>/dev/null | tr -d ' ') || alive=''
        if [ -n "$alive" ]; then
          fm_lock_log "lsof check failed for git lock $lock: no answer for live processes $pids; leaving it in place"
          return 0
        fi
      fi
      ;;
    *)
      fm_lock_log "lsof check failed for git lock $lock with exit $rc; leaving it in place"
      return 0
      ;;
  esac
  while IFS= read -r line; do
    case "$line" in
      n*)
        { [ -n "$canon_lock" ] && [ "${line#n}" = "$canon_lock" ]; } && return 0
        { [ -n "$canon_dir" ] && [ "${line#n}" = "$canon_dir" ]; } && return 0
        ;;
    esac
  done <<EOF
$out
EOF
  return 1
}

# fm_lock_age <lock>: prints the lock's mtime age in whole seconds, or fails.
fm_lock_age() {
  local lock=$1 m now
  m=$(fm_lock_path_mtime "$lock") || return 1
  case "$m" in ''|*[!0-9]*) return 1 ;; esac
  now=$(date +%s) || return 1
  case "$now" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$(( now - m ))"
}

# fm_lock_is_provably_stale <lock> <dir> <min_age_secs>: THE proof. Returns 0 iff
# the lock exists, has no live holder, and its mtime age is at least
# <min_age_secs>. Returns non-zero on any uncertainty - never remove a lock this
# returns non-zero for.
fm_lock_is_provably_stale() {
  local lock=$1 dir=$2 min_age=$3 age
  [ -n "$lock" ] && [ -e "$lock" ] || return 1
  fm_lock_has_live_holder "$lock" "$dir" && return 1
  if ! age=$(fm_lock_age "$lock"); then
    fm_lock_log "cannot read mtime for git lock $lock; leaving it in place"
    return 1
  fi
  [ "$age" -ge "$min_age" ]
}
