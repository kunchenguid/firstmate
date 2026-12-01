#!/usr/bin/env bash
# fm-bearings-board.sh - build and arm the /bearings lavish fleet board.
#
# The board is the captain-facing interactive surface of /bearings lavish: the
# shipped template (.agents/skills/bearings/assets/board-template.html) plus one
# injected fm-bearings-board.v1 JSON payload. This script owns the mechanics so
# the invoking agent's per-run work stays "compose the JSON, run build" - the
# agent never authors board UI at invocation time.
#
# Usage:
#   fm-bearings-board.sh build <data.json>
#   fm-bearings-board.sh render <data.json> <output.html>
#   fm-bearings-board.sh refresh
#   fm-bearings-board.sh path
#
# build      Validate the payload, drop the Captain's Call cards whose subject
#            already landed, give every surviving decision card the standard
#            reconcile choice, and inject the result into a fresh copy of the
#            shipped template at the stable board path. Establish the Lavish
#            session on that board and PROVE it is live BEFORE binding and
#            arming its answer source, so a registered poll can never race a
#            session that does not exist or attach to one that has ended.
#            Bind to the keyed-answer intake (bin/fm-captain-hold.sh) ALWAYS
#            precedes arm, so the board can never produce an answer that has
#            nowhere to go (captain-hold-lifecycle's ordering rule, enforced
#            here rather than left to agent memory). Output starts with
#            `board: <path>`, then includes lavish-axi's session output and
#            the remaining status:
#              session: live | reopened
#              served: <path>
#              bound: <source-id>
#              armed: <source-id>            (first registration)
#              already-armed: <source-id>    (registration already present)
#              listening: <owner>            (only when a replacement was needed)
#            Every dropped card is named on stderr as a `dropped-landed-card:`
#            line, so a rebuild states what it removed instead of quietly
#            shrinking Captain's Call.
# path       Print the stable board path for this home.
#
# A LIVE SESSION IS PROVED, NEVER ASSUMED. `lavish-axi <file>` exits 0 even
# when it refuses to reopen a session the captain ended from the browser,
# reporting `status: user-ended` with the same session id, so exit status alone
# cannot tell a live board from a dead one. build requires the server's fresh
# session listing to show the canonical board open and refuses rather than
# arming an ended session. After a reopen it retires the pre-reopen source
# generation through the guarded adapter path, arms a fresh registration, and
# accepts only the replacement listener as live. A registered board with no
# live owner also gets a replacement before build returns, because
# `already-armed` is not the same fact as `listening`.
#
# CAPTAIN'S CALL HYGIENE. A decision card is dropped when its work item, PR, or
# structured artifact/version subject appears among the payload's own landed
# rows, or when `bin/fm-captain-hold.sh open` reports the task is no longer an
# open captain call. A newer published version also supersedes a version card.
# A task whose state cannot be established is kept, because a call wrongly
# hidden is worse than a card wrongly shown. Cleanup is therefore a normal
# rebuild effect rather than a committed migration or direct state mutation.
#
# THE RECONCILE CHOICE. Every decision card carries the standard `reconcile`
# option, injected here (and on every in-flight decision call that has
# recorded choices) so the guarantee does not depend on the composer's
# memory, and the payload validator reserves that value across every card type.
# The validator's reservation scope must equal the adapter's reconcile
# classification scope, which is all card types because the captured payload
# carries no card type. Its meaning, and the reason it can never reach the
# keyed-answer intake as a blind close, are owned by
# docs/captain-hold-lifecycle.md.
#
# Validation is fail-closed: the payload must be valid JSON with
# schema=fm-bearings-board.v1 and every renderer-consumed field must satisfy
# the fm-bearings-board.v1 types and item invariants below. Every fleet row and
# Captain's Call item explicitly carries `repo`; the composer fills it from the
# snapshot and task records wherever known, and uses null or an empty string
# only as the deliberate genuinely-no-repo marker. In that exceptional case
# the template may display the routing id. Anything else refuses before the
# existing board is touched.
#
# Every Underway row likewise carries a non-empty `name`: the durable task name
# when known, otherwise its durable identifier.
# A Charted Next row MAY carry `filed`, the durable filed date (YYYY-MM-DD, or
# that date with a UTC timestamp) the template orders the section by, newest
# first; a row with no comparable date keeps its payload order after every dated
# row. Anything else in that field refuses rather than sorting on garbage.
# A Charted Next row's `title` and `reason` are the full, untruncated text -
# the composer fills them from the snapshot's `--fields gate-text` columns -
# and the template wraps them rather than clipping either one.
#
# The board path is stable - $FM_HOME/.lavish/bearings-board.html - so a
# re-invocation rebuilds the same file in place, which keeps the same Lavish
# session URL and the same canonical process-event source id. Injection escapes
# every `<` in the compact JSON as the \u003c string escape, so a payload string
# containing "</script>" can never terminate the data block early.
#
# IN-FLIGHT VIEW. build/render add an `inflight` object generated by
# fm-bearings-snapshot.sh --inflight unless the caller supplies that captured
# projection; when present it fills every board section, so no part of the
# page goes stale between composed builds. `today` is the home's local date.
# workers[] (Underway) carries recorded activity, model, PR, return time and
# last answered time; landed[] (Recently Landed) is the backlog's kept Done
# rows, newest first; charted[] (Charted Next) is queued work that can start,
# in the composed Charted Next row shape. calls[] holds single-PR merge choices
# and live captain holds whose recorded question carries two or more choices,
# also listed in needs_you[]; a live hold with fewer choices is a recheck in
# rechecks[], never a card. items[] supplies the dated returns, blocked[] the
# work waiting on unfinished work, and parked[] the undated deferrals.
# MERGE ACCESS. A generated merge card uses repository permission for the
# PR. Before offering one for a github.com PR, the generated view looks up the
# authenticated user's permission on the PR's base repository in one batched five-second
# query, cached for a day in $FM_HOME/.lavish/bearings-merge-access.json
# (render reads but never writes it). READ, TRIAGE or NONE turns the card into
# an Underway row waiting on the repository owner, and the template withholds a
# composed merge card for that task; WRITE, MAINTAIN or ADMIN, an unreadable
# permission, or another host keeps the card.
# Fresh composed Captain's Call cards and Charted Next warning rows join the
# generated ones for 24 hours after the composed build.
# Event timestamps are UTC seconds or null when unrecorded. A worker row with
# an unverified current state labels its last declaration as historical.
#
# render writes only the requested HTML artifact (no session, binding, listener,
# or home changes), for read-only proof against a live home. build keeps its
# existing serve/bind/arm behavior. Both use the same renderer and validation.
# refresh regenerates only the in-flight projection in the existing board;
# composed digest sections retain their original generation time. It never
# opens/reopens a session, binds answers, or launches a browser. Lavish's stock
# file watching updates the same page/URL. A per-board lock serializes
# build/render/refresh.
#
# FM_BEARINGS_BOARD_TEMPLATE overrides the shipped template path (tests only).
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"

# shellcheck source=bin/fm-wake-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-timeout-lib.sh"

TEMPLATE="${FM_BEARINGS_BOARD_TEMPLATE:-$SCRIPT_DIR/../.agents/skills/bearings/assets/board-template.html}"
PLACEHOLDER='__FM_BEARINGS_BOARD_DATA__'
BOARD_SCHEMA=fm-bearings-board.v1

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

fail() {
  printf 'fm-bearings-board: %s\n' "$*" >&2
  exit 1
}

board_path() { printf '%s/.lavish/bearings-board.html\n' "$FM_HOME"; }

validate_payload() {  # <data.json>
  jq -e --arg schema "$BOARD_SCHEMA" '
    def nonempty_string: type == "string" and length > 0;
    def slug($max): type == "string" and test("^[A-Za-z0-9._-]{1," + ($max | tostring) + "}$");
    def repo_marker: has("repo") and (.repo == null or (.repo | type == "string"));
    def name_marker: has("name") and (.name | nonempty_string);
    def valid_filed:
      . as $filed
      | type == "string"
      and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}(T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)?$")
      and (if test("T")
        then try ((fromdateiso8601 | strftime("%Y-%m-%dT%H:%M:%SZ")) == $filed) catch false
        else try (((. + "T00:00:00Z") | fromdateiso8601 | strftime("%Y-%m-%d")) == $filed) catch false
        end);
    def optional_filed:
      (has("filed") | not) or (.filed == null) or (.filed | valid_filed);
    def optional_string($name): (has($name) | not) or (.[$name] | type == "string");
    def optional_https_url($name):
      (has($name) | not)
      or (.[$name]
        | type == "string"
          and test("^https://[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?(?::[0-9]{1,5})?(?:[/?#][^[:space:]]*)?$"));
    def version: type == "string" and test("^(0|[1-9][0-9]{0,8})\\.(0|[1-9][0-9]{0,8})\\.(0|[1-9][0-9]{0,8})$");
    def optional_subject:
      (has("subject") | not)
      or (.subject
        | type == "object"
          and (keys | sort) == ["artifact", "version"]
          and (.artifact | slug(128))
          and (.version | version));
    def call_item:
      type == "object"
      and (.key | slug(128))
      and (.type == "decision" or .type == "merge" or .type == "credential")
      and repo_marker
      and (.title | nonempty_string)
      and (.options | type == "array")
      and ((.options | length) > 0 or .allow_freeform == true)
      and ([.options[]
        | type == "object"
          and (.value | slug(128))
          and (.label | nonempty_string)
          and optional_string("hint")] | all)
      and (optional_string("about"))
      and (optional_string("decide"))
      and (optional_string("detail"))
      and (optional_https_url("pr_url"))
      and optional_subject
      and (if has("subject") then .type == "decision" else true end)
      and (optional_string("freeform_hint"))
      and ((has("close") | not) or (.close == "done" or .close == "release"))
      and ((has("allow_freeform") | not) or (.allow_freeform | type == "boolean"))
      and ((has("recommend_value") | not)
        or ((.recommend_value | slug(128))
          and (.recommend_value as $recommend
            | ([.options[].value] | index($recommend) != null))))
      and ([.options[].value] | index("reconcile") == null)
      and (if .type == "merge" then (.risk | nonempty_string) else true end);
    def underway_item:
      type == "object" and repo_marker and name_marker and (.id | nonempty_string)
      and (.state | nonempty_string) and (.doing | nonempty_string) and (.kind | nonempty_string);
    def landed_item:
      type == "object" and repo_marker and (.id | nonempty_string)
      and (.what | nonempty_string) and (.owner | nonempty_string)
      and optional_https_url("pr_url")
      and optional_subject;
    def charted_item:
      type == "object" and repo_marker and (.id | slug(128))
      and (.title | nonempty_string) and (.reason | type == "string")
      and (.dispatchable | type == "boolean")
      and ((has("kind") | not) or (.kind == "queued" or .kind == "warning"))
      and optional_filed
      and (if .kind == "warning" then .dispatchable == false else true end);
    def nullable_date: . == null or valid_filed;
    def flight_item:
      type == "object" and (.id | nonempty_string) and (.title | nonempty_string) and repo_marker
      and (.state as $s | ["working","dependent","dated","waiting","finished","unknown"] | index($s) != null)
      and (.deps | type == "array") and ([.deps[] | nonempty_string] | all)
      and (.until | nullable_date) and (.detail | type == "string")
      and ((has("since_precision") | not) or .since_precision == "day" or .since_precision == "second")
      and (.since == null or (.since | type == "number" and . >= 0 and floor == .));
    def optional_epoch: . == null or (type == "number" and . >= 0 and floor == .);
    def worker_tile:
      (.id | nonempty_string) and (.title | nonempty_string) and (.state | nonempty_string)
      and repo_marker and (.doing | type == "string") and (.model == null or (.model | type == "string"))
      and (.pr_url == null or optional_https_url("pr_url"))
      and ([.answered,.at,.promised] | all(.[]; optional_epoch))
      and (.lines | type == "array" and all(.[]; type == "string"));
    def optional_list($name; f): (has($name) | not) or (.[$name] | type == "array" and all(.[]; f));
    def flight_view:
      type == "object" and (.generated | valid_filed)
      and ((has("today") | not) or (.today | valid_filed))
      and optional_list("landed"; type == "object" and (.id | nonempty_string) and (.title | nonempty_string)
        and repo_marker and (.verb == null or (.verb | type == "string")) and (.date | nullable_date)
        and (.pr_url == null or optional_https_url("pr_url")))
      and optional_list("charted"; charted_item)
      and optional_list("blocked"; type == "object" and (.id | nonempty_string) and (.title | nonempty_string)
        and repo_marker and (.waits_on | type == "array" and all(.[]; type == "string")))
      and optional_list("rechecks"; type == "object" and (.id | nonempty_string) and (.title | nonempty_string)
        and (.reason | type == "string"))
      and (.items | type == "array") and ([.items[] | flight_item] | all)
      and ([.items[].id] | length == (unique | length))
      and ((has("calls") | not) or (.calls | type == "array" and all(.[];
        (.id | nonempty_string) and (.key | slug(128)) and (.title | nonempty_string)
        and (.question | nonempty_string) and (.since | optional_epoch)
        and (if .type == "merge" then .key == ("merge." + .id) and has("pr_url") and optional_https_url("pr_url")
             else .type == "decision" and .key == .id end)
        and (.options | type == "array" and all(.[]; (.value | slug(128)) and (.label | nonempty_string))
          and all(.[]; .value != "reconcile"))) ))
      and ((has("workers") | not) or (.workers | type == "array" and all(.[]; worker_tile)))
      and ((has("parked") | not) or (.parked | type == "array" and all(.[];
        (.id | nonempty_string) and (.title | nonempty_string) and (.reason | type == "string"))))
      and (.needs_you | type == "array")
      and ([.needs_you[] | type == "object" and (.id | nonempty_string)
        and (.title | nonempty_string) and (.question | nonempty_string)
        and (.until | nullable_date)] | all);
    type == "object"
    and ((has("inflight") | not) or (.inflight | flight_view))
    and (.schema == $schema)
    and (.home | nonempty_string)
    and (.generated | nonempty_string)
    and (.prs_live | type == "boolean")
    and (.captains_call | type == "array")
    and (.underway | type == "array")
    and (.landed | type == "array")
    and (.charted | type == "array")
    and ((has("charted_more") | not)
      or ((.charted_more | type == "number") and (.charted_more >= 0) and (.charted_more | floor == .)))
    and ((has("charted_warning_more") | not)
      or ((.charted_warning_more | type == "number") and (.charted_warning_more >= 0) and (.charted_warning_more | floor == .)))
    and ([.captains_call[] | call_item] | all)
    and ([.underway[] | underway_item] | all)
    and ([.landed[] | landed_item] | all)
    and ([.charted[] | charted_item] | all)
  ' "$1" >/dev/null
}

# --- Lavish session liveness -------------------------------------------------
# Verified against lavish-axi 0.1.61. `lavish-axi <file>` EXITS 0 even when it
# refuses to reopen a session the captain ended from the browser, reporting
# `status: user-ended` and the same session id, so an exit-code check alone
# cannot tell a live board from a dead one. The establish status is an initial
# signal only; the server's fresh session listing must also show the canonical
# board open before the build may bind or arm its source.

board_realpath() {  # <board>
  perl -MCwd=realpath -e '$p = realpath($ARGV[0]); defined($p) or exit 1; print "$p\n"' "$1" 2>/dev/null
}

lavish_status_field() {  # <lavish-axi output>
  printf '%s\n' "$1" | sed -n 's/^[[:space:]]*status:[[:space:]]*//p' | head -1 | tr -d '"'
}

# The server's own listing, keyed on the canonical artifact path. Rows are
# `<file>,<status>,"<url>",<pending>`, and only a live session is listed `open`.
lavish_session_listed_open() {  # <canonical-board-path>
  local listing
  listing=$(lavish-axi 2>/dev/null) || return 1
  printf '%s\n' "$listing" | awk -v path="$1" '
    { line = $0; sub(/^[[:space:]]+/, "", line) }
    index(line, path ",") == 1 {
      rest = substr(line, length(path) + 2)
      split(rest, field, ",")
      if (field[1] == "open") { found = 1 }
    }
    END { exit found ? 0 : 1 }
  '
}

lavish_board_live() {  # <establish output> <canonical-board-path>
  lavish_session_listed_open "$2"
}

# Establish the board session and PROVE it is live before anything arms a poll
# on it. A session the captain ended is reopened once - the captain asked for
# this board, which is exactly the attention `--reopen` exists for - and a
# session that is still not live after that refuses the build rather than
# arming a poll that can never attach.
establish_board_session() {  # <board>
  local board=$1 real out status version
  BOARD_SESSION_REOPENED=0
  real=$(board_realpath "$board") || fail "cannot resolve the board path: $board"
  out=$(lavish-axi "$board") || fail "cannot establish the board Lavish session"
  printf '%s\n' "$out"
  if lavish_board_live "$out" "$real"; then
    printf 'session: live\n'
    return 0
  fi
  out=$(lavish-axi "$board" --reopen) || fail "cannot reopen the ended board Lavish session"
  printf '%s\n' "$out"
  if lavish_board_live "$out" "$real"; then
    BOARD_SESSION_REOPENED=1
    printf 'session: reopened\n'
    return 0
  fi
  status=$(lavish_status_field "$out")
  version=$(lavish-axi --version 2>/dev/null | tr -d '[:space:]')
  fail "the board Lavish session is not live after reopening it (lavish-axi ${version:-version-unknown} reported status ${status:-none}); refusing to arm a poll on an ended session"
}

# --- Captain's Call hygiene ---------------------------------------------------
# A held decision whose subject already shipped is not a live call, so it is
# dropped here instead of being carded again. All checks use exact structured
# identities; unknown subject state keeps the card.

decision_card_is_stale() {  # <task-id> <landed-0-or-1>
  local task=$1 landed=$2 rc=0
  if [ "$landed" = 1 ]; then
    printf 'structured subject already landed\n'
    return 0
  fi
  "$SCRIPT_DIR/fm-captain-hold.sh" open "$task" --distinguish-absent >/dev/null 2>&1 || rc=$?
  # 1 is a definite "no longer an open captain call". 2 is "cannot tell", 3 is
  # absent from this backlog, and a call wrongly hidden is worse than a card
  # wrongly shown, so both uncertain and absent cards stay.
  if [ "$rc" -eq 1 ]; then
    printf 'no longer an open captain call\n'
    return 0
  fi
  return 1
}

# Drop every stale decision card, then give every surviving decision card the
# standard reconcile choice. Injecting it here is what makes "every decision
# card offers reconcile" a property of the board rather than of the composer's
# memory; the validator prevents duplicate decision options.
effective_payload() {  # <data.json> <dest.json>
  local data=$1 dest=$2 landed_keys key reason drop='' tmp landed=0
  landed_keys=$(jq -c '
    def version_parts: split(".") | map(tonumber);
    . as $payload
    | [$payload.captains_call[]
      | select(.type == "decision")
      | . as $card
      | select(
          ($payload.landed | any(.id == $card.key))
          or (($card.pr_url? != null) and ($payload.landed | any(.pr_url? == $card.pr_url)))
          or (($card.subject? != null) and ($payload.landed | any(
            (.subject? != null)
            and (.subject.artifact == $card.subject.artifact)
            and ((.subject.version | version_parts) >= ($card.subject.version | version_parts)))))
        )
      | .key]
  ' "$data") || return 1
  while IFS= read -r key; do
    [ -n "$key" ] || continue
    landed=0
    if jq -e --arg key "$key" 'index($key) != null' <<< "$landed_keys" >/dev/null; then
      landed=1
    fi
    reason=$(decision_card_is_stale "$key" "$landed") || continue
    printf 'dropped-landed-card: %s (%s)\n' "$key" "$reason" >&2
    drop=$drop$key$'\n'
  done < <(jq -r '.captains_call[]? | select(.type == "decision") | .key' "$data")
  tmp=$(printf '%s' "$drop" | jq -R -s 'split("\n") | map(select(length > 0))') || return 1
  jq --argjson dropped "$tmp" '
    def effective_card:
      . as $card
      | select(.type != "decision" or ($dropped | index($card.key)) == null)
      | if .type == "decision" then .options += [{
          value: "reconcile",
          label: "Reconcile",
          hint: "Re-check the latest state, then close this with evidence or keep it open with a note"
        }]
        else . end;
    .captains_call |= map(effective_card)
    | if (.inflight | type == "object" and has("calls")) then .inflight.calls |= map(effective_card)
      else . end' "$data" > "$dest" || return 1
}

# The OWNER column bin/fm-procevent.sh already publishes: live, none,
# orphaned, or uncertain. Empty means the source is not registered at all.
source_owner() {  # <source-id>
  "$SCRIPT_DIR/fm-procevent.sh" list 2>/dev/null \
    | awk -v id="$1" 'NR > 1 && $1 == id { print $3 }'
}

# A replacement listener is started detached, so it claims the source shortly
# after reconcile returns. Wait for that claim rather than reporting the race.
await_source_owner() {  # <source-id>
  local owner i=0
  while [ "$i" -lt 50 ]; do
    owner=$(source_owner "$1")
    [ "$owner" != live ] || { printf '%s\n' "$owner"; return 0; }
    sleep 0.1
    i=$((i + 1))
  done
  printf '%s\n' "${owner:-none}"
}

merge_access_cache() { printf '%s/.lavish/bearings-merge-access.json\n' "$FM_HOME"; }

# The in-flight projection, with merge cards only for repositories the authenticated user can
# merge (see MERGE ACCESS in the header). <persist> 1 records fresh lookups.
inflight_view() {  # <persist>
  local persist=$1 cache now known flight wanted query encoded fetched tmp
  cache=$(merge_access_cache)
  now=$(date +%s)
  known=$(jq -c --argjson now "$now" \
    'with_entries(select((.value.at | type) == "number" and $now - .value.at < 86400))' "$cache" 2>/dev/null) || known=''
  [ -n "$known" ] || known='{}'
  flight=$(FM_BEARINGS_MERGE_ACCESS=$(jq -c 'map_values(.permission)' <<< "$known") \
    "$SCRIPT_DIR/fm-bearings-snapshot.sh" --inflight) || return 1
  wanted=$(jq -c --argjson known "$known" '[.calls[]? | select(.type == "merge") | .pr_url
      | capture("^https://github\\.com/(?<o>[^/]+)/(?<r>[^/]+)/pull/[0-9]+")
      | {key:("github.com/\(.o)/\(.r)" | ascii_downcase),o,r} | select($known[.key] == null)]
    | unique_by(.key)' <<< "$flight") || wanted='[]'
  if [ "$wanted" != '[]' ] && command -v gh-axi >/dev/null 2>&1; then
    query=$(jq -r 'to_entries | map("r\(.key):repository(owner:\(.value.o | @json),name:\(.value.r | @json)){viewerPermission}")
      | "query {" + join(" ") + "}"' <<< "$wanted") || query=''
    encoded=$(fm_run_timed 5 gh-axi api POST graphql --hostname github.com --raw-field "query=$query" \
      --jq '.data | @base64' --full 2>/dev/null) || encoded=''
    fetched=$(jq -c --arg encoded "$encoded" --argjson now "$now" '
      (try ($encoded | @base64d | fromjson) catch {}) as $data
      | [to_entries[] | {key:.value.key,value:{permission:$data["r\(.key)"].viewerPermission?,at:$now}}
         | select(.value.permission | type == "string")] | from_entries' <<< "$wanted") || fetched='{}'
    if [ "$fetched" != '{}' ]; then
      known=$(jq -c --argjson fetched "$fetched" '. + $fetched' <<< "$known")
      if [ "$persist" = 1 ] && (umask 077; mkdir -p "${cache%/*}") \
        && tmp=$(umask 077; mktemp "${cache%/*}/.merge-access.XXXXXX"); then
        if ! { printf '%s\n' "$known" > "$tmp" && mv -f -- "$tmp" "$cache"; }; then rm -f -- "$tmp"; fi
      fi
      if jq -e 'any(.[]; .permission | IN("READ", "TRIAGE", "NONE"))' <<< "$fetched" >/dev/null; then
        flight=$(FM_BEARINGS_MERGE_ACCESS=$(jq -c 'map_values(.permission)' <<< "$known") \
          "$SCRIPT_DIR/fm-bearings-snapshot.sh" --inflight) || return 1
      fi
    fi
  fi
  printf '%s\n' "$flight"
}

command_build() (
  local data=${1-} board tmp sid effective owner version pre_reopen_owner persist stage
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  command -v jq >/dev/null 2>&1 || fail "jq is required"
  [ -f "$data" ] || fail "board data does not exist: $data"
  jq empty "$data" 2>/dev/null || fail "board data is not valid JSON: $data"
  validate_payload "$data" || fail "board data does not satisfy $BOARD_SCHEMA: $data"
  [ -f "$TEMPLATE" ] && [ ! -L "$TEMPLATE" ] || fail "board template is missing: $TEMPLATE"
  [ "$(grep -cxF "$PLACEHOLDER" "$TEMPLATE")" -eq 1 ] \
    || fail "board template does not carry exactly one data slot: $TEMPLATE"

  stage=$(mktemp -d "${TMPDIR:-/tmp}/fm-bearings-board.XXXXXX") || fail "cannot stage the board"
  trap 'rm -rf -- "$stage"' EXIT
  if ! jq -e 'has("inflight")' "$data" >/dev/null; then
    persist=1
    [ "${BOARD_RENDER_ONLY:-0}" != 1 ] || persist=0
    if ! inflight_view "$persist" > "$stage/flight.json" \
      || ! jq --slurpfile flight "$stage/flight.json" '.inflight = $flight[0]' "$data" > "$stage/combined.json" \
      || ! validate_payload "$stage/combined.json"; then
      fail "cannot generate the in-flight view"
    fi
    data="$stage/combined.json"
  fi

  effective="$stage/effective.json"
  effective_payload "$data" "$effective" || fail "cannot reconcile the board payload against landed work"
  # An unbounded worker list can exceed the per-argument limit on Linux.
  # Inject from a file and escape '<' inside JSON strings for the script element.
  jq -c . "$effective" > "$stage/compact.json" || fail "cannot compact the board data"
  board=${BOARD_OUTPUT:-$(board_path)}
  (umask 077; mkdir -p "${board%/*}") || fail "cannot create ${board%/*}"
  tmp=$(umask 077; mktemp "${board%/*}/.board.XXXXXX") || fail "cannot stage the board"
  if ! perl -pe '
    BEGIN {
      $slot = shift @ARGV;
      open my $payload, "<", shift(@ARGV) or die $!;
      chomp($json = <$payload>);
      $json =~ s/</\\u003c/g;
    }
    s/^\Q$slot\E$/$json/;
  ' "$PLACEHOLDER" "$stage/compact.json" "$TEMPLATE" > "$tmp"; then
    rm -f -- "$tmp"
    fail "cannot inject the board data"
  fi
  if grep -qxF "$PLACEHOLDER" "$tmp"; then
    rm -f -- "$tmp"
    fail "the board data slot survived injection"
  fi
  # Round-trip the injected payload back out of the built page, so a board that
  # would fail to parse in the browser fails here instead.
  if ! extract_payload "$tmp" | jq -e --arg schema "$BOARD_SCHEMA" '.schema == $schema' >/dev/null 2>&1; then
    rm -f -- "$tmp"
    fail "the built board does not carry a readable $BOARD_SCHEMA payload"
  fi
  if ! { chmod 0600 "$tmp" && mv -f -- "$tmp" "$board"; }; then
    rm -f -- "$tmp"
    fail "cannot publish the board"
  fi
  printf 'board: %s\n' "$board"
  [ "${BOARD_RENDER_ONLY:-0}" != 1 ] || return 0

  command -v lavish-axi >/dev/null 2>&1 || fail "lavish-axi is not installed"
  sid=$("$SCRIPT_DIR/fm-procevent-lavish.sh" source-id "$board") \
    || fail "cannot derive the board source id"
  pre_reopen_owner=$(source_owner "$sid")
  establish_board_session "$board"
  if [ "$BOARD_SESSION_REOPENED" = 1 ]; then
    "$SCRIPT_DIR/fm-procevent-lavish.sh" retire "$board" >/dev/null \
      || fail "cannot retire the pre-reopen source generation (observed owner: ${pre_reopen_owner:-none})"
  fi
  if ! lavish_session_listed_open "$(board_realpath "$board")"; then
    version=$(lavish-axi --version 2>/dev/null | tr -d '[:space:]')
    fail "the board Lavish session is not listed open immediately before arming (lavish-axi ${version:-version-unknown}); refusing to arm a poll on observed state not-open"
  fi
  printf 'served: %s\n' "$board"

  "$SCRIPT_DIR/fm-captain-hold.sh" bind "$sid" >/dev/null \
    || fail "cannot bind the board source to the keyed-answer intake"
  printf 'bound: %s\n' "$sid"

  owner=$(source_owner "$sid")
  if [ "$BOARD_SESSION_REOPENED" = 1 ]; then
    "$SCRIPT_DIR/fm-procevent-lavish.sh" arm "$board" >/dev/null \
      || fail "cannot arm a fresh board source after reopening"
    printf 'armed: %s\n' "$sid"
    owner=$(source_owner "$sid")
  elif [ -n "$owner" ]; then
    printf 'already-armed: %s\n' "$sid"
  else
    "$SCRIPT_DIR/fm-procevent-lavish.sh" arm "$board" >/dev/null \
      || fail "cannot arm the board as a process-event source"
    printf 'armed: %s\n' "$sid"
    owner=$(source_owner "$sid")
  fi
  # Registered is not listening. A board whose source has no live owner gets a
  # replacement started now rather than at the next supervision cycle, which is
  # what keeps a rebuilt board from sitting silent behind `already-armed`.
  if [ "$owner" != live ]; then
    "$SCRIPT_DIR/fm-procevent.sh" reconcile >/dev/null 2>&1 || true
    owner=$(await_source_owner "$sid")
    if [ "$owner" != live ]; then
      fail "source $sid is not listening after reconcile (observed owner: ${owner:-none})"
    fi
    printf 'listening: live\n'
  fi
)

# All publications share the same lock; refresh cannot replace a newer build.
with_board_lock() {  # <output> <command> [args...]
  local output=$1
  shift
  (umask 077; mkdir -p "$(dirname -- "$output")")
  BOARD_LOCK="${output}.lock"
  fm_lock_try_acquire "$BOARD_LOCK" || { printf 'fm-bearings-board: another board publication is in progress\n' >&2; return 1; }
  trap 'fm_lock_release "$BOARD_LOCK"' EXIT
  "$@"
}

command_render() {  # <payload> <output>
  [ "$#" -eq 2 ] || { usage >&2; return 2; }
  local output=$2
  case "$output" in */*) ;; *) output=./$output ;; esac
  BOARD_OUTPUT=$output BOARD_RENDER_ONLY=1 command_build "$1"
}

extract_payload() {  # <board>
  sed -n '/<script id="bearings-data" type="application\/json">/,/<\/script>/p' "$1" | sed '1d;$d'
}

command_refresh() {
  local board scratch
  board=$(board_path)
  [ -f "$board" ] || return 0
  scratch=$(mktemp -d "${TMPDIR:-/tmp}/fm-bearings-refresh.XXXXXX") || return 1
  if ! extract_payload "$board" > "$scratch/old.json" \
    || ! inflight_view 1 > "$scratch/flight.json" \
    || ! jq --slurpfile fresh "$scratch/flight.json" '
      .inflight = $fresh[0]
      | .captains_call[].options |= map(select(.value != "reconcile"))
    ' "$scratch/old.json" > "$scratch/payload.json" \
    || ! BOARD_RENDER_ONLY=1 command_build "$scratch/payload.json" >/dev/null; then
    rm -rf -- "$scratch"
    return 1
  fi
  rm -rf -- "$scratch"
}

BOARD_RENDER_ONLY=0
BOARD_OUTPUT=
case "${1-}" in
  build) shift; with_board_lock "$(board_path)" command_build "$@" ;;
  render) shift; [ "$#" -eq 2 ] || { usage >&2; exit 2; }; with_board_lock "$2" command_render "$@" ;;
  refresh) with_board_lock "$(board_path)" command_refresh ;;
  path) board_path ;;
  -h|--help|help) usage ;;
  *) usage >&2; exit 2 ;;
esac
