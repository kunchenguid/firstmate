#!/usr/bin/env bash
# fm-infinitary-note.sh - hand one outside program's event to the running
# Infinitary app, so it lands in the Inbox that wakes the first mate.
#
# Who runs this. The app's own command, infinitary-axi, acts as the captain and
# the app's door refuses it from any program Infinitary started, a crewmate's
# shell included (the app's docs/axi-commands.md, "Never the crew's"). So this
# script belongs to a program the captain's own account runs outside Infinitary,
# such as a Slack front end watching a channel, a launchd job, or the captain's
# shell; a crewmate never calls it.
#
# Two lanes, in order:
#
#   infinitary  `infinitary-axi note` records one event in the Inbox and answers
#               its id, whether this drop recorded it, and how many rules
#               listen. --request-id makes a retry record once. A receipt that
#               counts no listening rule means nothing wakes the first mate, so
#               that is not a delivery and the next lane is tried.
#   local       When the command is missing, the app is closed (NO_CHANNEL),
#               the door refuses, no rule listens, or a duplicate was never
#               heard (below), the same words go to fm-inbox.sh note, which keeps a
#               durable record under the home's state/inbox and appends one
#               check wake, so a firstmate still draining that queue receives
#               the ask. The line `[from <source>, not the captain]` and a blank
#               line precede the words there, with `unknown source` when no
#               --source was passed. This lane is a fallback record, not a
#               second Inbox: under Infinitary the app's Inbox is what wakes the
#               first mate, so a caller should keep retrying the infinitary lane
#               unless the outcome is `duplicate`.
#
# Duplicates. When the app answers `recorded: false` with `duplicate: true` it
# already holds the words and fires no rule, so retrying the same request id
# cannot make the app wake anyone. The outcome `duplicate` is terminal and the
# caller must stop: lane `infinitary` when state/infinitary-note-delivered/
# holds that request id, and otherwise lane `local`, once the words are saved to
# the home inbox and their wake is announced. A caller that wants a fresh wake
# sends a new request id. When the home inbox saves the words but cannot
# announce the wake, the outcome is `local` instead, and rerunning the same
# request id announces the saved note.
#
# A run that lands nowhere exits 1 and names what each lane said.
#
# Usage:
#   fm-infinitary-note.sh [--source <label>] [--request-id <id>] [--json] [--] <text>...
#   fm-infinitary-note.sh [--source <label>] [--request-id <id>] [--json] -
#   fm-infinitary-note.sh -h | --help
#
#   --source <label>      where the event came from, one word of letters,
#                         digits and ._:@/+- (the app's rule), at most 128
#   --request-id <id>     the caller's id for this event: letters, digits and
#                         ._:- with no leading dot, at most 128. This is
#                         fm-inbox.sh's rule, narrower than the app's, so both
#                         lanes accept it and a repeat records once in either
#   -                     read the words from stdin, which is how a multi-line
#                         brief travels; without it the words are the arguments
#   --json                one JSON object on stdout instead of the plain answer:
#                         outcome (infinitary, local, duplicate or failed), lane
#                         (infinitary, local or empty), reason, answer, wake.
#                         Stop on infinitary or duplicate; retry local or failed.
#                         A duplicate saved locally with no wake is local
#   -h, --help            this text
#
# The words are sent as one argument after the flags and `--`, so a body whose
# first character is '-' stays a body, not an option. Every run that tries the
# lanes appends one line to state/infinitary-note.log naming the lane and the
# app's first answer line; the app's answer is a receipt, never a secret.
# A heard app delivery also writes state/infinitary-note-delivered/<request-id>.
# That file, not the log, is what a later duplicate checks: the log is only a
# record, and a failed append or a later rotation must not forget a delivery.
#
# FM_INFINITARY_AXI names the app's command by path; unset, infinitary-axi is
# found on PATH. FM_HOME selects the home whose log and inbox are used.
#
# Exit codes: 0 landed in one of the two lanes, 1 landed nowhere, 2 a malformed
# ask. A run's log line names the lane, and for the app the event id and how
# many rules listen.

set -u

usage() {
  # The whole leading comment block, ending at the first non-comment line.
  sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'
}

die_usage() {
  printf 'error: %s\n' "$1" >&2
  printf 'help: run %s --help\n' "${0##*/}" >&2
  exit 2
}

SOURCE_LABEL=''
REQUEST_ID=''
JSON=0
while [ "$#" -gt 0 ]; do
  case $1 in
    --source)
      [ "$#" -ge 2 ] || die_usage '--source needs a value'
      SOURCE_LABEL=$2
      shift 2
      ;;
    --request-id)
      [ -n "${2:-}" ] || die_usage '--request-id needs a value'
      REQUEST_ID=$2
      shift 2
      ;;
    --json)
      JSON=1
      shift
      ;;
    --)
      shift
      break
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    --*)
      die_usage "unknown option '$1'"
      ;;
    *)
      break
      ;;
  esac
done

# A bad field fails here with a clear message instead of deep inside a lane, and
# one log line stays one line.
case $SOURCE_LABEL in
  *[!A-Za-z0-9._:@/+-]*) die_usage "--source must be letters, digits and ._:@/+-, with no spaces (the app's rule)" ;;
esac
[ "${#SOURCE_LABEL}" -le 128 ] || die_usage "--source is longer than 128 characters (the app's rule)"
case $REQUEST_ID in
  .* | *[!A-Za-z0-9._:-]*) die_usage "--request-id must be letters, digits and ._:- with no spaces or leading dot (fm-inbox.sh's rule for the fallback lane)" ;;
esac
[ "${#REQUEST_ID}" -le 128 ] || die_usage "--request-id is longer than 128 characters (fm-inbox.sh's rule for the fallback lane)"

FM_SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
FM_DEFAULT_ROOT=$(cd "$FM_SCRIPT_DIR/.." && pwd)
FM_ROOT=${FM_ROOT_OVERRIDE:-${FM_ROOT:-$FM_DEFAULT_ROOT}}
FM_HOME=${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}
STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}
LOG=$STATE/infinitary-note.log
DELIVERED=$STATE/infinitary-note-delivered

infinitary_command() {
  if [ -n "${FM_INFINITARY_AXI:-}" ]; then
    [ -x "$FM_INFINITARY_AXI" ] || return 1
    printf '%s\n' "$FM_INFINITARY_AXI"
    return 0
  fi
  command -v infinitary-axi 2>/dev/null || return 1
}

# One JSON object, so a caller in any language reads the outcome without
# splitting prose. python3 is the repository's JSON writer; fm-inbox.sh needs it
# for the same job.
emit_json() {  # <outcome> <lane> <reason> <answer> <wake>
  python3 - "$@" <<'PY'
import json
import sys

outcome, lane, reason, answer, wake = sys.argv[1:6]
print(json.dumps({"outcome": outcome, "lane": lane, "reason": reason, "answer": answer, "wake": wake}))
PY
}

first_line() {  # <text>: the app's answer without blank lines, one readable line
  printf '%s\n' "$1" | awk 'NF { print; exit }' | tr -d '\r' | cut -c1-400
}

# The app's receipt, parsed from its own JSON answer: <event>|<recorded>|<listening>.
# Nothing prints when the answer is not that receipt, so a changed shape reads as
# a failed lane rather than a delivery nobody hears.
receipt_fields() {  # <stdout>
  printf '%s' "$1" | python3 -c '
import json, sys

receipt = json.loads(sys.stdin.read())
recorded = bool(receipt.get("recorded"))
if not recorded and receipt.get("duplicate") is not True:
    sys.exit(1)
print("%s|%s|%d" % (receipt["event"], "yes" if recorded else "no", int(receipt["listening"])))
' 2>/dev/null
}

log_line() {  # <outcome> <detail>
  mkdir -p "$STATE" 2>/dev/null || return 0
  printf '%s source=%s request_id=%s outcome=%s detail=%s\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${SOURCE_LABEL:--}" "$REQUEST_ID" "$1" "${2:--}" \
    >>"$LOG" 2>/dev/null || return 0
}

# The log is not the proof. A reader that keeps only the last thousand lines, or
# an append that fails, would otherwise send an already heard event to the home
# inbox and wake the first mate again.
delivered_before() {
  [ -n "$REQUEST_ID" ] || return 1
  [ -f "$DELIVERED/$REQUEST_ID" ]
}

mark_delivered() {
  [ -n "$REQUEST_ID" ] || return 0
  mkdir -p "$DELIVERED" 2>/dev/null || return 1
  local tmp
  tmp=$(mktemp "$DELIVERED/.tmp.XXXXXX") || return 1
  if ! printf '%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  mv -f "$tmp" "$DELIVERED/$REQUEST_ID"
}

AXI=$(infinitary_command) || AXI=''

if [ "$#" -eq 0 ]; then
  die_usage 'a note needs words, as arguments or as - on stdin'
fi
if [ "$1" = '-' ] && [ "$#" -eq 1 ]; then
  # Same sentinel as fm-inbox.sh: command substitution drops trailing newlines,
  # and the exact words are the contract.
  WORDS=$(cat; printf .)
  WORDS=${WORDS%.}
else
  WORDS=$*
fi
if [ -z "$(printf '%s' "$WORDS" | tr -d '[:space:]')" ]; then
  die_usage 'a note needs words, as arguments or as - on stdin'
fi

# Lane one: the app's Inbox. The body follows `--`, so one starting with '-' is
# never read as an option.
repeat=''
axi_reason=''
axi_answer=''
if [ -z "$AXI" ]; then
  axi_reason='no infinitary-axi command on PATH'
else
  set -- note --json
  [ -z "$REQUEST_ID" ] || set -- "$@" --request-id "$REQUEST_ID"
  [ -z "$SOURCE_LABEL" ] || set -- "$@" --source "$SOURCE_LABEL"
  set -- "$@" -- "$WORDS"
  # A warning on stderr must not be parsed as the receipt. Mixing the streams
  # turns a successful recording into a second delivery on the home inbox.
  axi_err=$(mktemp)
  trap 'rm -f "$axi_err"' EXIT
  axi_answer=$("$AXI" "$@" 2>"$axi_err")
  axi_rc=$?
  if [ "$axi_rc" -eq 0 ]; then
    receipt=$(receipt_fields "$axi_answer")
    if [ -z "$receipt" ]; then
      shown=$(first_line "$axi_answer")
      [ -n "$shown" ] || shown=$(first_line "$(cat "$axi_err")")
      axi_reason="the app answered without its receipt${shown:+: $shown}"
    else
      event=${receipt%%|*}
      recorded=${receipt#*|}
      recorded=${recorded%%|*}
      listening=${receipt##*|}
      [ "$recorded" = yes ] || repeat=duplicate
      if [ "$recorded" = no ] && ! delivered_before; then
        axi_reason="the app called it a duplicate, which fires no rule, and this home has no record of an earlier delivery"
      elif [ "$recorded" = yes ] && [ "$listening" -eq 0 ]; then
        axi_reason="the app recorded it, but no turned-on rule listens, so nothing wakes the first mate"
      elif [ "$recorded" = no ]; then
        # The marker already proves this request was heard. Rewriting it can
        # fail when the directory is not writable, and that failure must not
        # turn a terminal duplicate into a retry.
        detail="id $event recorded $recorded listening $listening"
        log_line infinitary "$detail"
        if [ "$JSON" = 1 ]; then
          emit_json duplicate infinitary '' "$detail" ''
        else
          printf 'duplicate: lane infinitary: %s\n' "$detail"
        fi
        exit 0
      elif ! mark_delivered; then
        axi_reason="the app accepted request id $REQUEST_ID, but this home could not record that delivery"
        heard_unrecorded=1
      else
        detail="id $event recorded $recorded listening $listening"
        log_line infinitary "$detail"
        if [ "$JSON" = 1 ]; then
          emit_json "${repeat:-infinitary}" infinitary '' "$detail" ''
        else
          printf '%s%s\n' "${repeat:+duplicate: lane infinitary: }" "$detail"
        fi
        exit 0
      fi
    fi
  else
    axi_reason=$(first_line "$axi_answer")
    [ -n "$axi_reason" ] || axi_reason=$(first_line "$(cat "$axi_err")")
    [ -n "$axi_reason" ] || axi_reason="infinitary-axi exited $axi_rc with no answer"
  fi
fi

if [ "${heard_unrecorded:-0}" = 1 ]; then
  log_line failed "app=$axi_reason"
  if [ "$JSON" = 1 ]; then
    emit_json failed '' "app: $axi_reason" '' ''
  else
    printf 'error: the note landed nowhere\n' >&2
    printf 'app: %s\n' "$axi_reason" >&2
  fi
  exit 1
fi

# Lane two: the home's own capture surface keeps the ask and appends one wake.
local_reason=''
local_wake=''
if [ ! -x "$FM_ROOT/bin/fm-inbox.sh" ]; then
  local_reason="no executable $FM_ROOT/bin/fm-inbox.sh"
else
  local_args=(note)
  [ -z "$REQUEST_ID" ] || local_args+=(--request-id "$REQUEST_ID")
  local_args+=(--json -)
  local_out=$(printf '[from %s, not the captain]\n\n%s\n' "${SOURCE_LABEL:-unknown source}" "$WORDS" |
    "$FM_ROOT/bin/fm-inbox.sh" "${local_args[@]}" 2>&1)
  local_rc=$?
  case $local_rc in
    0) local_wake=announced ;;
    3) local_wake=unannounced ;;
    *) local_reason=$(first_line "$local_out") ;;
  esac
  [ -n "$local_reason" ] || [ -n "$local_wake" ] || local_reason="fm-inbox.sh exited $local_rc"
fi

if [ -n "$local_wake" ]; then
  [ "$local_wake" = announced ] || repeat=''
  log_line local "wake=$local_wake app=${axi_reason:-refused}"
  if [ "$JSON" = 1 ]; then
    emit_json "${repeat:-local}" local "$axi_reason" '' "$local_wake"
  else
    printf '%slocal: saved to the home inbox (wake %s); the app took it not: %s\n' \
      "${repeat:+duplicate: lane }" "$local_wake" "$axi_reason"
  fi
  exit 0
fi

log_line failed "app=${axi_reason:-refused} local=${local_reason:-unknown}"
if [ "$JSON" = 1 ]; then
  emit_json failed '' "app: ${axi_reason:-refused}; local: ${local_reason:-unknown}" '' ''
else
  printf 'error: the note landed nowhere\n' >&2
  printf 'app: %s\n' "${axi_reason:-refused}" >&2
  printf 'local: %s\n' "${local_reason:-unknown}" >&2
fi
exit 1
