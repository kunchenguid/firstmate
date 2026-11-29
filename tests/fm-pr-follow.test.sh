#!/usr/bin/env bash
# Explicit PR follows through the public CLI and real outcome store, with local forge reads.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-pr-follow)
home="$TMP_ROOT/home"
mkdir -p "$home/state" "$home/data" "$home/config" "$TMP_ROOT/tools"
export FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config"
export FM_FOLLOW_FIXTURE="$TMP_ROOT/forge.json" FM_FOLLOW_READS="$TMP_ROOT/reads"
export PATH="$TMP_ROOT/tools:$PATH"
cat > "$TMP_ROOT/tools/gh" <<'SH'
#!/usr/bin/env bash
printf 'read\n' >> "$FM_FOLLOW_READS"
case "$*" in
  *'--json state --jq .state') jq -r .state "$FM_FOLLOW_FIXTURE" ;;
  *) cat "$FM_FOLLOW_FIXTURE" ;;
esac
SH
cp "$TMP_ROOT/tools/gh" "$TMP_ROOT/tools/glab"
chmod +x "$TMP_ROOT/tools/gh" "$TMP_ROOT/tools/glab"
follow() { bash "$ROOT/bin/fm-pr-follow.sh" "$@"; }
surface() {
  printf '%s\n' "$$" > "$home/state/.lock"
  rm -f "$home/state/.lock-session"
  if [ "$1" = claude-calm ]; then
    printf 'follow-test\n' > "$home/state/.lock-session"
    jq -n --arg owner "$$" --argjson now "$(date +%s)" \
      '{surface:"claude-calm",owner:$owner,session:"follow-test",epoch:$now}' > "$home/state/.pr-follow-surface"
  else
    jq -n --arg owner "$$" --argjson now "$(date +%s)" --arg surface "$1" \
      '{surface:$surface,owner:$owner,epoch:$now}' > "$home/state/.pr-follow-surface"
  fi
}
fixture() {
  jq -n --arg state "$1" --arg head "${2:-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa}" \
    --arg conclusion "${3:-SUCCESS}" --arg review "${4:-APPROVED}" \
    '{state:$state,headRefOid:$head,reviewDecision:$review,statusCheckRollup:[{name:"test",status:"COMPLETED",conclusion:$conclusion,startedAt:"2026-11-19T00:00:00Z"}]}' > "$FM_FOLLOW_FIXTURE"
}
url=https://github.com/example/project/pull/1
fixture OPEN
surface pi
if follow add "$url" --requested 'Tell me when this changes' > "$TMP_ROOT/out" 2>&1; then fail 'default-off enrollment succeeded'; fi
[ ! -e "$FM_FOLLOW_READS" ] || fail 'default-off enrollment read the forge'
touch "$home/config/pr-follow"
follow add "$url" --requested 'Tell me when this changes' > "$TMP_ROOT/out"
[ -f "$home/data/pr-follows.json" ] || fail 'follow is not durable'
[ ! -e "$home/state/named-pr.meta" ] || fail 'following fabricated a task'
[ ! -s "$home/state/branch-outcomes.jsonl" ] || fail 'baseline notified'

fixture MERGED
follow poll
follow poll
[ "$(jq -s length "$home/state/branch-outcomes.jsonl")" = 1 ] || fail 'merge was not reported once'
jq -e --arg url "$url" '.verdict == "notice" and (.summary | contains("MERGED") and contains($url))' "$home/state/branch-outcomes.jsonl" >/dev/null || fail 'merge outcome missing'
[ ! -s "$home/state/.wake-queue" ] || fail 'taskless merge woke the model'
FM_HOME="$home" bash "$ROOT/bin/fm-branch-outcome.sh" mark-read --through 1
[ -z "$(bash "$ROOT/bin/fm-branch-outcome.sh" unprocessed)" ] || fail 'notice asks for a processing turn'
[ -n "$(bash "$ROOT/bin/fm-branch-outcome.sh" notices)" ] || fail 'model cursor consumed an unseen direct notice'
bash "$ROOT/bin/fm-branch-outcome.sh" mark-notices --through 1
[ -z "$(bash "$ROOT/bin/fm-branch-outcome.sh" notices)" ] || fail 'displayed notice remains pending'
seq=$(bash "$ROOT/bin/fm-branch-outcome.sh" append --task fleet --verdict notice \
  --wake "$(jq -r .wake "$home/state/branch-outcomes.jsonl")" --summary "MERGED: $url")
[ "$seq" = 1 ] || fail 'retry after interrupted baseline save duplicated the notice'
pass 'taskless merge reaches the outcome store once without a processing request'

follow remove "$url"
fixture OPEN
follow add "$url" --requested 'Follow closure' >/dev/null
fixture CLOSED
follow poll
[ "$(jq -s length "$home/state/branch-outcomes.jsonl")" = 2 ] || fail 'closed outcome missing'
jq -s -e '.[1].summary | contains("CLOSED")' "$home/state/branch-outcomes.jsonl" >/dev/null
pass 'closed without merging is an outcome'

follow remove "$url"
fixture OPEN
follow add "$url" --requested 'Follow checks and review' >/dev/null
fixture OPEN bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb FAILURE
follow poll
follow poll
[ "$(jq -s length "$home/state/branch-outcomes.jsonl")" = 3 ] || fail 'new-head failure not reported once'
jq -s -e '.[2].summary | contains("FAILURE") and contains("bbbbbbb")' "$home/state/branch-outcomes.jsonl" >/dev/null
fixture OPEN bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb SUCCESS
jq '.statusCheckRollup += [{name:"test",status:"COMPLETED",conclusion:"FAILURE",startedAt:"2026-11-18T00:00:00Z"}]' "$FM_FOLLOW_FIXTURE" > "$TMP_ROOT/next"
mv "$TMP_ROOT/next" "$FM_FOLLOW_FIXTURE"
follow poll
[ "$(jq -s length "$home/state/branch-outcomes.jsonl")" = 3 ] || fail 'old failed run overrode a passing rerun'
fixture OPEN bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb FAILURE
follow poll
[ "$(jq -s length "$home/state/branch-outcomes.jsonl")" = 4 ] || fail 'green-to-red recurrence lost'
fixture OPEN bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb FAILURE CHANGES_REQUESTED
follow poll
[ "$(jq -s length "$home/state/branch-outcomes.jsonl")" = 5 ] || fail 'requested changes not reported'
pass 'checks and review transitions preserve forge words and suppress unchanged reads'

jq '.statusCheckRollup += [{name:"lint",status:"COMPLETED",conclusion:"FAILURE",startedAt:"2026-11-19T00:00:00Z"}]' "$FM_FOLLOW_FIXTURE" > "$TMP_ROOT/next"
mv "$TMP_ROOT/next" "$FM_FOLLOW_FIXTURE"
follow poll
[ "$(jq -s length "$home/state/branch-outcomes.jsonl")" = 6 ] || fail 'a second check that newly fails on the same commit was not reported'
jq -s -e '.[5].summary | contains("lint: FAILURE")' "$home/state/branch-outcomes.jsonl" >/dev/null || fail 'newly failing check is not named'
fixture OPEN bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb FAILURE CHANGES_REQUESTED
follow poll
[ "$(jq -s length "$home/state/branch-outcomes.jsonl")" = 6 ] || fail 'a partial check recovery repeated the still-failing check'
jq -e '.follows[0].observation.checks | map(.name) == ["test"]' "$home/data/pr-follows.json" >/dev/null || fail 'partial recovery did not advance the baseline'
fixture OPEN dddddddddddddddddddddddddddddddddddddddd SUCCESS CHANGES_REQUESTED
follow poll
[ "$(jq -s length "$home/state/branch-outcomes.jsonl")" = 6 ] || fail 'a push repeated an unchanged requested-changes review'
fixture OPEN dddddddddddddddddddddddddddddddddddddddd SUCCESS APPROVED
follow poll
fixture OPEN dddddddddddddddddddddddddddddddddddddddd SUCCESS CHANGES_REQUESTED
follow poll
[ "$(jq -s length "$home/state/branch-outcomes.jsonl")" = 7 ] || fail 'a new requested-changes review after approval was lost'
pass 'only a newly failing check name or a changed review value adds a line'

before=$(cksum < "$home/data/pr-follows.json")
printf 'not json\n' > "$FM_FOLLOW_FIXTURE"
follow poll
[ "$before" = "$(cksum < "$home/data/pr-follows.json")" ] || fail 'failed read advanced baseline'
reads=$(wc -l < "$FM_FOLLOW_READS")
rm "$home/config/pr-follow"
follow poll
[ "$reads" = "$(wc -l < "$FM_FOLLOW_READS")" ] || fail 'disabled poll read forge'
touch "$home/config/pr-follow"
surface codex
if follow add https://github.com/example/project/pull/2 --requested 'Follow this' > "$TMP_ROOT/out" 2>&1; then fail 'unsupported surface enrolled'; fi
assert_contains "$(< "$TMP_ROOT/out")" 'model-free outcome surface' 'missing clear surface refusal'
pass 'bad reads preserve evidence and disabled or unsupported homes do not enroll'

refused() {
  if follow add https://github.com/example/project/pull/2 --requested 'Follow this' > "$TMP_ROOT/out" 2>&1; then fail "$1 enrolled"; fi
  assert_contains "$(< "$TMP_ROOT/out")" 'model-free outcome surface' "$1 refusal is unclear"
}
surface pi
printf '1\n' > "$home/state/.lock"
refused 'a Pi heartbeat from another lock owner'
surface claude-calm
printf 'other-session\n' > "$home/state/.lock-session"
refused 'a Claude heartbeat from another session'
rm "$home/state/.lock-session"
refused 'a Claude heartbeat without the session sidecar'
pass 'a heartbeat from another owner or Claude session does not enroll'

surface claude-calm
fixture OPEN
follow remove "$url"
follow add "$url" --requested 'Follow my task PR' >/dev/null
printf 'kind=ship\npr=%s\n' "$url" > "$home/state/ship.meta"
fixture OPEN cccccccccccccccccccccccccccccccccccccccc FAILURE
[ -z "$(follow poll)" ] || fail 'task-owned failure also returned a duplicate check wake'
assert_contains "$(< "$home/state/.wake-queue")" "$url" 'task action is not durably queued'
pass 'task-owned failure still wakes supervision for action'
fixture MERGED
[ -z "$(follow poll)" ] || fail 'direct follow duplicated the task merge wake'
[ "$(bash "$ROOT/bin/fm-pr-poll.sh" --validated github "$url" github.com example/project 1)" = merged ] || fail 'task merge observer changed'
[ -f "$home/state/ship.meta" ] || fail 'direct follow removed task custody'

mr=https://gitlab.example/group/project/-/merge_requests/2
jq -n '{state:"opened",sha:"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",detailed_merge_status:"mergeable",head_pipeline:{status:"success",sha:"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}' > "$FM_FOLLOW_FIXTURE"
follow remove "$url"
follow add "$mr" --requested 'Follow this merge request' >/dev/null
count=$(jq -s length "$home/state/branch-outcomes.jsonl")
jq '.sha="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" | .head_pipeline.status="failed"' "$FM_FOLLOW_FIXTURE" > "$TMP_ROOT/next"
mv "$TMP_ROOT/next" "$FM_FOLLOW_FIXTURE"
follow poll
[ "$(jq -s length "$home/state/branch-outcomes.jsonl")" = "$count" ] || fail 'old GitLab pipeline attributed to a new head'
jq '.head_pipeline.sha=.sha' "$FM_FOLLOW_FIXTURE" > "$TMP_ROOT/next"
mv "$TMP_ROOT/next" "$FM_FOLLOW_FIXTURE"
follow poll
[ "$(jq -s length "$home/state/branch-outcomes.jsonl")" = "$((count + 1))" ] || fail 'current GitLab failure missing'
jq '.state="merged"' "$FM_FOLLOW_FIXTURE" > "$TMP_ROOT/next"
mv "$TMP_ROOT/next" "$FM_FOLLOW_FIXTURE"
follow poll
jq -s -e --arg url "$mr" '.[-1].summary | contains("merged") and contains($url)' "$home/state/branch-outcomes.jsonl" >/dev/null
pass 'GitLab follows use the shared observer and outcome store'

follow remove "$mr"
url=https://github.com/example/project/pull/3
fixture OPEN
follow add "$url" --requested 'Follow through interruptions' >/dev/null
export FM_FOLLOW_CRASH="$TMP_ROOT/crash-next-save" FM_FOLLOW_CRASH_URL="$url"
export FM_FOLLOW_REAL_MV
FM_FOLLOW_REAL_MV=$(command -v mv)
cat > "$TMP_ROOT/tools/mv" <<'SH'
#!/usr/bin/env bash
args=("$@")
if [ "$#" -ge 2 ] && [ -e "$FM_FOLLOW_CRASH" ]; then
  destination=${args[${#args[@]}-1]}
  source=${args[${#args[@]}-2]}
  if [ "$destination" = "$FM_DATA_OVERRIDE/pr-follows.json" ] &&
    jq -e --arg url "$FM_FOLLOW_CRASH_URL" 'any(.follows[]; .url == $url and .revision > 0)' "$source" >/dev/null; then
    rm -f "$FM_FOLLOW_CRASH"
    kill -TERM "$PPID"
    exit 1
  fi
fi
exec "$FM_FOLLOW_REAL_MV" "$@"
SH
chmod +x "$TMP_ROOT/tools/mv"
touch "$FM_FOLLOW_CRASH"
fixture OPEN bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb FAILURE
count=$(jq -s length "$home/state/branch-outcomes.jsonl")
if follow poll > "$TMP_ROOT/interrupted.out" 2>&1; then fail 'observer did not stop before baseline replacement'; fi
[ "$(jq -s length "$home/state/branch-outcomes.jsonl")" = "$((count + 1))" ] || fail 'interruption did not follow the actual outcome append'
jq -e --arg url "$url" '.follows[] | select(.url == $url) | .revision == 0 and .observation.head == "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"' "$home/data/pr-follows.json" >/dev/null || fail 'interrupted observer changed its baseline'
fixture OPEN cccccccccccccccccccccccccccccccccccccccc FAILURE
follow poll
follow poll
[ "$(jq -s length "$home/state/branch-outcomes.jsonl")" = "$((count + 2))" ] || fail 'recovery lost or duplicated the later observation'
jq -s -e '.[-1].summary | contains("ccccccc")' "$home/state/branch-outcomes.jsonl" >/dev/null || fail 'recovery did not report the new commit'
pass 'interruption after append cannot make a later observation reuse a different event key'

second=https://github.com/example/project/pull/4
fixture OPEN
follow add "$second" --requested 'Follow the slow forge too' >/dev/null
fixture MERGED
count=$(jq -s length "$home/state/branch-outcomes.jsonl")
[ -z "$(FM_CHECK_TIMEOUT=10 follow poll)" ] || fail 'a pass that ran out of time printed a model wake'
[ "$(jq -s length "$home/state/branch-outcomes.jsonl")" = "$((count + 1))" ] || fail 'a pass with no time to spare did not read exactly one follow'
[ -z "$(FM_CHECK_TIMEOUT=soon follow poll 2>&1)" ] || fail 'a non-numeric check timeout broke the resumed pass'
[ "$(jq -s length "$home/state/branch-outcomes.jsonl")" = "$((count + 2))" ] || fail 'the next pass did not resume at the follow it skipped'
jq -s -e --arg a "$url" --arg b "$second" '[.[-2:][].summary] | any(contains($a)) and any(contains($b))' "$home/state/branch-outcomes.jsonl" >/dev/null || fail 'the two passes did not cover both follows'
pass 'a pass out of time stops quietly after one follow and the next pass resumes'

if follow add "$url" > "$TMP_ROOT/out" 2>&1; then fail 'enrollment without request accepted'; fi
if follow add 'https://github.com/example/project/pull/1;touch-bad' --requested 'Follow this' > "$TMP_ROOT/out" 2>&1; then fail 'unsafe URL accepted'; fi
cp "$home/data/pr-follows.json" "$TMP_ROOT/safe.json"
rm "$home/data/pr-follows.json"
ln -s "$TMP_ROOT/safe.json" "$home/data/pr-follows.json"
if follow add "$url" --requested 'Follow this' > "$TMP_ROOT/out" 2>&1; then fail 'symlinked follow store accepted'; fi
pass 'enrollment requires explicit request, canonical URL, and a safe durable record'

# The session-local watch must work even with persistent following disabled,
# and never write to a home the session does not own.
watch_home="$TMP_ROOT/read-only-home"
mkdir -p "$watch_home/state" "$watch_home/data" "$watch_home/config"
printf 'other-owner\n' > "$watch_home/state/.lock"
export FM_WATCH_FIXTURES="$TMP_ROOT/watch-fixtures" FM_WATCH_STEP="$TMP_ROOT/watch-step"
mkdir "$FM_WATCH_FIXTURES"
cat > "$TMP_ROOT/tools/gh" <<'SH'
#!/usr/bin/env bash
set -eu
step=$(< "$FM_WATCH_STEP")
case "$1 $2" in
  'pr list')
    [ "$*" = "pr list --repo github.com/example/project --head ${FM_WATCH_HEAD:-fixes/retired} --state all --limit 100 --json url,headRefName" ] || exit 2
    list='[{"url":"https://github.com/example/project/pull/17","headRefName":"fixes/retired"}]'
    printf '%s\n' "${FM_WATCH_LIST:-$list}"
    ;;
  'pr view')
    case "$3" in https://github.com/example/project/pull/*) ;; *) exit 2 ;; esac
    fixture="$FM_WATCH_FIXTURES/${3##*/}-$step.json"
    [ -f "$fixture" ] || fixture="$FM_WATCH_FIXTURES/$step.json"
    cat "$fixture"
    ;;
  *) exit 2 ;;
esac
SH
cat > "$TMP_ROOT/tools/sleep" <<'SH'
#!/usr/bin/env bash
set -eu
step=$(< "$FM_WATCH_STEP")
next=$((step + 1))
[ "$next" -lt "$FM_WATCH_MAX_STEPS" ] || exit 42
if [ "$step" = 0 ] && [ "${FM_WATCH_APPEND:-0}" = 1 ]; then
  printf '%s\n' 'blocked [at=1]: dependency unavailable' 'working: resumed' \
    'needs-decision [key=route]: pick a route' 'failed: worker exited' \
    'paused: parked on review' >> "$FM_HOME/state/ship.status"
fi
if [ -x "$FM_WATCH_FIXTURES/hook" ]; then "$FM_WATCH_FIXTURES/hook" "$step"; fi
printf '%s\n' "$next" > "$FM_WATCH_STEP"
SH
chmod +x "$TMP_ROOT/tools/sleep"
watch() {
  printf '0\n' > "$FM_WATCH_STEP"
  FM_HOME="$watch_home" FM_STATE_OVERRIDE="$watch_home/state" FM_CONFIG_OVERRIDE="$watch_home/config" \
    FM_DATA_OVERRIDE="$watch_home/data" FM_WATCH_MAX_STEPS=10 follow watch --interval 1 --error-after 2 "$@"
}
watch_fixture() {
  jq -n --arg state "$2" --argjson draft "$3" --argjson checks "$4" --arg ref "${WATCH_REF:-fm/ship}" \
    '{state:$state,isDraft:$draft,statusCheckRollup:$checks,headRefName:$ref,
      headRefOid:"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      mergedAt:"2026-01-01T00:00:00Z",mergeCommit:{oid:"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}}' \
    > "$FM_WATCH_FIXTURES/$1.json"
}
watched=https://github.com/example/project/pull/17
ready='[{"name":"build","status":"COMPLETED","conclusion":"SUCCESS"},{"context":"lint","state":"SUCCESS"}]'
merged="WATCH MERGED $watched at=2026-01-01T00:00:00Z commit=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
green="WATCH READY $watched head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

watch_fixture 0 MERGED false '[]'
assert_equals "$merged" "$(watch "$watched")" 'already merged on first poll'
assert_equals 0 "$(< "$FM_WATCH_STEP")" 'already merged watch slept'
watch_fixture 0 OPEN false "$ready"
watch_fixture 1 OPEN false "$ready"
watch_fixture 2 MERGED false '[]'
assert_equals "$green"$'\n'"$merged" "$(watch "$watched")" 'already ready or repeated reports'
pass 'watch reports already-merged and already-ready immediately, and does not repeat ready'

watch_fixture 0 OPEN true "$ready"
watch_fixture 1 OPEN false '[]'
watch_fixture 2 OPEN false '[{"context":"lint","state":"PENDING"}]'
watch_fixture 3 OPEN false '[{"name":"build","status":"COMPLETED","conclusion":"ACTION_REQUIRED"},{"context":"lint","state":"PENDING"}]'
watch_fixture 4 OPEN false "$ready"
watch_fixture 5 CLOSED false '[]'
red="WATCH CHECK-FAILED $watched head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa build:ACTION_REQUIRED"
assert_equals "$red"$'\n'"$green"$'\n'"WATCH CLOSED $watched" "$(watch "$watched")" 'draft, zero checks, pending, failed, ready and closed'
pass 'watch waits for all checks, reports failure separately, and terminates on unmerged closure'

WATCH_REF=fixes/retired watch_fixture 0 MERGED false '[]'
assert_equals "$merged" "$(watch --task retired --repo https://github.com/example/project --branch fixes/retired)" 'deleted task records hide its merged PR'
printf 'done: PR %s checks green\npaused: parked on review\n' "$watched" > "$watch_home/state/ship.status"
watch_fixture 0 OPEN false "$ready"
watch_fixture 1 MERGED false '[]'
task_results=$green$'\nWATCH TASK blocked [at=1]: dependency unavailable\nWATCH TASK needs-decision [key=route]: pick a route\nWATCH TASK failed: worker exited\n'$merged
assert_equals "$task_results" "$(FM_WATCH_APPEND=1 watch --task ship)" 'quiet wait masked the PR or intervening actionable status'
pass 'watch resolves an archived task by branch and reads task events past a later pause'

watch_fixture 0 OPEN false "$ready"
for step in 1 2 3 5 6; do printf 'unreadable\n' > "$FM_WATCH_FIXTURES/$step.json"; done
watch_fixture 4 OPEN false "$ready"
watch_fixture 7 MERGED false '[]'
outage="WATCH ERROR cannot read $watched from github for 2 consecutive polls"
assert_equals "$green"$'\n'"$outage"$'\n'"$outage"$'\n'"$merged" "$(watch "$watched")" 'forge outage should alert once per streak and preserve observation'
assert_equals other-owner "$(< "$watch_home/state/.lock")" 'watch changed the fleet lock'
[ -z "$(find "$watch_home/data" "$watch_home/config" -type f)" ] || fail 'read-only watch created fleet records'
[ "$(find "$watch_home/state" -type f | wc -l | tr -d ' ')" = 2 ] || fail 'read-only watch wrote a status or notification record'
pass 'watch reports a bounded forge outage without writing fleet state'

cat > "$TMP_ROOT/tools/glab" <<'SH'
#!/usr/bin/env bash
set -eu
[ "$GITLAB_HOST" = gitlab.example ] || exit 2
[ "$*" = 'mr view 2 -R https://gitlab.example/group/sub/project -F json' ] || exit 2
cat "$FM_WATCH_FIXTURES/$(< "$FM_WATCH_STEP").json"
SH
mr=https://gitlab.example/group/sub/project/-/merge_requests/2
cat > "$FM_WATCH_FIXTURES/0.json" <<'JSON'
{"state":"opened","draft":false,"sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","head_pipeline":{"status":"success","sha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}}
JSON
jq '.head_pipeline.sha = .sha' "$FM_WATCH_FIXTURES/0.json" > "$FM_WATCH_FIXTURES/1.json"
jq '.state = "merged" | .merged_at = "2026-01-01T00:00:00Z" | .merge_commit_sha = .head_pipeline.sha' \
  "$FM_WATCH_FIXTURES/0.json" > "$FM_WATCH_FIXTURES/2.json"
assert_equals "WATCH READY $mr head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"$'\n'"WATCH MERGED $mr at=2026-01-01T00:00:00Z commit=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" \
  "$(watch "$mr")" 'GitLab must ignore the pipeline for an old head'
pass 'GitLab readiness uses the current head pipeline and reports authoritative merge details'

# GitHub keeps a cancelled run beside the rerun that replaced it; only the
# newest run of each check name decides readiness.
rerun='[{"name":"build","status":"COMPLETED","conclusion":"CANCELLED","startedAt":"2026-01-01T00:00:00Z"},
  {"name":"build","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-01-01T00:05:00Z"}]'
stale='[{"name":"build","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-01-01T00:00:00Z"},
  {"name":"build","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-01-01T00:05:00Z"}]'
watch_fixture 0 OPEN false "$rerun"
watch_fixture 1 OPEN false "$stale"
watch_fixture 2 MERGED false '[]'
assert_equals "$green"$'\n'"WATCH CHECK-FAILED $watched head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa build:FAILURE"$'\n'"$merged" \
  "$(watch "$watched")" 'a superseded check run decided readiness'
pass 'watch judges each GitHub check by its newest run'

split='[{"name":"test","workflowName":"CI","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-01-01T00:00:00Z"},
  {"name":"test","workflowName":"Release","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-01-01T00:05:00Z"}]'
watch_fixture 0 OPEN false "$split"
watch_fixture 1 MERGED false '[]'
assert_equals "WATCH CHECK-FAILED $watched head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa CI/test:FAILURE"$'\n'"$merged" \
  "$(watch "$watched")" 'a same-named job in another workflow hid a failing check'
pass 'watch judges same-named jobs from different workflows separately'

# An undated rerun cannot be proved older than the run it may replace, so it
# still decides readiness.
undated='[{"name":"build","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-01-01T00:00:00Z"},
  {"name":"build","status":"QUEUED"}]'
watch_fixture 0 OPEN false "$undated"
watch_fixture 1 MERGED false '[]'
assert_equals "$merged" "$(watch "$watched")" 'an undated pending rerun was hidden by an older passing run'
pass 'watch keeps an undated rerun blocking readiness'

# A PR the worker only mentions is not the task's PR, and pr= in metadata
# replaces any URL found another way.
other='{"state":"MERGED","isDraft":false,"statusCheckRollup":[],"headRefName":"fm/upstream-dep",
  "headRefOid":"cccccccccccccccccccccccccccccccccccccccc","mergedAt":"2026-01-01T00:00:00Z","mergeCommit":{"oid":"cccccccccccccccccccccccccccccccccccccccc"}}'
rm -f "$FM_WATCH_FIXTURES"/*.json
printf '%s\n' "$other" > "$FM_WATCH_FIXTURES/12-0.json"
printf 'blocked: waiting on https://github.com/example/project/pull/12 to land\n' > "$watch_home/state/detour.status"
cat > "$FM_WATCH_FIXTURES/hook" <<SH
#!/usr/bin/env bash
[ "\$1" = 0 ] && rm "$watch_home/state/detour.status"
exit 0
SH
chmod +x "$FM_WATCH_FIXTURES/hook"
rc=0; out=$(watch --task detour) || rc=$?
assert_equals "WATCH ERROR task detour records are gone with no PR found and no known repository; rerun with --repo" "$out" 'a mentioned PR on another branch was bound, or loss of records went silent'
assert_equals 2 "$rc" 'unresolvable task watch kept running'
WATCH_REF=fm/swap watch_fixture 12-0 OPEN false '[{"context":"lint","state":"PENDING"}]'
WATCH_REF=fm/swap watch_fixture 12-1 MERGED false '[]'
WATCH_REF=fm/swap watch_fixture 12-2 MERGED false '[]'
watch_fixture 1 OPEN false "$ready"
watch_fixture 2 MERGED false '[]'
printf 'working: see https://github.com/example/project/pull/12\n' > "$watch_home/state/swap.status"
cat > "$FM_WATCH_FIXTURES/hook" <<SH
#!/usr/bin/env bash
[ "\$1" = 0 ] && printf 'pr=https://github.com/example/project/pull/17\n' > "$watch_home/state/swap.meta"
exit 0
SH
assert_equals "$green"$'\n'"$merged" "$(watch --task swap)" 'a status-log URL outranked the task metadata pr='
rm -f "$FM_WATCH_FIXTURES/hook" "$FM_WATCH_FIXTURES"/12-*.json "$watch_home/state/swap.status" "$watch_home/state/swap.meta"
pass 'watch binds only the task branch PR and lets metadata replace a log URL'

# The task's own PR stays a candidate when a later-mentioned dependency PR is
# rejected as belonging to another branch.
printf '%s\n' "$other" > "$FM_WATCH_FIXTURES/12-0.json"
WATCH_REF=fm/dep watch_fixture 0 OPEN false "$ready"
WATCH_REF=fm/dep watch_fixture 1 MERGED false '[]'
printf 'working: opened %s\nblocked: waiting on https://github.com/example/project/pull/12 to land\n' "$watched" > "$watch_home/state/dep.status"
assert_equals "$green"$'\n'"$merged" "$(watch --task dep)" 'a rejected dependency PR made the task PR in the log unrecoverable'
rm -f "$FM_WATCH_FIXTURES"/*.json "$watch_home/state/dep.status"
pass 'watch tries earlier status-log PR URLs after rejecting a later one'

rc=0; out=$(FM_WATCH_HEAD=fm/twins FM_WATCH_LIST='[{"url":"https://github.com/example/project/pull/17","headRefName":"fm/twins"},{"url":"https://github.com/example/project/pull/18","headRefName":"fm/twins"}]' \
  watch --task twins --repo https://github.com/example/project 2>/dev/null) || rc=$?
assert_equals "WATCH ERROR multiple PRs match task twins branch fm/twins; watch the exact PR URL" "$out" 'ambiguous branch lookup ended the watch silently'
assert_equals 2 "$rc" 'ambiguous branch lookup kept running'
pass 'watch reports a watch-ending failure on its WATCH stream'

forge_pr=https://forge.example/example/project/pulls/17
if watch "$forge_pr" > "$TMP_ROOT/out" 2>&1; then fail 'Forgejo PR watch started'; fi
assert_equals 'fm-pr-follow watch: forgejo PRs are not supported; watch supports GitHub and GitLab only' "$(< "$TMP_ROOT/out")" 'Forgejo PR refusal'
printf 'pr=%s\n' "$forge_pr" > "$watch_home/state/gitea.meta"
rc=0; out=$(watch --task gitea) || rc=$?
assert_equals "WATCH ERROR $forge_pr is a forgejo PR; watch supports GitHub and GitLab only" "$out" 'Forgejo task PR polled silently'
assert_equals 2 "$rc" 'Forgejo task PR watch kept running'
rm "$watch_home/state/gitea.meta"
pass 'watch refuses Forgejo PRs as unsupported'
