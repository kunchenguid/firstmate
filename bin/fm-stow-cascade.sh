#!/usr/bin/env bash
# Enumerate this home's registered secondmates for an internal /stow cascade.
# Usage: fm-stow-cascade.sh [--help]
#        fm-stow-cascade.sh --record-pass [<secondmate-id>]
#        fm-stow-cascade.sh --last-pass
#
# The internal /stow skill owns curation judgement; this command owns only the
# mechanical inputs a cascade needs: which homes exist, what each home's own
# startup-memory accounting says right now, and how the sweep can reach it.
#
# Enumeration comes from data/secondmates.md, the registry that already refuses
# a duplicate id, a duplicate home, and an overlapping home, so each registered
# secondmate is emitted exactly once and no home is accounted twice. A home's
# budget is that home's alone: this command never sums a fleet total, because
# config/startup-memory-budget is a per-home allowance.
#
# Each home is reported as one blank-line-separated key=value stanza:
#   secondmate=<id>
#   placement=local|remote            (host=<alias> on a remote route)
#   home=<path>
#   last_stow=<UTC timestamp>|never|unknown
#   budget_report=ok|error|timeout    (report lines follow on ok)
#   transport=agent|direct|deferred|unavailable
#   reason=<one line>                 (whenever a step did not complete)
#
# transport says how the sweep reaches that home:
#   agent     - a live secondmate agent owns the home; steer it with
#               bin/fm-send.sh so it sweeps its own uncaptured session
#               knowledge and replies through its marked return channel.
#   direct    - a local home with no live agent; curate its editable memory
#               files in place.
#   deferred  - a remote home with no live agent. There is deliberately no
#               generic remote write path (bin/fm-remote-file.sh put reaches
#               only the handoff outbox), so that home is accounted read-only
#               and curated by its next cascade once its agent is back.
#   unavailable - the home's own accounting did not complete, so no transport
#               conclusion is safe.
#
# Every step that crosses a host, plus each home's own accounting, runs under
# one hard bound (FM_STOW_CASCADE_TIMEOUT seconds, default 60), so a slow or
# unreachable home reports an exception and the sweep continues instead of
# blocking the primary's own /stow. A local endpoint probe reads this host's
# recorded backend in process, like every other caller of that contract.
#
# A secondmate home never cascades: secondmates do not own secondmates, so this
# command reports the empty cascade there rather than reaching for a registry.
#
# last_stow is when that home last recorded a completed /stow pass, so a home
# already stowed today is visible before it is asked again. --record-pass
# stamps this home's state/.stow-last-pass with the current UTC time; with a
# registered local secondmate id it stamps that home instead, for a pass the
# primary curated directly. --last-pass prints this home's last_stow line.
# never means no pass was ever recorded; unknown means the stamp could not be
# read (including a remote code root that predates it), which is shown but is
# not a cascade exception.
#
# Exit status: 0 every home reported cleanly (or there were none); 3 at least
# one home reported an exception and every home was still reported; 1 the
# cascade input itself is unusable; 2 invalid use.
set -u

usage() {
  sed -n '2,59{s/^# \{0,1\}//;p;}' "$0"
}

MODE=cascade
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  "") [ "$#" -eq 0 ] || { usage >&2; exit 2; } ;;
  --record-pass) MODE=record; [ "$#" -le 2 ] || { usage >&2; exit 2; } ;;
  --last-pass) MODE=show; [ "$#" -eq 1 ] || { usage >&2; exit 2; } ;;
  *) usage >&2; exit 2 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
REGISTRY="$DATA/secondmates.md"
BUDGET_CMD=fm-startup-memory-budget.sh
SUB_HOME_MARKER="${SUB_HOME_MARKER:-.fm-secondmate-home}"

# shellcheck source=bin/fm-ff-lib.sh
. "$SCRIPT_DIR/fm-ff-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

BOUND=${FM_STOW_CASCADE_TIMEOUT:-60}
case "$BOUND" in
  ''|*[!0-9]*) printf 'error: FM_STOW_CASCADE_TIMEOUT must be a positive integer: %s\n' "$BOUND" >&2; exit 2 ;;
esac
[ "$BOUND" -gt 0 ] \
  || { printf 'error: FM_STOW_CASCADE_TIMEOUT must be a positive integer: %s\n' "$BOUND" >&2; exit 2; }

die() { printf 'error: %s\n' "$1" >&2; exit 1; }
emit() { printf '%s\n' "$1"; }

LAST_PASS_FILE=.stow-last-pass
LAST_PASS_SHAPE='[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z'
last_pass_valid() { # <value>
  # shellcheck disable=SC2254
  case "$1" in never|$LAST_PASS_SHAPE) return 0 ;; *) return 1 ;; esac
}
last_pass_of() { # <state-dir> -> UTC stamp, never, or unknown
  local file="$1/$LAST_PASS_FILE" stamp=
  if [ ! -e "$file" ] && [ ! -L "$file" ]; then
    printf 'never\n'
    return 0
  fi
  if [ -f "$file" ] && [ ! -L "$file" ]; then
    IFS= read -r stamp < "$file" || true
  fi
  if [ "$stamp" != never ] && last_pass_valid "$stamp"; then
    printf '%s\n' "$stamp"
  else
    printf 'unknown\n'
  fi
}

record_pass() { # <state-dir>
  local dir=$1 stamp tmp
  [ -d "$dir" ] && [ ! -L "$dir" ] || die "state directory is missing: $dir"
  if [ -L "$dir/$LAST_PASS_FILE" ] || { [ -e "$dir/$LAST_PASS_FILE" ] && [ ! -f "$dir/$LAST_PASS_FILE" ]; }; then
    die "refusing $dir/$LAST_PASS_FILE: it is not a regular file"
  fi
  stamp=$(date -u +%Y-%m-%dT%H:%M:%SZ) || die "the clock could not be read"
  tmp=$(mktemp "$dir/$LAST_PASS_FILE.XXXXXX") || die "cannot write under $dir"
  if ! { printf '%s\n' "$stamp" > "$tmp" && mv -f "$tmp" "$dir/$LAST_PASS_FILE"; }; then
    rm -f "$tmp"
    die "cannot record the pass under $dir"
  fi
  emit "last_stow=$stamp"
}

if [ "$MODE" = show ]; then
  emit "last_stow=$(last_pass_of "$STATE")"
  exit 0
fi
if [ "$MODE" = record ]; then
  if [ -z "${2:-}" ]; then
    record_pass "$STATE"
    exit 0
  fi
  secondmate_registry_line_for_id "$REGISTRY" "$2" \
    || die "no single registered secondmate $2 in $REGISTRY"
  [ "$SECONDMATE_REGISTRY_REMOTE" -eq 0 ] \
    || die "secondmate $2 is remote; it records its own pass"
  validate_secondmate_home "$2" "$SECONDMATE_REGISTRY_HOME" \
    || die "secondmate $2 home is unusable: $VALIDATION_ERROR"
  record_pass "$VALIDATED_HOME/state"
  exit 0
fi

TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-stow-cascade.XXXXXX") || exit 1
# shellcheck disable=SC2317,SC2329 # Invoked by the EXIT trap.
cleanup() { rm -rf -- "$TMP"; }
trap cleanup EXIT
STEP_OUT="$TMP/step.out"

# Run one bounded external step, capturing its stdout for the caller.
# Returns the step's own status, or 124 when the bound was hit.
run_step() {
  local rc=0
  fm_run_timed "$BOUND" "$@" < /dev/null > "$STEP_OUT" 2>/dev/null || rc=$?
  return "$rc"
}

# This home's recorded secondmate endpoint for <id>, if it has one.
meta_for() { # <id>
  local meta="$STATE/$1.meta"
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 1
  grep -q '^kind=secondmate$' "$meta" 2>/dev/null || return 1
  printf '%s\n' "$meta"
}

TRANSPORT=
TRANSPORT_REASON=
set_transport() { TRANSPORT=$1; TRANSPORT_REASON=${2:-}; }

# A local home is curated in place when no live agent owns it.
resolve_local_transport() { # <id> <resolved-home>
  local id=$1 home=$2 meta backend target meta_home
  if ! meta=$(meta_for "$id"); then
    set_transport direct 'no recorded endpoint for this home'
    return 0
  fi
  meta_home=$(fm_meta_get "$meta" home)
  if [ -n "$meta_home" ] \
    && [ "$(secondmate_registry_path_key "$meta_home" 2>/dev/null || true)" != "$home" ]; then
    set_transport direct 'recorded endpoint belongs to another home'
    return 0
  fi
  backend=$(fm_backend_of_meta "$meta")
  target=$(fm_backend_target_of_meta "$meta")
  [ -n "$target" ] || target=$(fm_meta_get "$meta" window)
  if [ -z "$target" ]; then
    set_transport direct 'recorded endpoint has no target'
    return 0
  fi
  case "$(fm_backend_agent_state "$backend" "$target" 2>/dev/null || printf 'unreadable')" in
    alive) set_transport agent ;;
    *) set_transport direct 'no live agent on the recorded endpoint' ;;
  esac
}

# A remote home with no live agent is deferred, never direct: this repo has no
# generic remote write path for a home's own memory files.
resolve_remote_transport() { # <id>
  local id=$1 rc=0
  if ! meta_for "$id" >/dev/null; then
    set_transport deferred 'no recorded endpoint and no remote memory write path'
    return 0
  fi
  run_step "$SCRIPT_DIR/fm-on.sh" "$id" fm-remote-secondmate-control.sh state "$id" || rc=$?
  if [ "$rc" -eq 124 ]; then
    set_transport deferred "remote endpoint probe exceeded the ${BOUND}s bound"
    return 0
  fi
  if [ "$rc" -ne 0 ]; then
    set_transport deferred 'remote endpoint probe failed'
    return 0
  fi
  case "$(tail -1 "$STEP_OUT")" in
    alive) set_transport agent ;;
    *) set_transport deferred 'no live agent and no remote memory write path' ;;
  esac
}

if [ -e "$FM_HOME/$SUB_HOME_MARKER" ] || [ -L "$FM_HOME/$SUB_HOME_MARKER" ]; then
  emit 'role=secondmate'
  emit 'secondmates=0'
  emit 'reason=a secondmate home stows its own memory only and never cascades'
  exit 0
fi
emit 'role=primary'

if [ ! -e "$REGISTRY" ] && [ ! -L "$REGISTRY" ]; then
  emit 'secondmates=0'
  emit 'exceptions=0'
  emit 'reason=no secondmate registry in this home'
  exit 0
fi
if ! secondmate_registry_validate_bindings "$REGISTRY" secondmate_registry_path_key; then
  die "$SECONDMATE_REGISTRY_ERROR"
fi

grep '^- ' "$REGISTRY" > "$TMP/records" 2>/dev/null || : > "$TMP/records"
total=0
exceptions=0
while IFS= read -r line || [ -n "$line" ]; do
  [ -n "$line" ] || continue
  secondmate_registry_parse_line "$line" || die "malformed secondmate registry entry: $line"
  id=$SECONDMATE_REGISTRY_ID
  home=$SECONDMATE_REGISTRY_HOME
  remote=$SECONDMATE_REGISTRY_REMOTE
  host=$SECONDMATE_REGISTRY_HOST
  total=$((total + 1))
  rc=0
  printf '\n'
  emit "secondmate=$id"
  if [ "$remote" -eq 1 ]; then
    emit 'placement=remote'
    emit "host=$host"
    emit "home=$home"
    last=unknown
    run_step "$SCRIPT_DIR/fm-on.sh" "$id" fm-stow-cascade.sh --last-pass || rc=$?
    if [ "$rc" -eq 0 ]; then
      last=$(sed -n 's/^last_stow=//p' "$STEP_OUT" | head -1)
      last_pass_valid "$last" || last=unknown
    fi
    emit "last_stow=$last"
    if [ "$rc" -ne 124 ]; then
      rc=0
      run_step "$SCRIPT_DIR/fm-on.sh" "$id" "$BUDGET_CMD" report || rc=$?
    fi
  else
    emit 'placement=local'
    if ! validate_secondmate_home "$id" "$home"; then
      emit "home=$home"
      emit 'last_stow=unknown'
      emit 'budget_report=error'
      emit 'transport=unavailable'
      emit "reason=$VALIDATION_ERROR"
      exceptions=$((exceptions + 1))
      continue
    fi
    resolved=$VALIDATED_HOME
    emit "home=$resolved"
    emit "last_stow=$(last_pass_of "$resolved/state")"
    # Every FM_*_OVERRIDE is restated so a caller's own override cannot leak
    # this home's memory files into the accounting of another home.
    run_step env \
      FM_ROOT_OVERRIDE="$FM_ROOT" \
      FM_HOME="$resolved" \
      FM_STATE_OVERRIDE="$resolved/state" \
      FM_DATA_OVERRIDE="$resolved/data" \
      FM_CONFIG_OVERRIDE="$resolved/config" \
      "$SCRIPT_DIR/$BUDGET_CMD" report || rc=$?
  fi
  if [ "$rc" -eq 124 ]; then
    emit 'budget_report=timeout'
    emit 'transport=unavailable'
    emit "reason=this home exceeded the ${BOUND}s bound"
    exceptions=$((exceptions + 1))
    continue
  fi
  if [ "$rc" -ne 0 ]; then
    emit 'budget_report=error'
    emit 'transport=unavailable'
    emit "reason=this home's own accounting failed"
    exceptions=$((exceptions + 1))
    continue
  fi
  emit 'budget_report=ok'
  cat "$STEP_OUT"
  if [ "$remote" -eq 1 ]; then
    resolve_remote_transport "$id"
  else
    resolve_local_transport "$id" "$resolved"
  fi
  emit "transport=$TRANSPORT"
  [ -z "$TRANSPORT_REASON" ] || emit "reason=$TRANSPORT_REASON"
  case "$TRANSPORT" in agent|direct) ;; *) exceptions=$((exceptions + 1)) ;; esac
done < "$TMP/records"

printf '\n'
emit "secondmates=$total"
emit "exceptions=$exceptions"
[ "$exceptions" -eq 0 ] || exit 3
exit 0
