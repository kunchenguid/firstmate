#!/usr/bin/env bash
# Read-only preview of Orca items as the Board threads a bridge would propose.
#
# Usage:
#   fm-orca-board.sh plan --bot <name> --policy <file> [--baseline <file>] [--now <utc-time>]
#
# plan   Read one bot's Orca items and print, for each item the policy opts
#        in, the item key, the labels, the root text and the Board operation
#        a later bridge would propose. It writes nothing: no Board call, no
#        Orca write, no forge call, no state file. The only commands it runs
#        are `orca bot item list --bot <name> --all --json` (every page) and
#        `orca bot item show <n> --json` (every event page).
#
# --policy    Required disclosure policy, one `key = value` per line. A line
#             whose first non-blank character is # is a comment; there are
#             no trailing comments, because a value may contain #.
#               host   = <short name>   lowercase letters, digits and dashes;
#                                       the first half of every item key
#               bot    = <bot name>     must equal --bot and Orca's bot name
#               bot_id = <bot id>       must equal the bot id Orca reports
#               mode   = allowlist | all
#               items  = <host>.<uid>, ...   allowlist mode only; never a
#                                            bare item number
#               fields = <field>, ...   may be empty
#               deny   = <regex>        repeatable, jq (Oniguruma) syntax
#             A missing file, an unknown key or field, a missing key, an
#             entry for another host, or a bot that differs from the policy
#             refuses the run before anything is rendered.
# --baseline  A saved `read <channel> --json` document from the Board, as a
#             file. With it each item's operation is a difference against
#             that file; without it the output is a projection only. The
#             file is one read and is not checked for completeness, so a
#             root it lacks is reported as such, not as proof none exists.
# --now       UTC time (YYYY-MM-DDTHH:MM:SSZ) printed on the local header
#             line so that two runs print identical bytes.
#
# Field contract. Routing metadata is always emitted for a rendered item:
# bot name, item key (<host>.<uid>) and number, status, mirrored version,
# ask event id with each open question's index, linked worker count and
# states, and linked PR count. Everything else is emitted only when
# `fields` lists it:
#   title        the item title, in the root
#   waiting_on   who the status waits on, in the root and the waiting-on label
#   wait_note    the wait note, in the root
#   done_means   the done-means text, in the root
#   question     each open question's text, in the root
#   options      each open question's option labels, in the root
#   recommended  which option Orca marks recommended, in the root
#   status       accepted for readability; status is always emitted
# Never emitted under any policy: descriptions, comment bodies, owner answer
# text, ask context, worker titles and report bodies, link URLs.
#
# The current Orca card alone decides which questions are open; history is
# read only to find each open question's index in its ask event (q? when the
# card text matches no single prompt). Worker states print as Orca reports
# them; outcome, PR head and checks always print `unknown`, because nothing
# here binds a result to a head revision.
#
# If any allowed field of an item matches a deny pattern the whole item is
# withheld. Status is always emitted, so it is always inspected, as both its
# Orca value and its printed word; recommended is inspected as the option
# number it would print.
# The local summary names a withheld item by item key, pattern ordinal and
# field name only. Items not opted in are only counted.
#
# Exit 0 on a complete preview; 1 on a refused policy, a bot mismatch, or
# any unreadable or incomplete Orca page (no item is printed); 2 on usage.
# Environment: FM_ORCA_BOARD_ORCA_BIN overrides the orca CLI (tests).
set -u
# shellcheck source=bin/fm-bash-compat-lib.sh
. "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; CDPATH='' cd -- "${d:-/}" && pwd)/fm-bash-compat-lib.sh"

# shellcheck source=bin/fm-bash-compat-lib.sh
. "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; CDPATH='' cd -- "${d:-/}" && pwd)/fm-bash-compat-lib.sh"

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "${BASH_SOURCE[0]}" >&2
  exit 2
}
die() { printf 'error: %s\n' "$1" >&2; exit 1; }
trim() { local s=$1; s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"; printf '%s' "$s"; }

ORCA_BIN=${FM_ORCA_BOARD_ORCA_BIN:-orca}
FIELD_NAMES=' title status waiting_on wait_note done_means question options recommended '
ID_RE='^[A-Za-z0-9][A-Za-z0-9-]{0,63}$'
NUM_RE='^[1-9][0-9]{0,17}$'
MAX_PAGES=1000

[ "${1-}" = plan ] || usage
shift
bot=; policy_file=; baseline_file=; now=
while [ $# -gt 0 ]; do
  case "$1" in
    --bot|--policy|--baseline|--now)
      [ $# -ge 2 ] || usage
      case "$1" in
        --bot) bot=$2 ;; --policy) policy_file=$2 ;; --baseline) baseline_file=$2 ;; --now) now=$2 ;;
      esac
      shift 2 ;;
    *) usage ;;
  esac
done
[ -n "$bot" ] || usage
[ -n "$policy_file" ] || die "a disclosure policy is required: pass --policy <file>"
[ -f "$policy_file" ] && [ -r "$policy_file" ] || die "the policy file is not readable"
now_re='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'
[ -n "$now" ] || now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
[[ "$now" =~ $now_re ]] || die "--now must look like 2026-01-02T03:04:05Z"
command -v jq >/dev/null 2>&1 || die "jq is required"

# --- policy ---------------------------------------------------------------------
p_host=; p_bot=; p_bot_id=; p_mode=; p_items=; p_fields=; p_deny=; seen=' '
while IFS= read -r line || [ -n "$line" ]; do
  line=$(trim "$line")
  case "$line" in ''|'#'*) continue ;; esac
  case "$line" in *=*) ;; *) die "policy: a line is not key = value" ;; esac
  key=$(trim "${line%%=*}"); value=$(trim "${line#*=}")
  case "$key" in
    host|bot|bot_id|mode|items|fields)
      case "$seen" in *" $key "*) die "policy: $key is set twice" ;; esac
      seen="$seen$key " ;;
  esac
  case "$key" in
    host) p_host=$value ;;
    bot) p_bot=$value ;;
    bot_id) p_bot_id=$value ;;
    mode) p_mode=$value ;;
    items) p_items=$value ;;
    fields) p_fields=$value ;;
    deny) [ -n "$value" ] || die "policy: an empty deny pattern"
          p_deny="$p_deny$value"$'\n' ;;
    *) die "policy: unknown key" ;;
  esac
done < "$policy_file"

host_re='^[a-z0-9][a-z0-9-]{0,31}$'
[[ "$p_host" =~ $host_re ]] || die "policy: host must be a short lowercase name"
[ -n "$p_bot" ] || die "policy: bot is required"
case "$p_bot" in *[[:cntrl:]]*) die "policy: bot must not contain control characters" ;; esac
[[ "$p_bot_id" =~ $ID_RE ]] || die "policy: bot_id is required"
case "$seen" in *' fields '*) ;; *) die "policy: fields is required (it may be empty)" ;; esac
[ "$p_bot" = "$bot" ] || die "policy: --bot does not match the bot this policy is bound to"

csv_lines() (  # <comma list>: one trimmed entry per line (noglob)
  set -f
  IFS=,
  for part in $1; do part=$(trim "$part"); [ -z "$part" ] || printf '%s\n' "$part"; done
)
fields=$(csv_lines "$p_fields")
while IFS= read -r f; do
  [ -z "$f" ] && continue
  case "$FIELD_NAMES" in *" $f "*) ;; *) die "policy: unknown field name" ;; esac
done <<EOF
$fields
EOF
uids=
case "$p_mode" in
  all)
    case "$seen" in *' items '*) die "policy: items is not allowed when mode = all" ;; esac ;;
  allowlist)
    case "$seen" in *' items '*) ;; *) die "policy: mode = allowlist needs items" ;; esac
    while IFS= read -r entry; do
      [ -z "$entry" ] && continue
      case "$entry" in
        "$p_host".*) ;;
        *) die "policy: every items entry must be $p_host.<uid>, never a bare number or another host" ;;
      esac
      uid=${entry#"$p_host".}
      [[ "$uid" =~ $ID_RE ]] || die "policy: an items entry has a malformed uid"
      uids="$uids$uid"$'\n'
    done <<EOF
$(csv_lines "$p_items")
EOF
    ;;
  *) die "policy: mode must be allowlist or all" ;;
esac
policy_json=$(jq -cn --arg host "$p_host" --arg bot "$p_bot" --arg bot_id "$p_bot_id" --arg mode "$p_mode" \
  --arg uids "$uids" --arg fields "$fields" --arg deny "$p_deny" '
  def lines: split("\n") | map(select(length > 0));
  {host: $host, bot: $bot, bot_id: $bot_id, mode: $mode,
   uids: ($uids | lines | unique), fields: ($fields | lines), deny: ($deny | lines)}') \
  || die "policy: could not be read"
# An invalid deny pattern must refuse here, not after items were read.
jq -en --argjson p "$policy_json" '$p.deny | all(. as $re | "" | test($re) | true)' >/dev/null 2>&1 \
  || die "policy: a deny pattern is not a valid regular expression"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-orca-board.XXXXXX") || die "could not create a scratch directory"
trap 'rm -rf "$TMP"' EXIT

if [ -n "$baseline_file" ]; then
  jq -e '(.threads | type) == "array"' "$baseline_file" >/dev/null 2>&1 \
    || die "the baseline is not a Board read document with a threads list"
  cp "$baseline_file" "$TMP/baseline.json" || die "the baseline could not be read"
else
  printf 'null\n' > "$TMP/baseline.json"
fi

# --- Orca reads -------------------------------------------------------------------
# orca_page <out-file> <args...>: one read; a non-zero exit, unparseable JSON
# or ok != true fails the whole run.
orca_page() {
  local out=$1; shift
  "$ORCA_BIN" "$@" > "$out" 2>/dev/null </dev/null || die "an Orca read failed: orca $1 $2 $3"
  jq -e '.ok == true and (.result | type) == "object"' "$out" >/dev/null 2>&1 \
    || die "an Orca read returned no usable page: orca $1 $2 $3"
}

: > "$TMP/items.ndjson"
cursor=; pages=0; seen_cursors=$'\n'
while :; do
  pages=$((pages + 1))
  [ "$pages" -le "$MAX_PAGES" ] || die "the Orca item list did not end"
  if [ -z "$cursor" ]; then
    orca_page "$TMP/page.json" bot item list --bot "$bot" --all --json
  else
    orca_page "$TMP/page.json" bot item list --bot "$bot" --all --json --cursor "$cursor"
  fi
  # The policy's bot binding is checked on every page, before any item is read
  # in detail or rendered.
  jq -e --argjson p "$policy_json" '
    .result.botId == $p.bot_id and .result.botName == $p.bot and (.result.items | type) == "array"
    and (.result.items | all((.uid | type) == "string" and (.uid | test("^[A-Za-z0-9][A-Za-z0-9-]{0,63}$"))
      and (.number | type) == "number" and .number >= 1 and .number == (.number | floor)
      and (.number | tostring | test("^[1-9][0-9]{0,17}$"))))' \
    "$TMP/page.json" >/dev/null 2>&1 \
    || die "Orca listed a different bot than the policy is bound to, or a malformed item list"
  jq -c '.result.items[]' "$TMP/page.json" >> "$TMP/items.ndjson" || die "an Orca list page could not be read"
  cursor=$(jq -r '.result.nextCursor // empty' "$TMP/page.json") || die "an Orca list page could not be read"
  [ -n "$cursor" ] || break
  case "$seen_cursors" in *$'\n'"$cursor"$'\n'*) die "the Orca item list cursor did not advance" ;; esac
  seen_cursors="$seen_cursors$cursor"$'\n'
done

jq -es 'map(.uid) as $uids | ($uids | unique | length) == ($uids | length)' "$TMP/items.ndjson" >/dev/null \
  || die "duplicate item in Orca list; nothing is printed"

# Selection is by uid only. An item number is used solely to address
# `item show`, whose answer is then checked against the selected uid.
jq -r --argjson p "$policy_json" '
  select($p.mode == "all" or (.uid as $u | $p.uids | index($u) != null)) | "\(.number) \(.uid)"' \
  "$TMP/items.ndjson" > "$TMP/selected" || die "the item list could not be filtered"
stats=$(jq -cs --argjson p "$policy_json" '
  (map(.uid)) as $listed
  | {read: length,
     missing: (if $p.mode == "all" then [] else ($p.uids - $listed | map($p.host + "." + .)) end)}' \
  "$TMP/items.ndjson") || die "the item list could not be counted"

: > "$TMP/docs.ndjson"
while read -r number uid; do
  [ -n "$number" ] || continue
  # `orca bot item show` rejects `--` as an unknown flag; enforce positive digits
  # here as well so $number can never be parsed as an option.
  [[ "$number" =~ $NUM_RE ]] || die "Orca listed a malformed item number"
  : > "$TMP/events.ndjson"
  cursor=; pages=0; seen_cursors=$'\n'
  while :; do
    pages=$((pages + 1))
    [ "$pages" -le "$MAX_PAGES" ] || die "an item's event history did not end"
    if [ -z "$cursor" ]; then
      orca_page "$TMP/page.json" bot item show "$number" --json
      cp "$TMP/page.json" "$TMP/first.json"
    else
      orca_page "$TMP/page.json" bot item show "$number" --json --after "$cursor"
    fi
    jq -e --arg uid "$uid" --argjson n "$number" --argjson p "$policy_json" '
      .result.item.uid == $uid and .result.item.number == $n and .result.item.owner.botId == $p.bot_id and .result.item.owner.name == $p.bot
      and (.result.item.status as $status | ["needs_you", "in_progress", "waiting", "planned", "done", "canceled"] | index($status) != null)
      and (.result.item.lastEventId | type) == "string" and (.result.item.lastEventId | length) > 0
      and (.result.item.version | type) == "number" and .result.item.version >= 0
      and .result.item.version == (.result.item.version | floor)
      and (.result.events | type) == "array"
      and (.result.events | all(type == "object" and (.id | type) == "string"))' "$TMP/page.json" >/dev/null 2>&1 \
      || die "Orca returned a different item than the one selected (uid, number or owner mismatch) or a malformed item or event page"
    jq -c '.result.events[]' "$TMP/page.json" >> "$TMP/events.ndjson" || die "an event page could not be read"
    cursor=$(jq -r '.result.nextCursor // empty' "$TMP/page.json") || die "an event page could not be read"
    [ -n "$cursor" ] || break
    case "$seen_cursors" in *$'\n'"$cursor"$'\n'*) die "an item's event cursor did not advance" ;; esac
    seen_cursors="$seen_cursors$cursor"$'\n'
  done
  # A history that does not reach the item's own last event is a partial read.
  jq -cs --slurpfile first "$TMP/first.json" '
    $first[0].result.item as $item
    | if (map(.id) | index($item.lastEventId) != null)
      then {item: $item, events: .} else error("incomplete") end' \
    "$TMP/events.ndjson" >> "$TMP/docs.ndjson" 2>/dev/null \
    || die "an item's event history is incomplete; nothing is printed"
done < "$TMP/selected"

# --- render -------------------------------------------------------------------------
# Everything is rendered into a file first, so a failure prints no item.
jq -rs --argjson p "$policy_json" --argjson stats "$stats" --arg now "$now" \
  --slurpfile baseline "$TMP/baseline.json" '
  def clean: tostring | gsub("[\\p{Cc}\\p{Cf}\\s]+"; " ") | sub("^ "; "") | sub(" $"; "");
  def allowed($f): $p.fields | index($f) != null;
  def status_word: {"needs_you": "Needs you", "in_progress": "In progress", "waiting": "Waiting",
    "planned": "Planned", "done": "Done", "canceled": "Canceled"}[tostring] // "unknown";
  def status_label: tostring | if test("^[a-z_]{1,32}$") then . else "unknown" end;
  def waiting_on: {"needs_you": "owner", "waiting": "external", "in_progress": "bot", "planned": "bot"}[tostring] // "none";
  def event_id: tostring | if test("^e[0-9]{1,18}$") then . else "unknown" end;
  def slug: ascii_downcase | gsub("[^a-z0-9]+"; "-") | sub("^-"; "") | sub("-$"; "");
  def key: $p.host + "." + .item.uid;

  # deny_hit: the first {pattern, field} whose pattern matches an allowed field.
  def deny_hit:
    .item as $i
    | [ {f: "title", t: [$i.title]},
        {f: "wait_note", t: [$i.wait.text?]},
        {f: "done_means", t: [$i.doneMeans]},
        {f: "question", t: [$i.question.decisions[]?.question]},
        {f: "options", t: [$i.question.decisions[]?.replies[]?.label]} ]
      | ( map(select(.f as $f | allowed($f)))
          + [ {f: "status", t: [$i.status, ($i.status | status_word)]} ]
          + (if allowed("waiting_on") then [ {f: "waiting_on", t: [$i.status | waiting_on]} ] else [] end)
          + (if allowed("recommended") then [ {f: "recommended", t: [
               $i.question.decisions[]?.replies // [] | to_entries[] | select(.value.recommended == true) | .key + 1 ]} ]
             else [] end) ) as $texts
    | [ range(0; $p.deny | length) as $n
        | $texts[] | .f as $f | .t[] | select(. != null) | tostring
        | select(test($p.deny[$n]) or (clean | test($p.deny[$n])))
        | {pattern: ($n + 1), field: $f} ]
    | .[0] // null;

  # open_questions: the card decisions, each with its index in the ask event.
  def open_questions:
    .item.question as $card
    | ([.events[] | select(.id == $card.eventId) | .data.ask.questions?] | .[0] // []) as $asked
    | [ $card.decisions[]? | . as $d
        | [ $asked | to_entries[] | select(.value.prompt == $d.question) | .key ] as $at
        | {idx: (if ($at | length) == 1 then "q\($at[0])" else "q?" end), d: $d} ];

  def option_line($with_rec):
    [ .replies // [] | to_entries[]
      | "\(.key + 1). \(.value.label | clean)" + (if $with_rec and .value.recommended == true then " (recommended)" else "" end) ]
    | join("   ");

  def root_lines:
    .item as $i | open_questions as $qs
    | [$i.links[]? | select(.kind == "dispatch")] as $workers
    | ([$i.links[]? | select(.kind == "pr") | .ref]
       + [$workers[] | select(.pr != null) | (.pr.ref // .pr.url)] | map(select(. != null)) | unique | length) as $prs
    | [ "[\($p.bot) #\($i.number)]" + (if allowed("title") and $i.title != null then " " + ($i.title | clean) else "" end),
        "Status: \($i.status | status_word)",
        (if allowed("waiting_on") then "Waiting on: \($i.status | waiting_on)" else empty end),
        (if allowed("wait_note") and $i.wait.text? != null then "Wait note: \($i.wait.text | clean)" else empty end),
        (if allowed("done_means") and $i.doneMeans != null then "Done means: \($i.doneMeans | clean)" else empty end),
        (if $i.question != null then
           "Open ask \($i.question.eventId | event_id): \($qs | length) open on the card (\($qs | map(.idx) | join(", ")))",
           ( $qs[]
             | (if allowed("question") then "\(.idx): \(.d.question | clean)" else empty end),
               (if allowed("options") then .idx as $x | .d | "\($x) options: \(option_line(allowed("recommended")))"
                elif allowed("recommended") then .idx as $x
                  | (.d.replies // [] | to_entries[] | select(.value.recommended == true) | "\($x) recommended: option \(.key + 1)")
                else empty end) )
         else empty end),
        (if ($workers | length) == 0 then "Work: none linked. Outcome: unknown."
         else "Work: \($workers | length) workers linked (states: \($workers | map(.state // "unknown" | status_label) | unique | join(", "))). Outcome: unknown." end),
        (if $prs == 0 then "PR: none linked. Head: unknown. Checks: unknown."
         else "PR: \($prs) linked. Head: unknown. Checks: unknown." end),
        (if $i.question != null then "Only the owner decides, in Orca." else empty end),
        "Mirrored from Orca version \($i.version | tostring | clean)." ];

  def labels:
    .item as $i
    | [ "source=orca", "item=\(key)", "bot=\($p.bot | slug)", "status=\($i.status | status_label)",
        "v=\($i.version | tostring | clean)",
        (if allowed("waiting_on") then "waiting-on=\($i.status | waiting_on)" else empty end),
        (if $i.question != null then "ask=\($i.question.eventId | event_id)", "help=open" else empty end) ];

  def label_set: if type == "object" then to_entries | map("\(.key)=\(.value)")
    elif type == "array" then map(tostring) else [] end;

  def operation($text; $labels):
    if $baseline[0] == null then "post root"
    else key as $k
      | [ $baseline[0].threads[]?.message
          | select((.labels | label_set) as $l | ($l | index("source=orca") != null) and ($l | index("item=\($k)") != null)) ] as $roots
      | if ($roots | length) == 0 then "post root (no root for this item in the supplied baseline, which may be an incomplete read)"
        elif ($roots | length) > 1 then "unknown (\($roots | length) baseline roots carry this item key)"
        else $roots[0] as $r
          | ($r.text == $text) as $same_text
          | (($r.labels | label_set | sort) == ($labels | sort)) as $same_labels
          | if $same_text and $same_labels then "none (matches baseline root \($r.id | tostring | clean))"
            else "edit root \($r.id | tostring | clean) (" +
              (if $same_text then "labels differ" elif $same_labels then "text differs" else "text and labels differ" end) + ")"
            end
        end
    end;

  map(. + {hit: deny_hit}) as $docs
  | [$docs[] | select(.hit == null)] as $shown
  | [$docs[] | select(.hit != null)] as $withheld
  | [ "fm-orca-board plan: read-only preview. Nothing was written to the Board or to Orca.",
      "bot: \($p.bot) (\($p.bot_id))  host: \($p.host)  as of: \($now)",
      (if $baseline[0] == null then "baseline: none - projection only, not a difference against the Board"
       else "baseline: \($baseline[0].threads | length) threads read from the supplied file" end),
      "",
      ( $shown[] | root_lines as $root | labels as $labels
        | "item \(key)",
          "operation: \(operation($root | join("\n"); $labels))",
          "labels: \($labels | join(" "))",
          "root:",
          ($root[] | "  " + .),
          "" ),
      "local summary (never published):",
      "  items read: \($stats.read); opted in: \($docs | length); not opted in: \($stats.read - ($docs | length)); rendered: \($shown | length); withheld: \($withheld | length)",
      ($withheld[] | "  withheld: \(key) (deny pattern \(.hit.pattern) matched field \(.hit.field))"),
      ($stats.missing[] | "  opted in but not found: \(.)") ]
  | .[]' "$TMP/docs.ndjson" > "$TMP/out" 2>/dev/null || die "the preview could not be rendered; nothing is printed"
cat "$TMP/out"
