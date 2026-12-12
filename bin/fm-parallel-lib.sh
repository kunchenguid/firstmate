#!/usr/bin/env bash
# fm-parallel-lib.sh - bounded batches of independent jobs with per-job
# exit-status files.
#
# Why this exists: three callers had grown three copies of the same pattern -
# run independent per-item probes concurrently up to a cap, wait for the
# batch, and let the caller render results in its own order so concurrency
# can never interleave or mis-attribute output (fm-bootstrap.sh's deferred
# network sweeps, fm-fleet-snapshot.sh's per-task current-state reads).
# fm-session-start.sh's per-task endpoint reads were the remaining serial
# copy: N tasks paid N sequential probe bounds. This lib codifies the shared
# shape once; callers keep their own rendering and bounds.
#
# Contract:
#   fm_par_begin <max-concurrent>  # sets FM_PAR_DIR; returns 1 on failure
#                                  # or while a batch is already active
#                                  # (caller falls back to its serial path)
#   fm_par_submit <name> <cmd...>  # runs cmd in the background; its exit
#                                  # status lands in the job's status file
#                                  # when the job finishes. Submitting beyond
#                                  # the cap first waits for the whole active
#                                  # batch (batch semantics, as in the fleet
#                                  # snapshot: a batch pays its slowest job
#                                  # once, never a rolling tail). Returns 1
#                                  # without launching when no command words
#                                  # remain after the name.
#   fm_par_finish                  # waits for every outstanding job
#   fm_par_rc <name>               # sets FM_PAR_RC; returns 1 with
#                                  # FM_PAR_RC empty when no status file
#                                  # exists (the job died before recording
#                                  # one) - the caller maps that to its own
#                                  # failure class
#   fm_par_cleanup                 # waits for outstanding jobs, then
#                                  # removes the result dir; idempotent
#
# All entry points must run in the caller's current shell, never in a
# pipeline or command substitution: the counters they maintain would
# update only the subshell copy and silently evaporate.
#
# Job stdout/stderr go to /dev/null: this lib transports exit statuses only.
# Callers that need output capture it to per-job files themselves inside
# their submitted command. Job names map to file names by sanitizing
# ([^A-Za-z0-9._-] becomes '_', an empty name becomes 'job', the sanitized
# part is truncated to 150 chars) and appending a hash of the full original
# name, so distinct names never share one status file and long names stay
# within filename limits. fm_par_submit and fm_par_rc map identically, so
# a surprising task id still round-trips to its own status file.

FM_PAR_DIR=''
FM_PAR_MAX=8
FM_PAR_ACTIVE=0
FM_PAR_PIDS=''
# shellcheck disable=SC2034 # Output global, read by the sourcing caller.
FM_PAR_RC=''

fm_par_begin() {  # <max-concurrent>
  local _fm_par_max=${1:-8}
  [ -z "${FM_PAR_DIR:-}" ] || return 1
  case "$_fm_par_max" in
    ''|*[!0-9]*) _fm_par_max=8 ;;
  esac
  while [ ${#_fm_par_max} -gt 1 ]; do
    case "$_fm_par_max" in
      0*) _fm_par_max=${_fm_par_max#0} ;;
      *) break ;;
    esac
  done
  [ ${#_fm_par_max} -gt 2 ] && _fm_par_max=32
  [ "$_fm_par_max" -gt 0 ] 2>/dev/null || _fm_par_max=8
  [ "$_fm_par_max" -le 32 ] || _fm_par_max=32
  FM_PAR_DIR=$(mktemp -d "${TMPDIR:-/tmp}/fm-par.XXXXXX" 2>/dev/null) || return 1
  [ -n "$FM_PAR_DIR" ] && [ -d "$FM_PAR_DIR" ] || return 1
  FM_PAR_MAX=$_fm_par_max
  FM_PAR_ACTIVE=0
  FM_PAR_PIDS=''
  FM_PAR_RC=''
}

fm_par_wait_batch() {
  local _fm_par_pid
  for _fm_par_pid in $FM_PAR_PIDS; do
    wait "$_fm_par_pid" 2>/dev/null || true
  done
  FM_PAR_PIDS=''
  FM_PAR_ACTIVE=0
}

# shellcheck disable=SC2034 # Scratch global shared by the helpers below.
FM_PAR_NAME=''
fm_par_sanitize() {  # <name> -> FM_PAR_NAME holds the file-safe job name
  local _fm_par_raw=${1:-} _fm_par_h=5381 _fm_par_i _fm_par_c _fm_par_code _fm_par_hash
  FM_PAR_NAME=${_fm_par_raw//[!A-Za-z0-9._-]/_}
  [ -n "$FM_PAR_NAME" ] || FM_PAR_NAME=job
  [ ${#FM_PAR_NAME} -le 150 ] || FM_PAR_NAME=${FM_PAR_NAME:0:150}
  for ((_fm_par_i = 0; _fm_par_i < ${#_fm_par_raw}; _fm_par_i++)); do
    _fm_par_c=${_fm_par_raw:_fm_par_i:1}
    printf -v _fm_par_code '%d' "'$_fm_par_c"
    _fm_par_h=$(( (_fm_par_h * 33 + _fm_par_code) & 0xffffffff ))
  done
  printf -v _fm_par_hash '%08x' "$_fm_par_h"
  FM_PAR_NAME="$FM_PAR_NAME.$_fm_par_hash"
}

fm_par_submit() {  # <name> <cmd...>
  local _fm_par_name=${1:-} _fm_par_rc_file
  [ $# -ge 1 ] || return 1
  shift
  [ $# -ge 1 ] || return 1
  fm_par_sanitize "$_fm_par_name"
  _fm_par_name=$FM_PAR_NAME
  [ -n "$FM_PAR_DIR" ] && [ -d "$FM_PAR_DIR" ] || return 1
  _fm_par_rc_file="$FM_PAR_DIR/$_fm_par_name.rc"
  (
    "$@" >/dev/null 2>&1
    printf '%s' "$?" > "$_fm_par_rc_file" 2>/dev/null
  ) &
  FM_PAR_PIDS="$FM_PAR_PIDS $!"
  FM_PAR_ACTIVE=$((FM_PAR_ACTIVE + 1))
  if [ "$FM_PAR_ACTIVE" -ge "$FM_PAR_MAX" ]; then
    fm_par_wait_batch
  fi
}

fm_par_finish() {
  fm_par_wait_batch
}

fm_par_rc() {  # <name> -> FM_PAR_RC, rc 1 when no status was recorded
  local _fm_par_name=${1:-}
  fm_par_sanitize "$_fm_par_name"
  _fm_par_name=$FM_PAR_NAME
  FM_PAR_RC=''
  [ -n "$FM_PAR_DIR" ] && [ -f "$FM_PAR_DIR/$_fm_par_name.rc" ] || return 1
  FM_PAR_RC=$(cat "$FM_PAR_DIR/$_fm_par_name.rc" 2>/dev/null) || return 1
  case "$FM_PAR_RC" in
    ''|*[!0-9]*) FM_PAR_RC=''; return 1 ;;
  esac
}

fm_par_cleanup() {
  [ -n "${FM_PAR_DIR:-}" ] || return 0
  [ -n "${FM_PAR_PIDS:-}" ] && fm_par_wait_batch
  rm -rf "$FM_PAR_DIR" 2>/dev/null || true
  FM_PAR_DIR=''
  FM_PAR_ACTIVE=0
  FM_PAR_PIDS=''
}
