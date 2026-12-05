#!/usr/bin/env bash
# fm-infinitary-note.sh - hand one outside program's event to the running
# Infinitary app, so it lands in the Inbox that wakes the first mate.
#
# Who runs this. The app's own command, infinitary-axi, acts as the captain and
# the app's door refuses it from any program Infinitary started, a crewmate's
# shell included (the app's docs/axi-commands.md, "Never the crew's"). So this
# script belongs to a program the captain's own account runs outside Infinitary,
# such as a Slack front end watching a channel, a launchd job, or the captain's
# shell; a crewmate never calls it, and `--check` says so here.
#
# Two lanes, in order:
#
#   infinitary  `infinitary-axi note` records one event in the Inbox and answers
#               its id, whether this drop recorded it, and how many rules
#               listen. --request-id makes a retry record once. A receipt that
#               counts no listening rule means nothing wakes the first mate, so
#               that is not a delivery and the next lane is tried.
#   local       When the command is missing, the app is closed (NO_CHANNEL),
#               the door refuses, or no rule listens, the same words go to
#               fm-inbox.sh note, which keeps a durable record under the home's
#               data/inbox and appends one check wake, so a firstmate still
#               draining that queue receives the ask. This lane is a fallback
#               record, not a second Inbox: under Infinitary the app's Inbox is
#               what wakes the first mate, so a caller should keep retrying the
#               infinitary lane.
#
# A run that lands nowhere exits 1 and names what each lane said.
#
# Usage:
#   fm-infinitary-note.sh [--source <label>] [--request-id <id>] [--json] [--] <text>...
#   fm-infinitary-note.sh [--source <label>] [--request-id <id>] [--json] -
#   fm-infinitary-note.sh [--json] --check
#   fm-infinitary-note.sh -h | --help
#
#   --source <label>      where the event came from, one word of letters,
#                         digits and ._:@/+- (the app's rule), at most 128
#   --request-id <id>     the caller's id for this event, same character rule;
#                         a repeat records once in either lane
#   -                     read the words from stdin, which is how a multi-line
#                         brief travels; without it the words are the arguments
#   --json                one JSON object on stdout instead of the plain answer
#   --check               send nothing; report whether the command and the app's
#                         local door are readable here, exit 0 ready and 3
#                         closed, so a caller can warn before a real event
#   -h, --help            this text
#
# The words are sent as one argument with the flags before it, so a body whose
# first character is '-' stays a body, not an option. Every run appends one line
# to state/infinitary-note.log naming the lane and the app's first answer line;
# the app's answer is a receipt, never a secret.
#
# Exit codes: 0 landed in one of the two lanes, 1 landed nowhere, 2 a malformed
# ask, 3 closed for --check. A run's log line names the lane, and for the app the
# event id and how many rules received it.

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
CHECK=0
while [ "$#" -gt 0 ]; do
  case $1 in
    --source)
      [ "$#" -ge 2 ] || die_usage '--source needs a value'
      SOURCE_LABEL=$2
      shift 2
      ;;
    --source=*)
      SOURCE_LABEL=${1#*=}
      shift
      ;;
    --request-id)
      [ "$#" -ge 2 ] || die_usage '--request-id needs a value'
      REQUEST_ID=$2
      shift 2
      ;;
    --request-id=*)
      REQUEST_ID=${1#*=}
      shift
      ;;
    --json)
      JSON=1
      shift
      ;;
    --check)
      CHECK=1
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

# The app's own character rule for these two fields, so a bad id fails here with
# a clear message instead of deep inside the app, and one log line stays one line.
check_word() {  # <value> <label>
  case $1 in
    '') return 0 ;;
    *[!A-Za-z0-9._:@/+-]*) die_usage "$2 must be letters, digits and ._:@/+-, with no spaces" ;;
  esac
  [ "${#1}" -le 128 ] || die_usage "$2 is longer than 128 characters"
}
check_word "$SOURCE_LABEL" --source
check_word "$REQUEST_ID" --request-id

FM_SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
FM_DEFAULT_ROOT=$(cd "$FM_SCRIPT_DIR/.." && pwd)
FM_ROOT=${FM_ROOT_OVERRIDE:-${FM_ROOT:-$FM_DEFAULT_ROOT}}
FM_HOME=${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}
STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}
LOG=$STATE/infinitary-note.log

# The launcher and the door decide who may ask; these two readers only preflight
# and never send. The launcher owns the environment names, read here in the same
# order it reads them: INFINITARY_DATA, else the release's own data folder.
infinitary_command() {
  if [ -n "${FM_INFINITARY_AXI:-}" ]; then
    [ -x "$FM_INFINITARY_AXI" ] || return 1
    printf '%s\n' "$FM_INFINITARY_AXI"
    return 0
  fi
  command -v infinitary-axi 2>/dev/null || return 1
}

infinitary_data_dir() {
  if [ -n "${INFINITARY_DATA:-}" ]; then
    printf '%s\n' "$INFINITARY_DATA"
    return 0
  fi
  case $(uname -s) in
    Darwin) printf '%s\n' "$HOME/Library/Application Support/infinitary" ;;
    *) printf '%s\n' "${XDG_CONFIG_HOME:-$HOME/.config}/infinitary" ;;
  esac
}

# One JSON object, so a caller in any language reads the outcome without
# splitting prose. python3 is the repository's JSON writer; fm-inbox.sh needs it
# for the same job.
emit_json() {  # <ready|closed|infinitary|local|failed> <reason> <answer> <wake>
  python3 - "$@" <<'PY'
import json
import sys

outcome, reason, answer, wake = (list(sys.argv[1:]) + [""] * 4)[:4]
if outcome in ("ready", "closed"):
    print(json.dumps({"check": outcome, "reason": reason}))
else:
    print(json.dumps({"outcome": outcome, "reason": reason, "answer": answer, "wake": wake}))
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
print("%s|%s|%d" % (receipt["event"], "yes" if receipt.get("recorded") else "no", int(receipt["listening"])))
' 2>/dev/null
}

log_line() {  # <outcome> <detail>
  mkdir -p "$STATE" 2>/dev/null || return 0
  printf '%s source=%s request_id=%s outcome=%s detail=%s\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${SOURCE_LABEL:--}" "${REQUEST_ID:--}" "$1" "${2:--}" \
    >>"$LOG" 2>/dev/null || return 0
}

AXI=$(infinitary_command) || AXI=''

if [ "$CHECK" = 1 ]; then
  reason=''
  if [ -n "${INFINITARY_AXI_KEY:-}" ]; then
    reason='this is a crewmate shell, where the app refuses the captain command'
  elif [ -z "$AXI" ]; then
    reason='no infinitary-axi command on PATH'
  else
    data=$(infinitary_data_dir)
    for door_file in address pin key; do
      if [ ! -r "$data/local-door/$door_file" ]; then
        reason="no readable $door_file in $data/local-door, so the app is closed"
        break
      fi
    done
  fi
  if [ -z "$reason" ]; then
    if [ "$JSON" = 1 ]; then emit_json ready '' '' ''; else printf 'ready\n'; fi
    exit 0
  fi
  if [ "$JSON" = 1 ]; then emit_json closed "$reason" '' ''; else printf 'closed: %s\n' "$reason"; fi
  exit 3
fi

if [ "$#" -eq 0 ]; then
  die_usage 'a note needs words, as arguments or as - on stdin'
fi
if [ "$1" = '-' ] && [ "$#" -eq 1 ]; then
  WORDS=$(cat)
else
  WORDS=$*
fi
if [ -z "$(printf '%s' "$WORDS" | tr -d '[:space:]')" ]; then
  die_usage 'a note needs words, as arguments or as - on stdin'
fi

# Lane one: the app's Inbox. Flags first, body last, so a body line starting
# with '-' is never read as an option.
axi_reason=''
axi_answer=''
if [ -z "$AXI" ]; then
  axi_reason='no infinitary-axi command on PATH'
else
  axi_out=$(mktemp "${TMPDIR:-/tmp}/fm-infinitary-note.XXXXXX") || die_usage 'cannot make a temp file'
  trap 'rm -f "$axi_out"' EXIT
  set -- note --json
  [ -z "$REQUEST_ID" ] || set -- "$@" --request-id "$REQUEST_ID"
  [ -z "$SOURCE_LABEL" ] || set -- "$@" --source "$SOURCE_LABEL"
  set -- "$@" "$WORDS"
  "$AXI" "$@" >"$axi_out" 2>&1
  axi_rc=$?
  axi_answer=$(cat "$axi_out")
  rm -f "$axi_out"
  trap - EXIT
  if [ "$axi_rc" -eq 0 ]; then
    receipt=$(receipt_fields "$axi_answer")
    if [ -z "$receipt" ]; then
      axi_reason="the app answered without its receipt: $(first_line "$axi_answer")"
    else
      event=${receipt%%|*}
      recorded=${receipt#*|}
      recorded=${recorded%%|*}
      listening=${receipt##*|}
      if [ "$listening" -eq 0 ]; then
        axi_reason="the app recorded it, but no turned-on rule listens, so nothing wakes the first mate"
      else
        detail="id $event recorded $recorded listening $listening"
        log_line infinitary "$detail"
        if [ "$JSON" = 1 ]; then
          emit_json infinitary '' "$detail" ''
        else
          printf '%s\n' "$detail"
        fi
        exit 0
      fi
    fi
  else
    axi_reason=$(first_line "$axi_answer")
    [ -n "$axi_reason" ] || axi_reason="infinitary-axi exited $axi_rc with no answer"
  fi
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
  local_out=$(printf '%s\n' "$WORDS" | "$FM_ROOT/bin/fm-inbox.sh" "${local_args[@]}" 2>&1)
  local_rc=$?
  case $local_rc in
    0) local_wake=announced ;;
    3) local_wake=unannounced ;;
    *) local_reason=$(first_line "$local_out") ;;
  esac
  [ -n "$local_reason" ] || [ -n "$local_wake" ] || local_reason="fm-inbox.sh exited $local_rc"
fi

if [ -n "$local_wake" ]; then
  log_line local "wake=$local_wake app=${axi_reason:-refused}"
  if [ "$JSON" = 1 ]; then
    emit_json local "$axi_reason" '' "$local_wake"
  else
    printf 'local: saved to the home inbox (wake %s); the app took it not: %s\n' "$local_wake" "$axi_reason"
  fi
  exit 0
fi

log_line failed "app=${axi_reason:-refused} local=${local_reason:-unknown}"
if [ "$JSON" = 1 ]; then
  emit_json failed "app: ${axi_reason:-refused}; local: ${local_reason:-unknown}" '' ''
else
  printf 'error: the note landed nowhere\n' >&2
  printf 'app: %s\n' "${axi_reason:-refused}" >&2
  printf 'local: %s\n' "${local_reason:-unknown}" >&2
fi
exit 1
