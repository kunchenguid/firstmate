#!/usr/bin/env bash
# Behavior tests for the read-only Orca items -> Board preview
# (bin/fm-orca-board.sh plan).
#
# Every scenario drives the public command against a stub orca CLI that
# serves fixture pages and logs its argv. No test contacts a real Orca, a
# real board or a forge, and the stubs prove the command calls neither a
# board CLI nor gh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP_ROOT=$(fm_test_tmproot fm-orca-board-tests) || { printf "not ok - no scratch root; refusing to write fixtures\n" >&2; exit 1; }
NOW=2026-01-02T03:04:05Z
BOT_ID=b0700000-0000-4000-8000-000000000001

# --- stubs --------------------------------------------------------------------
STUB_DIR="$TMP_ROOT/stubbin"; mkdir -p "$STUB_DIR"
ORCA_STUB="$STUB_DIR/orca"
cat > "$ORCA_STUB" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$ORCA_STUB_LOG"
[ "${1-} ${2-}" = "bot item" ] || exit 1
sub=${3-}; shift 3
key=first; num=
case "$sub" in
  list)
    while [ $# -gt 0 ]; do
      case "$1" in --cursor) key=$2; shift 2 ;; --bot) shift 2 ;; *) shift ;; esac
    done
    f="$ORCA_STUB_FIX/list.$key.json" ;;
  show)
    num=$1; shift
    while [ $# -gt 0 ]; do
      case "$1" in --after) key=$2; shift 2 ;; *) shift ;; esac
    done
    f="$ORCA_STUB_FIX/show.$num.$key.json" ;;
  *) exit 1 ;;
esac
if [ ! -f "$f" ]; then
  printf '{"ok":false,"error":{"code":"not_found","message":"stub has no page"}}\n'
  exit 1
fi
cat "$f"
SH
for name in board-cli gh; do
  cat > "$STUB_DIR/$name" <<'SH'
#!/usr/bin/env bash
printf '%s %s\n' "$(basename "$0")" "$*" >> "$SIDE_EFFECT_LOG"
SH
done
chmod +x "$STUB_DIR"/*
ORCA_LOG="$TMP_ROOT/orca.log"; SIDE_LOG="$TMP_ROOT/side.log"
TEST_HOME="$TMP_ROOT/home"; mkdir -p "$TEST_HOME"
before=$(find "$TEST_HOME" | sort)  # taken before the first preview of any kind

# preview <fixture-dir> <args...>: run the command against one fixture set.
preview() {
  local fix=$1; shift
  PATH="$STUB_DIR:$PATH" FM_HOME="$TEST_HOME" FM_ORCA_BOARD_ORCA_BIN="$ORCA_STUB" \
    FM_BOARD_CLI="$STUB_DIR/board-cli" ORCA_STUB_FIX="$fix" ORCA_STUB_LOG="$ORCA_LOG" \
    SIDE_EFFECT_LOG="$SIDE_LOG" "$ROOT/bin/fm-orca-board.sh" "$@"
}

# refused <label> <reason> <fixture-dir> <args...>: the run must fail for the
# stated reason, print nothing on stdout and (unless ALLOW_ORCA=1) never reach
# the orca CLI.
refused() {
  local label=$1 reason=$2 out; shift 2
  : > "$ORCA_LOG"
  if out=$(preview "$@" 2>"$TMP_ROOT/refusal.err"); then fail "$label: unexpectedly succeeded"; fi
  [ -z "$out" ] || fail "$label: printed output on refusal: $out"
  assert_grep "$reason" "$TMP_ROOT/refusal.err" "$label: refused for another reason: $(cat "$TMP_ROOT/refusal.err")"
  if [ "${ALLOW_ORCA:-0}" != 1 ] && [ -s "$ORCA_LOG" ]; then
    fail "$label: reached the orca CLI: $(cat "$ORCA_LOG")"
  fi
  return 0
}

# --- fixtures -------------------------------------------------------------------
# item <number> <uid> <status> <lastEventId> [extra-json]
item() {
  local extra=${5-}
  [ -n "$extra" ] || extra='{}'
  jq -cn --argjson n "$1" --arg uid "$2" --arg s "$3" --arg last "$4" --arg bot "$BOT_ID" \
    --argjson extra "$extra" '
    {number: $n, uid: $uid, status: $s, version: ($n + 40), lastEventId: $last,
     title: "Item \($n) title", description: "DESCRIPTION-SECRET", doneMeans: "DONE-MEANS-TEXT \($n)",
     owner: {botId: $bot, name: "Test Bot"}, links: []} + $extra'
}
list_page() {  # <items-json-array> <nextCursor-json> [botId] [botName]
  jq -cn --argjson items "$1" --argjson next "$2" --arg bot "${3:-$BOT_ID}" --arg name "${4:-Test Bot}" \
    '{ok: true, _meta: {runtimeId: "r"}, result: {botId: $bot, botName: $name, items: $items, nextCursor: $next}}'
}
show_page() {  # <item-json> <events-json-array> <nextCursor-json>
  jq -cn --argjson item "$1" --argjson events "$2" --argjson next "$3" \
    '{ok: true, _meta: {runtimeId: "r"}, result: {item: $item, events: $events, nextCursor: $next}}'
}

CARD13='{"question":{"eventId":"e58","gist":"GIST-SECRET","text":"CARD-CONTEXT-SECRET","decisions":[
  {"question":"Q-B ship it?","replies":[{"label":"Yes ship","recommended":true},{"label":"No hold","recommended":false}]},
  {"question":"Q-C which region?","replies":[{"label":"East","recommended":false},{"label":"West","recommended":false}]},
  {"question":"Q-D when?","replies":[{"label":"Now","recommended":false},{"label":"Later","recommended":true}]}]},
 "links":[
  {"kind":"dispatch","state":"completed","ref":"ctx_1","title":"WORKER-TITLE-SECRET","report":{"subject":"s","body":"REPORT-SECRET"},
   "pr":{"ref":"pr:o/r#5","url":"https://example.invalid/o/r/pull/5","checks":"success","state":"open"}},
  {"kind":"dispatch","state":"working","ref":"ctx_2","title":"t","pr":null},
  {"kind":"pr","ref":"pr:o/r#5","pr":{"ref":"pr:o/r#5","checks":"success","state":"open"}},
  {"kind":"url","ref":"https://example.invalid/doc"},
  {"kind":"automation","ref":"a1","name":"n","active":true}]}'
ITEM13=$(item 13 u-13 needs_you e60 "$CARD13")
ITEM21=$(item 21 u-21 waiting e3 '{"wait":{"text":"WAIT-NOTE-TEXT","at":1}}')
ITEM22=$(item 22 u-22 canceled e2)
ITEM7=$(item 7 u-7 in_progress e2 '{"title":"Acme Corp renewal"}')
ITEM30=$(item 30 u-30 needs_you e3 '{"question":{"eventId":"e3","decisions":[{"question":"Edited prompt?","replies":[{"label":"A"},{"label":"B"}]}]}}')

# Item 13 history: 60 events over two pages. An old four-question ask (e5) was
# answered (e6); the current ask (e58) sits past the first 50 events and has
# one native answer in history (e59) while the card still shows three.
EVENTS13_P1=$(jq -cn '[range(1; 51) | {id: "e\(.)", kind: "commented", actor: {kind: "bot"}, data: {text: "COMMENT-SECRET \(.)"}}]
  | .[4] = {id: "e5", kind: "commented", actor: {kind: "bot"}, data: {text: "COMMENT-SECRET", ask: {context: "OLD-CONTEXT-SECRET", questions: [
      {prompt: "OLD-Q1", options: [{label: "x"}], recommended: null}, {prompt: "OLD-Q2", options: [{label: "x"}]},
      {prompt: "OLD-Q3", options: [{label: "x"}]}, {prompt: "OLD-Q4", options: [{label: "x"}]}]}}}
  | .[5] = {id: "e6", kind: "status", actor: {kind: "owner"}, data: {cause: "answer", answers: ["ANSWER-SECRET one", "ANSWER-SECRET two"], from: "needs_you", to: "in_progress"}}')
EVENTS13_P2=$(jq -cn '[range(51; 61) | {id: "e\(.)", kind: "commented", actor: {kind: "bot"}, data: {text: "COMMENT-SECRET \(.)"}}]
  | .[7] = {id: "e58", kind: "commented", actor: {kind: "bot"}, data: {text: "COMMENT-SECRET", ask: {context: "ASK-CONTEXT-SECRET", questions: [
      {prompt: "Q-A done already?", options: [{label: "a"}, {label: "b"}], recommended: null},
      {prompt: "Q-B ship it?", options: [{label: "Yes ship"}, {label: "No hold"}], recommended: 0},
      {prompt: "Q-C which region?", options: [{label: "East"}, {label: "West"}], recommended: null},
      {prompt: "Q-D when?", options: [{label: "Now"}, {label: "Later"}], recommended: 1}]}}}
  | .[8] = {id: "e59", kind: "commented", actor: {kind: "owner"}, data: {cause: "answer", answers: ["ANSWER-SECRET partial"]}}')
EV_SHORT='[{"id":"e1","kind":"made","data":{}},{"id":"e2","kind":"status","data":{}},{"id":"e3","kind":"commented","data":{"text":"COMMENT-SECRET","ask":{"questions":[{"prompt":"Original prompt?","options":[{"label":"A"},{"label":"B"}]}]}}}]'

MAIN="$TMP_ROOT/fix-main"; mkdir -p "$MAIN"
list_page "[$ITEM13,$ITEM21]" '"c2"' > "$MAIN/list.first.json"
list_page "[$ITEM22,$ITEM7,$ITEM30]" null > "$MAIN/list.c2.json"
show_page "$ITEM13" "$EVENTS13_P1" '"e50"' > "$MAIN/show.13.first.json"
show_page "$ITEM13" "$EVENTS13_P2" null > "$MAIN/show.13.e50.json"
show_page "$ITEM21" "$EV_SHORT" null > "$MAIN/show.21.first.json"
show_page "$ITEM22" "$(jq -c '.[0:2]' <<<"$EV_SHORT")" null > "$MAIN/show.22.first.json"
show_page "$ITEM7" "$(jq -c '.[0:2]' <<<"$EV_SHORT")" null > "$MAIN/show.7.first.json"
show_page "$ITEM30" "$EV_SHORT" null > "$MAIN/show.30.first.json"

variant() {  # <name>: a private copy of the main fixture set to break
  local dir="$TMP_ROOT/fix-$1"
  rm -rf "$dir"; cp -R "$MAIN" "$dir"; printf '%s\n' "$dir"
}

# policy <name> <body>: write a policy bound to the test host and bot.
policy() {
  printf 'host = th\nbot = Test Bot\nbot_id = %s\n%s\n' "$BOT_ID" "$2" > "$TMP_ROOT/policy-$1"
  printf '%s\n' "$TMP_ROOT/policy-$1"
}
P_TWO=$(policy two 'mode = allowlist
items = th.u-13, th.u-21
fields = title, status')
P_FULL=$(policy full 'mode = all
fields = title, status, waiting_on, wait_note, done_means, question, options, recommended')
SECRETS="DESCRIPTION-SECRET COMMENT-SECRET REPORT-SECRET ANSWER-SECRET GIST-SECRET CARD-CONTEXT-SECRET ASK-CONTEXT-SECRET OLD-CONTEXT-SECRET WORKER-TITLE-SECRET example.invalid"

# --- AC-1: the policy is required and strict -------------------------------------
refused "no --policy" "a disclosure policy is required" "$MAIN" plan --bot "Test Bot"
refused "missing policy file" "policy file is not readable" "$MAIN" plan --bot "Test Bot" --policy "$TMP_ROOT/absent"
cp "$P_TWO" "$TMP_ROOT/policy-locked"; chmod 000 "$TMP_ROOT/policy-locked"
if [ ! -r "$TMP_ROOT/policy-locked" ]; then  # a superuser can read any file
  refused "existing unreadable policy file" "policy file is not readable" "$MAIN" plan --bot "Test Bot" --policy "$TMP_ROOT/policy-locked"
fi
chmod 600 "$TMP_ROOT/policy-locked"
refused "unknown key" "policy: unknown key" "$MAIN" plan --bot "Test Bot" --policy "$(policy bad1 'mode = all
fields = title
publish = yes')"
refused "unknown field name" "policy: unknown field name" "$MAIN" plan --bot "Test Bot" --policy "$(policy bad2 'mode = all
fields = title, description')"
refused "missing fields key" "policy: fields is required" "$MAIN" plan --bot "Test Bot" --policy "$(policy bad3 'mode = all')"
refused "unknown mode" "policy: mode must be allowlist or all" "$MAIN" plan --bot "Test Bot" --policy "$(policy bad4 'mode = everything
fields = title')"
printf 'host = th\nbot = Test Bot\nmode = all\nfields = title\n' > "$TMP_ROOT/policy-nobotid"
refused "missing bot_id" "policy: bot_id is required" "$MAIN" plan --bot "Test Bot" --policy "$TMP_ROOT/policy-nobotid"
printf 'bot = Test Bot\nbot_id = %s\nmode = all\nfields = title\n' "$BOT_ID" > "$TMP_ROOT/policy-nohost"
refused "missing host" "policy: host must be" "$MAIN" plan --bot "Test Bot" --policy "$TMP_ROOT/policy-nohost"
refused "unknown subcommand" "Usage:" "$MAIN" publish --bot "Test Bot" --policy "$P_TWO"
refused "bad --now" "--now must look like" "$MAIN" plan --bot "Test Bot" --policy "$P_TWO" --now yesterday
GLOB_CWD="$TMP_ROOT/globcwd"; mkdir -p "$GLOB_CWD"
: > "$GLOB_CWD/title"; : > "$GLOB_CWD/th.u-13"
P_GLOB_F1=$(policy glob-f1 'mode = all
fields = titl*')
P_GLOB_F2=$(policy glob-f2 'mode = all
fields = *')
P_GLOB_I1=$(policy glob-i1 'mode = allowlist
items = th.u-*
fields = status')
P_GLOB_I2=$(policy glob-i2 'mode = allowlist
items = *
fields = status')
(
  cd "$GLOB_CWD" || exit 1
  refused "glob in fields (prefix)" "policy: unknown field name" "$MAIN" plan --bot "Test Bot" --policy "$P_GLOB_F1"
  refused "glob in fields (star)" "policy: unknown field name" "$MAIN" plan --bot "Test Bot" --policy "$P_GLOB_F2"
  refused "glob in items (uid)" "policy: an items entry has a malformed uid" "$MAIN" plan --bot "Test Bot" --policy "$P_GLOB_I1"
  refused "glob in items (star)" "never a bare number or another host" "$MAIN" plan --bot "Test Bot" --policy "$P_GLOB_I2"
) || exit 1
pass "a missing, unreadable or malformed policy refuses before any Orca read"

# --- AC-2: host and bot binding ---------------------------------------------------
refused "bare item number" "never a bare number or another host" "$MAIN" plan --bot "Test Bot" --policy "$(policy bare 'mode = allowlist
items = 13, 21
fields = title')"
refused "another host's entry" "never a bare number or another host" "$MAIN" plan --bot "Test Bot" --policy "$(policy foreign 'mode = allowlist
items = th.u-13, mini.u-21
fields = title')"
refused "items in all-items mode" "items is not allowed when mode = all" "$MAIN" plan --bot "Test Bot" --policy "$(policy allitems 'mode = all
items = th.u-13
fields = title')"
refused "allowlist without items" "mode = allowlist needs items" "$MAIN" plan --bot "Test Bot" --policy "$(policy noitems 'mode = allowlist
fields = title')"
printf 'host = th\nbot = Test\033[2J Bot\nbot_id = %s\nmode = all\nfields = title\n' "$BOT_ID" > "$TMP_ROOT/policy-escbot"
refused "a bot name with a control character" "must not contain control characters" "$MAIN" plan --bot "$(printf 'Test\033[2J Bot')" --policy "$TMP_ROOT/policy-escbot"
refused "--bot differs from the policy" "--bot does not match" "$MAIN" plan --bot "Other Bot" --policy "$P_TWO"
OTHERBOT=$(variant otherbot)
list_page "[$ITEM13,$ITEM21]" null "b0700000-0000-4000-8000-00000000ffff" > "$OTHERBOT/list.first.json"
ALLOW_ORCA=1 refused "allowlist: the listed bot id differs" "Orca listed a different bot" "$OTHERBOT" plan --bot "Test Bot" --policy "$P_TWO"
grep -q ' show ' "$ORCA_LOG" && fail "a bot mismatch still read an item"
ALLOW_ORCA=1 refused "all-items: the listed bot id differs" "Orca listed a different bot" "$OTHERBOT" plan --bot "Test Bot" --policy "$P_FULL"
grep -q ' show ' "$ORCA_LOG" && fail "an all-items bot mismatch still read an item"
PAGE2BOT=$(variant page2bot)
list_page "[$ITEM22,$ITEM7,$ITEM30]" null "b0700000-0000-4000-8000-00000000ffff" > "$PAGE2BOT/list.c2.json"
ALLOW_ORCA=1 refused "a later list page belongs to another bot" "Orca listed a different bot" "$PAGE2BOT" plan --bot "Test Bot" --policy "$P_TWO"
grep -q ' show ' "$ORCA_LOG" && fail "a second-page bot mismatch still read an item"
OTHERNAME=$(variant othername)
list_page "[$ITEM13,$ITEM21]" null "$BOT_ID" "Renamed Bot" > "$OTHERNAME/list.first.json"
ALLOW_ORCA=1 refused "the listed bot name differs" "Orca listed a different bot" "$OTHERNAME" plan --bot "Test Bot" --policy "$P_TWO"
ALLOW_ORCA=1 refused "all-items: the listed bot name differs" "Orca listed a different bot" "$OTHERNAME" plan --bot "Test Bot" --policy "$P_FULL"
grep -q ' show ' "$ORCA_LOG" && fail "an all-items bot-name mismatch still read an item"
pass "the policy binds host and bot in both modes and a mismatch is rejected before rendering"

# --- AC-4: the title+status-only contract, byte for byte --------------------------
: > "$ORCA_LOG"
out=$(preview "$MAIN" plan --bot "Test Bot" --policy "$P_TWO" --now "$NOW") || fail "two-item preview failed"
expected="fm-orca-board plan: read-only preview. Nothing was written to the Board or to Orca.
bot: Test Bot ($BOT_ID)  host: th  as of: $NOW
baseline: none - projection only, not a difference against the Board

item th.u-13
operation: post root
labels: source=orca item=th.u-13 bot=test-bot status=needs_you v=53 ask=e58 help=open
root:
  [Test Bot #13] Item 13 title
  Status: Needs you
  Open ask e58: 3 open on the card (q1, q2, q3)
  Work: 2 workers linked (states: completed, working). Outcome: unknown.
  PR: 1 linked. Head: unknown. Checks: unknown.
  Only the owner decides, in Orca.
  Mirrored from Orca version 53.

item th.u-21
operation: post root
labels: source=orca item=th.u-21 bot=test-bot status=waiting v=61
root:
  [Test Bot #21] Item 21 title
  Status: Waiting
  Work: none linked. Outcome: unknown.
  PR: none linked. Head: unknown. Checks: unknown.
  Mirrored from Orca version 61.

local summary (never published):
  items read: 5; opted in: 2; not opted in: 3; rendered: 2; withheld: 0"
assert_equals "$expected" "$out" "a title+status-only policy emits exactly the essential metadata plus the title"
for secret in $SECRETS DONE-MEANS-TEXT WAIT-NOTE-TEXT Q-B Q-C Q-D "Yes ship" recommended "Waiting on"; do
  assert_not_contains "$out" "$secret" "title+status-only policy"
done
assert_grep "bot item list --bot Test Bot --all --json" "$ORCA_LOG" "enumeration passes --bot"
pass "a title+status-only policy emits exactly the documented fields, labels included"

# --- AC-9: read-only ---------------------------------------------------------------
[ ! -s "$SIDE_LOG" ] || fail "the preview called a board CLI or gh: $(cat "$SIDE_LOG")"
bad=$(grep -Ev '^bot item (list|show) ' "$ORCA_LOG" || true)
[ -z "$bad" ] || fail "the preview ran an orca command other than item list/show: $bad"
assert_equals "$before" "$(find "$TEST_HOME" | sort)" "the preview creates nothing in the home"
pass "the preview only reads Orca items: zero board CLI, gh or home writes"

# --- AC-8: every page is read -------------------------------------------------------
assert_grep "bot item list --bot Test Bot --all --json --cursor c2" "$ORCA_LOG" "the second list page is read"
assert_grep "bot item show 13 --json --after e50" "$ORCA_LOG" "the second event page is read"
BROKEN=$(variant nolist2); rm "$BROKEN/list.c2.json"
ALLOW_ORCA=1 refused "unreadable list page" "an Orca read failed: orca bot item list" "$BROKEN" plan --bot "Test Bot" --policy "$P_TWO"
BROKEN=$(variant noshow2); rm "$BROKEN/show.13.e50.json"
ALLOW_ORCA=1 refused "unreadable event page" "an Orca read failed: orca bot item show" "$BROKEN" plan --bot "Test Bot" --policy "$P_TWO"
BROKEN=$(variant garbled); printf '{"ok":true,"result":{"items":' > "$BROKEN/list.c2.json"
ALLOW_ORCA=1 refused "malformed list page" "returned no usable page: orca bot item list" "$BROKEN" plan --bot "Test Bot" --policy "$P_TWO"
BROKEN=$(variant notok); printf '{"ok":false,"error":{"code":"x"}}\n' > "$BROKEN/show.21.first.json"
ALLOW_ORCA=1 refused "an ok:false page with exit 0" "returned no usable page: orca bot item show" "$BROKEN" plan --bot "Test Bot" --policy "$P_TWO"
BROKEN=$(variant shortread); show_page "$ITEM13" "$EVENTS13_P1" null > "$BROKEN/show.13.first.json"
ALLOW_ORCA=1 refused "an event read that stops before the item's last event" "event history is incomplete" "$BROKEN" plan --bot "Test Bot" --policy "$P_TWO"
BROKEN=$(variant badevent); show_page "$ITEM21" '[{"id":"e3"},42]' null > "$BROKEN/show.21.first.json"
ALLOW_ORCA=1 refused "an event page with a malformed entry" "malformed item or event page" "$BROKEN" plan --bot "Test Bot" --policy "$P_TWO"
BROKEN=$(variant loop); show_page "$ITEM13" "$EVENTS13_P2" '"e50"' > "$BROKEN/show.13.e50.json"
ALLOW_ORCA=1 refused "a cursor that never advances" "event cursor did not advance" "$BROKEN" plan --bot "Test Bot" --policy "$P_TWO"
pass "list and event paging is complete, and any unreadable page fails with no item printed"

# --- AC-6, AC-7 and the gated fields -------------------------------------------------
full=$(preview "$MAIN" plan --bot "Test Bot" --policy "$P_FULL" --now "$NOW") || fail "full-field preview failed"
assert_contains "$full" "Open ask e58: 3 open on the card (q1, q2, q3)" "the card's three decisions are the open questions"
assert_contains "$full" "q1: Q-B ship it?" "question index comes from the ask event past the first 50 events"
assert_contains "$full" "q1 options: 1. Yes ship (recommended)   2. No hold" "a recommended first option is marked"
assert_contains "$full" "q3 options: 1. Now   2. Later (recommended)" "a recommended later option is marked"
assert_contains "$full" "q2 options: 1. East   2. West" "a question with no recommendation marks none"
assert_not_contains "$full" "Q-A" "a question the card no longer shows"
assert_not_contains "$full" "OLD-Q" "a replaced ask set"
assert_contains "$full" "Open ask e3: 1 open on the card (q?)" "an unmatched prompt prints an unknown index"
assert_contains "$full" "Waiting on: owner" "waiting_on is emitted when allowed"
assert_contains "$full" "waiting-on=owner" "the waiting-on label is emitted when allowed"
assert_contains "$full" "Wait note: WAIT-NOTE-TEXT" "the wait note is emitted when allowed"
assert_contains "$full" "Done means: DONE-MEANS-TEXT 13" "done-means is emitted when allowed"
assert_contains "$full" "status=canceled" "a canceled item on the second list page is rendered when opted in"
assert_contains "$full" "items read: 5; opted in: 5; not opted in: 0; rendered: 5; withheld: 0" "all-items mode opts in every item"
for secret in $SECRETS; do assert_not_contains "$full" "$secret" "full-field policy"; done
DUPE=$(variant dupe)
show_page "$ITEM30" '[{"id":"e1","kind":"made","data":{}},{"id":"e3","kind":"commented","data":{"ask":{"questions":[{"prompt":"Edited prompt?"},{"prompt":"Edited prompt?"}]}}}]' null > "$DUPE/show.30.first.json"
out=$(preview "$DUPE" plan --bot "Test Bot" --policy "$P_FULL" --now "$NOW") || fail "duplicate-prompt preview failed"
assert_contains "$out" "Open ask e3: 1 open on the card (q?)" "a card text matching two prompts prints an unknown index"
pass "the current card decides what is open, and never-published text stays out under every policy"

assert_contains "$full" "Work: 2 workers linked (states: completed, working). Outcome: unknown." "dispatch states print as observed"
assert_contains "$full" "PR: 1 linked. Head: unknown. Checks: unknown." "PR head and checks are unknown"
for word in success succeeded green passing; do assert_not_contains "$full" "$word" "evidence lines"; done
pass "a completed dispatch and an Orca check rollup never print as a green outcome"

NOSTATE=$(variant nostate)
ITEM13N=$(jq -c '.links[1].state = null' <<<"$ITEM13")
list_page "[$ITEM13N,$ITEM21]" '"c2"' > "$NOSTATE/list.first.json"
show_page "$ITEM13N" "$EVENTS13_P1" '"e50"' > "$NOSTATE/show.13.first.json"
show_page "$ITEM13N" "$EVENTS13_P2" null > "$NOSTATE/show.13.e50.json"
out=$(preview "$NOSTATE" plan --bot "Test Bot" --policy "$P_TWO" --now "$NOW") || fail "stateless-worker preview failed"
assert_contains "$out" "Work: 2 workers linked (states: completed, unknown). Outcome: unknown." "a linked worker with no state prints unknown"
pass "a linked worker whose state Orca does not report prints as unknown"

P_REC=$(policy rec 'mode = allowlist
items = th.u-13
fields = recommended')
out=$(preview "$MAIN" plan --bot "Test Bot" --policy "$P_REC" --now "$NOW") || fail "recommended-only preview failed"
assert_contains "$out" "q1 recommended: option 1" "recommended alone names the option number only"
assert_not_contains "$out" "Yes ship" "recommended-only policy"
assert_not_contains "$out" "Item 13 title" "recommended-only policy"
pass "each gated field is emitted only when the policy lists it"

# --- AC-5: deny patterns withhold, diagnostics carry no denied text -------------------
P_DENY=$(policy deny 'mode = all
fields = title
deny = /Users/
deny = (?i)acme')
out=$(preview "$MAIN" plan --bot "Test Bot" --policy "$P_DENY" --now "$NOW") || fail "deny preview failed"
assert_contains "$out" "withheld: th.u-7 (deny pattern 2 matched field title)" "a withheld item is named by stable key, pattern ordinal and field"
assert_contains "$out" "opted in: 5; not opted in: 0; rendered: 4; withheld: 1" "the withheld item is counted"
for text in Acme acme renewal "item th.u-7" "#7"; do assert_not_contains "$out" "$text" "deny diagnostics"; done
P_DENY2=$(policy deny2 'mode = all
fields = title
deny = DONE-MEANS')
out=$(preview "$MAIN" plan --bot "Test Bot" --policy "$P_DENY2" --now "$NOW") || fail "deny preview failed"
assert_contains "$out" "rendered: 5; withheld: 0" "a deny pattern only inspects fields the policy allows"
out=$(preview "$MAIN" plan --bot "Test Bot" --policy "$(policy deny4 'mode = all
fields = title
deny = ^needs_you$')" --now "$NOW") || fail "status deny preview failed"
assert_contains "$out" "withheld: th.u-13 (deny pattern 1 matched field status)" "the always-emitted status is inspected too"
assert_contains "$out" "rendered: 3; withheld: 2" "both needs-you items are withheld"
assert_not_contains "$out" "status=needs_you" "status deny"
out=$(preview "$MAIN" plan --bot "Test Bot" --policy "$(policy deny5 'mode = all
fields = waiting_on
deny = ^external$')" --now "$NOW") || fail "waiting_on deny preview failed"
assert_contains "$out" "withheld: th.u-21 (deny pattern 1 matched field waiting_on)" "an allowed waiting_on word is inspected"
out=$(preview "$MAIN" plan --bot "Test Bot" --policy "$(policy deny6 'mode = all
fields = recommended
deny = ^2$')" --now "$NOW") || fail "recommended deny preview failed"
assert_contains "$out" "withheld: th.u-13 (deny pattern 1 matched field recommended)" "an allowed recommended option number is inspected"
# Each allowed free-text field is inspected: one pattern per field, each
# matching text only that field carries.
for pair in "wait_note:WAIT-NOTE:th.u-21" "done_means:DONE-MEANS-TEXT 21:th.u-21" "question:which region:th.u-13" "options:No hold:th.u-13"; do
  field=${pair%%:*}; rest=${pair#*:}; pattern=${rest%%:*}; key=${rest#*:}
  out=$(preview "$MAIN" plan --bot "Test Bot" --policy "$(policy "deny-$field" "mode = all
fields = $field
deny = $pattern")" --now "$NOW") || fail "$field deny preview failed"
  assert_contains "$out" "withheld: $key (deny pattern 1 matched field $field)" "an allowed $field is inspected"
  assert_not_contains "$out" "item $key" "$field deny"
  assert_not_contains "$out" "$pattern" "$field deny diagnostics"
done
refused "invalid deny pattern" "deny pattern is not a valid regular expression" "$MAIN" plan --bot "Test Bot" --policy "$(policy deny3 'mode = all
fields = title
deny = (unclosed')"
P_MISSING=$(policy missing 'mode = allowlist
items = th.u-21, th.u-404
fields = title')
out=$(preview "$MAIN" plan --bot "Test Bot" --policy "$P_MISSING" --now "$NOW") || fail "missing-entry preview failed"
assert_contains "$out" "opted in but not found: th.u-404" "an allowlist entry Orca does not list is named"
assert_contains "$out" "items read: 5; opted in: 1; not opted in: 4; rendered: 1; withheld: 0" "items not opted in are only counted"
pass "deny patterns withhold whole items and the local summary never echoes denied text"

# --- AC-3: same number, different uid --------------------------------------------------
COLLIDE=$(variant collide)
TWIN=$(item 13 x-13 needs_you e2 '{"title":"OTHER-HOST-TITLE"}')
list_page "[$ITEM13,$TWIN,$ITEM21]" null > "$COLLIDE/list.first.json"
out=$(preview "$COLLIDE" plan --bot "Test Bot" --policy "$P_TWO" --now "$NOW") || fail "collision preview failed"
assert_equals "item th.u-13
item th.u-21" "$(grep '^item ' <<<"$out")" "exactly the opted-in uid is selected for a shared number"
assert_not_contains "$out" "OTHER-HOST-TITLE" "collision fixture"
assert_not_contains "$out" "x-13" "collision fixture"
show_page "$TWIN" "$(jq -c '.[0:2]' <<<"$EV_SHORT")" null > "$COLLIDE/show.13.first.json"
ALLOW_ORCA=1 refused "item show returns a different uid for the number" "uid, number or owner mismatch" "$COLLIDE" plan --bot "Test Bot" --policy "$P_TWO"
FOREIGN=$(variant foreignowner)
show_page "$(jq -c '.owner.botId = "someone-else"' <<<"$ITEM21")" "$EV_SHORT" null > "$FOREIGN/show.21.first.json"
ALLOW_ORCA=1 refused "item show returns another bot's item" "uid, number or owner mismatch" "$FOREIGN" plan --bot "Test Bot" --policy "$P_TWO"
show_page "$(jq -c '.owner.name = "Another Bot"' <<<"$ITEM21")" "$EV_SHORT" null > "$FOREIGN/show.21.first.json"
ALLOW_ORCA=1 refused "item show returns another bot name" "uid, number or owner mismatch" "$FOREIGN" plan --bot "Test Bot" --policy "$P_TWO"
ODD=$(variant odduid)
list_page "[$ITEM13,$(jq -c '.uid = "u 21 status=done"' <<<"$ITEM21")]" null > "$ODD/list.first.json"
ALLOW_ORCA=1 refused "a uid that could forge a label" "malformed item list" "$ODD" plan --bot "Test Bot" --policy "$P_FULL"
BADNUM=$(variant badnumber)
NEG_ITEM=$(jq -c '.number = -1' <<<"$ITEM21")
show_page "$NEG_ITEM" "$EV_SHORT" null > "$BADNUM/show.-1.first.json"
for badnum in -1 0 13.5 1e+25 '"13"'; do
  list_page "[$ITEM13,$(jq -c --argjson n "$badnum" '.number = $n' <<<"$ITEM21")]" null > "$BADNUM/list.first.json"
  ALLOW_ORCA=1 refused "malformed item number $badnum" "malformed item list" "$BADNUM" plan --bot "Test Bot" --policy "$P_FULL"
  grep -q ' show ' "$ORCA_LOG" && fail "malformed item number $badnum reached orca bot item show"
done
BADVER=$(variant badversion)
show_page "$(jq -c '.version = "REPORT-SECRET"' <<<"$ITEM21")" "$EV_SHORT" null > "$BADVER/show.21.first.json"
ALLOW_ORCA=1 refused "a version that is not a number" "malformed item or event page" "$BADVER" plan --bot "Test Bot" --policy "$P_TWO"
for version in -1 61.5; do
  show_page "$(jq -c --argjson v "$version" '.version = $v' <<<"$ITEM21")" "$EV_SHORT" null > "$BADVER/show.21.first.json"
  ALLOW_ORCA=1 refused "version $version" "malformed item or event page" "$BADVER" plan --bot "Test Bot" --policy "$P_TWO"
done
pass "a shared item number selects exactly one uid, and a uid or owner mismatch fails the run"

show_page "$(jq -c 'del(.lastEventId)' <<<"$ITEM21")" "$EV_SHORT" null > "$BADVER/show.21.first.json"
ALLOW_ORCA=1 refused "missing last event marker" "malformed item or event page" "$BADVER" plan --bot "Test Bot" --policy "$P_TWO"
show_page "$(jq -c 'del(.status)' <<<"$ITEM21")" "$EV_SHORT" null > "$BADVER/show.21.first.json"
ALLOW_ORCA=1 refused "missing item status" "malformed item or event page" "$BADVER" plan --bot "Test Bot" --policy "$P_TWO"

DUP_ROW=$(variant duplicate-list-row)
list_page "[$ITEM22,$ITEM7,$ITEM30,$ITEM13]" null > "$DUP_ROW/list.c2.json"
ALLOW_ORCA=1 refused "same item repeated across list pages" "duplicate item in Orca list" "$DUP_ROW" plan --bot "Test Bot" --policy "$P_TWO"

# --- AC-10: repeatable output ------------------------------------------------------------
preview "$MAIN" plan --bot "Test Bot" --policy "$P_FULL" --now "$NOW" > "$TMP_ROOT/run-a.out" || fail "first repeat run failed"
preview "$MAIN" plan --bot "Test Bot" --policy "$P_FULL" --now "$NOW" > "$TMP_ROOT/run-b.out" || fail "second repeat run failed"
[ -s "$TMP_ROOT/run-a.out" ] || fail "the repeat run printed nothing"
cmp "$TMP_ROOT/run-a.out" "$TMP_ROOT/run-b.out" || fail "two runs with the same --now differ byte for byte"
a=$(cat "$TMP_ROOT/run-a.out")
assert_equals 1 "$(grep -c "$NOW" <<<"$a")" "the clock appears only on the local header line"
grep -E '^  .*[0-9]{2}:[0-9]{2}' <<<"$a" && fail "a root line carries a time of day"
pass "output is repeatable and no root carries a time of day"

# --- AC-11: baseline difference ------------------------------------------------------------
assert_contains "$a" "baseline: none - projection only, not a difference against the Board" "no baseline says projection only"
root21=$(awk '/^item th.u-21$/ {on=1; next} /^item / {on=0} on && /^  / {sub(/^  /, ""); print}' <<<"$a")
labels21=$(awk '/^item th.u-21$/ {on=1; next} /^item / {on=0} on && /^labels: / {sub(/^labels: /, ""); print}' <<<"$a")
BASE="$TMP_ROOT/baseline.json"  # built from the preview's own root and labels
jq -n --arg text "$root21" --arg labels "$labels21" '
  {threads: [{message: {id: 901, text: $text,
     labels: ($labels | split(" ") | map(split("=") | {key: .[0], value: (.[1:] | join("="))}) | from_entries)}, replies: 0, last: null},
   {message: {id: 902, text: "unrelated", labels: {}}, replies: 0, last: null}], cursor: "902"}' > "$BASE"
out=$(preview "$MAIN" plan --bot "Test Bot" --policy "$P_FULL" --now "$NOW" --baseline "$BASE") || fail "baseline preview failed"
assert_contains "$out" "baseline: 2 threads read from the supplied file" "the baseline is described"
block21=$(awk '/^item th.u-21$/ {on=1} /^item / && !/th.u-21$/ {on=0} on' <<<"$out")
assert_contains "$block21" "operation: none (matches baseline root 901)" "an unchanged item proposes no operation"
assert_equals 4 "$(grep -c '^operation: post root (no root for this item in the supplied baseline, which may be an incomplete read)$' <<<"$out")" "an item absent from the baseline says the baseline may be incomplete"
CHANGED=$(variant changed)
ITEM21B=$(jq -c '.status = "in_progress" | .version = 62' <<<"$ITEM21")
list_page "[$ITEM13,$ITEM21B]" '"c2"' > "$CHANGED/list.first.json"
show_page "$ITEM21B" "$EV_SHORT" null > "$CHANGED/show.21.first.json"
out=$(preview "$CHANGED" plan --bot "Test Bot" --policy "$P_FULL" --now "$NOW" --baseline "$BASE") || fail "changed baseline preview failed"
assert_equals "operation: edit root 901 (text and labels differ)" "$(grep '^operation: edit' <<<"$out")" "a changed status proposes exactly one edit"
jq '.threads[0].message.labels |= (to_entries | map("\(.key)=\(.value)"))' "$BASE" > "$BASE.list"
out=$(preview "$MAIN" plan --bot "Test Bot" --policy "$P_FULL" --now "$NOW" --baseline "$BASE.list") || fail "list-label baseline failed"
assert_contains "$out" "operation: none (matches baseline root 901)" "labels given as a k=v list compare the same"
jq '.threads += [.threads[0] | .message.id = 903]' "$BASE" > "$BASE.dup"
out=$(preview "$MAIN" plan --bot "Test Bot" --policy "$P_FULL" --now "$NOW" --baseline "$BASE.dup") || fail "duplicate baseline failed"
assert_contains "$out" "operation: unknown (2 baseline roots carry this item key)" "two roots for one item are not guessed at"
printf 'not json' > "$BASE.bad"
refused "unreadable baseline" "baseline is not a Board read document" "$MAIN" plan --bot "Test Bot" --policy "$P_FULL" --baseline "$BASE.bad"
pass "a supplied baseline yields no operation when unchanged and one edit when the status changed"

# --- Darwin bash here-document gate ------------------------------------------
COMPAT_TRACE="$TMP_ROOT/compat.trace"
: > "$COMPAT_TRACE"
env -u BASH_COMPAT FM_HOME="$TEST_HOME" FM_TEST_SEAM=1 FM_TEST_BASH_RUNTIME='darwin25 5 3 9' \
  FM_BASH_COMPAT_PROBE="$COMPAT_TRACE" "$ROOT/bin/fm-orca-board.sh" </dev/null >/dev/null 2>&1 \
  || fail "bash-compat probe invocation failed"
grep -qx $'fm-orca-board.sh\tapplied' "$COMPAT_TRACE" \
  || fail "fm-orca-board.sh did not apply the Darwin bash here-document gate (trace: $(tr '\n' ' ' < "$COMPAT_TRACE"))"
compat_out=$(unset BASH_COMPAT; FM_TEST_SEAM=1 FM_TEST_BASH_RUNTIME='darwin25 5 3 9' \
  preview "$MAIN" plan --bot "Test Bot" --policy "$P_TWO" --now "$NOW") \
  || fail "preview failed with Darwin bash-compat gate active"
assert_equals "$expected" "$compat_out" "preview output is identical when BASH_COMPAT=50 is active"
pass "fm-orca-board.sh applies the Darwin bash here-document gate on startup without altering preview output"

# Checked once, after every scenario above: no run of any kind reached a
# board CLI or gh, and none created anything in the home.
[ ! -s "$SIDE_LOG" ] || fail "a preview called a board CLI or gh: $(cat "$SIDE_LOG")"
assert_equals "$before" "$(find "$TEST_HOME" | sort)" "no scenario creates anything in the home"
pass "across every scenario the board CLI and gh stubs recorded zero calls"

# --- Live guard: an open card that only appears on the second list page -------
GUARD="$TMP_ROOT/fix-guard"; mkdir -p "$GUARD"
jq -cn --argjson items "[$ITEM21]" '{ok: true, result: {botId: "'"$BOT_ID"'", botName: "Test Bot", counts: {waiting: 1, needs_you: 1}, items: $items, nextCursor: "c2"}}' > "$GUARD/list.first.json"
jq -cn --argjson items "[$ITEM13]" '{ok: true, result: {botId: "'"$BOT_ID"'", botName: "Test Bot", counts: {waiting: 1, needs_you: 1}, items: $items, nextCursor: null}}' > "$GUARD/list.c2.json"
show_page "$ITEM21" "$EV_SHORT" null > "$GUARD/show.21.first.json"
show_page "$ITEM13" "$EVENTS13_P1" '"e50"' > "$GUARD/show.13.first.json"
show_page "$ITEM13" "$EVENTS13_P2" null > "$GUARD/show.13.e50.json"
guard_out=$(PATH="$STUB_DIR:$PATH" ORCA_STUB_FIX="$GUARD" ORCA_STUB_LOG="$TMP_ROOT/guard-orca.log" \
  FM_TEST_KEEP_AMBIENT_ENV=1 FM_ORCA_BOARD_LIVE=1 FM_ORCA_BOARD_LIVE_BOT="Test Bot" \
  bash "$ROOT/tests/fm-orca-board-live-e2e.test.sh" 2>&1) \
  || fail "the live guard missed an open card that is only on the second list page: $guard_out"
assert_contains "$guard_out" "open cards checked=1" "the live guard checked the second-page card"
pass "the live guard reads every list page before choosing its open card"

printf 'fm-orca-board: all scenarios passed\n'
