#!/usr/bin/env bash
# fm-afk-contract.sh - the one owner of the away-posture record: its schema, the
# captain's away words recorded verbatim, the read-back rendering, the entry
# announcement, and the archive at return.
#
# POSTURE. Away mode is a posture of the one supervision session, recorded in
# state/.afk-contract and never inferred from chat. While an away record exists
# the home is afk; the captain's first unmarked message archives it (the return
# path in bin/fm-afk-return.sh calls `archive` through bin/fm-afk-launch.sh stop).
# Being away changes how the captain is informed and what happens at a
# captain-owned decision point, never the authority set. Hold-for-return is the
# only reach profile this release records: there is no phone channel, and the
# entry announcement says so every time.
#
# AWAY OR QUIET. The same record also backs daemon-backed quiet mode, which a
# quiet entry marks with `mode: quiet`: the captain is present there, so a quiet
# record holds nothing for a return. fm_afk_contract_mode (the `mode`
# subcommand) is the one reading of which posture a record is, and
# fm_afk_contract_away_present is true only for an away record; any record
# without a valid quiet mode reads as away, so a damaged mode keeps the holds.
# A quiet record's announcement and read-back say it holds nothing and name no
# reach, return, or spend cap; an away record's are unchanged. Only a quiet
# entry over no record or over a quiet record writes one: an away entry over a
# quiet record, a refresh included, rewrites it as away, and a quiet entry never
# turns a standing away record quiet (the captain's return comes first).
#
# ENTRY IS THE GO. `/afk` itself is the captain's go: `enter` writes the record
# in the same turn, before any other work, and never waits for a further human
# response, because the captain who typed /afk may not look at the screen again.
# The read-back is printed after the record exists; it is informational, never a
# gate, and never asks for a go.
#
# THE RECORD IS THE WORDS. The captain's away words are the whole mandate: they
# are recorded verbatim, read back as plain sentences by firstmate after entry,
# and acted on by the supervision session's own judgment at the
# moment an event makes them relevant, through the guarded scripts and under the
# standing authority it already has (bin/fm-branch-prompt.sh "Postures" owns the
# execution rules). NO PARSER, TOKENIZER, CLASSIFIER, OR GRAMMAR READS THE WORDS
# HERE, BY THE CAPTAIN'S MANDATE: this script never tokenizes, classifies, or
# semantically validates them, records no clause fields, ids, or verbs, and keeps
# no per-task merge-grant list. What stays mechanical is exactly what a script can
# check without reading words: a merge green at its live head under this record's
# lock, synchronous merges only, the spend cap, and the never-set.
# HARD RULE: destructive, irreversible, and security-sensitive actions are never
# pre-authorizable whatever the words say.
#
# RECORD (state/.afk-contract; written only by this script; YAML-shaped so a
# human can read it, but parsed only here - consumers use the read subcommands):
#   version: 2
#   entered: <UTC ISO 8601>
#   entered_epoch: <seconds>
#   expected_return: <UTC ISO 8601> | -
#   reach_channels: none
#   reach_announced: <the one-sentence reach announcement>
#   spend_max_concurrent_workers: <n>   concurrent-worker cap (SPEND CAP below)
#   confirmed: <UTC ISO 8601>       when this mandate was recorded; /afk itself
#   confirmed_epoch: <seconds>        is the go, so no later human step stamps it
#   mode: quiet                    only on a quiet entry (FM_AFK_MODE=quiet); absent
#                                  means away
#   words: | or |-                 the captain's words, verbatim, never edited,
#     <line>                       one record line per input line (or `words: -`
#     ...                          when /afk carried no words); `|` retains a
#                                  final newline and `|-` records its absence
# The words block runs to the end of a version 2 record; in a version 1 record
# only its legacy clauses:, refused:, and merge_grants: sections end it. Any
# other line after the header that is not a stored line is damage, not a
# boundary, so a truncated mandate can never read as a whole one.
# A version 1 record (the retired clause model) still validates and reads: its
# scalar fields and words are read exactly as above, and its clauses:, refused:,
# and merge_grants: sections are ignored, so an upgrade never breaks a live away
# window. Only version 2 is ever written.
# The retired two-step entry staged a proposal at state/.afk-contract.proposed;
# no proposal is written any more, and `enter` removes one an older version left
# behind. Archived final records live under state/afk-contracts/ as
# <entered_epoch>.afk-contract, and replaced mandates use
# <entered_epoch>-superseded-<confirmed_epoch>.afk-contract.
# A replacement carries the original session entry forward. Durable
# archive-chain identity and same-second session identity are deferred, with no
# owner: no incident motivates them.
#
# Usage:
#   fm-afk-contract.sh enter [--words-file <path> | --words <text>]
#       [--expected-return <UTC ISO 8601>] [--spend <n>]
#     Write the record now, with no separate confirmation step, then print the
#     entry announcement and the read-back. Exit 0 on success and 2 on a usage
#     error. --words-file keeps the file's bytes verbatim, trailing newlines
#     included. With no words while a record stands, this is a refresh that
#     leaves the standing record untouched; new words replace the mandate,
#     carry the original session entry forward, and archive the superseded
#     record. A replacement is staged before the prior record is archived and
#     replaced. `propose` and `confirm` were retired with the wait-for-go gate.
#     Without --spend the recorded cap follows SPEND CAP below.
#   fm-afk-contract.sh readback
#     The record's content for the captain and for the away session: the words
#     verbatim plus the entry time, expected return, spend cap, and reach line
#     (for a quiet record, the entry time and that nothing is held).
#   fm-afk-contract.sh mode [--path <record>]
#     Print `away` or `quiet` (AWAY OR QUIET above); exit 1 with no record.
#   fm-afk-contract.sh field <name> [--path <record>]
#   fm-afk-contract.sh words [--path <record>]
#   fm-afk-contract.sh validate [--path <record>]  exit 0 when the record is readable and complete
#   fm-afk-contract.sh live-workers
#     Print the ordinary worker count this home holds right now (SPEND CAP
#     below). Reads no posture record, so it answers before an entry as well as
#     during one.
#   fm-afk-contract.sh archive              move the record aside; print its path
#   fm-afk-contract.sh archived <entered_epoch>   print that archived record's path
#
# CROSS-SUBSYSTEM LOCK (state/.afk-contract.lock; this script is its one owner).
# This record is authority another subsystem reads and then ACTS on outside this
# script: bin/fm-pr-merge.sh reads an away record as away merge authority
# and afterwards hands a merge to the forge. A publication, replacement, or
# archive landing between that read and the forge handoff would land a merge on
# authority that no longer holds, so the two subsystems share one lock instead of
# each locking its own records: the record-mutating subcommands (enter,
# archive) hold it across their mutation, and a reader that acts on the record
# holds it across both its read and that action (fm_afk_contract_lock_hold /
# fm_afk_contract_lock_release). The read-only subcommands never take it, so a
# holder can still read the record it locked. Neither side ever proceeds without
# it: the acquire is bounded, and a bound that is hit refuses and names the live
# holder rather than racing. That fixed bound is 120 seconds, sized so only a
# genuinely wedged holder trips it. A lock left by a killed process is reclaimed
# by the ordinary stale-owner recovery in bin/fm-wake-lib.sh, which owns the lock
# primitive itself.
#
# SPEND CAP (spend_max_concurrent_workers; this script is its one owner, for
# both the number written at entry and the counting rule behind it).
# The cap bounds how many ordinary workers this home runs concurrently while an
# away record stands; bin/fm-spawn.sh enforces it by refusing a fresh ordinary
# spawn once the home already holds that many. `live-workers` is this script's
# one count implementation, read by entry, spawn admission and return reporting.
# This estimates eligible worker concurrency; it does not meter token spend.
# It counts ordinary workers still able to spend: launch-grace and unproven
# endpoints reserve capacity, while proven-dead endpoints and proven-idle
# accepted deliveries or waiting workers free it. A spawn_gen younger than
# FM_SPAWN_CAP_LAUNCH_GRACE (default 120 seconds) reserves a slot without a
# probe. The reads share one total deadline (FM_AFK_LIVE_WORKERS_TIMEOUT,
# default 20 seconds); once it is spent, each remaining record counts as
# spending without being read, so a slow probe cannot stall entry or a spawn
# for 30s per record. Each endpoint probe is also bounded by
# FM_AFK_CONTRACT_PROBE_SECONDS (default 10 seconds) or whatever budget
# remains, whichever is smaller; activity and current-state detail reads each
# use FM_AFK_CONTRACT_DETAIL_SECONDS (default 5 seconds) under the same cap.
# Without --spend, entry records the count standing at that moment, so away mode
# never narrows work already under way; it never records less than
# FM_AFK_CONTRACT_SPEND_DEFAULT, so an idle home still enters with the ordinary
# room to work, and never 0. An explicit --spend is the captain's number and is
# recorded unchanged.
#
# Sourceable: with the BASH_SOURCE guard, other scripts get the path, presence,
# posture, spend-cap, and lock helpers (fm_afk_contract_path,
# fm_afk_contract_present, fm_afk_contract_mode, fm_afk_contract_away_present,
# fm_afk_contract_archive_dir, fm_afk_contract_live_ordinary_workers,
# fm_afk_contract_lock_hold, fm_afk_contract_lock_release) without running main.
set -u

FM_AFK_CONTRACT_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$FM_AFK_CONTRACT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
FM_AFK_CONTRACT_STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

# shellcheck source=bin/fm-classify-lib.sh
. "$FM_AFK_CONTRACT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$FM_AFK_CONTRACT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$FM_AFK_CONTRACT_DIR/fm-control-lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$FM_AFK_CONTRACT_DIR/fm-dod-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$FM_AFK_CONTRACT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$FM_AFK_CONTRACT_DIR/fm-busy-lib.sh"

FM_AFK_CONTRACT_VERSION=2
# Older record versions this script still reads (never writes).
FM_AFK_CONTRACT_READABLE_VERSIONS="1 2"
FM_AFK_CONTRACT_REACH_ANNOUNCED='No phone channel is configured; anything that needs you waits for your return.'
FM_AFK_CONTRACT_SPEND_DEFAULT=4
FM_AFK_CONTRACT_QUIET_HOLDS_NOTHING='you are present, so nothing waits for your return: every action you ask for, a local landing or a merge included, proceeds now under ordinary attended authority, and quiet mode changes only which updates reach this conversation.'
# Generous against the longest legitimate holder, a merge waiting on the forge,
# so the bound only ever trips on something genuinely wedged.
_FM_AFK_CONTRACT_LOCK_TIMEOUT=120
FM_AFK_CONTRACT_LOCK_HELD=

fm_afk_contract_path() {  # [state-dir]
  printf '%s/.afk-contract' "${1:-$FM_AFK_CONTRACT_STATE}"
}

# Where the retired two-step entry staged its proposal; kept only so `enter` can
# remove one an older version left behind.
fm_afk_contract_legacy_proposal_path() {  # [state-dir]
  printf '%s/.afk-contract.proposed' "${1:-$FM_AFK_CONTRACT_STATE}"
}

fm_afk_contract_archive_dir() {  # [state-dir]
  printf '%s/afk-contracts' "${1:-$FM_AFK_CONTRACT_STATE}"
}

fm_afk_contract_present() {  # [state-dir]
  [ -f "$(fm_afk_contract_path "${1:-$FM_AFK_CONTRACT_STATE}")" ]
}

# Return the newest event before any trailing resolutions, using the
# classifier's event boundary so continuation text cannot mask activity.
fm_afk_contract_latest_non_resolved_verb() {
  local line verb i=0 legacy_re
  local -a event_lines=()
  legacy_re="^[[:space:]]*(${FM_CAPTAIN_RE:-$FM_CLASSIFY_CAPTAIN_RE_DEFAULT})"
  while IFS= read -r line || [ -n "$line" ]; do
    event_lines[i]=$line
    i=$((i + 1))
  done
  while [ "$i" -gt 0 ]; do
    i=$((i - 1))
    line=${event_lines[i]}
    _fm_status_line_is_event "$line" "$legacy_re" || continue
    status_line_verb "$line" verb
    [ "$verb" != "${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}" ] || continue
    printf '%s\n' "$verb"
    return 0
  done
  return 1
}

# True when the whole-count deadline has elapsed. Sets `left` to remaining
# seconds when budget remains. Callers count the record as spending and
# `continue`.
fm_afk_contract_live_deadline_elapsed() {
  left=$((deadline - SECONDS))
  [ "$left" -le 0 ]
}

# Count workers still able to spend, the shared SPEND CAP owner. Recent launch
# records and unproven backend/activity/state reads reserve capacity. The
# backend probe deadline is bounded; idle exclusions retain the activity,
# newest-event, DoD and current-state gates. All timed reads share
# FM_AFK_LIVE_WORKERS_TIMEOUT (default 20s); remaining records after that
# bound count as spending, the same fail-closed direction as an uncertain
# reading.
fm_afk_contract_live_ordinary_workers() {  # [state-dir]
  local state=${1:-$FM_AFK_CONTRACT_STATE} meta live=0 gen now id backend target
  local meta_lock endpoint_state absence status kind line verb newest_verb activity current
  local paused_verb=${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}
  local held_verb=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
  local left probe_secs detail_secs truncated=0
  local deadline=$((SECONDS + ${FM_AFK_LIVE_WORKERS_TIMEOUT:-20}))
  now=$(date +%s)
  for meta in "$state"/*.meta; do
    [ -f "$meta" ] || continue
    [ "$(fm_meta_get "$meta" kind)" != secondmate ] || continue
    if fm_afk_contract_live_deadline_elapsed; then
      truncated=1
      live=$((live + 1))
      continue
    fi
    # Sourcing the wake library creates state; defer it until worker metadata exists.
    FM_STATE_OVERRIDE="$state" fm_afk_contract_lock_helpers || return 1
    meta_lock=$(fm_meta_lock_path "$meta") || { live=$((live + 1)); continue; }
    if fm_pid_alive "$(cat "$meta_lock/pid" 2>/dev/null)"; then
      live=$((live + 1))
      continue
    fi
    gen=$(fm_meta_get "$meta" spawn_gen)
    gen=${gen#s}
    gen=${gen%%.*}
    case "$gen" in
      ''|*[!0-9]*) ;;
      *)
        if [ "$((now - gen))" -lt "${FM_SPAWN_CAP_LAUNCH_GRACE:-120}" ]; then
          live=$((live + 1))
          continue
        fi
        ;;
    esac
    id=${meta##*/}
    id=${id%.meta}
    backend=$(fm_backend_of_meta "$meta")
    target=$(fm_backend_target_of_meta "$meta")
    if [ -z "$target" ]; then
      live=$((live + 1))
      continue
    fi
    # A stalled backend must neither hang entry nor hold the spawn task-set
    # lock. Any timeout or failed read is unproven and remains counted.
    if fm_afk_contract_live_deadline_elapsed; then
      truncated=1
      live=$((live + 1))
      continue
    fi
    probe_secs=${FM_AFK_CONTRACT_PROBE_SECONDS:-10}
    [ "$probe_secs" -le "$left" ] || probe_secs=$left
    # shellcheck disable=SC2016 # child positional parameters are intentional
    endpoint_state=$(fm_run_timed "$probe_secs" bash -c \
      '. "$1"; fm_backend_worker_state "$2" "$3"' \
      _ "$FM_AFK_CONTRACT_DIR/fm-backend.sh" "$backend" "$target" 2>/dev/null) \
      || endpoint_state=unreadable
    if [ "$endpoint_state" = missing ]; then
      if fm_afk_contract_live_deadline_elapsed; then
      truncated=1
      live=$((live + 1))
      continue
    fi
      probe_secs=${FM_AFK_CONTRACT_PROBE_SECONDS:-10}
      [ "$probe_secs" -le "$left" ] || probe_secs=$left
      if [ "$backend" = herdr ]; then
        # shellcheck disable=SC2016
        if ! fm_run_timed "$probe_secs" bash -c \
          '. "$1"; fm_backend_source herdr && fm_backend_herdr_endpoint_confirmed_gone "$2"' \
          _ "$FM_AFK_CONTRACT_DIR/fm-backend.sh" "$target" >/dev/null 2>&1; then
          endpoint_state=unreadable
        fi
      else
        # shellcheck disable=SC2016
        absence=$(fm_run_timed "$probe_secs" bash -c \
          '. "$1"; . "$2"; fm_control_endpoint_absence_verdict "$3" "$4" "$5"' \
          _ "$FM_AFK_CONTRACT_DIR/fm-backend.sh" "$FM_AFK_CONTRACT_DIR/fm-control-lib.sh" \
          "$backend" "$target" "$meta" 2>/dev/null) || absence=unreadable
        [ "${absence%%$'\t'*}" = gone ] || endpoint_state=unreadable
      fi
    fi
    if [ "$(fm_meta_get "$meta" cleanup_recovery)" = launch ] && [ "$endpoint_state" != missing ]; then
      live=$((live + 1))
      continue
    fi
    case "$endpoint_state" in
      dead|missing) continue ;;
      alive|ambiguous) ;;
      *) live=$((live + 1)); continue ;;
    esac

    status="$state/$id.status"
    kind=$(fm_meta_get "$meta" kind)
    line=$(status_current_line "$status" "$kind")
    verb=$(status_line_verb "$line")
    case "$verb" in
      "$paused_verb"|"$held_verb"|needs-decision)
        newest_verb=$(tail -n "$FM_CLASSIFY_EVENT_WINDOW_LINES" "$status" 2>/dev/null \
          | fm_afk_contract_latest_non_resolved_verb) \
          || newest_verb=$(fm_afk_contract_latest_non_resolved_verb < "$status") \
          || newest_verb=
        case "$newest_verb" in
          "$paused_verb"|"$held_verb"|needs-decision) ;;
          *) live=$((live + 1)); continue ;;
        esac
        ;;
      done)
        if [ "$kind" = ship ] && ! fm_dod_should_gate_ship_done \
          "$kind" "$(fm_meta_get "$meta" mode)" "$line"; then
          live=$((live + 1))
          continue
        fi
        ;;
      *) live=$((live + 1)); continue ;;
    esac
    if fm_afk_contract_live_deadline_elapsed; then
      truncated=1
      live=$((live + 1))
      continue
    fi
    detail_secs=${FM_AFK_CONTRACT_DETAIL_SECONDS:-5}
    [ "$detail_secs" -le "$left" ] || detail_secs=$left
    # shellcheck disable=SC2016 # child positional parameters are intentional
    activity=$(fm_run_timed "$detail_secs" bash -c \
      '. "$1/fm-backend.sh"; . "$1/fm-busy-lib.sh"; fm_busy_classify_meta "$2" "$3" "$4"' \
      _ "$FM_AFK_CONTRACT_DIR" "$meta" "$id" "$state" 2>/dev/null) \
      || activity=unknown
    if [ "${activity%% *}" != idle ]; then
      live=$((live + 1))
      continue
    fi
    if fm_afk_contract_live_deadline_elapsed; then
      truncated=1
      live=$((live + 1))
      continue
    fi
    detail_secs=${FM_AFK_CONTRACT_DETAIL_SECONDS:-5}
    [ "$detail_secs" -le "$left" ] || detail_secs=$left
    current=$(fm_run_timed "$detail_secs" env \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_NO_FORGE=1 \
      "$FM_AFK_CONTRACT_DIR/fm-crew-state.sh" "$id" 2>/dev/null) || current=
    case "$verb:$current" in
      done:"state: done "*) continue ;;
      "$paused_verb":"state: paused "*|"$paused_verb":"state: parked "*|"$paused_verb":"state: done "*) continue ;;
      needs-decision:"state: parked "*|needs-decision:"state: done "*|"$held_verb":"state: parked "*|"$held_verb":"state: done "*) continue ;;
      "$held_verb":"state: unknown · source: none · no current-state source available") continue ;;
    esac
    live=$((live + 1))
  done
  if [ "$truncated" = 1 ]; then
    echo "live-workers truncated: remaining records counted as spending" >&2
  fi
  printf '%s\n' "$live"
}

# The cap to record when the captain gave no --spend: the count standing at
# entry, never below the default and so never 0.
fm_afk_contract_entry_spend_default() {  # [state-dir]
  local live
  live=$(fm_afk_contract_live_ordinary_workers "${1:-$FM_AFK_CONTRACT_STATE}")
  [ "$live" -gt "$FM_AFK_CONTRACT_SPEND_DEFAULT" ] || live=$FM_AFK_CONTRACT_SPEND_DEFAULT
  printf '%s\n' "$live"
}

# The posture a record at <path> is (the header's AWAY OR QUIET): quiet only
# for an exact `mode: quiet`, away otherwise.
fm_afk_contract_record_mode() {  # <path>
  if [ "$(fm_afk_contract_read_field "$1" mode)" = quiet ]; then
    printf 'quiet\n'
  else
    printf 'away\n'
  fi
}

# Print away or quiet for this home's record; 1 with no record.
fm_afk_contract_mode() {  # [state-dir]
  local path
  path=$(fm_afk_contract_path "${1:-$FM_AFK_CONTRACT_STATE}")
  [ -f "$path" ] || return 1
  fm_afk_contract_record_mode "$path"
}

# True only while an away record exists; a quiet record is a present captain.
fm_afk_contract_away_present() {  # [state-dir]
  [ "$(fm_afk_contract_mode "$@")" = away ]
}

fm_afk_contract_lock_path() {  # [state-dir]
  printf '%s/.afk-contract.lock' "${1:-$FM_AFK_CONTRACT_STATE}"
}

# Lazily reach the lock primitive. bin/fm-wake-lib.sh is a canonical lint root
# in its own right, so keep this an analysis boundary for the same reason
# bin/fm-lease-lib.sh's fm_lease_lock_helpers does.
fm_afk_contract_lock_helpers() {
  command -v fm_lock_acquire_wait_bounded >/dev/null 2>&1 && return 0
  # shellcheck source=/dev/null
  . "$FM_AFK_CONTRACT_DIR/fm-wake-lib.sh"
}

# fm_afk_contract_lock_hold [state-dir]: take the cross-subsystem lock described
# in the header. The acquire is bounded so a wedged holder is refused instead of
# blocking a merge or a captain return forever, and returns 1 WITHOUT the lock so
# every caller refuses rather than proceeding unlocked. A caller that defers on
# contention instead of waiting for a merge passes its own shorter bound.
fm_afk_contract_lock_hold() {  # [state-dir] [timeout-seconds]
  local lock rc=0 STATE timeout
  STATE=${1:-$FM_AFK_CONTRACT_STATE}
  lock=$(fm_afk_contract_lock_path "$STATE")
  timeout=${2:-${FM_TEST_AFK_CONTRACT_LOCK_TIMEOUT:-$_FM_AFK_CONTRACT_LOCK_TIMEOUT}}
  fm_afk_contract_lock_helpers || {
    fm_afk_contract_log "could not load the lock primitive for $lock"
    return 1
  }
  fm_lock_acquire_wait_bounded "$lock" "$timeout" || rc=$?
  if [ "$rc" -ne 0 ]; then
    if [ "$rc" -eq 124 ] && [ -n "${FM_LOCK_HELD_PID:-}" ]; then
      fm_afk_contract_log "the away-posture record is locked by live process $FM_LOCK_HELD_PID (an in-flight merge, or another change to this record); nothing was changed"
    else
      fm_afk_contract_log "could not take the away-posture record lock at $lock; nothing was changed"
    fi
    return 1
  fi
  FM_AFK_CONTRACT_LOCK_HELD=$lock
}

# Release the lock taken by fm_afk_contract_lock_hold. Idempotent, so callers can
# invoke it unconditionally from their own cleanup.
fm_afk_contract_lock_release() {
  local lock=$FM_AFK_CONTRACT_LOCK_HELD
  [ -n "$lock" ] || return 0
  FM_AFK_CONTRACT_LOCK_HELD=
  fm_afk_contract_lock_helpers || return 1
  fm_lock_release "$lock"
}

fm_afk_contract_log() { printf 'fm-afk-contract: %s\n' "$*" >&2; }

fm_afk_contract_usage() {
  sed -n '/^# Usage:/,/^# CROSS-SUBSYSTEM LOCK/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'
}

fm_afk_contract_now_iso() {
  date -u +%Y-%m-%dT%H:%M:%SZ
}

# --- record writing ---------------------------------------------------------

fm_afk_contract_validate_iso() {  # <ts>
  fm_utc_iso_to_epoch "$1" >/dev/null 2>&1
}

# Render a whole record on stdout.
# Inputs: WORDS (verbatim), EXPECTED_RETURN, SPEND.
fm_afk_contract_render_record() {  # <entered-iso> <entered-epoch> <confirmed-iso> <confirmed-epoch>
  local entered=$1 entered_epoch=$2 confirmed=$3 confirmed_epoch=$4
  printf 'version: %s\n' "$FM_AFK_CONTRACT_VERSION"
  printf 'entered: %s\n' "$entered"
  printf 'entered_epoch: %s\n' "$entered_epoch"
  printf 'expected_return: %s\n' "${EXPECTED_RETURN:--}"
  printf 'reach_channels: none\n'
  printf 'reach_announced: %s\n' "$FM_AFK_CONTRACT_REACH_ANNOUNCED"
  printf 'spend_max_concurrent_workers: %s\n' "${SPEND:-$FM_AFK_CONTRACT_SPEND_DEFAULT}"
  printf 'confirmed: %s\n' "$confirmed"
  printf 'confirmed_epoch: %s\n' "$confirmed_epoch"
  [ "${FM_AFK_CONTRACT_ENTRY_MODE:-away}" != quiet ] || printf 'mode: quiet\n'
  if [ -n "$WORDS" ]; then
    local words_body=$WORDS words_indicator='|-'
    case "$words_body" in
      *$'\n') words_indicator='|'; words_body=${words_body%$'\n'} ;;
    esac
    printf 'words: %s\n' "$words_indicator"
    printf '%s\n' "$words_body" | sed 's/^/  /'
  else
    printf 'words: -\n'
  fi
}

fm_afk_contract_write_atomic() {  # <path> (content on stdin)
  local path=$1 pending
  mkdir -p "$(dirname "$path")" || return 1
  pending=$(mktemp "$(dirname "$path")/.afk-contract.pending.XXXXXX") || return 1
  if ! cat > "$pending"; then
    rm -f "$pending"
    return 1
  fi
  mv "$pending" "$path" || { rm -f "$pending"; return 1; }
}

# --- record reading (the only parser) --------------------------------------

fm_afk_contract_read_field() {  # <path> <name>
  local path=$1 name=$2
  [ -f "$path" ] || return 1
  sed -n "s/^${name}: //p" "$path" | head -1
}

# The words block runs from its header to the end of a version 2 record, and in a
# version 1 record to one of its legacy sections. Every stored line carries the
# two-space record prefix; anything else there is damage, and reading refuses
# rather than returning the mandate truncated at the damage.
fm_afk_contract_read_words() {  # <path>
  local path=$1 version
  [ -f "$path" ] || return 1
  version=$(fm_afk_contract_read_field "$path" version)
  awk -v record="$path" -v version="$version" '
    function die(reason) {
      printf "fm-afk-contract: record %s has an invalid words block: %s\n", record, reason > "/dev/stderr"
      bad = 1
      exit 2
    }
    /^words: \|$/ && !found { found = inwords = 1; keep_final = 1; next }
    /^words: \|-$/ && !found { found = inwords = 1; keep_final = 0; next }
    /^words: -$/ && !found { found = scalar = 1; next }
    !found { next }
    /^[^ ]/ {
      if (version != "1" || ($0 != "clauses:" && $0 != "refused:" && $0 != "merge_grants:")) {
        die("the line after the stored words is neither a stored line nor a section this record version ends the block at: " $0)
      }
      if (inwords && count == 0) die("the block indicator has no stored lines")
      exit
    }
    inwords && /^  / { lines[++count] = substr($0, 3); next }
    { die("a line after the words field is not a stored line with its two-space record prefix") }
    END {
      if (bad) exit 2
      if (!found) die("the words field is missing")
      if (inwords && count == 0) die("the block indicator has no stored lines")
      for (i = 1; i <= count; i++) {
        printf "%s", lines[i]
        if (i < count || keep_final) printf "\n"
      }
    }
  ' "$path"
}

# A record is valid when its version is one this script reads and the required
# scalar fields and words block are present. Refuses rather than guessing at a
# foreign schema. A version 1 record's clause and grant sections are ignored.
fm_afk_contract_validate() {  # <path>
  local path=$1 version entered entered_epoch expected reach announced spend words_header confirmed
  [ -f "$path" ] || return 1
  version=$(fm_afk_contract_read_field "$path" version)
  case " $FM_AFK_CONTRACT_READABLE_VERSIONS " in
    *" $version "*) ;;
    *)
      fm_afk_contract_log "record $path carries version '${version:-none}', expected one of ${FM_AFK_CONTRACT_READABLE_VERSIONS// /, }; refusing to read it"
      return 1 ;;
  esac
  entered=$(fm_afk_contract_read_field "$path" entered)
  fm_afk_contract_validate_iso "$entered" || { fm_afk_contract_log "record $path has no valid entered time"; return 1; }
  entered_epoch=$(fm_afk_contract_read_field "$path" entered_epoch)
  case "$entered_epoch" in ''|*[!0-9]*) fm_afk_contract_log "record $path has no entered_epoch"; return 1 ;; esac
  expected=$(fm_afk_contract_read_field "$path" expected_return)
  [ "$expected" = - ] || fm_afk_contract_validate_iso "$expected" || { fm_afk_contract_log "record $path has no valid expected_return"; return 1; }
  reach=$(fm_afk_contract_read_field "$path" reach_channels)
  [ "$reach" = none ] || { fm_afk_contract_log "record $path has no valid reach_channels"; return 1; }
  announced=$(fm_afk_contract_read_field "$path" reach_announced)
  [ -n "$announced" ] || { fm_afk_contract_log "record $path has no reach announcement"; return 1; }
  spend=$(fm_afk_contract_read_field "$path" spend_max_concurrent_workers)
  case "$spend" in ''|*[!0-9]*|0) fm_afk_contract_log "record $path has no valid spend cap"; return 1 ;; esac
  case "$(fm_afk_contract_read_field "$path" mode)" in
    ''|quiet) ;;
    *) fm_afk_contract_log "record $path has an invalid mode"; return 1 ;;
  esac
  words_header=$(sed -n '/^words: /{p;q;}' "$path")
  case "$words_header" in 'words: -'|'words: |'|'words: |-') ;; *) fm_afk_contract_log "record $path has no valid words field"; return 1 ;; esac
  fm_afk_contract_read_words "$path" >/dev/null || return 1
  confirmed=$(fm_afk_contract_read_field "$path" confirmed)
  fm_afk_contract_validate_iso "$confirmed" || { fm_afk_contract_log "record $path has no valid confirmed time"; return 1; }
  case "$(fm_afk_contract_read_field "$path" confirmed_epoch)" in
    ''|*[!0-9]*) fm_afk_contract_log "record $path has no confirmed_epoch"; return 1 ;;
  esac
}

# --- rendering --------------------------------------------------------------

# The read-back is the record's content and nothing else: the words verbatim
# beside the entry time, expected return, spend cap, and reach line. Firstmate's
# plain-sentence restatement is spoken in chat after entry, and the execution
# rules live in bin/fm-branch-prompt.sh, so this render stays a faithful mirror
# of the record for the captain at entry and for the away session on every wake.
# It never asks for a go: the record already stands when it is printed.
# A quiet record reads back as quiet mode: no return, reach, or spend cap
# applies while the captain is present.
fm_afk_contract_render_readback() {  # <path>
  local path=$1 words expected spend
  if [ "$(fm_afk_contract_record_mode "$path")" = quiet ]; then
    printf 'Quiet mode (recorded):\n'
    printf '  entered: %s\n' "$(fm_afk_contract_read_field "$path" entered)"
    printf '  holds: none - %s\n' "$FM_AFK_CONTRACT_QUIET_HOLDS_NOTHING"
  else
    expected=$(fm_afk_contract_read_field "$path" expected_return)
    spend=$(fm_afk_contract_read_field "$path" spend_max_concurrent_workers)
    printf 'Away posture (recorded):\n'
    printf '  entered: %s\n' "$(fm_afk_contract_read_field "$path" entered)"
    printf '  expected return: %s\n' "$( [ "$expected" = - ] && printf 'not given' || printf '%s' "$expected")"
    printf '  spend cap: %s concurrent workers\n' "$spend"
    printf '  reach: hold-for-return only. %s\n' "$(fm_afk_contract_read_field "$path" reach_announced)"
  fi
  words=$(fm_afk_contract_read_words "$path"; rc=$?; printf x; exit "$rc") || return 1
  words=${words%x}
  if [ -n "$words" ]; then
    printf '  your words (verbatim):\n'
    printf '%s' "$words" | sed 's/^/    /'
    case "$words" in *$'\n') ;; *) printf '\n' ;; esac
  else
    printf '  your words: (none)\n'
  fi
}

fm_afk_contract_render_announcement() {  # <path>
  local path=$1 expected words mandate_text
  if [ "$(fm_afk_contract_record_mode "$path")" = quiet ]; then
    printf 'Quiet mode recorded at %s: %s Only an explicit /quiet off ends it.\n' \
      "$(fm_afk_contract_read_field "$path" confirmed)" "$FM_AFK_CONTRACT_QUIET_HOLDS_NOTHING"
    return 0
  fi
  expected=$(fm_afk_contract_read_field "$path" expected_return)
  words=$(fm_afk_contract_read_words "$path"; rc=$?; printf x; exit "$rc") || return 1
  words=${words%x}
  if [ -n "$words" ]; then
    mandate_text='Your away instructions are recorded verbatim; the away session will carry them out where it can, and anything it is unsure of, or that needs you, waits for your return.'
  else
    mandate_text='No away instructions were recorded; the away session acts on standing authority only, and anything that needs you waits for your return.'
  fi
  printf 'Away posture recorded at %s: hold-for-return only. %s %s Destructive, irreversible, and security-sensitive actions are never pre-authorizable, whatever the words say. Expected return: %s. Spend cap: %s concurrent workers.\n' \
    "$(fm_afk_contract_read_field "$path" confirmed)" \
    "$(fm_afk_contract_read_field "$path" reach_announced)" \
    "$mandate_text" \
    "$( [ "$expected" = - ] && printf 'not given' || printf '%s' "$expected")" \
    "$(fm_afk_contract_read_field "$path" spend_max_concurrent_workers)"
}

# --- subcommands ------------------------------------------------------------

fm_afk_contract_parse_inputs() {  # <args...>; sets WORDS, EXPECTED_RETURN, SPEND
  local words_file='' spend_given=0
  WORDS=; EXPECTED_RETURN=-; SPEND=$FM_AFK_CONTRACT_SPEND_DEFAULT; FM_AFK_CONTRACT_SCALARS_GIVEN=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --words-file)
        [ "$#" -gt 1 ] || { fm_afk_contract_log '--words-file requires a path'; return 2; }
        words_file=$2
        shift 2 ;;
      --words)
        [ "$#" -gt 1 ] || { fm_afk_contract_log '--words requires text'; return 2; }
        WORDS=$2
        shift 2 ;;
      --expected-return)
        [ "$#" -gt 1 ] || { fm_afk_contract_log '--expected-return requires a UTC ISO 8601 time'; return 2; }
        if ! fm_afk_contract_validate_iso "$2"; then
          fm_afk_contract_log "--expected-return must be UTC ISO 8601 (YYYY-MM-DDTHH:MM[:SS]Z), got '$2'"
          return 2
        fi
        EXPECTED_RETURN=$2
        FM_AFK_CONTRACT_SCALARS_GIVEN=1
        shift 2 ;;
      --spend)
        [ "$#" -gt 1 ] || { fm_afk_contract_log '--spend requires a positive integer'; return 2; }
        case "$2" in ''|*[!0-9]*|0) fm_afk_contract_log "--spend must be a positive integer, got '$2'"; return 2 ;; esac
        SPEND=$2
        spend_given=1
        FM_AFK_CONTRACT_SCALARS_GIVEN=1
        shift 2 ;;
      --action|--object|--when|--stop|--grant|--grant=*)
        fm_afk_contract_log "$1 was retired: the captain's away words are the whole mandate, so pass them with --words or --words-file and nothing else"
        return 2 ;;
      *)
        fm_afk_contract_log "unknown option '$1'"
        return 2 ;;
    esac
  done
  if [ -n "$words_file" ]; then
    [ -f "$words_file" ] || { fm_afk_contract_log "words file not found: $words_file"; return 2; }
    # Command substitution strips trailing newlines; the sentinel keeps the
    # file's bytes verbatim, trailing newlines included.
    WORDS=$(cat "$words_file"; rc=$?; printf x; exit "$rc") || return 1
    WORDS=${WORDS%x}
  fi
  [ "$spend_given" -eq 1 ] || SPEND=$(fm_afk_contract_entry_spend_default) || return 1
  return 0
}

fm_afk_contract_archive_target() {  # <record> [superseded-stamp]
  local record=$1 stamp=${2:-} dir entered_epoch target
  dir=$(fm_afk_contract_archive_dir)
  mkdir -p "$dir" || return 1
  entered_epoch=$(fm_afk_contract_read_field "$record" entered_epoch)
  case "$entered_epoch" in ''|*[!0-9]*) entered_epoch=$(date +%s) ;; esac
  if [ -n "$stamp" ]; then
    target="$dir/$entered_epoch-superseded-$stamp.afk-contract"
    [ ! -e "$target" ] || target="$dir/$entered_epoch-superseded-$stamp-$$.afk-contract"
  else
    target="$dir/$entered_epoch.afk-contract"
  fi
  printf '%s\n' "$target"
}

# /afk is the go: write the record in this same call, with no proposal and no
# later confirmation step. Inputs were parsed before the lock (WORDS,
# EXPECTED_RETURN, SPEND, FM_AFK_CONTRACT_SCALARS_GIVEN). The written mode
# follows the header's AWAY OR QUIET rules.
fm_afk_contract_cmd_enter() {
  local record legacy now now_epoch session_entered session_entered_epoch staged archived archived_tmp standing=''
  record=$(fm_afk_contract_path)
  legacy=$(fm_afk_contract_legacy_proposal_path)
  FM_AFK_CONTRACT_ENTRY_MODE=away
  [ "${FM_AFK_MODE:-}" != quiet ] || FM_AFK_CONTRACT_ENTRY_MODE=quiet
  if [ -f "$record" ]; then
    fm_afk_contract_validate "$record" || return 1
    standing=$(fm_afk_contract_record_mode "$record")
    [ "$standing" = quiet ] || FM_AFK_CONTRACT_ENTRY_MODE=away
  fi
  if [ -f "$record" ] && [ -z "$WORDS" ] && [ "$standing" = "$FM_AFK_CONTRACT_ENTRY_MODE" ]; then
    if [ "$standing" = quiet ]; then
      fm_afk_contract_log "quiet mode already recorded at $(fm_afk_contract_read_field "$record" entered); a refresh leaves it untouched"
    else
      fm_afk_contract_log "away posture already recorded at $(fm_afk_contract_read_field "$record" entered); a refresh leaves it untouched"
    fi
    if [ "$FM_AFK_CONTRACT_SCALARS_GIVEN" -eq 1 ]; then
      fm_afk_contract_log "the expected return and spend cap given with this refresh were not applied; enter new words to replace the mandate"
    fi
    rm -f "$legacy"
    fm_afk_contract_render_announcement "$record" || return 1
    fm_afk_contract_render_readback "$record"
    return
  fi
  now=$(fm_afk_contract_now_iso)
  now_epoch=$(date +%s)
  session_entered=$now
  session_entered_epoch=$now_epoch
  # A replacement carries the session entry forward; quiet mode becoming the
  # away posture starts the away session now.
  if [ -f "$record" ] && [ "$standing" = "$FM_AFK_CONTRACT_ENTRY_MODE" ]; then
    session_entered=$(fm_afk_contract_read_field "$record" entered)
    session_entered_epoch=$(fm_afk_contract_read_field "$record" entered_epoch)
  fi
  mkdir -p "$(dirname "$record")" || return 1
  staged=$(mktemp "$(dirname "$record")/.afk-contract.entering.XXXXXX") || return 1
  fm_afk_contract_render_record "$session_entered" "$session_entered_epoch" "$now" "$now_epoch" > "$staged" \
    || { rm -f "$staged"; return 1; }
  fm_afk_contract_validate "$staged" || { rm -f "$staged"; return 1; }
  if [ -f "$record" ]; then
    archived=$(fm_afk_contract_archive_target "$record" "$now_epoch") || { rm -f "$staged"; return 1; }
    # Copy into a temporary name first and rename atomically, so a failed copy
    # never leaves a partial archive at a glob-visible name.
    archived_tmp=$(mktemp "$(dirname "$archived")/.afk-contract.archiving.XXXXXX") || { rm -f "$staged"; return 1; }
    if ! cp -p "$record" "$archived_tmp" || ! mv "$archived_tmp" "$archived"; then
      rm -f "$staged" "$archived_tmp"
      return 1
    fi
  fi
  mv "$staged" "$record" || {
    rm -f "$staged"
    [ -z "${archived:-}" ] || rm -f "$archived"
    return 1
  }
  if [ -n "${archived:-}" ]; then
    if [ "$standing" = "$FM_AFK_CONTRACT_ENTRY_MODE" ]; then
      fm_afk_contract_log "replaced the earlier $( [ "$standing" = quiet ] && printf 'quiet mode' || printf 'away posture'); its record is archived at $archived"
    else
      fm_afk_contract_log "quiet mode became the away posture; the quiet record is archived at $archived"
    fi
  fi
  rm -f "$legacy"
  fm_afk_contract_render_announcement "$record" || return 1
  fm_afk_contract_render_readback "$record"
}

fm_afk_contract_cmd_archive() {
  local record target
  record=$(fm_afk_contract_path)
  [ -f "$record" ] || return 0
  if ! fm_afk_contract_validate "$record"; then
    fm_afk_contract_log "away-posture record at $record is invalid; refusing to archive"
    return 1
  fi
  target=$(fm_afk_contract_archive_target "$record") || return 1
  mv "$record" "$target" || return 1
  printf '%s\n' "$target"
}

fm_afk_contract_select_path() {  # <args...> -> prints the record path chosen by --path
  local path
  path=$(fm_afk_contract_path)
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --proposal)
        fm_afk_contract_log "--proposal was retired with the wait-for-go gate: /afk writes the record directly, so read the record itself"
        return 2 ;;
      --path) [ "$#" -gt 1 ] || return 2; path=$2; shift 2 ;;
      *) return 2 ;;
    esac
  done
  printf '%s' "$path"
}

# The record-mutating subcommands run inside the cross-subsystem lock, so no
# publication, replacement, or archive can land between another subsystem's
# authority read and the action it takes on that authority.
fm_afk_contract_locked_cmd() {  # <command> [args...]
  local rc=0
  fm_afk_contract_lock_hold || return 1
  trap 'fm_afk_contract_lock_release || true' EXIT
  "$@" || rc=$?
  trap - EXIT
  fm_afk_contract_lock_release || true
  return "$rc"
}

fm_afk_contract_main() {
  local cmd=${1:-} path
  [ -n "$cmd" ] || { fm_afk_contract_usage >&2; return 2; }
  shift
  case "$cmd" in
    enter)
      fm_afk_contract_parse_inputs "$@" || return 2
      fm_afk_contract_locked_cmd fm_afk_contract_cmd_enter ;;
    propose|confirm)
      fm_afk_contract_log "'$cmd' was retired with the wait-for-go gate: /afk is itself the go, so run 'enter' to write the record in the same turn"
      return 2 ;;
    readback)
      [ "$#" -eq 0 ] || { fm_afk_contract_select_path "$@" >/dev/null; fm_afk_contract_usage >&2; return 2; }
      path=$(fm_afk_contract_path)
      [ -f "$path" ] || { fm_afk_contract_log "no record at $path"; return 1; }
      fm_afk_contract_render_readback "$path" || return 1 ;;
    field)
      [ "$#" -ge 1 ] || { fm_afk_contract_usage >&2; return 2; }
      local name=$1; shift
      path=$(fm_afk_contract_select_path "$@") || { fm_afk_contract_usage >&2; return 2; }
      fm_afk_contract_read_field "$path" "$name" ;;
    words)
      path=$(fm_afk_contract_select_path "$@") || { fm_afk_contract_usage >&2; return 2; }
      fm_afk_contract_read_words "$path" ;;
    mode)
      path=$(fm_afk_contract_select_path "$@") || { fm_afk_contract_usage >&2; return 2; }
      [ -f "$path" ] || { fm_afk_contract_log "no record at $path"; return 1; }
      fm_afk_contract_record_mode "$path" ;;
    validate)
      path=$(fm_afk_contract_select_path "$@") || { fm_afk_contract_usage >&2; return 2; }
      fm_afk_contract_validate "$path" ;;
    live-workers)
      [ "$#" -eq 0 ] || { fm_afk_contract_usage >&2; return 2; }
      fm_afk_contract_live_ordinary_workers ;;
    clauses|flags|refused|grants)
      fm_afk_contract_log "'$cmd' was retired with the clause and merge-grant apparatus: the record is the captain's words (read them with 'words' or 'readback')"
      return 2 ;;
    archive) fm_afk_contract_locked_cmd fm_afk_contract_cmd_archive ;;
    archived)
      [ "$#" -eq 1 ] || { fm_afk_contract_usage >&2; return 2; }
      path="$(fm_afk_contract_archive_dir)/$1.afk-contract"
      [ -f "$path" ] || { fm_afk_contract_log "no archived record for entered_epoch $1"; return 1; }
      printf '%s\n' "$path" ;;
    -h|--help|help) fm_afk_contract_usage ;;
    *) fm_afk_contract_usage >&2; return 2 ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  fm_afk_contract_main "$@"
fi
