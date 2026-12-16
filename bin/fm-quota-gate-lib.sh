#!/usr/bin/env bash
# fm-quota-gate-lib.sh - the pre-dispatch quota and roster check that runs
# before a merge-review seat call and before every `ak council run`.
#
# Sourced, never executed. Shared by bin/fm-merge-review.sh and
# bin/fm-watch.sh so both council call sites use one check.
#
#   fm_quota_seat_usable <harness> [model]
#       Maps <harness> to its quota provider and binds the seat to its
#       provider row and the scopes that bound <model> through
#       bin/fm-quota-axi-lib.sh (fm_quota_provider_for_harness, quota_row,
#       quota_applicable), so AGY groups, Cursor pools and account lanes follow
#       the shared join. Returns 1 only when the reading proves the seat absent
#       (notSetUp) or exhausted: a known applicable scope at 0% effective
#       remaining. A harness with no provider mapping, a missing tool, a failed
#       or timed-out read, or an answer that cannot be parsed is disclosed on
#       stderr and returns 0. The read is bounded by FM_QUOTA_GATE_TIMEOUT seconds
#       (default 20) and reuses a reading younger than five minutes, so seats
#       started together make one vendor read.
#
#   fm_quota_council_usable <roster>
#       Reads only the seat harness (the base name of each launcher's
#       command[0]) and model (requested) of an AgentKit council roster.
#       Checks each seat `ak council run` dispatches to: both pair seats and
#       the veto. A seat's launchers are tried in chain order, so a later
#       launcher is checked only when every earlier one is proven unusable,
#       and a seat refuses only when every launcher in its chain does.
#       Returns 1 when a dispatched seat refuses; a roster that cannot be read
#       is disclosed and returns 0.

# shellcheck source=bin/fm-timeout-lib.sh
command -v fm_run_timed >/dev/null 2>&1 || . "$(dirname "${BASH_SOURCE[0]}")/fm-timeout-lib.sh"
# shellcheck source=bin/fm-quota-axi-lib.sh
[ -n "${FM_QUOTA_ROW_JQ:-}" ] || . "$(dirname "${BASH_SOURCE[0]}")/fm-quota-axi-lib.sh"

fm_quota_seat_usable() {  # <harness> [model]
  local harness=$1 model=${2:-} provider lane out status
  case "$harness" in
    opencode)
      printf 'quota check: OpenCode seat quota is not inferred from the tool name; proceeding (disclosed)\n' >&2
      return 0 ;;
  esac
  if ! command -v jq >/dev/null 2>&1; then
    printf 'quota check: jq unavailable for seat harness "%s"; proceeding (disclosed)\n' "$harness" >&2
    return 0
  fi
  provider=$(fm_quota_provider_for_harness "$harness" "$model" 2>/dev/null) \
    || provider=$(fm_quota_single_provider_for_harness "$harness" 2>/dev/null) || {
    printf 'quota check: no quota provider for seat harness "%s"; proceeding (disclosed)\n' "$harness" >&2
    return 0
  }
  if ! command -v quota-axi >/dev/null 2>&1; then
    printf 'quota check: quota-axi unavailable for %s; proceeding (disclosed)\n' "$provider" >&2
    return 0
  fi
  lane=$(jq -rn --arg h "$harness" --arg m "$model" "$FM_QUOTA_ROW_JQ"'quota_lane($h; $m)' 2>/dev/null) || lane=''
  out=$(fm_run_timed "${FM_QUOTA_GATE_TIMEOUT:-20}" quota-axi --json --max-age 5m --provider "$provider" < /dev/null 2>/dev/null) || {
    printf 'quota check: quota read failed for %s; proceeding (disclosed)\n' "$provider" >&2
    return 0
  }
  status=$(printf '%s' "$out" | jq -r --arg p "$provider" --arg lane "$lane" --arg m "${model#*/}" "$FM_QUOTA_ROW_JQ"'
    quota_row(.; $p; $lane) as $r
    | if $r == null then "unknown"
      elif ($r.notSetUp // false) == true then "absent"
      elif (quota_applicable($r; $m) | length) == 0 then "unknown"
      elif (quota_applicable($r; $m) | map(select(.status == "known")) | length) == 0 then "unknown"
      elif any(quota_applicable($r; $m)[];
             .status == "known" and (.effectivePercentRemaining | type) == "number"
             and .effectivePercentRemaining <= 0) then "exhausted"
      else "ok" end' 2>/dev/null) || status=unknown
  case "$status" in
    absent)
      printf 'quota check: seat %s is not on the roster (not set up); refusing dispatch\n' "$provider" >&2
      return 1 ;;
    exhausted)
      printf 'quota check: seat %s%s has proven exhausted quota (0%% remaining); refusing dispatch\n' "$provider" "${model:+ ($model)}" >&2
      return 1 ;;
    ok) return 0 ;;
    *)
      printf 'quota check: quota unknown for %s; proceeding (disclosed)\n' "$provider" >&2
      return 0 ;;
  esac
}

# fm_quota_veto_launchable: 0 when the roster's veto seat may be launched at
# the moment AgentKit is about to call it (quota usable or unknown), 1 only
# when its first launcher is proven unusable (absent or exhausted).
fm_quota_veto_launchable() {  # <roster>
  local roster=$1 harness model
  command -v jq >/dev/null 2>&1 || return 0
  harness=$(jq -r '(.veto.chain[0] | ((.command // [""])[0] | split("/") | last)) // ""' "$roster" 2>/dev/null) || harness=''
  model=$(jq -r '.veto.chain[0].requested // ""' "$roster" 2>/dev/null) || model=''
  [ -n "$harness" ] || return 0
  fm_quota_seat_usable "$harness" "$model"
}

fm_quota_council_usable() {  # <roster>
  local roster=$1 rows tab seat kind harness model seen='' refused=0
  tab=$(printf '\t')
  if ! command -v jq >/dev/null 2>&1 || ! rows=$(jq -r '
      ([(.pair // [])[] | . + {kind: "pair"}] + (if .veto then [.veto + {kind: "veto"}] else [] end))
      | map(select(. != null))[]
      | .seat as $s | .kind as $k | .chain[0]
      | [$s, $k, ((.command // [""])[0] | split("/") | last), (.requested // "")] | @tsv' "$roster" 2>/dev/null); then
    printf 'quota check: the council roster cannot be read; proceeding (disclosed)\n' >&2
    return 0
  fi
  if [ -z "$rows" ]; then
    printf 'quota check: the council roster names no seat; proceeding (disclosed)\n' >&2
    return 0
  fi
  # Only the first launcher of each pair seat is ever attempted first, so a
  # proven-unusable first launcher refuses that seat; a healthy fallback does
  # not rescue it. The veto is called only on a matching pair, so its quota
  # never blocks the pair's decision.
  while IFS="$tab" read -r seat kind harness model; do
    case "$seen" in *" $seat "*) continue ;; esac
    seen="$seen$seat "
    [ "$kind" = veto ] && continue
    fm_quota_seat_usable "$harness" "$model" || {
      printf 'quota check: council seat %s has no usable launcher; refusing the council\n' "$seat" >&2
      refused=1
    }
  done <<EOF
$rows
EOF
  [ "$refused" = 0 ]
}
