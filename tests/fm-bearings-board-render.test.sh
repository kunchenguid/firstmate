#!/usr/bin/env bash
# Behavior tests for the shipped bearings board renderer
# (.agents/skills/bearings/assets/board-template.html), exercised through a real
# `fm-bearings-board.sh build` and then executed under the minimal DOM shim in
# tests/assets/board-render-harness.mjs. The assertions are on what the page
# renders - the totals, decision cards, and fleet rows -
# never on the template's source text.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BOARD="$ROOT/bin/fm-bearings-board.sh"
HARNESS="$ROOT/tests/assets/board-render-harness.mjs"
TMP_ROOT=$(fm_test_tmproot fm-bearings-board-render)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v node >/dev/null 2>&1 || { echo "skip: node not found"; exit 0; }

make_home() {  # <name>
  local home="$TMP_ROOT/$1" fakebin
  # A build starts a listener for the board it publishes. Registered with
  # tests/lib.sh, not with a shell array: make_home runs inside a command
  # substitution, where an array append never reaches the caller.
  fm_test_track_procevent_home "$home" "$home/procevent-claims"
  mkdir -p "$home/state" "$home/data" "$home/lavish-state"
  fakebin=$(fm_fakebin "$home")
  # The build proves the board session is live before it arms anything, so the
  # stub reports the opened shape the real lavish-axi emits, and records that
  # session in this home's own store. The listener resolves its server from that
  # store; the machine-wide default has no session for this board.
  cat > "$fakebin/lavish-axi" <<'SH'
#!/usr/bin/env bash
case "${1-}" in
  --version) printf '0.1.80\n' ;;
  '')
    printf 'sessions[1]{file,status,url,pending_prompts}:\n'
    [ ! -s "$FM_HOME/lavish-open" ] \
      || printf '  %s,open,"http://127.0.0.1:4387/session/0123456789abcdef",0\n' "$(cat "$FM_HOME/lavish-open")"
    ;;
  poll)
    # The build's listening sample can land before this process resolves a
    # session. Recording entry makes that gap observable: a claim that dies
    # without reaching poll is not a listener.
    printf 'entered\n' > "$FM_HOME/stub-poll"
    # Bounded, so a listener that escapes its test stops on its own.
    while [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do sleep 1; done
    exit 75
    ;;
  *)
    real=$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")
    printf '%s\n' "$real" > "$FM_HOME/lavish-open"
    jq -n --arg file "$real" \
      '{sessions:{"0123456789abcdef":{file:$file,url:"http://127.0.0.1:4387/session/0123456789abcdef"}}}' \
      > "$LAVISH_AXI_STATE_DIR/state.json"
    printf 'session:\n  status: opened\n'
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/lavish-axi"
  printf '%s\n' "$home"
}

# The build treats a claimed runner as listening before that runner resolves a
# Lavish session. Wait until the stub poll is entered or the source is no longer
# live, and require both: a claim that dies in the gap is the flake.
require_listener_reached_poll() {  # <home>
  local home=$1 i=0 owner=''
  while [ "$i" -lt 40 ]; do
    i=$((i + 1))
    owner=$(PATH="$home/fakebin:$PATH" FM_HOME="$home" \
      FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
      FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
      LAVISH_AXI_STATE_DIR="$home/lavish-state" \
      "$ROOT/bin/fm-procevent.sh" list 2>/dev/null \
      | awk 'NR > 1 { print $3; exit }')
    if [ -s "$home/stub-poll" ] && [ "$owner" = live ]; then
      return 0
    fi
    case "$owner" in
      none|orphaned)
        if [ -s "$home/stub-poll" ]; then
          fail "the board listener reached the Lavish poll and then exited (owner: $owner)"
        fi
        fail "the board listener exited before it reached the Lavish poll (owner: $owner)"
        ;;
    esac
    sleep 0.05
  done
  fail "the board listener did not reach the Lavish poll (owner: ${owner:-none})"
}

NOW_UTC=$(date -u +%Y-%m-%dT%H:%M:%SZ)

# Build (serve, bind and arm) the board from a composed payload whose
# Captain's Call cards and Charted Next rows are <calls-json> and
# <charted-json>; the in-flight view comes from the home's own records.
render_board() {  # <home> <charted-json> [charted_warning_more] [calls-json]
  local home=$1 data="$1/payload.json"
  jq -n --arg now "$NOW_UTC" --argjson charted "$2" --argjson warning_more "${3:-0}" --argjson calls "${4:-[]}" '{
    schema:"fm-bearings-board.v1", home:"render-home", generated:$now,
    prs_live:false, captains_call:$calls, underway:[], landed:[],
    charted:$charted, charted_warning_more:$warning_more}' > "$data"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    LAVISH_AXI_STATE_DIR="$home/lavish-state" \
    FM_BEARINGS_NOW="$NOW_UTC" \
    "$BOARD" build "$data" >/dev/null || fail "the board did not build"
  require_listener_reached_poll "$home"
  node "$HARNESS" "$home/.lavish/bearings-board.html" \
    || fail "the built board could not be rendered"
}

# Render (no session) a payload whose in-flight view is supplied as <flight-json>.
render_flight() {  # <home> <flight-json> [composed-charted-json] [choice-label]
  local home=$1
  jq -n --arg now "$NOW_UTC" --argjson flight "$2" --argjson charted "${3:-[]}" '{
    schema:"fm-bearings-board.v1", home:"render-home", generated:$now, prs_live:false,
    captains_call:[], underway:[], landed:[], charted:$charted,
    inflight:({generated:$now, items:[], needs_you:[]} + $flight)}' > "$home/flight.json"
  FM_HOME="$home" "$BOARD" render "$home/flight.json" "$home/flight.html" >/dev/null \
    || fail "the in-flight board did not render"
  node "$HARNESS" "$home/flight.html" ${4:+"$4"} || fail "the in-flight board could not be rendered"
}

# Render (no session) with the in-flight view generated from the home's records.
render_home() {  # <home> [choice-label]
  local home=$1
  printf '%s\n' '{"schema":"fm-bearings-board.v1","home":"test","generated":"2026-11-11T20:00:00Z","prs_live":false,"captains_call":[],"underway":[],"landed":[],"charted":[]}' > "$home/data.json"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_BEARINGS_NOW="${RENDER_NOW:-2026-11-11T20:00:00Z}" "$BOARD" render "$home/data.json" "$home/page.html" >/dev/null \
    || fail "the home board did not render"
  node "$HARNESS" "$home/page.html" ${2:+"$2"} || fail "the home board could not be rendered"
}

stat() {  # <render-json> <label>
  printf '%s' "$1" | jq -r --arg label "$2" '.stats[] | select(.label == $label) | .n'
}

test_a_warning_row_reads_as_a_repair_not_as_queued_work() {
  local home out
  home=$(make_home warning-badge)
  printf '## In flight\n## Queued\n- [ ] real-queued - Queued work (repo: sample) (since 2026-11-01)\n## Done\n' > "$home/data/backlog.md"
  out=$(render_board "$home" '[
    {"id":"main-inventory","repo":"sample","title":"Main inventory integrity","reason":"main inventory","dispatchable":false,"kind":"warning"}
  ]')
  printf '%s' "$out" | jq -e '
    .error == "" and (.charted | length) == 2
      and (.charted[0] | .title == "Queued work" and .badges == [] and .pickable == true
        and .sub == "sample")
      and (.charted[1] | .title == "Main inventory integrity"
        and [.badges[] | .text] == ["needs repair"] and [.badges[] | .tone] == ["danger"]
        and .pickable == false)
  ' >/dev/null || fail "a warning row did not read differently from queued work: $out"
  pass "a warning row badges needs repair while queued work is pickable"
}

test_warnings_are_excluded_from_the_charted_next_count() {
  local home out
  home=$(make_home warning-count)
  out=$(render_flight "$home" '{"charted":[{"id":"queued-one","repo":"sample","title":"One","reason":"","dispatchable":true}]}' '[
    {"id":"warn-one","repo":"sample","title":"Home unreadable","reason":"current home state unavailable","dispatchable":false,"kind":"warning"},
    {"id":"warn-two","repo":"sample","title":"Inventory mismatch","reason":"main inventory","dispatchable":false,"kind":"warning"}
  ]')
  [ "$(stat "$out" "charted next")" = 1 ] || fail "the charted next tally counted alarms as queued work: $out"
  printf '%s' "$out" | jq -e '(.charted | length) == 3' >/dev/null \
    || fail "excluding warnings from the count also dropped their rows: $out"
  pass "the charted next count counts queued work only, and still renders warnings"
}

test_a_board_of_only_warnings_still_reports_nothing_queued() {
  local home out
  home=$(make_home warning-only)
  out=$(render_flight "$home" '{"charted":[]}' '[
    {"id":"warn-only","repo":"sample","title":"Home unreadable","reason":"current home state unavailable","dispatchable":false,"kind":"warning"}
  ]')
  [ "$(stat "$out" "charted next")" = 0 ] || fail "a warning-only board claimed queued work: $out"
  printf '%s' "$out" | jq -e '.empty == ["Nothing is queued."] and (.charted | length) == 1' >/dev/null \
    || fail "a warning-only board hid the warning or the empty state: $out"
  pass "a warning-only board reports nothing queued and still shows the warning"
}

test_omitted_warnings_never_count_as_more_queued() {
  local home out
  home=$(make_home warning-more)
  out=$(render_board "$home" '[
    {"id":"warn-visible","repo":"sample","title":"Home unreadable","reason":"current home state unavailable","dispatchable":false,"kind":"warning"}
  ]' 1)
  [ "$(stat "$out" "charted next")" = 0 ] || fail "an omitted warning was counted as queued work: $out"
  printf '%s' "$out" | jq -e '
    .empty == ["Nothing is queued."]
      and .more == ["+1 more repair warning - ask firstmate for the full chart"]
  ' >/dev/null || fail "an omitted warning was labeled as more queued: $out"
  pass "omitted warnings remain separate from queued work"
}

test_charted_next_reads_newest_filed_first() {
  local home out rows
  home=$(make_home charted-order)
  rows=$(jq -n '[range(0; 8) as $i | {id:("later-\($i)"),repo:"sample",title:"Filed day \($i + 1)",reason:"",dispatchable:true,
      filed:("2026-06-0\($i + 1)")}]
    + [{id:"undated",repo:"sample",title:"Undated",reason:"",dispatchable:true},
       {id:"blocked",repo:"sample",title:"Not yet",reason:"after the cutover",dispatchable:false,filed:"2026-08-14T09:30:00Z"}]')
  out=$(render_flight "$home" "$(jq -n --argjson rows "$rows" '{charted:$rows}')")
  printf '%s' "$out" | jq -e '
    [.charted[] | .title] == ["Not yet","Filed day 8","Filed day 7","Filed day 6","Filed day 5","Filed day 4",
      "Filed day 3","Filed day 2","Filed day 1","Undated"]
      and .more == []
      and (.charted[0] | [.badges[] | .text] == ["waiting"] and .pickable == false and (.sub | contains("after the cutover")))
      and (.charted[1] | .sub == "sample")
  ' >/dev/null || fail "charted next was not newest filed first with undated rows last: $out"
  [ "$(stat "$out" "charted next")" = 10 ] || fail "charted next count missed rows: $out"
  pass "charted next renders newest filed first with undated rows last"
}

test_full_snapshot_question_reaches_the_rendered_decision() {
  local home a b reason snapshot calls out
  home=$(make_home full-decision-question)
  a='A: retain the existing workflow through the complete staged verification and preserve all current integrations until each dependency has reported its result.'
  b='B: defer the independent migration until the remaining review has finished, keeping the full fallback route and the final café / 東京 approval.'
  reason="Which route should proceed? $a $b"
  cat > "$home/data/backlog.md" <<EOF
## In flight

## Queued
- [ ] scope-call - Choose rollout scope (repo: sample) (kind: captain) (hold: $reason) (hold-kind: captain)

## Done
EOF
  snapshot=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-bearings-snapshot.sh" --json) \
    || fail "the decision snapshot failed"
  calls=$(printf '%s' "$snapshot" | jq '[.decisions_open[] | {
    key:.key,type:"decision",repo:"sample",title:"Rollout scope",decide:.question,
    options:[{value:"a",label:"Retain the workflow"},{value:"b",label:"Defer the migration"}]}]')
  out=$(render_board "$home" '[]' 0 "$calls")
  printf '%s' "$out" | jq -e --arg question "Choose rollout scope: $reason" --arg a "$a" --arg b "$b" '
    .error == "" and (.captains_call | length) == 1
      and (.captains_call[0] | contains($question) and contains($a) and contains($b)
        and contains("Retain the workflow") and contains("Reconcile"))
      and ([.stats[] | select(.label == "need you") | .n] == [1])
  ' >/dev/null || fail "the rendered call lost its full question or final option: $out"
  pass "the complete snapshot question and options reach the decision card"
}

test_the_board_day_is_the_local_date() {
  local home out
  home=$(make_home local-day)
  cat > "$home/data/backlog.md" <<'BACKLOG'
## In flight
## Queued
- [ ] tomorrow - Recheck tomorrow (hold: Recheck the box. A. Keep B. Drop) (hold-kind: captain) (hold-until: 2026-11-28)
## Done
- [x] shipped - Shipped this evening (repo: sample) (merged 2026-11-27) https://example.org/sample/pull/7
BACKLOG
  # 02:00 UTC on Nov 28 is still the evening of Nov 27 in Denver.
  out=$(TZ=America/Denver RENDER_NOW=2026-11-28T02:00:00Z render_home "$home")
  printf '%s' "$out" | jq -e '
    .error == "" and .captains_call == []
      and (.landed | length == 1) and (.landed[0] | .sub == "sample · merged Nov 27" and .pr == "https://example.org/sample/pull/7")
  ' >/dev/null || fail "the board day turned over at UTC midnight: $out"
  out=$(TZ=America/Denver RENDER_NOW=2026-11-28T08:00:00Z render_home "$home")
  printf '%s' "$out" | jq -e '(.captains_call[0] | contains("Recheck tomorrow") and contains("Keep"))' >/dev/null \
    || fail "the dated call did not open on its local day: $out"
  pass "dated holds and recent completions follow the local date, not UTC"
}

test_recently_landed_lists_the_kept_completions_newest_first() {
  local home out
  home=$(make_home landed)
  {
    printf '## In flight\n## Done\n'
    for i in 1 2 3 4 5 6 7 8; do
      printf -- '- [x] done-%s - Finished task %s (repo: sample) (reported 2026-11-0%s)\n' "$i" "$i" "$i"
    done
  } > "$home/data/backlog.md"
  out=$(render_home "$home")
  printf '%s' "$out" | jq -e '
    .error == "" and ([.stats[] | select(.label == "landed recently") | .n] == [8])
      and ([.landed[] | .title] == ["Finished task 8","Finished task 7","Finished task 6","Finished task 5",
        "Finished task 4","Finished task 3","Finished task 2","Finished task 1"])
      and .landed[0].sub == "sample · report delivered Nov 8"
  ' >/dev/null || fail "recently landed did not list kept completions newest first: $out"
  pass "recently landed lists the kept completions newest first, past today"
}

test_underway_rows_use_captured_status_and_metadata() {
  local home out
  home=$(make_home rows)
  printf '## In flight\n- [ ] trial-run - Trial the service\n## Done\n' > "$home/data/backlog.md"
  fm_write_meta "$home/state/trial-run.meta" "project=/work/repos/sample" "kind=ship" "harness=codex" "model=test-model" \
    "pr=https://example.org/sample/pull/42" "worktree=$home/missing"
  cat > "$home/state/trial-run.status" <<'STATUS'
resolved [key=one] [at=1794400000]: answered: use the fixture
paused [at=1794400060]: Running offline checks on branch fm/trial-run until 2026-11-11T18:00Z
STATUS
  out=$(render_home "$home")
  printf '%s' "$out" | jq -e '.error == "" and (.underway | length == 1) and (.underway[0] |
    .title == "Trial the service" and [.badges[] | .tone] == ["danger"] and [.badges[] | .text] == ["paused"]
    and (.sub | contains("last reported: Running offline checks on branch fm/trial-run")
      and contains("test-model · sample · ") and contains("past promised return") and (contains("/work/repos") | not))
    and (.lines | contains("Firstmate answered its question")) and .pr == "https://example.org/sample/pull/42")' >/dev/null \
    || fail "captured pause, promised return, answer, branch or identity lost: $out"
  pass "an underway row shows the recorded pause, overdue promise, answer, model, repo, branch and PR"
}

test_merge_choice_queues_one_key_and_deals_the_next_card() {
  local home out
  home=$(make_home merge-click)
  cat > "$home/data/backlog.md" <<'BACKLOG'
## In flight
- [ ] trial - Trial the service (repo: sample) (kind: ship)
## Queued
- [ ] region - Choose the region (repo: sample) (kind: captain) (hold: Where first? A. Start east B. Start west) (hold-kind: captain)
- [ ] later - Future trial (hold: Park it until requested) (hold-kind: captain)
## Done
BACKLOG
  fm_write_meta "$home/state/trial.meta" "kind=ship" "yolo=off" "worktree=$home/missing" "project=sample" "pr=https://example.org/sample/pull/42"
  printf 'done [at=1794400000]: PR https://example.org/sample/pull/42 checks green\n' > "$home/state/trial.status"
  out=$(render_home "$home" "Merge now") || fail "merge choice failed"
  printf '%s' "$out" | jq -e '.error == ""
    and (.captains_call | length == 2)
    and (.captains_call[0] | contains("Worker reported green checks") and contains("Hold for now") and contains("Not now, ask tomorrow"))
    and (.captains_call[1] | contains("Choose the region") and contains("Start east") and contains("Start west") and contains("Reconcile"))
    and ([.stats[] | select(.label == "need you") | .n] == [2])
    and .queued[0].tag == "choice" and (.queued | length == 1)
    and .queued[0].data == {schema:"fm-bearings-answer.v1",question:"merge.trial",selection:"merge",note:""}' >/dev/null \
    || fail "merge key, next card or parked hold wrong: $out"
  out=$(render_home "$home" "Not now, ask tomorrow") || fail "deferral choice failed"
  printf '%s' "$out" | jq -e '.queued[0].data.selection == "tomorrow" and .queued[0].data.question == "merge.trial"' >/dev/null \
    || fail "deferral became a merge: $out"
  pass "picking a merge choice and queueing it sends the exact merge answer; the next card waits"
}

test_a_composed_merge_card_stays_off_a_pr_only_its_owner_can_merge() {
  local home out
  home=$(make_home owner-merge)
  jq -n --arg now "$NOW_UTC" '
    def card($id): {key:("merge." + $id),type:"merge",repo:"sample",title:("Fix " + $id),
      pr_url:("https://github.com/acme/" + $id + "/pull/1"),risk:"low",
      options:[{value:"merge",label:"Merge now"},{value:"hold",label:"Hold for now"}]};
    def tile($id; $owner): {id:$id,title:("Fix " + $id),state:"Waiting",repo:"sample",doing:"Checks green",
      model:null,harness:"claude",pr_url:("https://github.com/acme/" + $id + "/pull/1"),
      answered:null,at:null,promised:null,lines:[],awaiting_owner_merge:$owner};
    {schema:"fm-bearings-board.v1",home:"render-home",generated:$now,prs_live:false,
     captains_call:[card("upstream"),card("local")],underway:[],landed:[],charted:[],
     inflight:{generated:$now,items:[],needs_you:[],calls:[],
       workers:[tile("upstream"; true),tile("local"; false)]}}' > "$home/owner.json"
  FM_HOME="$home" "$BOARD" render "$home/owner.json" "$home/owner.html" >/dev/null \
    || fail "the owner-merge board did not render"
  out=$(node "$HARNESS" "$home/owner.html") || fail "the owner-merge board could not be rendered"
  printf '%s' "$out" | jq -e '.error == "" and (.captains_call | length == 1)
    and (.captains_call[0] | contains("Fix local") and (contains("Fix upstream") | not))
    and (.underway | any(.title == "Fix upstream"))' >/dev/null \
    || fail "a composed merge card was offered for a PR only its owner can merge: $out"
  pass "a composed merge card stays off a PR only the repository owner can merge"
}

test_merge_choice_queues_one_key_and_deals_the_next_card
test_a_composed_merge_card_stays_off_a_pr_only_its_owner_can_merge
test_underway_rows_use_captured_status_and_metadata
test_full_snapshot_question_reaches_the_rendered_decision
LONG_TITLE="Make the 'Already packed with serial' pack-screen warning readable on the smallest handheld scanner we support"
LONG_REASON="Queued, nothing blocking, waiting on the scanner vendor to confirm which firmware ships next quarter"
long_charted() {
  jq -cn --arg title "$LONG_TITLE" --arg reason "$LONG_REASON" '[
    {id:"long-gate",repo:"packsmith-app",title:$title,reason:$reason,dispatchable:true},
    {id:"long-warning",repo:"packsmith-app",title:("Repair: " + $title),reason:$reason,dispatchable:false,kind:"warning"}
  ]'
}

render_long_charted() {
  local rows
  rows=$(long_charted)
  render_flight "$1" "$(jq -c '{charted:[.[] | select(.dispatchable)]}' <<< "$rows")" \
    "$(jq -c '[.[] | select(.kind == "warning")]' <<< "$rows")"
}

test_a_long_charted_row_renders_its_full_title_and_reason() {
  local home out
  home=$(make_home charted-long)
  out=$(render_long_charted "$home")
  printf '%s' "$out" | jq -e --arg title "$LONG_TITLE" --arg reason "$LONG_REASON" '
    (.charted | length) == 2
      and (.charted[0] | .title == $title and .sub == ($reason + " · packsmith-app")
        and .pickable)
      and (.charted[1] | .title == ("Repair: " + $title)
        and .sub == ($reason + " · packsmith-app"))
  ' >/dev/null || fail "a long charted row did not render its full title and reason: $out"
  pass "a long charted row renders its full title and reason text"
}

find_chrome() {
  local c
  for c in "${FM_TEST_CHROME:-}" google-chrome google-chrome-stable chromium chromium-browser \
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"; do
    [ -n "$c" ] || continue
    if command -v "$c" >/dev/null 2>&1; then command -v "$c"; return 0; fi
  done
  return 1
}

# Lay the built board out in a real browser at phone and desktop widths and
# measure every Charted Next title and reason line: none may clip its text, and
# the long ones must wrap rather than stay on one line.
test_a_long_charted_row_wraps_instead_of_clipping_in_a_browser() {
  local home chrome probe width dom measured
  if ! chrome=$(find_chrome); then
    echo "skip: no Chrome or Chromium found for the Charted Next layout check (set FM_TEST_CHROME)"
    return 0
  fi
  home=$(make_home charted-layout)
  render_long_charted "$home" >/dev/null
  probe="$home/probe.html"
  awk '{ sub(/<\/body>/, "<script>window.addEventListener(\"load\", function () { var rows = []; document.querySelectorAll(\"#bb-charted .bb-row\").forEach(function (r) { var line = function (c) { var n = r.querySelector(c); return {clipped: n.scrollWidth > n.clientWidth, height: n.getBoundingClientRect().height, lineHeight: parseFloat(getComputedStyle(n).lineHeight)}; }; rows.push({title: line(\".bb-row__title\"), sub: line(\".bb-row__sub\"), right: r.getBoundingClientRect().right}); }); var p = document.createElement(\"pre\"); p.id = \"layout-probe\"; p.textContent = JSON.stringify({rows: rows, viewport: document.documentElement.clientWidth, pageWidth: document.documentElement.scrollWidth}); document.body.appendChild(p); });</script></body>"); print }' \
    "$home/flight.html" > "$probe"
  for width in 500 1280; do
    dom=$("$chrome" --headless=new --user-data-dir="$home/chrome-profile" --no-sandbox --disable-gpu --hide-scrollbars \
      --virtual-time-budget=5000 --window-size="$width,1200" --dump-dom "file://$probe" 2>/dev/null) \
      || fail "Chrome could not lay out the board at width $width"
    measured=$(printf '%s' "$dom" | node -e '
      let s = ""; process.stdin.on("data", (d) => (s += d)).on("end", () => {
        const m = s.match(/<pre id="layout-probe">([\s\S]*?)<\/pre>/);
        const unescape = (t) => t.replace(/&quot;/g, "\"").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&amp;/g, "&");
        process.stdout.write(m ? unescape(m[1]) : "");
      });')
    [ -n "$measured" ] || fail "the layout probe did not report at width $width"
    printf '%s' "$measured" | jq -e '
      (.rows | length) == 2
        and all(.rows[]; (.title.clipped | not) and (.sub.clipped | not))
        and all(.rows[]; .title.height > (.title.lineHeight * 1.5))
        and all(.rows[]; .right <= $vw) and .pageWidth <= .viewport
    ' --argjson vw "$width" >/dev/null \
      || fail "a long charted row clipped or failed to wrap at width $width: $measured"
  done
  pass "a long charted row wraps its full text at phone and desktop widths in a browser"
}

test_a_long_charted_row_renders_its_full_title_and_reason
test_a_long_charted_row_wraps_instead_of_clipping_in_a_browser
test_the_board_day_is_the_local_date
test_recently_landed_lists_the_kept_completions_newest_first
test_charted_next_reads_newest_filed_first
test_a_warning_row_reads_as_a_repair_not_as_queued_work
test_warnings_are_excluded_from_the_charted_next_count
test_a_board_of_only_warnings_still_reports_nothing_queued
test_omitted_warnings_never_count_as_more_queued
