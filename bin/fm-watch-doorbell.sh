#!/usr/bin/env bash
# fm-watch-doorbell.sh - opt-in sub-second watcher doorbell (config/watch-fast-wake).
#
# Single owner of the producer-side fast-wake doorbell that interrupts an idle
# bin/fm-watch.sh wait without polling or external dependencies.
#
# Opt-in contract:
#   - Enabled when FM_WATCH_FAST_WAKE=1, or when FM_WATCH_FAST_WAKE is unset and
#     <config>/watch-fast-wake exists.
#   - Disabled when FM_WATCH_FAST_WAKE=0, or when <config>/watch-fast-wake is
#     absent (default): every call is a fast no-op that writes no file and sends
#     no signal.
#
# Safety invariants:
#   1. Atomic token first: writes state/.watch-doorbell via temp+mv before
#      inspecting state/.watch.lock, pairing with the watcher's post-trap token
#      re-check so a ring arriving just before `wait` is never lost.
#   2. Strict watcher identity proof: sends SIGUSR1 only when state/.watch.lock
#      carries a non-empty pid-identity (written exclusively by bin/fm-watch.sh
#      after installing `trap '' USR1`), no non-watcher lock role, and a live
#      numeric pid whose OS start time still matches state/.watch.lock/pid-start.
#      A recycled PID or non-watcher lock holder is never signaled.
#
# Usage:
#   fm-watch-doorbell.sh [ring] <state-dir> [config-dir]
#   fm-watch-doorbell.sh shell-cmd <state-dir> [config-dir]
#   fm-watch-doorbell.sh -h | --help
#
# Also sourceable by bin/ scripts for in-process calls and command generation:
#   fm_watcher_fast_wake_enabled [config-dir]
#   fm_watcher_ring_doorbell <state-dir> [config-dir]
#   fm_watcher_doorbell_shell_cmd <doorbell-script> <state-dir> <config-dir>

if [ "${BASH_SOURCE[0]}" != "$0" ] && [ "${_FM_WATCH_DOORBELL_LOADED:-0}" = 1 ]; then
  return 0
fi
_FM_WATCH_DOORBELL_LOADED=1

fm_watcher_fast_wake_enabled() {  # [config-dir]
  local cfg=${1:-${CONFIG:-${FM_CONFIG_OVERRIDE:-${FM_HOME:+$FM_HOME/config}}}}
  case "${FM_WATCH_FAST_WAKE:-}" in
    1) return 0 ;;
    0) return 1 ;;
    '') [ -n "$cfg" ] && [ -e "$cfg/watch-fast-wake" ] ;;
    *) return 1 ;;
  esac
}

_fm_doorbell_shell_quote() {  # <value>
  local rest=$1 out="'"
  while :; do
    case "$rest" in
      *"'"*)
        out="${out}${rest%%\'*}'\\''"
        rest=${rest#*\'}
        ;;
      *)
        printf "%s%s'" "$out" "$rest"
        return 0
        ;;
    esac
  done
}

# Emit a self-contained one-line shell command that rings the doorbell only
# when fast-wake is enabled (matching fm_watcher_fast_wake_enabled), paying
# zero forks on the default disabled path and always exiting zero.
fm_watcher_doorbell_shell_cmd() {  # <doorbell-script> <state-dir> <config-dir>
  local q_doorbell q_state q_cfg q_flag
  q_doorbell=$(_fm_doorbell_shell_quote "$1")
  q_state=$(_fm_doorbell_shell_quote "$2")
  q_cfg=$(_fm_doorbell_shell_quote "$3")
  q_flag=$(_fm_doorbell_shell_quote "$3/watch-fast-wake")
  # shellcheck disable=SC2016 # ${FM_WATCH_FAST_WAKE:-} expands when the emitted snippet runs.
  printf '{ { [ "${FM_WATCH_FAST_WAKE:-}" = 1 ] || { [ -z "${FM_WATCH_FAST_WAKE:-}" ] && [ -e %s ]; }; } && %s %s %s >/dev/null 2>&1 || true; }' \
    "$q_flag" "$q_doorbell" "$q_state" "$q_cfg"
}

_fm_doorbell_proc_starttime_to() {  # <output-var> <proc-root> <pid>
  local _fm_dpst_line _fm_dpst_val
  local -a _fm_dpst_fields
  _fm_dpst_line=$(cat "$2/$3/stat" 2>/dev/null) || return 1
  read -r -a _fm_dpst_fields <<< "${_fm_dpst_line##*)}"
  [ "${#_fm_dpst_fields[@]}" -ge 20 ] || return 1
  _fm_dpst_val=${_fm_dpst_fields[19]}
  case "$_fm_dpst_val" in
    ''|*[!0-9]*) return 1 ;;
  esac
  printf -v "$1" '%s' "$_fm_dpst_val"
}

_fm_doorbell_pid_start() {  # <pid>
  local pid=$1 proc_root starttime out
  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  if declare -F fm_pid_start_time >/dev/null 2>&1; then
    fm_pid_start_time "$pid"
    return $?
  fi
  proc_root=${FM_PROC_ROOT_OVERRIDE:-/proc}
  if [ -r "$proc_root/$pid/stat" ] && [ -r "$proc_root/$pid/cmdline" ]; then
    _fm_doorbell_proc_starttime_to starttime "$proc_root" "$pid" || return 1
    printf 'proc-starttime=%s\n' "$starttime"
    return 0
  fi
  out=$(LC_ALL=C TZ=UTC0 ps -p "$pid" -o lstart= 2>/dev/null) || return 1
  out=${out#"${out%%[![:space:]]*}"}
  out=${out%"${out##*[![:space:]]}"}
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

fm_watcher_ring_doorbell() {  # <state-dir> [config-dir]
  local state=${1:-} cfg=${2:-}
  local tmp token lockdir pid lock_role want_start cur_start recheck_pid
  [ -n "$state" ] || return 0
  [ -n "$cfg" ] || cfg=${CONFIG:-${FM_CONFIG_OVERRIDE:-${state%/*}/config}}
  fm_watcher_fast_wake_enabled "$cfg" || return 0
  [ -d "$state" ] && [ ! -L "$state" ] || return 0

  tmp=$(umask 077 && mktemp "$state/.watch-doorbell.tmp.XXXXXX" 2>/dev/null) || return 0
  token="${BASHPID:-$$}.${RANDOM:-0}.$(date +%s)"
  if ! printf '%s\n' "$token" > "$tmp" 2>/dev/null \
    || ! mv -f -- "$tmp" "$state/.watch-doorbell" 2>/dev/null; then
    rm -f -- "$tmp" 2>/dev/null || true
    return 0
  fi

  lockdir="$state/.watch.lock"
  [ -s "$lockdir/pid-identity" ] || return 0
  { IFS= read -r lock_role < "$lockdir/role"; } 2>/dev/null || lock_role=
  [ -z "$lock_role" ] || return 0
  { IFS= read -r pid < "$lockdir/pid"; } 2>/dev/null || return 0
  case "$pid" in
    ''|*[!0-9]*) return 0 ;;
  esac
  [ "$pid" != "${WATCHER_PID:-}" ] || return 0
  { IFS= read -r want_start < "$lockdir/pid-start"; } 2>/dev/null || return 0
  [ -n "$want_start" ] || return 0
  cur_start=$(_fm_doorbell_pid_start "$pid") || return 0
  [ "$cur_start" = "$want_start" ] || return 0
  [ -s "$lockdir/pid-identity" ] || return 0
  { IFS= read -r recheck_pid < "$lockdir/pid"; } 2>/dev/null || return 0
  [ "$recheck_pid" = "$pid" ] || return 0
  kill -USR1 "$pid" 2>/dev/null || true
  return 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -u
  case "${1:-}" in
    -h|--help)
      sed -n '2,33{s/^# \{0,1\}//;p;}' "$0"
      exit 0
      ;;
    shell-cmd)
      shift
      if [ "$#" -lt 1 ] || [ "$#" -gt 2 ] || [ -z "${1:-}" ]; then
        printf 'usage: %s shell-cmd <state-dir> [config-dir]\n' "${0##*/}" >&2
        exit 2
      fi
      _fm_db_dir=$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)
      _fm_db_cfg=${2:-${CONFIG:-${FM_CONFIG_OVERRIDE:-${1%/*}/config}}}
      fm_watcher_doorbell_shell_cmd "$_fm_db_dir/fm-watch-doorbell.sh" "$1" "$_fm_db_cfg"
      printf '\n'
      exit 0
      ;;
    ring)
      shift
      ;;
  esac
  if [ "$#" -lt 1 ] || [ "$#" -gt 2 ] || [ -z "${1:-}" ]; then
    printf 'usage: %s [ring|shell-cmd] <state-dir> [config-dir]\n' "${0##*/}" >&2
    exit 2
  fi
  fm_watcher_ring_doorbell "$1" "${2:-}"
fi
