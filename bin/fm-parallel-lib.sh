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
#                                  # (caller falls back to its serial path)
#   fm_par_submit <name> <cmd...>  # runs cmd in the background; its exit
#                                  # status lands in $FM_PAR_DIR/<name>.rc
#                                  # when the job finishes. Submitting beyond
#                                  # the cap first waits for the whole active
#                                  # batch (batch semantics, as in the fleet
#                                  # snapshot: a batch pays its slowest job
#                                  # once, never a rolling tail).
#   fm_par_finish                  # waits for every outstanding job
#   fm_par_rc <name>               # sets FM_PAR_RC; returns 1 with
#                                  # FM_PAR_RC empty when no status file
#                                  # exists (the job died before recording
#                                  # one) - the caller maps that to its own
#                                  # failure class
#   fm_par_cleanup                 # removes the result dir; idempotent
#
# Job stdout/stderr go to /dev/null: this lib transports exit statuses only.
# Callers that need output capture it to per-job files themselves inside
# their submitted command. Job names are sanitized for use as file names
# ([^A-Za-z0-9._-] becomes '_', an empty name becomes 'job'); fm_par_submit
# and fm_par_rc sanitize identically, so a surprising task id still
# round-trips to its own status file.

FM_PAR_DIR=''
FM_PAR_MAX=8
FM_PAR_ACTIVE=0
FM_PAR_PIDS=''
# shellcheck disable=SC2034 # Output global, read by the sourcing caller.
FM_PAR_RC=''

fm_par_begin() {  # <max-concurrent>
  local _fm_par_max=${1:-8}
  case "$_fm_par_max" in
    ''|*[!0-9]*) _fm_par_max=8 ;;
  esac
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
fm_par_sanitize() {  # <name> -> FM_PAR_NAME holds the sanitized name
  FM_PAR_NAME=''
  [ -n "$1" ] || { FM_PAR_NAME=job; return 0; }
  FM_PAR_NAME=${1//[!A-Za-z0-9._-]/_}
}

fm_par_submit() {  # <name> <cmd...>
  local _fm_par_name=$1 _fm_par_rc_file
  shift
  fm_par_sanitize "$_fm_par_name"
  _fm_par_name=$FM_PAR_NAME
  [ -n "$FM_PAR_DIR" ] && [ -d "$FM_PAR_DIR" ] || return 1
  _fm_par_rc_file="$FM_PAR_DIR/$_fm_par_name.rc"
  (
    "$@" >/dev/null 2>&1
    printf '%s' "$?" > "$_fm_par_rc_file"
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
  local _fm_par_name=$1
  fm_par_sanitize "$_fm_par_name"
  _fm_par_name=$FM_PAR_NAME
  FM_PAR_RC=''
  [ -n "$FM_PAR_DIR" ] && [ -f "$FM_PAR_DIR/$_fm_par_name.rc" ] || return 1
  FM_PAR_RC=$(cat "$FM_PAR_DIR/$_fm_par_name.rc" 2>/dev/null) || return 1
  case "$FM_PAR_RC" in
    ''|*[!0-9-]*) FM_PAR_RC=''; return 1 ;;
  esac
}

fm_par_cleanup() {
  [ -n "${FM_PAR_DIR:-}" ] || return 0
  rm -rf "$FM_PAR_DIR" 2>/dev/null || true
  FM_PAR_DIR=''
  FM_PAR_ACTIVE=0
  FM_PAR_PIDS=''
}
