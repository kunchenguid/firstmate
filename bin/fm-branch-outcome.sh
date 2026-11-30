#!/usr/bin/env bash
# fm-branch-outcome.sh - the durable outcome store for the Pi supervision
# branch (docs/pi-supervision-branch.md).
#
# CONTRACT (this header is the one owner of the store's format).
#   - Store: $STATE/branch-outcomes.jsonl, strictly APPEND-ONLY. One JSON
#     object per line: {"seq":N,"epoch":N,"task":"...","wake":"...",
#     "verdict":"routine"|"firstmate"|"captain"|"notice","summary":"...","silent":true|false,
#     "statusEndpoint":N,"statusIdent":"..."}. Legacy rows without `silent`
#     or status provenance remain valid and are treated as visible. A silent
#     row must have verdict `routine`; the branch prompt and delivery consumers
#     own the additional no-change eligibility rule.
#     A notice is a deterministic followed-PR outcome, rendered directly without
#     a processing turn. Its nonempty wake is an idempotency key: appending the
#     same notice returns its existing sequence. A different summary for that
#     key refuses. Notice creation requires config/pr-follow.
#     Every read and append validates the complete log as a gap-free sequence;
#     malformed, duplicate, or reordered rows fail closed.
#     Existing lines are never rewritten, reordered, or deleted by any
#     subcommand; the read state lives
#     entirely in the cursor sidecar so marking outcomes read cannot disturb
#     the log. Retention: the log is small (one line per handled fleet event)
#     and truncation, if ever needed, is a captain-approved manual act.
#   - Cursor: $STATE/.branch-outcomes-cursor holds the highest seq presented
#     by Pi as a routine merge note or sequence-keyed visible captain entry,
#     handed to MAIN as a durable firstmate check,
#     emitted by Pi's locked session-start replay, silently consumed there
#     because `silent` is true, or presented by the supervision-host drain.
#     Records above the cursor are unread. A captain row advances only after
#     Pi persists its matching visible entry or the host prints its drain
#     section, so interrupted presentation can be retried.
#     A cursor beyond the validated store tail fails closed.
#   - Processed marker: $STATE/.branch-outcomes-processed holds the highest
#     seq whose captain rows main has ACKNOWLEDGED as processed, separately
#     from the read cursor: reading (the visible entry) is the branch's act,
#     processing (main acting on the outcome and calling its acknowledgement
#     tool) is main's. A captain row between the two markers is "unprocessed":
#     delivered and shown, not yet acted on. Routine and firstmate rows never
#     wait on this marker. It only advances through an explicit sequence-bound
#     acknowledgement naming a currently unprocessed captain row at or below
#     the read cursor; a routine, firstmate, unread, or already-processed target is
#     refused. It never moves past the read cursor or backwards, so an
#     unrelated or empty model answer cannot move it. An absent marker reads as
#     0 (every delivered captain row is unprocessed, the safe direction), and
#     nothing ever creates it from the read cursor: the Pi branch's visible
#     entries and a supervision-host drain's presentation both advance that
#     cursor without main acknowledging anything, and no stored state tells
#     which one did. So a home without a marker, including one upgraded from
#     before the marker existed or switched between Pi and the host, presents
#     its delivered captain rows again, dated and check-first, until main
#     acknowledges them. A marker ahead of the read cursor fails closed.
#   - Notice cursor: $STATE/.branch-notices-cursor holds the highest notice
#     displayed by the active primary. It is separate from the model-facing
#     read/processed markers, so a drain can never consume an unseen notice.
#     Pi uses notices/mark-notices under this script's lock. Claude's existing
#     display-only mod writes it after $.ui.log, under its single active-owner
#     session check. A malformed cursor refuses rather than skipping a notice.
#   - Outcome index: $STATE/.<task>.branch-outcome-index stores one bounded
#     cache of the latest outcome's status provenance. The authoritative copy
#     is in the append-only row. $STATE/.branch-outcome-index-ready is removed
#     before append and published only after the cache update; processed-init
#     rebuilds every cache before publishing it, so interruption or upgrade
#     fails closed without making each drain scan lifetime history.
#     bin/fm-teardown.sh removes a retired task's cache with its other records,
#     and append skips the cache for a task that has neither a live meta nor a
#     status log (the outcome itself is still stored), so the branch's report
#     of a teardown it just performed leaves no index behind.
#     Main-actor drain calls processed-init under the outcome lock when that
#     ready marker is absent or invalid, on every harness; only a genuine store
#     fault keeps the lost-wake backstop skipped.
#   - Tail copy: $STATE/.branch-outcomes-tail.jsonl holds the newest
#     OUTCOME_TAIL_ROWS store lines verbatim, and only as many of the newest
#     as fit in OUTCOME_TAIL_MAX_BYTES (1 MiB): older rows leave first, a row
#     is never shortened, and a newest row larger than the budget leaves the
#     copy empty. It is replaced atomically after each append. It is a
#     read-only display source for readers that cannot read the
#     unbounded store (the Claude Code Calm mod's supervision notes, whose file
#     read rejects over 4 MiB); it is never authoritative, and a failed refresh
#     leaves the stored outcome and its delivery untouched. seed-tail creates
#     it from a bounded window of the store's newest complete rows when it is
#     absent, so a home whose store predates it gains one at its next session
#     start without scanning lifetime history.
#   - Every mutation runs under $STATE/.branch-outcomes.lock so the branch
#     extension and a concurrent session-start replay cannot interleave.
#   - The store is written BEFORE the outcome is delivered to main
#     (store-first durability): nothing about a handled event depends on
#     conversation memory.
#
# Usage:
#   fm-branch-outcome.sh append --task <id> --verdict routine|firstmate|captain|notice \
#       --summary <text> [--wake <text>] [--silent true|false]
#     Append one outcome record; prints the assigned seq.
#   fm-branch-outcome.sh handoff --seq <seq>
#     Queue a firstmate outcome as a durable MAIN-owned check in either posture.
#     Reporters call this before acknowledging the original wake; Pi also
#     retries it before marking an unread firstmate row read during recovery.
#     The wake queue owns delivery and acknowledgement, independently of the
#     captain-only processed marker, so handling it cannot acknowledge a held
#     captain decision. Replays prefer duplicate delivery over loss.
#   fm-branch-outcome.sh recover-handoffs
#     Retry every unread firstmate row after a store-first interruption, before
#     the supervision host starts its cycle or MAIN drains its wake queue.
#     Leave the read cursor unchanged; delivery/presentation still owns it.
#     $STATE/.branch-handoffs-recovered checkpoints the last recovered seq
#     only after every earlier unread firstmate row was queued in order.
#     An interrupted pass may duplicate delivery, never skip an unqueued row.
#     This separate checkpoint keeps a held unread captain row from causing
#     the same handled Firstmate wake to be re-queued on every host restart.
#   fm-branch-outcome.sh notices
#     Print notices not yet displayed, independently of model-facing cursors.
#   fm-branch-outcome.sh mark-notices --through <seq>
#     Advance the notice cursor after direct display, never after model delivery.
#   fm-branch-outcome.sh unread
#     Print every unread record (raw JSONL). Exit 0 with no output when none.
#   fm-branch-outcome.sh mark-read --through <seq>
#     Advance the cursor (never backwards) after Pi delivers the records or
#     the host drain presents routine and captain rows and recovers Firstmate
#     handoffs through recover-handoffs before advancing past them.
#   fm-branch-outcome.sh unprocessed
#     Print read but unprocessed captain records as JSONL in ascending seq, up to 32 per call, each with "recordedAgo".
#     Summaries over 1024 characters are abbreviated within that bound and point to lookup --seqs <n> for the full outcome.
#     Exit 0 with no output when none.
#   fm-branch-outcome.sh mark-processed --through <seq>
#     Advance the processed marker after main acknowledged the captain rows
#     through <seq>; the target itself must be a currently unprocessed captain
#     row at or below the read cursor.
#   fm-branch-outcome.sh present
#     A supervision-host drain's presentation off Pi (bin/fm-wake-drain.sh
#     "BRANCH OUTCOMES", docs/supervision-host.md "Captain outcomes"): under
#     the lock, print every unread record and every unprocessed captain record
#     (JSONL, ascending seq, each with an added "unread" boolean, and each
#     captain record also with "recordedAgo"). It moves nothing: off Pi the
#     drain owns presentation and runs mark-read after the verdict-specific
#     delivery above. Firstmate rows reach MAIN only through queued checks,
#     without a second listing in BRANCH OUTCOMES. The drain is the only
#     reader that advances the cursor there. Prints nothing when nothing is
#     unread or unprocessed.
#     "recordedAgo" is how long before this read the row was appended, as
#     whole minutes under an hour, whole hours under two days, else whole days
#     (for example "0m", "5h", "6d"; a future epoch reads "0m"). It is the one
#     owner of that wording for both presenters, the drain's BRANCH OUTCOMES
#     section and the Pi branch's processing request, because a row main never
#     acknowledged can be presented again long after its situation settled.
#   fm-branch-outcome.sh processed-init [--held-lock]
#     Validate the read cursor and the processed marker without changing them,
#     then rebuild the bounded per-task outcome indexes. --held-lock is only
#     for a descendant of the process holding $STATE/.branch-outcomes.lock
#     (fm-wake-drain.sh may run its redirected presentation body in a subshell
#     on Bash 3.2); it skips the nested acquire so drain's bounded lock wait
#     remains the deadline.
#   fm-branch-outcome.sh list [--recent <n>]
#     Print the last n records (default 20), read or not.
#   fm-branch-outcome.sh lookup --seqs <n,...>
#     Print the requested records in sequence order only when every sequence
#     exists; validate the full store while holding its lock.
#   fm-branch-outcome.sh startup-replay
#     Session-start recovery: print the leading routine unread records under a
#     labeled header into the locked startup digest, skip rows whose `silent`
#     field is true, and mark those leading routine rows read. Stop before the
#     first non-routine row: captain rows need Pi's visible entry, and
#     firstmate rows need their durable MAIN handoff before marking read.
#     Prints nothing when nothing replayable is unread.
#     Run it only when the session holds the lock (fm-session-start.sh owns the
#     call site).
#   fm-branch-outcome.sh seed-tail
#     Under the lock, when the store has rows and the display tail copy is
#     absent, validate only the newest complete rows within the display-tail
#     row and byte budget and write the copy from them; otherwise read and
#     change nothing. fm-session-start.sh runs it at every locked session
#     start, on every harness and away posture, before the drain.
set -eu

SCRIPT_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"

STORE="$STATE/branch-outcomes.jsonl"
CURSOR="$STATE/.branch-outcomes-cursor"
NOTICE_CURSOR="$STATE/.branch-notices-cursor"
PROCESSED="$STATE/.branch-outcomes-processed"
RECOVERED="$STATE/.branch-handoffs-recovered"
LOCK="$STATE/.branch-outcomes.lock"
MAX_SAFE_SEQ=9007199254740991
OUTCOME_INDEX_VERSION=fm-branch-outcome-index-v1
OUTCOME_INDEX_MAX_BYTES=512
OUTCOME_INDEX_READY="$STATE/.branch-outcome-index-ready"
OUTCOME_TAIL="$STATE/.branch-outcomes-tail.jsonl"
OUTCOME_TAIL_ROWS=200
OUTCOME_TAIL_MAX_BYTES=1048576
# The "recordedAgo" field present and unprocessed add to captain rows (see the
# usage above).
# Callers pass --argjson now "$(date +%s)".
# shellcheck disable=SC2016  # jq program text: $now and $s are jq variables.
RECORDED_AGO_JQ='def recorded_ago: ([$now - .epoch, 0] | max) as $s
  | if $s < 3600 then "\($s / 60 | floor)m"
    elif $s < 172800 then "\($s / 3600 | floor)h"
    else "\($s / 86400 | floor)d" end;'

usage() {
  echo "usage: fm-branch-outcome.sh append --task <id> --verdict routine|firstmate|captain|notice --summary <text> [--wake <text>] [--silent true|false] | handoff --seq <seq> | recover-handoffs | notices | mark-notices --through <seq> | unread | mark-read --through <seq> | unprocessed | mark-processed --through <seq> | present | processed-init [--held-lock] | list [--recent <n>] | lookup --seqs <n,...> | startup-replay | seed-tail" >&2
  exit 2
}

bounded_uint() {
  local value=$1
  case "$value" in ''|*[!0-9]*|0[0-9]*) return 1 ;; esac
  [ "${#value}" -le "${#MAX_SAFE_SEQ}" ] || return 1
  [ "$value" -le "$MAX_SAFE_SEQ" ]
}

read_recovered() {
  local value=0
  if [ -e "$RECOVERED" ] || [ -L "$RECOVERED" ]; then
    [ -f "$RECOVERED" ] && [ ! -L "$RECOVERED" ] || return 1
    value=$(cat "$RECOVERED") || return 1
  fi
  bounded_uint "$value" || { echo "error: malformed Firstmate recovery checkpoint" >&2; return 1; }
  printf '%s\n' "$value"
}

json_escape() { # <text> -> escaped JSON string content on stdout
  printf '%s' "$1" | awk '
    BEGIN { ORS = "" }
    {
      if (NR > 1) print "\\n"
      line = $0
      gsub(/\\/, "\\\\", line)
      gsub(/"/, "\\\"", line)
      gsub(/\t/, "\\t", line)
      gsub(/\r/, "\\r", line)
      # Any remaining C0 control character would break the JSON line record.
      gsub(/[\001-\010\013\014\016-\037]/, "", line)
      print line
    }'
}

read_cursor() {
  local value
  [ -e "$CURSOR" ] || { printf '0\n'; return 0; }
  if ! value=$(cat "$CURSOR" 2>/dev/null); then
    echo "error: refusing operation because the outcome cursor is unreadable" >&2
    return 1
  fi
  case "$value" in
    ''|*[!0-9]*|0[0-9]*)
      echo "error: refusing operation because the outcome cursor is malformed" >&2
      return 1
      ;;
  esac
  if ! bounded_uint "$value"; then
    echo "error: refusing operation because the outcome cursor is out of range" >&2
    return 1
  fi
  printf '%s\n' "$value"
}

read_processed() {
  local value
  [ -e "$PROCESSED" ] || { printf '0\n'; return 0; }
  if ! value=$(cat "$PROCESSED" 2>/dev/null); then
    echo "error: refusing operation because the processed marker is unreadable" >&2
    return 1
  fi
  case "$value" in
    ''|*[!0-9]*|0[0-9]*)
      echo "error: refusing operation because the processed marker is malformed" >&2
      return 1
      ;;
  esac
  if ! bounded_uint "$value"; then
    echo "error: refusing operation because the processed marker is out of range" >&2
    return 1
  fi
  printf '%s\n' "$value"
}

last_seq() { # [<file> [<first expected seq, or null for a bounded suffix>]]
  local file=${1:-$STORE} start=${2:-1}
  [ -s "$file" ] || { printf '0\n'; return 0; }
  jq -Rse --argjson start "$start" '
    def valid:
      type == "object"
      and (
        keys == ["epoch", "seq", "summary", "task", "verdict", "wake"]
        or (keys == ["epoch", "seq", "silent", "summary", "task", "verdict", "wake"] and (.silent | type) == "boolean")
        or (
          keys == ["epoch", "seq", "silent", "statusEndpoint", "statusIdent", "summary", "task", "verdict", "wake"]
          and (.silent | type) == "boolean"
          and ((.statusEndpoint | type) == "number" and .statusEndpoint >= 0 and .statusEndpoint <= 9007199254740991 and .statusEndpoint == (.statusEndpoint | floor))
          and ((.statusIdent | type) == "string" and (.statusIdent | test("[\\t\\n]") | not))
        )
      )
      and ((.seq | type) == "number" and .seq >= 1 and .seq <= 9007199254740991 and .seq == (.seq | floor))
      and ((.epoch | type) == "number" and .epoch >= 0 and .epoch == (.epoch | floor))
      and ((.task | type) == "string" and (.wake | type) == "string")
      and ((.summary | type) == "string" and (.verdict | IN("routine", "firstmate", "captain", "notice")))
      and (.silent != true or .verdict == "routine");
    if endswith("\n") then split("\n")[:-1]
    else error("unterminated outcome store")
    end
    | map(fromjson)
    | . as $rows
    | if reduce range(0; length) as $i
        (true; . and ($rows[$i] | valid and .seq == ($i + ($start // $rows[0].seq))))
      then .[-1].seq
      else error("malformed or non-sequential outcome store")
      end
  ' "$file" 2>/dev/null
}

record_seq() { # <jsonl-line>
  [ -n "$1" ] || return 0
  printf '%s\n' "$1" | jq -er '.seq'
}

outcome_index_path() { # <task>
  case "$1" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  printf '%s/.%s.branch-outcome-index' "$STATE" "$1"
}

capture_status_position() { # <task>
  local f="$STATE/$1.status" size ident size_after ident_after
  CAPTURED_STATUS_ENDPOINT=0
  CAPTURED_STATUS_IDENT=-
  [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || return 0
  size=$(_fm_status_file_size "$f") || return 0
  size=${size//[[:space:]]/}
  ident=$(_fm_open_decisions_file_ident "$f") || return 0
  size_after=$(_fm_status_file_size "$f") || return 0
  size_after=${size_after//[[:space:]]/}
  ident_after=$(_fm_open_decisions_file_ident "$f") || return 0
  case "$size:$size_after" in *[!0-9:]*) return 0 ;; esac
  [ "$size" = "$size_after" ] && [ "$ident" = "$ident_after" ] || return 0
  case "$ident" in *$'\t'*|*$'\n'*|'') return 0 ;; esac
  CAPTURED_STATUS_ENDPOINT=$size
  CAPTURED_STATUS_IDENT=$ident
}

write_outcome_index() { # <task> <seq> [<endpoint> <identity>]
  local task=$1 seq=$2 endpoint=${3:-$CAPTURED_STATUS_ENDPOINT} ident=${4:-$CAPTURED_STATUS_IDENT} path tmp record
  path=$(outcome_index_path "$task") || return 1
  record=$(printf '%s\t%s\t%s\t%s\n' "$OUTCOME_INDEX_VERSION" "$seq" \
    "$endpoint" "$ident") || return 1
  [ "${#record}" -le "$OUTCOME_INDEX_MAX_BYTES" ] || return 1
  tmp=$(mktemp "$STATE/.branch-outcome-index.XXXXXX") || return 1
  chmod 0600 "$tmp" || { rm -f -- "$tmp"; return 1; }
  printf '%s\n' "$record" > "$tmp" || { rm -f -- "$tmp"; return 1; }
  mv -f -- "$tmp" "$path"
}

publish_outcome_index_ready() { # <seq>
  local tmp
  tmp=$(mktemp "$STATE/.branch-outcome-index-ready.XXXXXX") || return 1
  printf '%s\n' "$1" > "$tmp" || { rm -f -- "$tmp"; return 1; }
  mv -f -- "$tmp" "$OUTCOME_INDEX_READY"
}

rebuild_outcome_indexes() {
  local rows task seq epoch endpoint ident f mtime
  rm -f -- "$OUTCOME_INDEX_READY" || return 1
  [ -s "$STORE" ] || { publish_outcome_index_ready 0; return; }
  rows=$(jq -r -s '
    map(select(.task != "fleet"))
    | group_by(.task)
    | map(.[-1])[]
    | [.task, (.seq | tostring), (.epoch | tostring),
       ((.statusEndpoint // "") | tostring), (.statusIdent // "")]
    | @tsv
  ' "$STORE") || return 1
  while IFS=$(printf '\t') read -r task seq epoch endpoint ident; do
    [ -n "$task" ] || continue
    if [ -z "$endpoint" ] || [ -z "$ident" ]; then
      f="$STATE/$task.status"
      endpoint=0
      ident=-
      if [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ]; then
        mtime=$(_fm_status_file_mtime "$f") || mtime=
        case "$mtime" in ''|*[!0-9]*) ;;
          *)
            # Legacy rows have only whole-second epochs, so equal timestamps
            # cannot prove whether the status preceded the outcome. Leave that
            # span uncovered: migration may rarely duplicate an old handled
            # event, but it will not hide a plausibly later captain-facing one.
            if [ "$mtime" -lt "$epoch" ]; then
              capture_status_position "$task"
              endpoint=$CAPTURED_STATUS_ENDPOINT
              ident=$CAPTURED_STATUS_IDENT
            fi
            ;;
        esac
      fi
    fi
    write_outcome_index "$task" "$seq" "$endpoint" "$ident" || return 1
  done <<EOF
$rows
EOF
  publish_outcome_index_ready "$(last_seq)"
}

write_outcome_tail() { # [<bounded input file>] (append uses the store)
  local tmp input=${1:-$STORE}
  tmp=$(mktemp "$STATE/.branch-outcomes-tail.XXXXXX") || return 1
  if ! { tail -n "$OUTCOME_TAIL_ROWS" "$input" | LC_ALL=C awk -v budget="$OUTCOME_TAIL_MAX_BYTES" '
        { row[NR] = $0 }
        END {
          first = NR + 1
          while (first > 1 && total + length(row[first - 1]) + 1 <= budget) {
            first--
            total += length(row[first]) + 1
          }
          for (i = first; i <= NR; i++) print row[i]
        }' > "$tmp" && mv -f -- "$tmp" "$OUTCOME_TAIL"; }; then
    rm -f -- "$tmp"
    return 1
  fi
}

print_unread() {
  local cursor last
  cursor=$(read_cursor)
  if ! last=$(last_seq); then
    echo "error: refusing read because the outcome store is malformed or non-sequential" >&2
    return 1
  fi
  if [ "$cursor" -gt "$last" ]; then
    echo "error: refusing read because the outcome cursor is ahead of the store" >&2
    return 1
  fi
  [ -s "$STORE" ] || return 0
  jq -c --argjson cursor "$cursor" 'select(.seq > $cursor)' "$STORE"
}

advance_cursor() { # <seq>
  local through=$1 cursor processed tmp
  cursor=$(read_cursor) || return 1
  processed=$(read_processed) || return 1
  if [ "$processed" -gt "$cursor" ]; then
    echo "error: refusing cursor advancement because the processed marker is ahead of the read cursor" >&2
    return 1
  fi
  [ "$through" -gt "$cursor" ] || return 0
  tmp=$(mktemp "$STATE/.branch-outcomes-cursor.XXXXXX")
  printf '%s\n' "$through" > "$tmp"
  mv -f -- "$tmp" "$CURSOR"
}

write_processed() { # <seq>
  local through=$1 tmp
  tmp=$(mktemp "$STATE/.branch-outcomes-processed.XXXXXX")
  printf '%s\n' "$through" > "$tmp"
  mv -f -- "$tmp" "$PROCESSED"
}

# Captain rows above the processed marker and at or below the read cursor.
print_unprocessed() {
  local cursor processed last
  cursor=$(read_cursor) || return 1
  processed=$(read_processed) || return 1
  if ! last=$(last_seq); then
    echo "error: refusing read because the outcome store is malformed or non-sequential" >&2
    return 1
  fi
  if [ "$cursor" -gt "$last" ]; then
    echo "error: refusing read because the outcome cursor is ahead of the store" >&2
    return 1
  fi
  if [ "$processed" -gt "$cursor" ]; then
    echo "error: refusing read because the processed marker is ahead of the read cursor" >&2
    return 1
  fi
  [ -s "$STORE" ] || return 0
  jq -cn --argjson processed "$processed" --argjson cursor "$cursor" --argjson now "$(date +%s)" \
    "$RECORDED_AGO_JQ"'(reduce inputs as $row ([];
        if length < 32 and $row.verdict == "captain" and $row.seq > $processed and $row.seq <= $cursor
        then . + [$row] else . end))[]
      | ("… [summary abbreviated; read the full outcome with bin/fm-branch-outcome.sh lookup --seqs \(.seq)]") as $note
      | .summary |= (if length > 1024 then .[:(1024 - ($note | length))] + $note else . end)
      | . + {recordedAgo: recorded_ago}' "$STORE"
}

# Assumes $LOCK is already held. Callers that do not already hold it use the
# processed-init command, which acquires and releases around this body.
processed_init_locked() {
  local store_last cursor_seq processed_seq
  if ! store_last=$(last_seq); then
    echo "error: refusing processed initialization because the outcome store is malformed or non-sequential" >&2
    return 1
  fi
  if ! cursor_seq=$(read_cursor); then
    return 1
  fi
  if [ "$cursor_seq" -gt "$store_last" ]; then
    echo "error: refusing processed initialization because the outcome cursor is ahead of the store" >&2
    return 1
  fi
  if ! processed_seq=$(read_processed); then
    return 1
  fi
  if [ "$processed_seq" -gt "$cursor_seq" ]; then
    echo "error: refusing processed initialization because the processed marker is ahead of the read cursor" >&2
    return 1
  fi
  if ! rebuild_outcome_indexes; then
    echo "error: outcome index migration could not be completed safely" >&2
    return 1
  fi
}

held_lock_owned_by_ancestor() {
  local owner owner_pid pid parent depth=0
  case "$PPID" in ''|*[!0-9]*|0|1) return 1 ;; esac
  if [ -L "$LOCK" ]; then
    owner=$(fm_lock_link_owner "$LOCK" 2>/dev/null) || return 1
    fm_lock_points_to_owner "$LOCK" "$owner" || return 1
  elif [ -d "$LOCK" ]; then
    owner=$LOCK
  else
    return 1
  fi
  owner_pid=$(cat "$owner/pid" 2>/dev/null) || return 1
  fm_pid_alive "$owner_pid" || return 1

  # Bash 3.2 keeps $$ unchanged in a redirected subshell while that subshell's
  # real pid becomes this script's parent. Walk the bounded live ancestry so
  # that legitimate drain shape is accepted without trusting an arbitrary
  # caller merely because it can name or observe the lock owner.
  pid=$PPID
  while [ "$depth" -lt 64 ]; do
    [ "$pid" = "$owner_pid" ] && return 0
    parent=$(ps -o ppid= -p "$pid" 2>/dev/null) || return 1
    parent=${parent//[[:space:]]/}
    case "$parent" in ''|*[!0-9]*|0|1) return 1 ;; esac
    [ "$parent" != "$pid" ] || return 1
    pid=$parent
    depth=$((depth + 1))
  done
  return 1
}

CMD=${1:-}
shift 2>/dev/null || true

case "$CMD" in
  append)
    TASK=''
    VERDICT=''
    SUMMARY=''
    WAKE=''
    SILENT=false
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --task) TASK=${2:-}; shift 2 || usage ;;
        --verdict) VERDICT=${2:-}; shift 2 || usage ;;
        --summary) SUMMARY=${2:-}; shift 2 || usage ;;
        --wake) WAKE=${2:-}; shift 2 || usage ;;
        --silent) SILENT=${2:-}; shift 2 || usage ;;
        *) usage ;;
      esac
    done
    [ -n "$TASK" ] || usage
    outcome_index_path "$TASK" >/dev/null || usage
    [ -n "$SUMMARY" ] || usage
    case "$VERDICT" in routine|firstmate|captain|notice) ;; *) usage ;; esac
    if [ "$VERDICT" = notice ]; then
      [ -e "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/pr-follow" ] && [ -n "$WAKE" ] || usage
    fi
    case "$SILENT" in true|false) ;; *) usage ;; esac
    if [ "$SILENT" = true ] && [ "$VERDICT" != routine ]; then
      echo "error: silent outcomes must have the routine verdict" >&2
      exit 2
    fi
    fm_lock_acquire_wait "$LOCK"
    if ! LAST_SEQ=$(last_seq); then
      fm_lock_release "$LOCK"
      echo "error: refusing append because the outcome store is malformed or non-sequential" >&2
      exit 1
    fi
    if ! CURSOR_SEQ=$(read_cursor) || [ "$CURSOR_SEQ" -gt "$LAST_SEQ" ]; then
      fm_lock_release "$LOCK"
      echo "error: refusing append because the outcome cursor is invalid or ahead of the store" >&2
      exit 1
    fi
    if [ "$VERDICT" = notice ] && [ -s "$STORE" ]; then
      EXISTING=$(jq -cs --arg wake "$WAKE" '[.[] | select(.verdict == "notice" and .wake == $wake)] | first // empty' "$STORE")
      if [ -n "$EXISTING" ]; then
        if ! printf '%s' "$EXISTING" | jq -e --arg task "$TASK" --arg summary "$SUMMARY" '.task == $task and .summary == $summary' >/dev/null; then
          fm_lock_release "$LOCK"
          echo 'error: conflicting notice for an existing event key' >&2
          exit 1
        fi
        write_outcome_tail || { fm_lock_release "$LOCK"; exit 1; }
        fm_lock_release "$LOCK"
        printf '%s' "$EXISTING" | jq -r '.seq'
        exit 0
      fi
    fi
    SEQ=$(( LAST_SEQ + 1 ))
    capture_status_position "$TASK"
    rm -f -- "$OUTCOME_INDEX_READY" || { fm_lock_release "$LOCK"; exit 1; }
    printf '{"seq":%s,"epoch":%s,"task":"%s","wake":"%s","verdict":"%s","summary":"%s","silent":%s,"statusEndpoint":%s,"statusIdent":"%s"}\n' \
      "$SEQ" "$(date +%s)" "$(json_escape "$TASK")" "$(json_escape "$WAKE")" \
      "$VERDICT" "$(json_escape "$SUMMARY")" "$SILENT" "$CAPTURED_STATUS_ENDPOINT" \
      "$(json_escape "$CAPTURED_STATUS_IDENT")" >> "$STORE"
    write_outcome_tail || echo "warning: outcome $SEQ was stored but its display tail copy could not be refreshed" >&2
    # A task with neither a live meta nor a status log is retired: the branch
    # reports the teardown it just performed, and writing the index here would
    # recreate the footprint teardown removed. The outcome itself is still
    # stored and delivered; only the reader-less cache is skipped.
    if { [ -e "$STATE/$TASK.meta" ] || [ -e "$STATE/$TASK.status" ]; } \
        && ! write_outcome_index "$TASK" "$SEQ"; then
      fm_lock_release "$LOCK"
      echo "error: outcome was stored but its bounded task index could not be updated" >&2
      exit 1
    fi
    if ! publish_outcome_index_ready "$SEQ"; then
      fm_lock_release "$LOCK"
      echo "error: outcome was stored but its bounded task index could not be updated" >&2
      exit 1
    fi
    fm_lock_release "$LOCK"
    printf '%s\n' "$SEQ"
    ;;
  handoff)
    [ "$#" -eq 2 ] && [ "$1" = --seq ] || usage
    bounded_uint "$2" && [ "$2" -gt 0 ] || usage
    ROW=$("$SCRIPT_DIR/fm-branch-outcome.sh" lookup --seqs "$2") || exit 1
    [ "$(printf '%s\n' "$ROW" | jq -r .verdict)" = firstmate ] || {
      echo "error: only a firstmate outcome may be handed to MAIN" >&2
      exit 2
    }
    NOTE=$(printf '%s\n' "$ROW" | jq -r '"firstmate-outcome: seq \(.seq) for \(.task): \(.summary | gsub("[\\t\\n\\r]"; " "))"') || exit 1
    fm_wake_append check "firstmate-outcome:$2" \
      "check: $NOTE; MAIN owns this decision: check current state and decide within standing authority this turn, or escalate only an act reserved for the captain. Acknowledge this wake after handling it; do not defer a Firstmate-owned OPEN DECISIONS entry to the return brief."
    ;;
  recover-handoffs)
    [ "$#" -eq 0 ] || usage
    fm_lock_acquire_wait "$LOCK"
    RECOVERED_SEQ=$(read_recovered) || { fm_lock_release "$LOCK"; exit 1; }
    LAST_SEQ=$(last_seq) || { fm_lock_release "$LOCK"; exit 1; }
    [ "$RECOVERED_SEQ" -le "$LAST_SEQ" ] || {
      fm_lock_release "$LOCK"
      echo "error: Firstmate recovery checkpoint is ahead of the store" >&2
      exit 1
    }
    fm_lock_release "$LOCK"
    ROWS=$("$SCRIPT_DIR/fm-branch-outcome.sh" unread) || exit 1
    SEQS=$(printf '%s\n' "$ROWS" | jq -r --argjson recovered "$RECOVERED_SEQ" \
      'select(.verdict == "firstmate" and .seq > $recovered) | .seq') || exit 1
    while IFS= read -r SEQ; do
      [ -n "$SEQ" ] || continue
      "$SCRIPT_DIR/fm-branch-outcome.sh" handoff --seq "$SEQ" || exit 1
      fm_lock_acquire_wait "$LOCK"
      RECOVERED_SEQ=$(read_recovered) || { fm_lock_release "$LOCK"; exit 1; }
      if [ "$SEQ" -gt "$RECOVERED_SEQ" ]; then
        TMP=$(mktemp "$STATE/.branch-handoffs-recovered.XXXXXX")
        printf '%s\n' "$SEQ" > "$TMP"
        mv -f -- "$TMP" "$RECOVERED"
      fi
      fm_lock_release "$LOCK"
    done <<SEQUENCES
$SEQS
SEQUENCES
    ;;
  notices|mark-notices)
    fm_lock_acquire_wait "$LOCK"
    CURSOR=$NOTICE_CURSOR
    LAST_SEQ=$(last_seq) || { fm_lock_release "$LOCK"; exit 1; }
    CURSOR_SEQ=$(read_cursor) || { fm_lock_release "$LOCK"; exit 1; }
    [ "$CURSOR_SEQ" -le "$LAST_SEQ" ] || { fm_lock_release "$LOCK"; exit 1; }
    if [ "$CMD" = notices ]; then
      [ "$#" -eq 0 ] || usage
      [ ! -s "$STORE" ] || jq -c --argjson cursor "$CURSOR_SEQ" 'select(.verdict == "notice" and .seq > $cursor)' "$STORE"
    else
      if [ "$#" -ne 2 ] || [ "$1" != --through ] || ! bounded_uint "$2"; then usage; fi
      THROUGH=$2
      if [ "$THROUGH" -gt "$CURSOR_SEQ" ]; then
        if [ "$THROUGH" -gt "$LAST_SEQ" ] || ! jq -e --argjson seq "$THROUGH" -s 'any(.[]; .seq == $seq and .verdict == "notice")' "$STORE" >/dev/null; then
          fm_lock_release "$LOCK"
          exit 1
        fi
        TMP=$(mktemp "$STATE/.branch-notices-cursor.XXXXXX")
        printf '%s\n' "$THROUGH" > "$TMP"
        mv -f -- "$TMP" "$NOTICE_CURSOR"
      fi
    fi
    fm_lock_release "$LOCK"
    ;;
  unread)
    [ "$#" -eq 0 ] || usage
    fm_lock_acquire_wait "$LOCK"
    print_unread
    fm_lock_release "$LOCK"
    ;;
  mark-read)
    [ "${1:-}" = --through ] || usage
    THROUGH=${2:-}
    bounded_uint "$THROUGH" || usage
    [ "$#" -eq 2 ] || usage
    fm_lock_acquire_wait "$LOCK"
    if ! LAST_SEQ=$(last_seq); then
      fm_lock_release "$LOCK"
      echo "error: refusing cursor advancement because the outcome store is malformed or non-sequential" >&2
      exit 1
    fi
    if ! CURSOR_SEQ=$(read_cursor); then
      fm_lock_release "$LOCK"
      exit 1
    fi
    if [ "$CURSOR_SEQ" -gt "$LAST_SEQ" ]; then
      fm_lock_release "$LOCK"
      echo "error: refusing cursor advancement because the outcome cursor is ahead of the store" >&2
      exit 1
    fi
    if [ "$THROUGH" -gt "$LAST_SEQ" ]; then
      fm_lock_release "$LOCK"
      echo "error: refusing cursor advancement beyond a valid stored outcome" >&2
      exit 1
    fi
    if ! advance_cursor "$THROUGH"; then
      fm_lock_release "$LOCK"
      exit 1
    fi
    fm_lock_release "$LOCK"
    ;;
  present)
    [ "$#" -eq 0 ] || usage
    fm_lock_acquire_wait "$LOCK"
    if ! LAST_SEQ=$(last_seq); then
      fm_lock_release "$LOCK"
      echo "error: refusing presentation because the outcome store is malformed or non-sequential" >&2
      exit 1
    fi
    if ! CURSOR_SEQ=$(read_cursor) || ! PROCESSED_SEQ=$(read_processed); then
      fm_lock_release "$LOCK"
      exit 1
    fi
    if [ "$CURSOR_SEQ" -gt "$LAST_SEQ" ] || [ "$PROCESSED_SEQ" -gt "$CURSOR_SEQ" ]; then
      fm_lock_release "$LOCK"
      echo "error: refusing presentation because the outcome cursor or processed marker is out of order" >&2
      exit 1
    fi
    if [ -s "$STORE" ] && ! jq -c --argjson cursor "$CURSOR_SEQ" --argjson processed "$PROCESSED_SEQ" \
        --argjson now "$(date +%s)" "$RECORDED_AGO_JQ"'
        select(.verdict != "notice" and (.seq > $cursor or (.verdict == "captain" and .seq > $processed)))
        | . + {unread: (.seq > $cursor)}
        | if .verdict == "captain" then . + {recordedAgo: recorded_ago} else . end' "$STORE"; then
      fm_lock_release "$LOCK"
      exit 1
    fi
    fm_lock_release "$LOCK"
    ;;
  unprocessed)
    [ "$#" -eq 0 ] || usage
    fm_lock_acquire_wait "$LOCK"
    print_unprocessed
    STATUS=$?
    fm_lock_release "$LOCK"
    exit "$STATUS"
    ;;
  mark-processed)
    [ "${1:-}" = --through ] || usage
    THROUGH=${2:-}
    bounded_uint "$THROUGH" || usage
    [ "$#" -eq 2 ] || usage
    fm_lock_acquire_wait "$LOCK"
    if ! CURSOR_SEQ=$(read_cursor) || ! PROCESSED_SEQ=$(read_processed); then
      fm_lock_release "$LOCK"
      exit 1
    fi
    if ! LAST_SEQ=$(last_seq); then
      fm_lock_release "$LOCK"
      echo "error: refusing processed advancement because the outcome store is malformed or non-sequential" >&2
      exit 1
    fi
    if [ "$CURSOR_SEQ" -gt "$LAST_SEQ" ]; then
      fm_lock_release "$LOCK"
      echo "error: refusing processed advancement because the outcome cursor is ahead of the store" >&2
      exit 1
    fi
    if [ "$PROCESSED_SEQ" -gt "$CURSOR_SEQ" ]; then
      fm_lock_release "$LOCK"
      echo "error: refusing processed advancement because the processed marker is ahead of the read cursor" >&2
      exit 1
    fi
    if [ "$THROUGH" -gt "$CURSOR_SEQ" ]; then
      fm_lock_release "$LOCK"
      echo "error: refusing processed advancement beyond the read cursor ($CURSOR_SEQ)" >&2
      exit 1
    fi
    if [ "$THROUGH" -le "$PROCESSED_SEQ" ]; then
      fm_lock_release "$LOCK"
      echo "error: refusing processed advancement because seq $THROUGH is already processed" >&2
      exit 1
    fi
    VERDICT=$(jq -r --argjson through "$THROUGH" 'select(.seq == $through) | .verdict' "$STORE")
    if [ "$VERDICT" != captain ]; then
      fm_lock_release "$LOCK"
      echo "error: refusing processed advancement because seq $THROUGH is not an unprocessed captain outcome" >&2
      exit 1
    fi
    write_processed "$THROUGH"
    fm_lock_release "$LOCK"
    ;;
  processed-init)
    HELD_LOCK=0
    if [ "${1:-}" = --held-lock ]; then
      HELD_LOCK=1
      shift
    fi
    [ "$#" -eq 0 ] || usage
    if [ "$HELD_LOCK" -eq 0 ]; then
      fm_lock_acquire_wait "$LOCK"
    elif ! held_lock_owned_by_ancestor; then
      echo "error: --held-lock requires an ancestor process to own the outcome lock" >&2
      exit 1
    fi
    if ! processed_init_locked; then
      if [ "$HELD_LOCK" -eq 0 ]; then
        fm_lock_release "$LOCK"
      fi
      exit 1
    fi
    if [ "$HELD_LOCK" -eq 0 ]; then
      fm_lock_release "$LOCK"
    fi
    ;;
  list)
    RECENT=20
    if [ "${1:-}" = --recent ]; then
      RECENT=${2:-}
      case "$RECENT" in ''|*[!0-9]*|0) usage ;; esac
      shift 2 || usage
    fi
    [ "$#" -eq 0 ] || usage
    fm_lock_acquire_wait "$LOCK"
    if ! last_seq >/dev/null; then
      fm_lock_release "$LOCK"
      echo "error: refusing read because the outcome store is malformed or non-sequential" >&2
      exit 1
    fi
    if [ -s "$STORE" ]; then
      tail -n "$RECENT" "$STORE"
    fi
    fm_lock_release "$LOCK"
    ;;
  lookup)
    [ "$#" -eq 2 ] && [ "$1" = --seqs ] || usage
    SEQS=$2
    case "$SEQS" in ''|,*|*,|*,,*) usage ;; esac
    IFS=, read -r -a REQUESTED <<< "$SEQS"
    [ "${#REQUESTED[@]}" -gt 0 ] || usage
    WANT='['
    SEP=
    for SEQ in "${REQUESTED[@]}"; do
      bounded_uint "$SEQ" || usage
      WANT="${WANT}${SEP}${SEQ}"
      SEP=,
    done
    WANT="${WANT}]"
    printf '%s\n' "$WANT" | jq -e 'length == (unique | length)' >/dev/null || usage
    fm_lock_acquire_wait "$LOCK"
    if ! last_seq >/dev/null; then
      fm_lock_release "$LOCK"
      echo "error: refusing lookup because the outcome store is malformed or non-sequential" >&2
      exit 1
    fi
    if ! jq -cs --argjson wanted "$WANT" '
      . as $rows
      | [ $wanted[] as $seq | $rows[] | select(.seq == $seq) ]
      | if length == ($wanted | length) then .[] else error("requested outcome sequence is missing") end
    ' "$STORE" 2>/dev/null; then
      fm_lock_release "$LOCK"
      echo "error: refusing lookup because one or more requested outcome sequences are missing" >&2
      exit 1
    fi
    fm_lock_release "$LOCK"
    ;;
  startup-replay)
    [ "$#" -eq 0 ] || usage
    fm_lock_acquire_wait "$LOCK"
    UNREAD=$(print_unread)
    if [ -n "$UNREAD" ]; then
      REPLAYABLE=$(printf '%s\n' "$UNREAD" | jq -sc '
        [ .[].verdict != "routine" ] as $actionable
        | ($actionable | index(true)) as $stop
        | .[0:($stop // length)][]
      ')
      VISIBLE=$(printf '%s\n' "$REPLAYABLE" | jq -c 'select(.silent != true)')
      if [ -n "$VISIBLE" ]; then
        printf 'BRANCH OUTCOMES (handled by the supervision branch, not yet seen by this session):\n'
        printf '%s\n' "$VISIBLE"
      fi
      LAST=$(record_seq "$(printf '%s\n' "$REPLAYABLE" | tail -n 1)")
      if [ -n "$LAST" ] && ! advance_cursor "$LAST"; then
        fm_lock_release "$LOCK"
        exit 1
      fi
    fi
    fm_lock_release "$LOCK"
    ;;
  seed-tail)
    [ "$#" -eq 0 ] || usage
    fm_lock_acquire_wait "$LOCK"
    if [ -e "$OUTCOME_TAIL" ] || [ ! -s "$STORE" ]; then
      fm_lock_release "$LOCK"
      exit 0
    fi
    WINDOW=$(mktemp "$STATE/.branch-outcomes-window.XXXXXX") || { fm_lock_release "$LOCK"; exit 1; }
    # One extra byte distinguishes a complete first row from a partial one.
    # Discard the first line when the store exceeds this window: it may be
    # partial (or empty when the boundary falls exactly on a newline).
    START=1
    STORE_SIZE=$(_fm_status_file_size "$STORE") || { rm -f -- "$WINDOW"; fm_lock_release "$LOCK"; exit 1; }
    if [ "$STORE_SIZE" -gt "$((OUTCOME_TAIL_MAX_BYTES + 1))" ]; then
      START=null
      tail -c "$((OUTCOME_TAIL_MAX_BYTES + 1))" "$STORE" | awk 'NR > 1' | tail -n "$OUTCOME_TAIL_ROWS" > "$WINDOW"
    else
      tail -n "$OUTCOME_TAIL_ROWS" "$STORE" > "$WINDOW"
      # Even a short store can have more rows than the display limit.
      [ "$(wc -l < "$STORE")" -le "$OUTCOME_TAIL_ROWS" ] || START=null
    fi
    if ! last_seq "$WINDOW" "$START" >/dev/null; then
      rm -f -- "$WINDOW"
      fm_lock_release "$LOCK"
      echo "error: refusing to seed the display tail copy because the outcome store is malformed or non-sequential" >&2
      exit 1
    fi
    if ! write_outcome_tail "$WINDOW"; then
      rm -f -- "$WINDOW"
      fm_lock_release "$LOCK"
      echo "error: the display tail copy could not be seeded from the outcome store" >&2
      exit 1
    fi
    rm -f -- "$WINDOW"
    fm_lock_release "$LOCK"
    ;;
  *) usage ;;
esac
