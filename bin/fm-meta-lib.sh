#!/usr/bin/env bash
# fm-meta-lib.sh - single-pass reader for state/<id>.meta key=value records.
#
# Why this exists: fm_meta_get (fm-backend.sh) answers one field per call by
# re-reading the whole file inside a command-substitution subshell. Callers
# that need many fields from one record - the fleet snapshot asks ~20 per
# task, the session-start digest asks window/backend/target per task - paid
# one full file scan and one fork per field. Measured on a 21-field record:
# 21 fm_meta_get calls cost ~33ms; one fm_meta_load plus in-memory lookups
# costs a small fraction of that and scales with tasks, not fields x tasks.
#
# Contract (value-identical to fm_meta_get for stored keys):
#   - lines are `key=value`; the LAST occurrence of a key wins
#   - a missing file or key yields an empty value; loading never errors
#   - only keys matching [A-Za-z0-9_]+ are stored (the meta format's key
#     alphabet); any other key reads back empty and is NOT stored, unlike
#     fm_meta_get which can read some out-of-alphabet keys - no writer
#     emits those, and migrated callers must not depend on them
#   - fm_meta_loaded_target mirrors fm_backend_target_of_meta's VALUE
#     only; it returns 0 always, where the legacy helper returns 1 when
#     no target exists (migrated callers ignore the code)
#
# Bash 3.2 safe: no associative arrays. Loaded values live in
# FM_META_VALUE_<KEY> variables, assigned once per line through a
# single-quoted eval word (printf %q is not used: on bash 3.2 it leaves
# a leading or post-colon tilde unescaped and eval would expand it), and
# read back through indirect expansion - no subshell, no file IO.
#
# Usage:
#   fm_meta_load "$meta"          # once per record, per process
#   fm_meta_field kind            # sets FM_META_VALUE (no subshell)
#   kind=$FM_META_VALUE
#   fm_meta_loaded_backend        # FM_META_VALUE = backend or tmux default
#   fm_meta_loaded_target         # FM_META_VALUE = recorded endpoint target
#
# fm_meta_field sets a global on purpose: capturing via $(...) would fork a
# subshell per field and recreate the cost this lib removes. Loading a new
# record replaces the previous one (tracked keys are unset first), so nested
# use must finish with one record before loading the next.

FM_META_KEYS=''
# shellcheck disable=SC2034 # Output global, read by the sourcing caller.
FM_META_LOADED=0
# shellcheck disable=SC2034 # Output global, read by the sourcing caller.
FM_META_VALUE=''

fm_meta_load() {  # <meta-file>
  local _fm_meta_file=${1:-} _fm_meta_line _fm_meta_key _fm_meta_val _fm_meta_old _fm_meta_q _fm_meta_c
  local _fm_meta_i
  for _fm_meta_old in $FM_META_KEYS; do
    unset "FM_META_VALUE_${_fm_meta_old}" 2>/dev/null || true
  done
  FM_META_KEYS=''
  FM_META_LOADED=0
  FM_META_VALUE=''
  [ -f "$_fm_meta_file" ] || return 0
  while IFS= read -r _fm_meta_line || [ -n "$_fm_meta_line" ]; do
    case "$_fm_meta_line" in
      *=*)
        _fm_meta_key=${_fm_meta_line%%=*}
        _fm_meta_val=${_fm_meta_line#*=}
        case "$_fm_meta_key" in
          ''|*[!A-Za-z0-9_]*) continue ;;
        esac
        case " $FM_META_KEYS " in
          *" $_fm_meta_key "*) ;;
          *) FM_META_KEYS="$FM_META_KEYS $_fm_meta_key" ;;
        esac
        # Single-quoted assignment word: literal by construction on every
        # bash (no tilde expansion, no command substitution). The wrap is
        # O(1) unless the value contains a quote, which takes the loop;
        # the key charset above is validated, so the variable name is safe.
        case "$_fm_meta_val" in
          *"'"*)
            _fm_meta_q="'"
            for ((_fm_meta_i = 0; _fm_meta_i < ${#_fm_meta_val}; _fm_meta_i++)); do
              _fm_meta_c=${_fm_meta_val:_fm_meta_i:1}
              if [ "$_fm_meta_c" = "'" ]; then
                _fm_meta_q="$_fm_meta_q'\\''"
              else
                _fm_meta_q="$_fm_meta_q$_fm_meta_c"
              fi
            done
            _fm_meta_q="$_fm_meta_q'"
            ;;
          *) _fm_meta_q="'$_fm_meta_val'" ;;
        esac
        eval "FM_META_VALUE_${_fm_meta_key}=${_fm_meta_q}"
        ;;
    esac
  done < "$_fm_meta_file" 2>/dev/null || true
  # shellcheck disable=SC2034 # Output global, read by the sourcing caller.
  FM_META_LOADED=1
}

fm_meta_field() {  # <key> -> FM_META_VALUE (empty when absent)
  local _fm_meta_name
  case "${1:-}" in
    ''|*[!A-Za-z0-9_]*) FM_META_VALUE=''; return 0 ;;
  esac
  _fm_meta_name="FM_META_VALUE_${1:-}"
  FM_META_VALUE="${!_fm_meta_name:-}"
}

# fm_meta_loaded_backend: the loaded record's backend, defaulting to tmux.
# Mirrors fm_backend_of_meta so migrated callers keep the P1 compatibility
# contract (a record with no backend= line is a legacy tmux record).
fm_meta_loaded_backend() {
  fm_meta_field backend
  [ -n "$FM_META_VALUE" ] || FM_META_VALUE=tmux
}

# fm_meta_loaded_target: the loaded record's endpoint target. Mirrors
# fm_backend_target_of_meta: orca and t3code carry opaque terminal ids in
# their own fields; every other backend addresses the recorded window.
fm_meta_loaded_target() {
  fm_meta_loaded_backend
  case "$FM_META_VALUE" in
    orca)
      fm_meta_field terminal
      [ -n "$FM_META_VALUE" ] || fm_meta_field window
      ;;
    t3code)
      fm_meta_field t3_thread_id
      [ -n "$FM_META_VALUE" ] || fm_meta_field window
      ;;
    *)
      fm_meta_field window
      ;;
  esac
}
