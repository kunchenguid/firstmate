#!/usr/bin/env bash
# Tests for bin/fm-park.sh: the parked-on-review gate, park transition,
# working-copy protection, relaunch triggers, merge-time cleanup, and the
# watcher-facing tick.
#
# The forges are faked through gh and glab stubs that serve recorded JSON, and
# the lifecycle owners (bin/fm-control.sh, bin/fm-teardown.sh,
# bin/fm-crew-state.sh) through the script's documented FM_PARK_*_BIN
# overrides, so each case drives the real decision procedure end to end and
# asserts what it did to the lane: its record, its status log, and the exact
# lifecycle calls it made.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

PARK="$ROOT/bin/fm-park.sh"
TMP_ROOT=$(fm_test_tmproot fm-park-tests)
GH_URL=https://github.com/example/repo/pull/7
GL_URL=https://gitlab.example.com/team/sub/repo/-/merge_requests/7
NOW_ISO=$(date -u +%Y-%m-%dT%H:%M:%SZ)
OLD_ISO=2026-01-01T00:00:00Z

# A home with one ship lane: a project, a Treehouse-shaped pool slot holding
# the lane's copy at a pushed head, an idle Claude busy record, an armed merge
# poll, and stubs for every external tool. Echoes the world dir; the copy's
# HEAD is in $WORLD/head.
make_world() {
  local name=$1 url=$2 world fakebin wt head
  world="$TMP_ROOT/$name"
  fakebin="$world/fakebin"
  mkdir -p "$world/state" "$world/config" "$fakebin" "$world/root/.treehouse/repo-1/3"
  git init -q -b main "$world/project"
  git -C "$world/project" commit -q --allow-empty -m base
  printf '{}\n' > "$world/root/.treehouse/repo-1/treehouse-state.json"
  wt="$world/root/.treehouse/repo-1/3/repo"
  git -C "$world/project" worktree add -q -b fm/lane "$wt" main
  printf 'work\n' > "$wt/work.txt"
  git -C "$wt" add work.txt
  git -C "$wt" commit -q -m work
  head=$(git -C "$wt" rev-parse HEAD)
  printf '%s\n' "$head" > "$world/head"
  fm_write_meta "$world/state/lane.meta" \
    "window=fm:fm-lane" "endpoint_task_id=lane" "worktree=$wt" \
    "project=$world/project" "kind=ship" "mode=no-mistakes" "harness=claude" \
    "branch=fm/lane" "spawn_gen=gen-1" "pr=$url"
  printf 'gen1\n' > "$world/state/lane.busy-gen"
  printf 'v1 gen=gen1 seq=3 state=idle source=claude-hook event=Stop ts=%s\n' "$(date +%s)" \
    > "$world/state/lane.busy-state"
  printf '#!/bin/sh\nexit 0\n' > "$world/state/lane.check.sh"
  printf 'done [at=1]: PR %s checks green\n' "$url" > "$world/state/lane.status"

  cat > "$fakebin/gh" <<SH
#!/usr/bin/env bash
# The base branch's required checks: gh.branch.json (unprotected by default,
# gh.branch.fail fails the read), with no rulesets.
case "\$*" in
  *"/rules/branches/"*) echo '[]'; exit 0 ;;
  *"/branches/"*) [ ! -e "$world/gh.branch.fail" ] || exit 1; cat "$world/gh.branch.json" 2>/dev/null || echo '{"protected":false}'; exit 0 ;;
esac
# Serves gh.<n>.json for the n-th GraphQL read, repeating the last one.
n=\$(( \$(cat "$world/gh.count" 2>/dev/null || echo 0) + 1 ))
printf '%s\n' "\$n" > "$world/gh.count"
[ ! -f "$world/gh.\$n.sh" ] || sh "$world/gh.\$n.sh"
f="$world/gh.\$n.json"
[ -f "\$f" ] || f=\$(ls "$world"/gh.[0-9]*.json | sort -t. -k2 -n | tail -1)
case "\$*" in
  *--paginate*)
    pages="$world/gh.\$n.pages.json"
    if [ -f "\$pages" ]; then cat "\$pages"; else jq -s . "\$f"; fi
    ;;
  *) cat "\$f" ;;
esac
SH
  cat > "$fakebin/glab" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$world/glab.log"
case "\$*" in
  *"/discussions"*)
    cat "$world/gl.discussions.json"
    case "\$*" in
      *--paginate*)
        [ ! -f "$world/gl.discussions.2.json" ] || cat "$world/gl.discussions.2.json"
        [ ! -e "$world/gl.discussions.fail" ] || exit 1
        ;;
    esac
    ;;
  *) [ ! -e "$world/gl.mr.fail" ] || exit 1; cat "$world/gl.mr.json" ;;
esac
SH
  cat > "$fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$world/treehouse.log"
if [ "\${1:-} \${2:-}" = "status --json" ]; then cat "$world/treehouse.status.json" 2>/dev/null || echo '[]'; exit 0; fi
# return succeeds unless treehouse.return.fail exists; get --lease hands out
# the copy named in treehouse.next unless treehouse.get.fail exists.
case "\${1:-}" in
  return) [ ! -e "$world/treehouse.return.fail" ] || { echo "a foreign process remains" >&2; exit 1; }; exit 0 ;;
  get) [ ! -e "$world/treehouse.get.fail" ] || { echo "no worktree is available" >&2; exit 1; }; cat "$world/treehouse.next"; exit 0 ;;
esac
[ "\${1:-}" = lease ] || exit 1
[ ! -e "$world/treehouse.fail" ] || exit 1
printf '%s\n' "$wt"
SH
  cat > "$fakebin/fm-control.sh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$world/control.log"
if [ "\${2:-}" = relaunch ] && [ "\${3:-}" = --note-file ]; then cat "\$4" >> "$world/control.log"; fi
[ ! -e "$world/control.fail" ] || { echo "error: control refused"; exit 1; }
if [ "\${2:-}" = exit ] && [ -e "$world/control.relaunch-after-exit" ]; then : > "$world/agent.alive"; fi
if [ "\${2:-}" = exit ] && [ -e "$world/control.regen-after-exit" ]; then sed -i.bak 's/^spawn_gen=.*/spawn_gen=gen-2/' "$world/state/lane.meta"; fi
SH
  cat > "$fakebin/fm-teardown.sh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$world/teardown.log"
if [ -e "$world/teardown.refuse" ]; then echo "REFUSED: worktree has work not on any remote and not landed." >&2; exit 1; fi
echo "Torn down \$1"
SH
  # The lane's tmux window: no server by default (the agent is dead), and a
  # live claude in the foreground while $world/agent.alive exists.
  cat > "$fakebin/tmux" <<SH
#!/usr/bin/env bash
[ ! -e "$world/tmux.hang" ] || sleep 30
[ ! -e "$world/tmux.unreadable" ] || { echo "lost server" >&2; exit 1; }
[ -e "$world/agent.alive" ] || { echo "no server running on /tmp/tmux-fake/default" >&2; exit 1; }
case "\$1" in
  list-windows) echo fm-lane ;;
  display-message) echo /dev/ttysfake ;;
  *) exit 1 ;;
esac
SH
  cat > "$fakebin/ps" <<SH
#!/usr/bin/env bash
case " \$* " in *" -t ttysfake "*) echo "1 1 1 claude"; exit 0 ;; esac
exec /bin/ps "\$@"
SH
  cat > "$fakebin/fm-crew-state.sh" <<SH
#!/usr/bin/env bash
cat "$world/crew-state" 2>/dev/null || echo 'state: done · source: status-log · PR ready'
SH
  chmod +x "$fakebin"/*
  printf '%s\n' "$world"
}

run_park() {  # <world> <args...>
  local world=$1
  shift
  if [ "${FM_TEST_EXEC_PARK:-0}" = 1 ]; then
    exec env \
      FM_HOME="$world" FM_STATE_OVERRIDE="$world/state" FM_CONFIG_OVERRIDE="$world/config" \
      FM_PARK_CONTROL_BIN="$world/fakebin/fm-control.sh" \
      FM_PARK_TEARDOWN_BIN="$world/fakebin/fm-teardown.sh" \
      FM_PARK_CREW_STATE_BIN="$world/fakebin/fm-crew-state.sh" \
      FM_PARK_QUIET_SECS="${FM_TEST_QUIET:-900}" \
      PATH="$world/fakebin:$PATH" "$PARK" "$@"
  fi
  FM_HOME="$world" FM_STATE_OVERRIDE="$world/state" FM_CONFIG_OVERRIDE="$world/config" \
    FM_PARK_CONTROL_BIN="$world/fakebin/fm-control.sh" \
    FM_PARK_TEARDOWN_BIN="$world/fakebin/fm-teardown.sh" \
    FM_PARK_CREW_STATE_BIN="$world/fakebin/fm-crew-state.sh" \
    FM_PARK_QUIET_SECS="${FM_TEST_QUIET:-900}" \
    PATH="$world/fakebin:$PATH" "$PARK" "$@"
}

# GitHub GraphQL fixture. Fields default to a clean PR whose only reviewer bot
# reviewed the current head; key=value arguments override them. The head's one
# check suite was created at pushed= (default: the committer time; none: no
# check suite).
gh_fixture() {  # <out> [key=value...]
  local out=$1 kv
  shift
  local state=OPEN draft=false head mergeable=MERGEABLE mss=BLOCKED decision=REVIEW_REQUIRED
  local rollup='"SUCCESS"' completed=$OLD_ISO committed=$OLD_ISO threads='[]' total=0 contexts='' check_status=COMPLETED
  local review_oid bot_at=$OLD_ISO comments='[]' extra_reviews='' pushed='' comment_count review_count
  head=$(cat "$(dirname "$out")/head")
  review_oid=$head
  for kv in "$@"; do
    case "$kv" in
      state=*) state=${kv#*=} ;; draft=*) draft=${kv#*=} ;; head=*) head=${kv#*=} ;;
      mergeable=*) mergeable=${kv#*=} ;; mss=*) mss=${kv#*=} ;; decision=*) decision=${kv#*=} ;;
      rollup=*) rollup=${kv#*=} ;; completed=*) completed=${kv#*=} ;; committed=*) committed=${kv#*=} ;;
      threads=*) threads=${kv#*=} ;; total=*) total=${kv#*=} ;; review_oid=*) review_oid=${kv#*=} ;;
      bot_at=*) bot_at=${kv#*=} ;; comments=*) comments=${kv#*=} ;; extra_reviews=*) extra_reviews=${kv#*=} ;;
      pushed=*) pushed=${kv#*=} ;; contexts=*) contexts=${kv#*=} ;;
    esac
  done
  comment_count=$(printf '%s' "$comments" | jq 'length')
  review_count=$(( 1 + $(printf '%s' "[${extra_reviews#,}]" | jq 'length') ))
  threads=$(printf '%s' "$threads" | jq 'map(.comments.totalCount = (.comments.nodes | length))')
  local suites="[{\"createdAt\":\"${pushed:-$committed}\"}]"
  [ "$pushed" != none ] || suites='[]'
  local rollup_obj=null
  [ "$rollup" != '"PENDING"' ] || check_status=IN_PROGRESS
  [ -n "$contexts" ] || contexts="[{\"__typename\":\"CheckRun\",\"name\":\"ci\",\"status\":\"$check_status\",\"conclusion\":$rollup,\"startedAt\":\"$committed\",\"completedAt\":\"$completed\"}]"
  [ "$rollup" = null ] || rollup_obj="{\"state\":$rollup,\"contexts\":{\"nodes\":$contexts,\"pageInfo\":{\"hasNextPage\":false}}}"
  cat > "$out" <<JSON
{"data":{"repository":{"pullRequest":{
  "state":"$state","isDraft":$draft,"headRefOid":"$head","baseRefName":"main","mergeable":"$mergeable",
  "mergeStateStatus":"$mss","reviewDecision":"$decision",
  "commits":{"nodes":[{"commit":{"oid":"$head","committedDate":"$committed","checkSuites":{"nodes":$suites},"statusCheckRollup":$rollup_obj}}]},
  "reviewThreads":{"totalCount":$total,"nodes":$threads},
  "reviews":{"totalCount":$review_count,"nodes":[{"author":{"login":"coderabbitai","__typename":"Bot"},"state":"COMMENTED","body":"lgtm",
    "submittedAt":"$bot_at","updatedAt":"$bot_at","commit":{"oid":"$review_oid"}}$extra_reviews]},
  "comments":{"totalCount":$comment_count,"nodes":$comments,"pageInfo":{"hasNextPage":false,"endCursor":null}}
}}}}
JSON
}

# GitLab fixtures: the merge request and its discussions, clean by default with
# a CodeRabbit group-bot note posted after the head pipeline was created.
gl_fixture() {  # <world> [key=value...]
  local world=$1 kv
  shift
  local state=opened draft=false head has_conflicts=false dms=not_approved pstatus=success
  local created=$OLD_ISO finished=$OLD_ISO notes psha=''
  head=$(cat "$world/head")
  notes="[{\"notes\":[{\"author\":{\"username\":\"group_42_bot_abc\"},\"system\":false,\"created_at\":\"2026-01-01T00:05:00Z\",\"resolvable\":false}]}]"
  for kv in "$@"; do
    case "$kv" in
      state=*) state=${kv#*=} ;; draft=*) draft=${kv#*=} ;; head=*) head=${kv#*=} ;;
      has_conflicts=*) has_conflicts=${kv#*=} ;; dms=*) dms=${kv#*=} ;; pstatus=*) pstatus=${kv#*=} ;;
      created=*) created=${kv#*=} ;; finished=*) finished=${kv#*=} ;; notes=*) notes=${kv#*=} ;;
      psha=*) psha=${kv#*=} ;;
    esac
  done
  local pipeline=null
  [ "$pstatus" = none ] || pipeline="{\"status\":\"$pstatus\",\"sha\":\"${psha:-$head}\",\"created_at\":\"$created\",\"finished_at\":\"$finished\"}"
  printf '{"state":"%s","draft":%s,"sha":"%s","has_conflicts":%s,"detailed_merge_status":"%s","head_pipeline":%s}\n' \
    "$state" "$draft" "$head" "$has_conflicts" "$dms" "$pipeline" > "$world/gl.mr.json"
  printf '%s\n' "$notes" > "$world/gl.discussions.json"
}

expect_unclean() {  # <world> <label> <reason-substring>
  local world=$1 label=$2 want=$3 out rc=0
  rm -f "$world/gh.count"
  out=$(run_park "$world" gate lane 2>&1) || rc=$?
  [ "$rc" = 3 ] || fail "$label: gate exit $rc, wanted 3 (unclean): $out"
  case "$out" in *"$want"*) ;; *) fail "$label: gate reason missing '$want': $out" ;; esac
}

expect_clean() {  # <world> <label>
  local world=$1 label=$2 out rc=0
  rm -f "$world/gh.count"
  out=$(run_park "$world" gate lane 2>&1) || rc=$?
  [ "$rc" = 0 ] || fail "$label: gate exit $rc, wanted clean: $out"
  [ "$out" = "clean head=$(cat "$world/head")" ] || fail "$label: unexpected clean output: $out"
}

test_github_gate_clean_and_each_unclean_condition() {
  local w
  w=$(make_world gh-gate "$GH_URL")
  gh_fixture "$w/gh.1.json"; expect_clean "$w" "github clean"
  gh_fixture "$w/gh.1.json" draft=true; expect_unclean "$w" draft "the PR is a draft"
  gh_fixture "$w/gh.1.json" state=CLOSED; expect_unclean "$w" closed "the PR is closed"
  gh_fixture "$w/gh.1.json" mergeable=CONFLICTING mss=DIRTY; expect_unclean "$w" conflict "merge conflicts"
  gh_fixture "$w/gh.1.json" mss=BEHIND; expect_unclean "$w" behind "behind its base"
  gh_fixture "$w/gh.1.json" mergeable=UNKNOWN mss=UNKNOWN; expect_unclean "$w" unknown "mergeability is not computed"
  gh_fixture "$w/gh.1.json" 'rollup="PENDING"'; expect_unclean "$w" ci-pending "CI is pending"
  gh_fixture "$w/gh.1.json" 'rollup="FAILURE"'; expect_unclean "$w" ci-failing "CI is failure"
  gh_fixture "$w/gh.1.json" rollup=null; expect_unclean "$w" ci-none "CI is none"
  gh_fixture "$w/gh.1.json" decision=CHANGES_REQUESTED; expect_unclean "$w" changes "changes are requested"
  gh_fixture "$w/gh.1.json" 'threads=[{"isResolved":true},{"isResolved":false}]' total=2
  expect_unclean "$w" threads "1 review thread(s) unresolved"
  gh_fixture "$w/gh.1.json" 'threads=[]' total=150; expect_unclean "$w" threads-truncated "could not all be read"
  gh_fixture "$w/gh.1.json"
  jq '.data.repository.pullRequest.reviews.totalCount = 101' "$w/gh.1.json" > "$w/truncated.json" && mv "$w/truncated.json" "$w/gh.1.json"
  expect_unclean "$w" reviews-truncated "review comments could not all be read"
  gh_fixture "$w/gh.1.json" 'threads=[{"isResolved":true,"comments":{"nodes":[{"author":{"login":"reviewer"}}]}}]'
  jq '.data.repository.pullRequest.reviewThreads.nodes[0].comments.totalCount = 101' "$w/gh.1.json" > "$w/truncated.json" && mv "$w/truncated.json" "$w/gh.1.json"
  expect_unclean "$w" thread-comments-truncated "review comments could not all be read"
  pass "github gate: clean PR parks, and draft, closed, conflict, behind, unknown mergeability, CI pending/failing/absent, changes requested, unresolved and unread threads each refuse"
}

test_github_gate_uses_merge_guard_check_supersession() {
  local w variant contexts rollup red
  w=$(make_world gh-reruns "$GH_URL")
  for variant in success failure running queued undated-old undated-new tied late-cancel status-context unnamed; do
    contexts=$(jq -nc --arg variant "$variant" '
      [{__typename:"CheckRun", name:"Full suite", status:"COMPLETED", conclusion:"FAILURE",
        startedAt:"2026-01-01T00:00:00Z", completedAt:"2026-01-01T00:01:00Z"},
       {__typename:"CheckRun", name:"Full suite", status:"COMPLETED", conclusion:"SUCCESS",
        startedAt:"2026-01-01T00:02:00Z", completedAt:"2026-01-01T00:03:00Z"},
       {__typename:"CheckRun", name:"Lint", status:"COMPLETED", conclusion:"SUCCESS"}]
      | if $variant == "failure" then .[1].conclusion = "FAILURE"
        elif $variant == "running" then .[1] += {status:"IN_PROGRESS", conclusion:null, completedAt:null}
        elif $variant == "queued" then .[1] += {status:"QUEUED", conclusion:null, startedAt:null, completedAt:null}
        elif $variant == "undated-old" then .[0].startedAt = null
        elif $variant == "undated-new" then .[1].startedAt = null
        elif $variant == "tied" then .[1].startedAt = .[0].startedAt
        elif $variant == "late-cancel" then .[0] += {conclusion:"CANCELLED", completedAt:"2026-01-01T00:04:00Z"}
        elif $variant == "status-context" then .[0] = {__typename:"StatusContext", context:"Full suite", state:"FAILURE"}
        elif $variant == "unnamed" then .[0].name = "" | .[1].name = ""
        else . end') || fail "reruns-$variant: fixture"
    gh_fixture "$w/gh.1.json" mss=CLEAN 'rollup="FAILURE"' "contexts=$contexts"
    case "$variant" in
      success|late-cancel) expect_clean "$w" "reruns-$variant" ;;
      *) expect_unclean "$w" "reruns-$variant" "CI is failure" ;;
    esac
    rollup=$(jq -nc --argjson contexts "$contexts" '{statusCheckRollup:$contexts}')
    red=$(bash -c '. "$1/bin/fm-pr-lib.sh"; github_checks_not_green "$2"' _ "$ROOT" "$rollup") \
      || fail "reruns-$variant: merge guard could not read checks"
    case "$variant:$red" in
      success:|late-cancel:) ;;
      success:*|late-cancel:*|*:) fail "reruns-$variant: merge guard disagrees: $red" ;;
    esac
  done
  gh_fixture "$w/gh.1.json" 'rollup="FAILURE"'
  jq '.data.repository.pullRequest.commits.nodes[0].commit.statusCheckRollup.contexts |=
    (.nodes[0].conclusion = "SUCCESS" | .pageInfo.hasNextPage = true)' \
    "$w/gh.1.json" > "$w/truncated.json" && mv "$w/truncated.json" "$w/gh.1.json"
  expect_unclean "$w" reruns-truncated "CI is failure"
  pass "github gate and merge guard agree on reruns, keeping unfinished, undated, tied, unrelated, and unread failures unclean"
}

test_github_gate_parks_past_named_maintainer_checks() {
  local w contexts
  w=$(make_world gh-maintainer "$GH_URL")
  contexts=$(jq -nc '[{__typename:"CheckRun", name:"Full suite", status:"COMPLETED", conclusion:"FAILURE"},
    {__typename:"CheckRun", name:"Lint", status:"COMPLETED", conclusion:"SUCCESS"}]')
  gh_fixture "$w/gh.1.json" mss=UNSTABLE 'rollup="FAILURE"' "contexts=$contexts"
  expect_unclean "$w" maintainer-unnamed "CI is failure"
  printf '# waits for the full-ci label\n\nFull suite\n' > "$w/config/park-maintainer-checks"
  expect_clean "$w" maintainer-named
  printf 'full suite\nFull\n' > "$w/config/park-maintainer-checks"
  expect_unclean "$w" maintainer-inexact "CI is failure"
  printf 'Full suite\n' > "$w/config/park-maintainer-checks"
  gh_fixture "$w/gh.1.json" mss=UNSTABLE 'rollup="FAILURE"' \
    "contexts=$(printf '%s' "$contexts" | jq -c '.[1].conclusion = "FAILURE"')"
  expect_unclean "$w" maintainer-other-red "CI is failure"
  gh_fixture "$w/gh.1.json" mss=UNSTABLE 'rollup="PENDING"' \
    "contexts=$(printf '%s' "$contexts" | jq -c '.[1] += {status:"IN_PROGRESS", conclusion:null}')"
  expect_unclean "$w" maintainer-other-pending "CI is pending"
  gh_fixture "$w/gh.1.json" mss=UNSTABLE 'rollup="FAILURE"' "contexts=$contexts"
  printf '%s\n' '{"protected":true,"protection":{"required_status_checks":{"contexts":["Full suite"]}}}' > "$w/gh.branch.json"
  expect_unclean "$w" maintainer-required "CI is failure"
  pass "github gate parks a PR whose only red checks are named in config/park-maintainer-checks by exact name, and stays unclean with no list, an inexact name, another red or pending check, or a named check the base branch requires"
}

test_parked_lane_waiting_on_a_named_maintainer_check_stays_parked() {
  local w contexts out
  contexts=$(jq -nc '[{__typename:"CheckRun", name:"Full suite", status:"COMPLETED", conclusion:"FAILURE"},
    {__typename:"CheckRun", name:"Lint", status:"COMPLETED", conclusion:"SUCCESS"}]')
  w=$(make_world maintainer-parked "$GH_URL")
  printf 'Full suite\n' > "$w/config/park-maintainer-checks"
  gh_fixture "$w/gh.1.json" mss=UNSTABLE 'rollup="FAILURE"' "contexts=$contexts"
  out=$(run_park "$w" park lane 2>&1) || fail "maintainer-parked: park refused: $out"
  rm -f "$w/control.log"
  out=$(run_park "$w" tick 2>&1)
  [ -z "$out" ] && [ ! -e "$w/control.log" ] || fail "maintainer-parked: the named check relaunched the lane: $out"
  gh_fixture "$w/gh.1.json" mss=UNSTABLE 'rollup="FAILURE"' \
    "contexts=$(printf '%s' "$contexts" | jq -c '.[1].conclusion = "FAILURE"')"
  expect_relaunch "$w" maintainer-other-red "checks are failing"
  pass "a lane parked while a named check waits on a maintainer stays parked, and another red check relaunches it"
}

test_parked_lane_relaunches_when_a_required_named_check_fails() {
  local w contexts out
  contexts=$(jq -nc '[{__typename:"CheckRun", name:"Full suite", status:"COMPLETED", conclusion:"SUCCESS"},
    {__typename:"CheckRun", name:"Lint", status:"COMPLETED", conclusion:"SUCCESS"}]')
  w=$(make_world maintainer-required-parked "$GH_URL")
  printf 'Full suite\n' > "$w/config/park-maintainer-checks"
  printf '%s\n' '{"protected":true,"protection":{"required_status_checks":{"contexts":["Full suite"]}}}' > "$w/gh.branch.json"
  gh_fixture "$w/gh.1.json" 'rollup="SUCCESS"' "contexts=$contexts"
  out=$(run_park "$w" park lane 2>&1) || fail "maintainer-required-parked: park refused: $out"
  rm -f "$w/control.log"
  gh_fixture "$w/gh.1.json" mss=UNSTABLE 'rollup="FAILURE"' \
    "contexts=$(printf '%s' "$contexts" | jq -c '.[0].conclusion = "FAILURE"')"
  expect_relaunch "$w" maintainer-required-parked "checks are failing"
  pass "a lane parked green relaunches when a named check the base branch requires fails on the same head"
}

test_github_gate_refuses_until_every_required_check_reports() {
  local w
  w=$(make_world gh-required "$GH_URL")
  gh_fixture "$w/gh.1.json"
  # The rollup is green, but it holds only the checks that reported: the
  # base branch also requires validate, which has not.
  printf '%s\n' '{"protected":true,"protection":{"required_status_checks":{"contexts":["ci","validate"]}}}' > "$w/gh.branch.json"
  expect_unclean "$w" required-missing "required check(s) validate have not reported on head"
  printf '%s\n' '{"protected":true,"protection":{"required_status_checks":{"contexts":["ci"]}}}' > "$w/gh.branch.json"
  expect_clean "$w" required-reported
  : > "$w/gh.branch.fail"
  expect_unclean "$w" required-unreadable "the required checks of the base branch could not be read"
  pass "github gate refuses while a required check of the base branch has not reported on the head, or the requirement cannot be read"
}

test_github_gate_waits_for_review_bots_or_quiet_window() {
  local w
  w=$(make_world gh-bots "$GH_URL")
  # The bot reviewed an older head and CI just finished: neither settled.
  gh_fixture "$w/gh.1.json" review_oid=0000000000000000000000000000000000000001 completed="$NOW_ISO" committed="$NOW_ISO"
  expect_unclean "$w" bot-stale "automated reviewers (coderabbitai) have not submitted a review of this head"
  # No reviewer bot ever posted and CI just finished: only the window can settle it.
  gh_fixture "$w/gh.1.json" completed="$NOW_ISO" committed="$NOW_ISO" extra_reviews=''
  sed -i.bak 's/"coderabbitai","__typename":"Bot"/"alice","__typename":"User"/' "$w/gh.1.json"
  expect_unclean "$w" no-bot "no automated reviewer has submitted a review of this head"
  # The same PR once the quiet window has elapsed.
  FM_TEST_QUIET=0 expect_clean "$w" quiet-elapsed
  # A bot comment or review edit after the push does not prove its review of
  # this head finished: only a review bound to the head, or the window, does.
  gh_fixture "$w/gh.1.json" review_oid=0000000000000000000000000000000000000001 completed="$NOW_ISO" committed="$OLD_ISO" bot_at="$NOW_ISO" \
    comments="[{\"author\":{\"login\":\"coderabbitai\",\"__typename\":\"Bot\"},\"createdAt\":\"$NOW_ISO\",\"updatedAt\":\"$NOW_ISO\"}]"
  expect_unclean "$w" bot-comment-after-push "automated reviewers (coderabbitai) have not submitted a review of this head"
  # A login named in config/contribution-review-bots counts as a reviewer bot.
  gh_fixture "$w/gh.1.json" completed="$NOW_ISO" committed="$NOW_ISO" \
    comments='[{"author":{"login":"greptile","__typename":"User"},"createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-01T00:00:00Z"}]'
  printf 'greptile\n' > "$w/config/contribution-review-bots"
  expect_unclean "$w" listed-bot "automated reviewers (coderabbitai, greptile)"
  rm -f "$w/config/contribution-review-bots"
  # The head was committed long ago but pushed just now: the window runs from
  # the push, not the commit.
  gh_fixture "$w/gh.1.json" review_oid=0000000000000000000000000000000000000001 committed="$OLD_ISO" \
    pushed="$NOW_ISO" completed="$OLD_ISO"
  expect_unclean "$w" committed-before-push "quiet window"
  # With no check suite on the head, the committer time stands in for the push.
  gh_fixture "$w/gh.1.json" review_oid=0000000000000000000000000000000000000001 committed="$NOW_ISO" \
    pushed=none completed="$OLD_ISO"
  expect_unclean "$w" no-check-suite "quiet window"
  pass "github gate waits for every reviewer bot to submit a review of the current head, or the quiet window since it was pushed"
}

test_gitlab_gate_clean_and_unclean_conditions() {
  local w
  w=$(make_world gl-gate "$GL_URL")
  gl_fixture "$w"; expect_clean "$w" "gitlab clean"
  grep -qF -- '--hostname gitlab.example.com projects/team%2Fsub%2Frepo/merge_requests/7' "$w/glab.log" \
    || fail "gitlab gate did not address the merge request on its own host"
  gl_fixture "$w" draft=true; expect_unclean "$w" gl-draft "the PR is a draft"
  gl_fixture "$w" has_conflicts=true dms=conflict; expect_unclean "$w" gl-conflict "merge conflicts"
  gl_fixture "$w" dms=need_rebase; expect_unclean "$w" gl-rebase "behind its base"
  gl_fixture "$w" pstatus=running; expect_unclean "$w" gl-ci-running "CI is pending"
  gl_fixture "$w" pstatus=failed; expect_unclean "$w" gl-ci-failed "CI is failure"
  gl_fixture "$w" pstatus=none; expect_unclean "$w" gl-ci-none "CI is none"
  # A green pipeline that ran on an older commit is not CI on this head.
  gl_fixture "$w" psha=0000000000000000000000000000000000000004; expect_unclean "$w" gl-ci-old-sha "CI is none"
  gl_fixture "$w" dms=requested_changes; expect_unclean "$w" gl-changes "changes are requested"
  gl_fixture "$w" dms=jira_association_missing; expect_unclean "$w" gl-other "merge status jira_association_missing"
  gl_fixture "$w" notes='[{"notes":[{"author":{"username":"bob"},"system":false,"created_at":"2026-01-01T00:00:00Z","resolvable":true,"resolved":false},{"author":{"username":"alice"},"system":false,"created_at":"2026-01-01T00:01:00Z","resolvable":true,"resolved":false},{"author":{"username":"carol"},"system":false,"created_at":"2026-01-01T00:02:00Z","resolvable":true,"resolved":true}]}]'
  expect_unclean "$w" gl-thread "2 review thread(s) unresolved"
  # CodeRabbit's group bot posted before this head's pipeline was created.
  gl_fixture "$w" created="$NOW_ISO" finished="$NOW_ISO"
  expect_unclean "$w" gl-bot-stale "automated reviewers (group_42_bot_abc) have not submitted a review of this head"
  # A bot note after the pipeline started proves no finished review: the
  # quiet window still decides.
  gl_fixture "$w" created="$OLD_ISO" finished="$NOW_ISO" \
    notes="[{\"notes\":[{\"author\":{\"username\":\"group_42_bot_abc\"},\"system\":false,\"created_at\":\"$NOW_ISO\",\"resolvable\":false}]}]"
  expect_unclean "$w" gl-bot-note-only "quiet window"
  # A full first page of system-note discussions: every page is read.
  gl_fixture "$w" notes="$(jq -cn '[range(100) | {notes: [{author: {username: "root"}, system: true, created_at: "2026-01-01T00:00:00Z", resolvable: false}]}]')"
  printf '%s\n' '[{"notes":[{"author":{"username":"group_42_bot_abc"},"system":false,"created_at":"2026-01-01T00:05:00Z","resolvable":false}]}]' \
    > "$w/gl.discussions.2.json"
  expect_clean "$w" gl-second-page
  printf '%s\n' '[{"notes":[{"author":{"username":"bob"},"system":false,"created_at":"2026-01-01T00:06:00Z","resolvable":true,"resolved":false}]}]' \
    > "$w/gl.discussions.2.json"
  expect_unclean "$w" gl-second-page-thread "1 review thread(s) unresolved"
  rm -f "$w/gl.discussions.2.json"
  # A failed later page leaves the read incomplete, like a truncated GitHub
  # read: the visible first page is discarded, the gate refuses, and a parked
  # lane relaunches with that trigger named.
  gl_fixture "$w"
  printf '%s\\n' '[{"notes":[{"author":{"username":"bob"},"system":false,"created_at":"2026-01-01T00:06:00Z","resolvable":true,"resolved":false}]}]' > "$w/gl.discussions.2.json"
  : > "$w/gl.discussions.fail"
  expect_unclean "$w" gl-failed-page "review threads could not all be read"
  printf 'pr=%s\nhead=%s\nparked_at=%s\nslot_leased=yes\n' "$GL_URL" "$(cat "$w/head")" "$(date +%s)" > "$w/state/lane.review-park"
  expect_relaunch "$w" gl-failed-page-parked "review threads could not all be read"
  # A failed merge request read means the forge is unreachable, so an outage
  # retries on the next tick and never relaunches.
  rm -f "$w/gl.discussions.fail" "$w/control.log"
  : > "$w/gl.mr.fail"
  printf 'pr=%s\nhead=%s\nparked_at=%s\nslot_leased=yes\n' "$GL_URL" "$(cat "$w/head")" "$(date +%s)" > "$w/state/lane.review-park"
  local rc=0 out
  out=$(run_park "$w" tick 2>&1) || rc=$?
  for _ in $(seq 1 20); do [ ! -e "$w/control.log" ] || break; sleep 0.1; done
  [ "$rc" = 0 ] && [ -z "$out" ] || fail "gitlab unreachable forge: tick acted: $rc $out"
  [ -e "$w/state/lane.review-park" ] && [ ! -e "$w/control.log" ] || fail "gitlab unreachable forge: parked lane was relaunched"
  pass "gitlab gate: clean MR parks, and draft, conflict, rebase, CI running/failed/absent, changes requested, other merge blockers, unresolved threads, a pipeline on an older commit, and a review bot that has not finished each refuse, across every page of discussions; a failed page is unreadable for gate and tick"
}

test_park_stops_agent_records_lane_and_leases_slot() {
  local w head out mode rc=0
  w=$(make_world park-ok "$GH_URL")
  head=$(cat "$w/head")
  gh_fixture "$w/gh.1.json"
  out=$(run_park "$w" park lane 2>&1) || rc=$?
  [ "$rc" = 0 ] || fail "park: exit $rc: $out"
  case "$out" in "parked lane: PR $GH_URL clean at ${head:0:12}; agent stopped") ;; *) fail "park: output $out" ;; esac
  [ "$(cat "$w/control.log")" = "lane exit" ] || fail "park: expected exactly one control exit, got $(cat "$w/control.log")"
  grep -qx "lease 3 --lease-holder lane --root $w/root" "$w/treehouse.log" || fail "park: slot was not durably leased: $(cat "$w/treehouse.log" 2>/dev/null)"
  grep -qx "head=$head" "$w/state/lane.review-park" || fail "park: record lacks the parked head"
  grep -qx "slot_leased=yes" "$w/state/lane.review-park" || fail "park: record does not note the lease"
  mode=$(stat -c %a "$w/state/lane.review-park" 2>/dev/null) \
    || mode=$(stat -f %Lp "$w/state/lane.review-park" 2>/dev/null) \
    || fail "park: could not read record mode"
  [ "$mode" = 600 ] || fail "park: record is not private (mode=$mode)"
  tail -1 "$w/state/lane.status" | grep -q "^paused \[at=[0-9]*\]: parked on review: PR $GH_URL clean at ${head:0:12}" \
    || fail "park: no declared wait in the status log: $(tail -1 "$w/state/lane.status")"
  [ "$(cat "$w/gh.count")" = 2 ] || fail "park: expected a fresh gate read and a re-check before the stop, got $(cat "$w/gh.count") reads"
  out=$(run_park "$w" list)
  case "$out" in "lane	PR $GH_URL	head ${head:0:12}	parked "*) ;; *) fail "park: list output $out" ;; esac
  pass "park evaluates the gate twice, leases the slot, writes a private record, stops the agent once, and declares the wait"
}

test_park_refuses_unsupported_backend_before_side_effects() {
  local w out rc=0
  w=$(make_world park-unsupported-backend "$GH_URL")
  printf '%s\n' 'backend=zellij' >> "$w/state/lane.meta"
  out=$(run_park "$w" park lane 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "park accepted unsupported backend"
  case "$out" in *"zellij backend cannot stop and relaunch the agent"*) ;; *) fail "park did not name unsupported backend: $out" ;; esac
  [ ! -e "$w/state/lane.review-park" ] || fail "park wrote a record before refusing"
  [ ! -e "$w/treehouse.log" ] || [ ! -s "$w/treehouse.log" ] || fail "park requested a Treehouse lease before refusing"
  [ ! -e "$w/control.log" ] || [ ! -s "$w/control.log" ] || fail "park invoked control before refusing"
  pass "park refuses an unsupported backend before leasing, recording, or stopping"
}

test_park_refuses_when_head_moves_after_the_verdict() {
  local w out rc=0
  w=$(make_world park-head-moved "$GH_URL")
  gh_fixture "$w/gh.1.json"
  gh_fixture "$w/gh.2.json" head=0000000000000000000000000000000000000002
  out=$(run_park "$w" park lane 2>&1) || rc=$?
  [ "$rc" = 3 ] || fail "head-moved: exit $rc: $out"
  case "$out" in *"the head moved from"*) ;; *) fail "head-moved: refusal does not name the moved head: $out" ;; esac
  [ ! -e "$w/control.log" ] || fail "head-moved: the agent was stopped: $(cat "$w/control.log")"
  [ ! -e "$w/state/lane.review-park" ] || fail "head-moved: a park record was left behind"
  ! grep -q "parked on review" "$w/state/lane.status" || fail "head-moved: a parked line was appended"
  pass "a head change between the verdict and the stop refuses the park and leaves the agent running"
}

test_park_serializes_final_check_with_inbox_delivery() {
  local w lock pid rc=0 out
  w=$(make_world park-inbox-lock "$GH_URL")
  local FM_HOME="$w"
  export FM_HOME
  . "$ROOT/bin/fm-task-inbox-lib.sh"
  gh_fixture "$w/gh.1.json"
  lock=$(fm_task_inbox_delivery_lock_path "$w/state" lane)
  fm_lock_acquire_wait "$lock" || fail "inbox-lock: could not hold the task metadata lock"
  run_park "$w" park lane >"$w/park.out" 2>&1 &
  pid=$!
  for _ in $(seq 1 200); do
    [ "$(cat "$w/gh.count" 2>/dev/null || echo 0)" -ge 2 ] && break
    sleep 0.05
  done
  [ "$(cat "$w/gh.count" 2>/dev/null || echo 0)" -ge 2 ] || fail "inbox-lock: park did not pass its final gate check"
  mkdir -p "$w/state/lane.inbox"
  printf 'schema=fm-task-inbox.v1\n--\nnew instruction\n' > "$w/state/lane.inbox/001.msg"
  fm_lock_release "$lock"
  wait "$pid" || rc=$?
  out=$(cat "$w/park.out")
  case "$rc:$out" in 1:*"steering inbox"*) ;; *) fail "inbox-lock: park did not refuse the newly delivered instruction: $rc $out" ;; esac
  [ -e "$w/state/lane.inbox/001.msg" ] || fail "inbox-lock: instruction was lost"
  [ ! -e "$w/control.log" ] || fail "inbox-lock: park stopped the agent: $(cat "$w/control.log")"
  [ ! -e "$w/state/lane.review-park" ] || fail "inbox-lock: park left a record behind"
  pass "park holds the inbox delivery lock across its final check and stop, refusing a newly delivered instruction without stopping the agent"
}

test_park_does_not_hold_metadata_lock_through_control_exit() {
  local w out
  w=$(make_world park-control-meta-lock "$GH_URL")
  gh_fixture "$w/gh.1.json"
  cat > "$w/fakebin/fm-control.sh" <<SH
#!/usr/bin/env bash
. "$ROOT/bin/fm-wake-lib.sh"
lock=\$(fm_meta_lock_path "$w/state/lane.meta")
fm_lock_acquire_wait "\$lock" || exit 1
fm_lock_release "\$lock"
printf '%s\\n' "\$*" > "$w/control.log"
SH
  chmod +x "$w/fakebin/fm-control.sh"
  out=$(run_park "$w" park lane 2>&1) || fail "control-meta-lock: park failed: $out"
  case "$out" in "parked lane: PR "*) ;; *) fail "control-meta-lock: unexpected output: $out" ;; esac
  [ -s "$w/control.log" ] || fail "control-meta-lock: control exit did not run"
  pass "park leaves the task metadata lock available to fm-control exit"
}

test_park_refuses_when_the_lane_is_steered_before_the_stop() {
  local w out rc
  w=$(make_world park-steered "$GH_URL")
  gh_fixture "$w/gh.1.json"
  printf 'mkdir -p "%s/state/lane.inbox"; : > "%s/state/lane.inbox/001.msg"\n' "$w" "$w" > "$w/gh.2.sh"
  rc=0; out=$(run_park "$w" park lane 2>&1) || rc=$?
  case "$rc:$out" in 1:*"steering inbox"*) ;; *) fail "steered-inbox: $rc $out" ;; esac
  [ ! -e "$w/control.log" ] || fail "steered-inbox: the agent was stopped: $(cat "$w/control.log")"
  [ ! -e "$w/state/lane.review-park" ] || fail "steered-inbox: a park record was left behind"

  rm -rf "$w/state/lane.inbox" "$w/gh.count"
  cat > "$w/gh.2.sh" <<SH
printf 'v1 gen=gen1 seq=9 state=busy source=claude-hook event=UserPromptSubmit ts=%s\\n' "\$(date +%s)" > "$w/state/lane.busy-state"
SH
  rc=0; out=$(run_park "$w" park lane 2>&1) || rc=$?
  case "$rc:$out" in 1:*"the agent is not idle"*) ;; *) fail "steered-busy: $rc $out" ;; esac
  [ ! -e "$w/control.log" ] || fail "steered-busy: the agent was stopped: $(cat "$w/control.log")"
  [ ! -e "$w/state/lane.review-park" ] || fail "steered-busy: a park record was left behind"
  ! grep -q "parked on review" "$w/state/lane.status" || fail "steered: a parked line was appended"

  w=$(make_world park-steered-job "$GH_URL")
  gh_fixture "$w/gh.1.json"
  printf 'printf "paused [wait=job] [at=1]: own job\\n" >> "%s/state/lane.status"\n' "$w" > "$w/gh.2.sh"
  rc=0; out=$(run_park "$w" park lane 2>&1) || rc=$?
  case "$rc:$out" in 1:*"declared a wait for its own running job"*) ;; *) fail "steered-job: $rc $out" ;; esac
  [ ! -e "$w/control.log" ] || fail "steered-job: the agent was stopped: $(cat "$w/control.log")"
  [ ! -e "$w/state/lane.review-park" ] || fail "steered-job: a park record was left behind"
  pass "an instruction or a new turn arriving after the preflight refuses the park before the agent is stopped"
}

# Starts a park whose stop hangs and kills it outright in the middle of it.
kill_park_during_stop() {  # <world>
  local w=$1 pid
  cp "$w/fakebin/fm-control.sh" "$w/fm-control.sh.orig"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/control.log"\nsleep 5\n' "$w" > "$w/fakebin/fm-control.sh"
  TMPDIR="$w" FM_TEST_EXEC_PARK=1 run_park "$w" park lane >/dev/null 2>&1 &
  pid=$!
  for _ in $(seq 1 100); do [ -s "$w/control.log" ] && break; sleep 0.1; done
  [ -s "$w/control.log" ] || fail "interrupted: the stop never started"
  kill -KILL "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  mv "$w/fm-control.sh.orig" "$w/fakebin/fm-control.sh"
  rm -f "$w/control.log" "$w/gh.count"
}

test_interrupted_park_reads_as_parking_and_the_tick_settles_it() {
  local w out
  w=$(make_world park-interrupted "$GH_URL")
  gh_fixture "$w/gh.1.json"
  kill_park_during_stop "$w"
  grep -qx 'pending=1' "$w/state/lane.review-park" || fail "interrupted: no pending park record"
  out=$(FM_HOME="$w" FM_STATE_OVERRIDE="$w/state" "$ROOT/bin/fm-crew-state.sh" lane 2>&1 | head -1)
  case "$out" in *"parking on review"*) ;; *) fail "interrupted: crew state does not read parking: $out" ;; esac
  case "$out" in *"agent stopped"*) fail "interrupted: crew state claims the agent stopped: $out" ;; esac
  case "$(run_park "$w" list)" in *"parking; stop not yet confirmed"*) ;; *) fail "interrupted: list: $(run_park "$w" list)" ;; esac
  # Feedback after the crash still relaunches the lane, and the tick first
  # promotes the record because the agent is confirmed dead.
  gh_fixture "$w/gh.1.json" 'rollup="FAILURE"'
  expect_relaunch "$w" interrupted-dead "checks are failing"

  w=$(make_world park-interrupted-quiet "$GH_URL")
  gh_fixture "$w/gh.1.json"
  kill_park_during_stop "$w"
  out=$(run_park "$w" tick 2>&1)
  [ -z "$out" ] && [ ! -e "$w/control.log" ] || fail "interrupted-quiet: tick acted: $out"
  [ -e "$w/state/lane.review-park" ] || fail "interrupted-quiet: the record of a stopped agent was dropped"
  ! grep -q '^pending=' "$w/state/lane.review-park" || fail "interrupted-quiet: the record of a stopped agent was not promoted to parked"

  w=$(make_world park-interrupted-alive "$GH_URL")
  gh_fixture "$w/gh.1.json"
  kill_park_during_stop "$w"
  : > "$w/agent.alive"
  gh_fixture "$w/gh.1.json" 'rollup="FAILURE"'
  out=$(run_park "$w" tick 2>&1)
  # A relaunch would run detached, so give one the time to appear.
  for _ in $(seq 1 20); do [ ! -e "$w/control.log" ] || break; sleep 0.1; done
  [ -z "$out" ] && [ ! -e "$w/control.log" ] || fail "interrupted-alive: tick acted: $out"
  grep -qx 'pending=1' "$w/state/lane.review-park" || fail "interrupted-alive: pending record dropped before stop bound"

  # An unreadable agent is no confirmation either, so feedback still waits.
  w=$(make_world park-interrupted-unreadable "$GH_URL")
  gh_fixture "$w/gh.1.json"
  kill_park_during_stop "$w"
  gh_fixture "$w/gh.1.json" 'rollup="FAILURE"'
  : > "$w/tmux.unreadable"
  run_park "$w" tick >/dev/null 2>&1
  for _ in $(seq 1 20); do [ ! -e "$w/control.log" ] || break; sleep 0.1; done
  [ ! -e "$w/control.log" ] || fail "interrupted-unreadable: tick relaunched: $(cat "$w/control.log")"
  grep -qx 'pending=1' "$w/state/lane.review-park" || fail "interrupted-unreadable: an unanswered check settled the record"

  w=$(make_world park-interrupted-expired "$GH_URL")
  gh_fixture "$w/gh.1.json"
  kill_park_during_stop "$w"
  : > "$w/agent.alive"
  sed -i.bak "s/^parked_at=.*/parked_at=$(( $(date +%s) - 2 ))/" "$w/state/lane.review-park"
  FM_PARK_ACTION_SECS=1 run_park "$w" tick >/dev/null 2>&1
  [ ! -e "$w/state/lane.review-park" ] || fail "interrupted-expired: alive worker record was not dropped after bound"
  pass "a pending park stays watched during stop, promotes a later stop, and expires only after the stop bound"
}

test_hung_pending_check_ends_within_the_tick() {
  local w out start took
  w=$(make_world park-pending-hang "$GH_URL")
  gh_fixture "$w/gh.1.json"
  kill_park_during_stop "$w"
  cp "$w/state/lane.meta" "$w/state/lane2.meta"
  cp "$w/state/lane.review-park" "$w/state/lane2.review-park"
  : > "$w/tmux.hang"
  start=$(date +%s)
  out=$(FM_PARK_TICK_SECS=2 run_park "$w" tick 2>&1)
  took=$(( $(date +%s) - start ))
  [ "$took" -lt 10 ] || fail "pending-hang: a hung agent check held the tick for ${took}s"
  [ -z "$out" ] && [ ! -e "$w/control.log" ] || fail "pending-hang: tick acted: $out"
  grep -qx 'pending=1' "$w/state/lane.review-park" || fail "pending-hang: an unanswered check settled a pending record"
  grep -qx 'pending=1' "$w/state/lane2.review-park" || fail "pending-hang: an unvisited pending record was settled"
  [ "$(cat "$w/state/.review-park-tick-next" 2>/dev/null)" = lane2 ] \
    || fail "pending-hang: the tick did not save the lane it never reached"
  rm -f "$w/tmux.hang"
  run_park "$w" tick >/dev/null 2>&1
  ! grep -q '^pending=' "$w/state/lane.review-park" "$w/state/lane2.review-park" \
    || fail "pending-hang: the next tick did not settle the pending records"
  pass "a hung agent check on a pending park ends within the tick, and the next tick resumes and settles it"
}

test_failed_park_record_write_leaves_the_agent_running() {
  local w out rc=0
  w=$(make_world park-record-fail "$GH_URL")
  gh_fixture "$w/gh.1.json"
  cat > "$w/fakebin/mv" <<SH
#!/usr/bin/env bash
dest=
for arg; do dest=\$arg; done
[ "\$dest" != "$w/state/lane.review-park" ] || exit 1
exec /bin/mv "\$@"
SH
  chmod +x "$w/fakebin/mv"
  out=$(run_park "$w" park lane 2>&1) || rc=$?
  case "$rc:$out" in 1:*"its park record could not be written"*) ;; *) fail "record-fail: $rc $out" ;; esac
  [ ! -e "$w/control.log" ] || fail "record-fail: the agent was stopped: $(cat "$w/control.log")"
  [ ! -e "$w/state/lane.review-park" ] || fail "record-fail: a park record was left behind"
  ! grep -q "parked on review" "$w/state/lane.status" || fail "record-fail: a parked line was appended"
  pass "a park whose record cannot be written refuses before the agent is stopped"
}

test_park_preflight_refusals_leave_the_agent_running() {
  local w out rc
  w=$(make_world park-preflight "$GH_URL")
  gh_fixture "$w/gh.1.json"

  printf 'v1 gen=gen1 seq=4 state=busy source=claude-hook event=UserPromptSubmit ts=%s\n' "$(date +%s)" > "$w/state/lane.busy-state"
  rc=0; out=$(run_park "$w" park lane 2>&1) || rc=$?
  case "$rc:$out" in 1:*"the agent is not idle"*) ;; *) fail "busy: $rc $out" ;; esac
  printf 'v1 gen=gen1 seq=5 state=idle source=claude-hook event=Stop ts=%s\n' "$(date +%s)" > "$w/state/lane.busy-state"

  printf 'state: working · source: run-step · ci\n' > "$w/crew-state"
  rc=0; out=$(run_park "$w" park lane 2>&1) || rc=$?
  case "$rc:$out" in 1:*"has not finished at a ready report"*) ;; *) fail "working: $rc $out" ;; esac
  rm -f "$w/crew-state"

  mkdir -p "$w/state/lane.inbox"; : > "$w/state/lane.inbox/001.msg"
  rc=0; out=$(run_park "$w" park lane 2>&1) || rc=$?
  case "$rc:$out" in 1:*"steering inbox"*) ;; *) fail "inbox: $rc $out" ;; esac
  rm -f "$w/state/lane.inbox/001.msg"

  printf 'dirty\n' > "$(fm_meta_get_test "$w" worktree)/dirty.txt"
  rc=0; out=$(run_park "$w" park lane 2>&1) || rc=$?
  case "$rc:$out" in 1:*"uncommitted changes"*) ;; *) fail "dirty: $rc $out" ;; esac
  rm -f "$(fm_meta_get_test "$w" worktree)/dirty.txt"

  mv "$w/state/lane.check.sh" "$w/state/lane.check.off"
  rc=0; out=$(run_park "$w" park lane 2>&1) || rc=$?
  case "$rc:$out" in 1:*"no merge poll is armed"*) ;; *) fail "no-poll: $rc $out" ;; esac
  mv "$w/state/lane.check.off" "$w/state/lane.check.sh"

  gh_fixture "$w/gh.1.json" head=0000000000000000000000000000000000000003
  rc=0; out=$(run_park "$w" park lane 2>&1) || rc=$?
  case "$rc:$out" in 1:*"the local copy is at"*) ;; *) fail "local-behind: $rc $out" ;; esac
  gh_fixture "$w/gh.1.json"

  : > "$w/treehouse.fail"
  rc=0; out=$(run_park "$w" park lane 2>&1) || rc=$?
  case "$rc:$out" in 1:*"could not be leased durably"*) ;; *) fail "lease-fail: $rc $out" ;; esac
  rm -f "$w/treehouse.fail"

  : > "$w/control.fail"
  rc=0; out=$(run_park "$w" park lane 2>&1) || rc=$?
  case "$rc:$out" in 1:*"the agent could not be stopped"*) ;; *) fail "control-fail: $rc $out" ;; esac
  grep -qx 'pending=1' "$w/state/lane.review-park" || fail "control-fail: no pending record for the tick to settle"
  rm -f "$w/control.fail" "$w/control.log"
  : > "$w/agent.alive"
  run_park "$w" tick >/dev/null 2>&1
  grep -qx 'pending=1' "$w/state/lane.review-park" || fail "control-fail: the tick dropped the record before the stop bound"
  FM_PARK_ACTION_SECS=0 run_park "$w" tick >/dev/null 2>&1
  [ ! -e "$w/state/lane.review-park" ] || fail "control-fail: the record of a running agent outlived the stop bound"
  [ ! -e "$w/control.log" ] || fail "control-fail: the tick acted on the lane: $(cat "$w/control.log")"

  ! grep -q "parked on review" "$w/state/lane.status" || fail "preflight: a parked line was appended"
  pass "park refuses a busy or unfinished worker, a waiting instruction, a dirty or lagging copy, an unarmed merge poll, an unleasable slot, and a failed stop"
}

test_park_refuses_a_declared_wait_for_the_workers_own_job() {
  local w out rc=0
  w=$(make_world park-own-job "$GH_URL")
  gh_fixture "$w/gh.1.json"
  printf 'state: paused · source: status-log · own background checks\n' > "$w/crew-state"
  printf 'paused [wait=job] [at=1]: own background checks; resume when /tmp/end exists\n' > "$w/state/lane.status"
  out=$(run_park "$w" park lane 2>&1) || rc=$?
  case "$rc:$out" in 1:*"declared a wait for its own running job"*) ;; *) fail "own-job wait: $rc $out" ;; esac
  [ ! -e "$w/control.log" ] || fail "own-job wait: the agent was stopped: $(cat "$w/control.log")"
  [ ! -e "$w/state/lane.review-park" ] || fail "own-job wait: a park record was written"
  pass "park refuses a lane whose newest status declares a wait for the worker's own job, and never stops its agent"
}

test_park_refuses_a_job_wait_behind_supervisor_lines() {
  local w out rc variant
  for variant in overdue resolved held; do
    w=$(make_world "park-job-$variant" "$GH_URL")
    gh_fixture "$w/gh.1.json"
    printf 'state: done · source: run-step · pipeline done\n' > "$w/crew-state"
    {
      printf 'paused [wait=job] [at=1]: own job\n'
      case "$variant" in
        overdue) printf 'blocked [key=paused-overdue-lane]: paused 90000s, wait overdue - decide or release\n' ;;
        resolved) printf 'blocked [key=paused-overdue-lane]: wait overdue\nresolved [key=paused-overdue-lane]: keep waiting\n' ;;
        held) printf 'captain-held [key=other]: transferred\n' ;;
      esac
    } > "$w/state/lane.status"
    rc=0; out=$(run_park "$w" park lane 2>&1) || rc=$?
    case "$rc:$out" in 1:*"declared a wait for its own running job"*) ;; *) fail "job-$variant: $rc $out" ;; esac
    [ ! -e "$w/control.log" ] || fail "job-$variant: the agent was stopped"
    [ ! -e "$w/state/lane.review-park" ] || fail "job-$variant: a park record was written"
  done
  for variant in "done" own-resolved other-blocked; do
    w=$(make_world "park-job-end-$variant" "$GH_URL")
    gh_fixture "$w/gh.1.json"
    printf 'state: done · source: run-step · pipeline done\n' > "$w/crew-state"
    case "$variant" in
      done) printf 'paused [wait=job] [at=1]: own job\ndone [at=2]: PR %s\n' "$GH_URL" ;;
      own-resolved) printf 'paused [wait=job] [at=1]: own job\nresolved: finished\n' ;;
      other-blocked) printf 'paused [wait=job] [at=1]: own job\nblocked [key=x]: stuck\n' ;;
    esac > "$w/state/lane.status"
    rc=0; out=$(run_park "$w" park lane 2>&1) || rc=$?
    [ "$rc" = 0 ] || fail "job-end-$variant: exit $rc: $out"
  done
  pass "park reads past supervisor lines to a job wait, and a later worker line ends it"
}

test_job_wait_tag_positions() {
  local jl
  for jl in 'paused [wait=job] [at=1]: x' 'paused [at=1] [wait=job]: x' 'paused [at=10:30] [wait=job]: x' 'paused: [wait=job] [at=1] x' 'paused [wait=job]'; do
    ( . "$ROOT/bin/fm-classify-lib.sh"; status_is_job_wait "$jl" ) || fail "job tag not read in: $jl"
  done
  for jl in 'paused: waiting, [wait=job] later' 'paused: [wait=jo' 'paused [wait=jobs]: x' 'paused: plain' 'done: [wait=job]'; do
    ! ( . "$ROOT/bin/fm-classify-lib.sh"; status_is_job_wait "$jl" ) || fail "job tag wrongly read in: $jl"
  done
  pass "the job-wait tag counts before the colon or at the note head, never later"
}

test_park_still_parks_a_done_pr_lane_and_a_paused_review_wait() {
  local w out rc=0
  w=$(make_world park-review-waits "$GH_URL")
  gh_fixture "$w/gh.1.json"
  printf 'done [at=1]: PR %s\n' "$GH_URL" > "$w/state/lane.status"
  out=$(run_park "$w" park lane 2>&1) || rc=$?
  [ "$rc" = 0 ] || fail "done PR: exit $rc: $out"
  [ "$(cat "$w/control.log")" = "lane exit" ] || fail "done PR lane was not stopped: $(cat "$w/control.log" 2>/dev/null)"
  w=$(make_world park-paused-review "$GH_URL")
  gh_fixture "$w/gh.1.json"
  printf 'state: paused · source: status-log · awaiting review\n' > "$w/crew-state"
  printf 'paused [at=1]: PR %s awaits review\n' "$GH_URL" > "$w/state/lane.status"
  rc=0; out=$(run_park "$w" park lane 2>&1) || rc=$?
  [ "$rc" = 0 ] || fail "paused review wait: exit $rc: $out"
  [ "$(cat "$w/control.log")" = "lane exit" ] || fail "paused review wait was not stopped"
  pass "park still stops a done PR lane and an untagged paused review wait"
}

test_repark_reuses_its_own_lease_and_refuses_a_foreign_one() {
  local w wt out rc=0
  w=$(make_world repark-lease "$GH_URL")
  gh_fixture "$w/gh.1.json"
  wt=$(cd "$(fm_meta_get_test "$w" worktree)" && pwd -P)
  printf '[{"name":"3","path":"%s","status":"leased","lease_holder":"lane"}]\n' "$wt" > "$w/treehouse.status.json"
  out=$(run_park "$w" park lane 2>&1) || fail "own-lease: park refused: $out"
  ! grep -q '^lease ' "$w/treehouse.log" || fail "own-lease: leased the slot a second time"
  grep -qx "slot_leased=yes" "$w/state/lane.review-park" || fail "own-lease: record does not note the lease"

  w=$(make_world foreign-lease "$GH_URL")
  gh_fixture "$w/gh.1.json"
  wt=$(cd "$(fm_meta_get_test "$w" worktree)" && pwd -P)
  printf '[{"name":"3","path":"%s","status":"leased","lease_holder":"other-task"}]\n' "$wt" > "$w/treehouse.status.json"
  : > "$w/treehouse.fail"
  out=$(run_park "$w" park lane 2>&1) || rc=$?
  case "$rc:$out" in 1:*"could not be leased durably"*) ;; *) fail "foreign-lease: $rc $out" ;; esac
  [ ! -e "$w/control.log" ] || fail "foreign-lease: the agent was stopped"
  pass "a lane re-parked after a relaunch keeps its own durable lease, and a slot leased to another holder refuses the park"
}

fm_meta_get_test() {  # <world> <key>
  sed -n "s/^$2=//p" "$1/state/lane.meta" | tail -1
}

# Park a world through the real park path, then reset the forge read counter.
park_world() {  # <world>
  local o; o=$(run_park "$1" park lane 2>&1) || fail "setup: park failed for $1: $o"
  rm -f "$1/gh.count" "$1/control.log"
}

# Waits for a detached lane action to publish its outcome for the next tick.
wait_report() {  # <world> <label>
  for _ in $(seq 1 200); do
    ! compgen -G "$1/state/.review-park-report-*" >/dev/null || return 0
    sleep 0.1
  done
  fail "$2: no detached action reported within 20s"
}

# Waits for a detached land to settle. It publishes its report before it
# removes the pending request, so a removed request means the report exists.
wait_land_settled() {  # <world> <label>
  for _ in $(seq 1 200); do
    [ -e "$1/state/lane.review-park-land" ] || break
    sleep 0.1
  done
  [ ! -e "$1/state/lane.review-park-land" ] || fail "$2: the pending cleanup request was not cleared within 20s"
  compgen -G "$1/state/.review-park-report-*" >/dev/null || fail "$2: the pending request was cleared without a reported outcome"
}

# One tick that starts a lane action, then the next tick, which reports its
# outcome; prints that report.
tick_and_report() {  # <world> <label>
  local out
  out=$(run_park "$1" tick 2>&1) || fail "$2: tick failed: $out"
  [ -z "$out" ] || fail "$2: the starting tick printed: $out"
  wait_report "$1" "$2"
  run_park "$1" tick 2>&1 || fail "$2: the reporting tick failed"
}

expect_relaunch() {  # <world> <label> <trigger-substring>
  local world=$1 label=$2 want=$3 out
  out=$(tick_and_report "$world" "$label")
  case "$out" in "relaunched lane: PR "*"$want"*) ;; *) fail "$label: tick output: $out" ;; esac
  head -1 "$world/control.log" | grep -q "^lane relaunch --note-file " || fail "$label: no relaunch call: $(cat "$world/control.log")"
  grep -qF "$want" "$world/control.log" || fail "$label: the relaunch note does not carry the trigger"
  grep -qF "same local copy on the same branch" "$world/control.log" || fail "$label: the note does not name the same copy and branch"
  [ ! -e "$world/state/lane.review-park" ] || fail "$label: park record kept after relaunch"
  tail -1 "$world/state/lane.status" | grep -q "^working \[at=[0-9]*\]: relaunched from review park: .*$want" \
    || fail "$label: no working line: $(tail -1 "$world/state/lane.status")"
}

test_each_relaunch_trigger_relaunches_a_fresh_worker() {
  local w later
  later=$(date -u -v+1H +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)

  w=$(make_world trig-head "$GH_URL"); gh_fixture "$w/gh.1.json"; park_world "$w"
  rm -f "$w"/gh.*.json; gh_fixture "$w/gh.1.json" head=0000000000000000000000000000000000000009
  expect_relaunch "$w" head "the head moved to 000000000000"

  w=$(make_world trig-ci "$GH_URL"); gh_fixture "$w/gh.1.json"; park_world "$w"
  gh_fixture "$w/gh.1.json" 'rollup="FAILURE"'
  expect_relaunch "$w" ci "checks are failing"

  w=$(make_world trig-changes "$GH_URL"); gh_fixture "$w/gh.1.json"; park_world "$w"
  gh_fixture "$w/gh.1.json" decision=CHANGES_REQUESTED
  expect_relaunch "$w" changes "changes were requested"

  w=$(make_world trig-thread "$GH_URL"); gh_fixture "$w/gh.1.json"; park_world "$w"
  gh_fixture "$w/gh.1.json" 'threads=[{"isResolved":false}]' total=1
  expect_relaunch "$w" thread "1 review thread(s) unresolved"

  w=$(make_world trig-incomplete-threads "$GH_URL"); gh_fixture "$w/gh.1.json"; park_world "$w"
  gh_fixture "$w/gh.1.json" 'threads=[]' total=150
  expect_relaunch "$w" incomplete-threads "review threads could not all be read"

  w=$(make_world trig-incomplete-reviews "$GH_URL"); gh_fixture "$w/gh.1.json"; park_world "$w"
  jq '.data.repository.pullRequest.reviews.totalCount = 101' "$w/gh.1.json" > "$w/truncated.json" && mv "$w/truncated.json" "$w/gh.1.json"
  expect_relaunch "$w" incomplete-reviews "review comments could not all be read"

  w=$(make_world trig-incomplete-thread-comments "$GH_URL"); gh_fixture "$w/gh.1.json"; park_world "$w"
  gh_fixture "$w/gh.1.json" 'threads=[{"isResolved":true,"comments":{"nodes":[{"author":{"login":"reviewer"}}]}}]'
  jq '.data.repository.pullRequest.reviewThreads.nodes[0].comments.totalCount = 101' "$w/gh.1.json" > "$w/truncated.json" && mv "$w/truncated.json" "$w/gh.1.json"
  expect_relaunch "$w" incomplete-thread-comments "review comments could not all be read"

  w=$(make_world trig-conflict "$GH_URL"); gh_fixture "$w/gh.1.json"; park_world "$w"
  gh_fixture "$w/gh.1.json" mergeable=CONFLICTING mss=DIRTY
  expect_relaunch "$w" conflict "merge conflicts"

  w=$(make_world trig-comment "$GH_URL"); gh_fixture "$w/gh.1.json"; park_world "$w"
  gh_fixture "$w/gh.1.json" comments="[{\"author\":{\"login\":\"carol\",\"__typename\":\"User\"},\"createdAt\":\"$later\",\"updatedAt\":\"$later\"}]"
  expect_relaunch "$w" comment "new comments from carol"

  w=$(make_world trig-same-second "$GH_URL"); gh_fixture "$w/gh.1.json"; park_world "$w"
  gh_fixture "$w/gh.1.json" comments="[{\"author\":{\"login\":\"carol\",\"__typename\":\"User\"},\"createdAt\":\"$NOW_ISO\",\"updatedAt\":\"$NOW_ISO\"}]"
  parked_at=$(jq -nr --arg t "$NOW_ISO" '$t | fromdateiso8601')
  sed -i.bak "s/^parked_at=.*/parked_at=$parked_at/" "$w/state/lane.review-park"
  expect_relaunch "$w" same-second "new comments from carol"

  # An inline reply in an already resolved thread leaves no unresolved thread
  # and no new review submission; the reply itself is the new feedback.
  w=$(make_world trig-thread-reply "$GH_URL"); gh_fixture "$w/gh.1.json"; park_world "$w"
  gh_fixture "$w/gh.1.json" total=1 \
    threads="[{\"isResolved\":true,\"comments\":{\"nodes\":[{\"author\":{\"login\":\"erin\",\"__typename\":\"User\"},\"createdAt\":\"$later\",\"updatedAt\":\"$later\"}]}}]"
  expect_relaunch "$w" thread-reply "new comments from erin"

  w=$(make_world trig-gl-edit "$GL_URL"); gl_fixture "$w"; park_world "$w"
  gl_fixture "$w" notes="[{\"notes\":[{\"author\":{\"username\":\"group_42_bot_abc\"},\"system\":false,\"created_at\":\"$OLD_ISO\",\"updated_at\":\"$later\",\"resolvable\":false}]}]"
  expect_relaunch "$w" gitlab-edited-note "new comments from group_42_bot_abc"

  w=$(make_world trig-gl-note "$GL_URL"); gl_fixture "$w"; park_world "$w"
  gl_fixture "$w" notes="[{\"notes\":[{\"author\":{\"username\":\"dave\"},\"system\":false,\"created_at\":\"$later\",\"resolvable\":false}]}]"
  expect_relaunch "$w" gitlab-note "new comments from dave"
  pass "head change, failing checks, changes requested, an unresolved thread, a conflict, and new or edited GitHub or GitLab comments, including an inline reply in a resolved thread, each relaunch a fresh worker with the trigger in its instructions"
}

test_edited_comment_beyond_first_hundred_triggers_relaunch() {
  local w later
  later=$(date -u -v+1H +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)
  w=$(make_world trig-edit-over-100 "$GH_URL")
  gh_fixture "$w/gh.1.json"; park_world "$w"
  # The old one-page response excludes this older edited comment.
  gh_fixture "$w/gh.1.json" comments='[{"author":{"login":"recent","__typename":"User"},"createdAt":"2026-02-01T00:00:00Z","updatedAt":"2026-02-01T00:00:00Z"}]'
  gh_fixture "$w/comment-page1.json" comments="$(jq -cn --arg old "$OLD_ISO" --arg later "$later" '[{author:{login:"greptile-apps",__typename:"Bot"},createdAt:$old,updatedAt:$later}] + [range(99) | {author:{login:"older",__typename:"User"},createdAt:$old,updatedAt:$old}]')"
  gh_fixture "$w/comment-page2.json" comments='[{"author":{"login":"newest","__typename":"User"},"createdAt":"2026-03-01T00:00:00Z","updatedAt":"2026-03-01T00:00:00Z"}]'
  jq -s '
    .[0] as $one | .[1] as $two
    | [($one | .data.repository.pullRequest.comments.totalCount=101
              | .data.repository.pullRequest.comments.pageInfo={hasNextPage:true,endCursor:"page-1"}),
       ($two | .data.repository.pullRequest.comments.totalCount=101
              | .data.repository.pullRequest.comments.pageInfo={hasNextPage:false,endCursor:null})]
  ' "$w/comment-page1.json" "$w/comment-page2.json" > "$w/gh.1.pages.json"
  expect_relaunch "$w" edited-comment-over-100 "new comments from greptile-apps"
  pass "an edited comment older than the latest 100 is detected and relaunches the parked lane"
}

test_behind_base_does_not_relaunch() {
  local w out
  w=$(make_world trig-behind "$GH_URL"); gh_fixture "$w/gh.1.json"; park_world "$w"
  gh_fixture "$w/gh.1.json" mss=BEHIND
  out=$(run_park "$w" tick 2>&1)
  [ -z "$out" ] && [ ! -e "$w/control.log" ] || fail "behind: tick acted: $out"
  [ -e "$w/state/lane.review-park" ] || fail "behind: park record lost"
  pass "a parked branch that merely fell behind its base stays parked"
}

# A Rex lane opted into config/park-release-slot whose copy carries the Claude
# hook wiring and this task's owner claim, with a second free pool slot ready
# for treehouse get --lease to hand out.
release_world() {  # <name> <url>
  local w wt next
  w=$(make_world "$1" "$2")
  printf 'backend=rex\n' >> "$w/state/lane.meta"
  sed -i.bak 's|^window=.*|window=aaaa-1111:bbbb-2222|' "$w/state/lane.meta"
  cat > "$w/fakebin/rex" <<SH
#!/usr/bin/env bash
[ ! -e "$w/rex.unreadable" ] || { echo "server down" >&2; exit 4; }
if [ -e "$w/agent.alive" ]; then echo '{"foreground":{"pid":1,"name":"claude","argv0":"claude"}}'; else echo '{"last_exit":0}'; fi
SH
  chmod +x "$w/fakebin/rex"
  : > "$w/config/park-release-slot"
  wt=$(fm_meta_get_test "$w" worktree)
  printf '.claude/\n' >> "$(git -C "$w/project" rev-parse --path-format=absolute --git-common-dir)/info/exclude"
  mkdir -p "$wt/.claude"
  printf '{}\n' > "$wt/.claude/settings.local.json"
  printf 'task=lane\nhome=%s\n' "$w" > "$(dirname "$wt")/.fm-slot-owner"
  next="$w/root/.treehouse/repo-1/4/repo"
  git -C "$w/project" worktree add -q --detach "$next" main
  printf '%s\n' "$next" > "$w/treehouse.next"
  printf '%s\n' "$w"
}

crew_state() {  # <world>
  FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" FM_CONFIG_OVERRIDE="$1/config" "$ROOT/bin/fm-crew-state.sh" lane 2>&1 | head -1
}

test_released_copy_returns_to_the_pool_and_resumes_in_a_new_one() {
  local w head old new out later
  later=$(date -u -v+1H +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)
  w=$(release_world release-resume "$GH_URL")
  head=$(cat "$w/head")
  old=$(fm_meta_get_test "$w" worktree)
  new=$(cat "$w/treehouse.next")
  gh_fixture "$w/gh.1.json"
  out=$(run_park "$w" park lane 2>&1) || fail "release: park failed: $out"
  [ "$out" = "parked lane: PR $GH_URL clean at ${head:0:12}; agent stopped; copy returned to the pool" ] \
    || fail "release: park output: $out"
  grep -qx "return --force --if-lease-holder lane $old" "$w/treehouse.log" \
    || fail "release: the leased slot was not returned: $(cat "$w/treehouse.log")"
  [ "$(fm_meta_get_test "$w" worktree)" = "$w/state/lane.released-copy" ] \
    || fail "release: the task record still names a copy: $(fm_meta_get_test "$w" worktree)"
  [ ! -e "$w/state/lane.released-copy" ] || fail "release: the released-copy path exists"
  grep -qx slot_released=1 "$w/state/lane.review-park" || fail "release: the park record does not note the release"
  [ ! -e "$old/.claude/settings.local.json" ] || fail "release: the hook wiring stayed in the returned copy"
  [ ! -e "$(dirname "$old")/.fm-slot-owner" ] || fail "release: the owner claim stayed on the returned slot"
  ! git -C "$old" symbolic-ref -q HEAD >/dev/null || fail "release: the returned copy still has the ship branch checked out"
  tail -1 "$w/state/lane.status" | grep -q "; agent stopped and its copy returned to the pool, relaunches in a new copy on review activity$" \
    || fail "release: status line: $(tail -1 "$w/state/lane.status")"
  case "$(run_park "$w" list)" in *"	copy returned to the pool") ;; *) fail "release: list does not show the release" ;; esac
  case "$(crew_state "$w")" in *"paused"*"review-park"*"copy returned to the pool"*) ;; *) fail "release: crew state: $(crew_state "$w")" ;; esac

  rm -f "$w/gh.count" "$w/control.log"
  gh_fixture "$w/gh.1.json" comments="[{\"author\":{\"login\":\"carol\",\"__typename\":\"User\"},\"createdAt\":\"$later\",\"updatedAt\":\"$later\"}]"
  out=$(tick_and_report "$w" release-resume)
  case "$out" in "relaunched lane: PR $GH_URL - new comments from carol") ;; *) fail "resume: tick output: $out" ;; esac
  grep -qx "get --lease --lease-holder lane" "$w/treehouse.log" || fail "resume: no copy was leased: $(cat "$w/treehouse.log")"
  [ "$(fm_meta_get_test "$w" worktree)" = "$new" ] || fail "resume: the task record names $(fm_meta_get_test "$w" worktree), not the new copy"
  [ "$(git -C "$new" symbolic-ref --short HEAD)" = fm/lane ] && [ "$(git -C "$new" rev-parse HEAD)" = "$head" ] \
    || fail "resume: the new copy is not on fm/lane at the parked head"
  grep -qx task=lane "$(dirname "$new")/.fm-slot-owner" || fail "resume: the new slot is not claimed for the lane"
  head -1 "$w/control.log" | grep -q "^lane relaunch --note-file " || fail "resume: no relaunch call: $(cat "$w/control.log")"
  grep -qF "relaunched in a new local copy (the parked one went back to the pool) on the same branch" "$w/control.log" \
    || fail "resume: the note does not name the new copy"
  [ ! -e "$w/state/lane.review-park" ] || fail "resume: park record kept after relaunch"
  pass "with config/park-release-slot a parked lane returns its slot, and review activity relaunches its worker in a new copy on the same branch"
}

test_resume_in_a_secondmate_home_leases_from_the_spawn_pool() {
  local w later parent pool out
  later=$(date -u -v+1H +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)
  w=$(release_world release-secondmate "$GH_URL")
  parent="$TMP_ROOT/release-secondmate-parent"
  mkdir -p "$parent/state" "$parent/config"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$parent" > "$w/.fm-secondmate-parent"
  pool="$TMP_ROOT/release-secondmate-pools/fm-secondmate/$(printf '%s' "$(cd "$w" && pwd -P)" | git hash-object --stdin)"
  gh_fixture "$w/gh.1.json"
  out=$(TREEHOUSE_ROOT="$TMP_ROOT/release-secondmate-pools" run_park "$w" park lane 2>&1) || fail "secondmate: park failed: $out"
  gh_fixture "$w/gh.1.json" comments="[{\"author\":{\"login\":\"carol\",\"__typename\":\"User\"},\"createdAt\":\"$later\",\"updatedAt\":\"$later\"}]"
  TREEHOUSE_ROOT="$TMP_ROOT/release-secondmate-pools" tick_and_report "$w" release-secondmate >/dev/null
  grep -qx "get --lease --lease-holder lane --root $pool" "$w/treehouse.log" \
    || fail "secondmate: the resume did not lease from the home's pool: $(cat "$w/treehouse.log")"
  pass "a resume in a secondmate home leases from that home's own Treehouse pool"
}

test_release_keeps_the_task_record_parseable_for_the_merge_poll() {
  local w
  w=$(release_world release-pr-identity "$GH_URL")
  grep -v '^backend=' "$w/state/lane.meta" | awk '/^pr=/{print "backend=rex"} {print}' > "$w/state/lane.meta.new"
  mv "$w/state/lane.meta.new" "$w/state/lane.meta"
  (. "$ROOT/bin/fm-pr-lib.sh"; fm_pr_metadata_identity_parse "$w/state/lane.meta") || fail "identity: the fixture record does not parse before the release"
  gh_fixture "$w/gh.1.json"
  run_park "$w" park lane >/dev/null 2>&1 || fail "identity: park failed"
  [ "$(fm_meta_get_test "$w" worktree)" = "$w/state/lane.released-copy" ] || fail "identity: the slot was not released"
  (
    # shellcheck source=bin/fm-pr-lib.sh disable=SC1091
    . "$ROOT/bin/fm-pr-lib.sh"
    fm_pr_metadata_identity_parse "$w/state/lane.meta" && [ "$FM_PR_META_URL" = "$GH_URL" ]
  ) || fail "identity: the released task record no longer parses as the PR identity"
  pass "a released lane's task record still parses as its PR identity, so its merge poll stays valid"
}

test_interrupted_release_resumes_in_a_new_copy() {
  local w old new later out
  later=$(date -u -v+1H +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)
  w=$(release_world release-interrupted "$GH_URL")
  old=$(fm_meta_get_test "$w" worktree)
  new=$(cat "$w/treehouse.next")
  gh_fixture "$w/gh.1.json"
  run_park "$w" park lane >/dev/null 2>&1 || fail "interrupted: park failed"
  sed -i.bak '/^slot_released=/d' "$w/state/lane.review-park"
  printf 'slot_releasing=1\n' >> "$w/state/lane.review-park"
  sed -i.bak "s|^worktree=.*|worktree=$old|" "$w/state/lane.meta"
  : > "$w/treehouse.log"
  gh_fixture "$w/gh.1.json" comments="[{\"author\":{\"login\":\"carol\",\"__typename\":\"User\"},\"createdAt\":\"$later\",\"updatedAt\":\"$later\"}]"
  out=$(tick_and_report "$w" release-interrupted)
  case "$out" in "relaunched lane: PR $GH_URL - new comments from carol") ;; *) fail "interrupted: tick output: $out" ;; esac
  grep -qx "get --lease --lease-holder lane" "$w/treehouse.log" || fail "interrupted: no new copy was leased: $(cat "$w/treehouse.log")"
  [ "$(fm_meta_get_test "$w" worktree)" = "$new" ] || fail "interrupted: the task record names $(fm_meta_get_test "$w" worktree), not the new copy"
  pass "a release cut short after the return resumes in a newly leased copy, never the returned one"
}

# A release cut short after the return: the record names the returned slot, its
# owner claim is still this task's, and Treehouse reports $2 for it.
interrupted_release_world() {  # <name> <status-row-json-or-empty>
  local w old
  w=$(release_world "$1" "$GH_URL")
  old=$(fm_meta_get_test "$w" worktree)
  gh_fixture "$w/gh.1.json"
  run_park "$w" park lane >/dev/null 2>&1 || fail "$1: park failed"
  sed -i.bak '/^slot_released=/d' "$w/state/lane.review-park"
  printf 'slot_releasing=1\n' >> "$w/state/lane.review-park"
  sed -i.bak "s|^worktree=.*|worktree=$old|" "$w/state/lane.meta"
  printf 'task=lane\nhome=%s\n' "$w" > "$(dirname "$old")/.fm-slot-owner"
  printf '%s\n' "$2" | sed "s|@OLD@|$old|g" > "$w/treehouse.status.json"
  : > "$w/treehouse.log"
  printf '%s\n' "$w"
}

test_resume_reuses_an_owned_copy_only_while_treehouse_leases_it_to_the_task() {
  local w old new out rc
  new_for() { cat "$1/treehouse.next"; }

  w=$(interrupted_release_world resume-returned '[{"name":"3","path":"@OLD@","status":"available","lease_holder":""}]')
  old=$(fm_meta_get_test "$w" worktree); new=$(new_for "$w")
  out=$(run_park "$w" resume lane --trigger "new comments" 2>&1) || fail "returned: resume failed: $out"
  grep -qx "get --lease --lease-holder lane" "$w/treehouse.log" || fail "returned: no new lease: $(cat "$w/treehouse.log")"
  ! grep -q '^lease ' "$w/treehouse.log" || fail "returned: treehouse lease ran on the returned copy"
  [ "$(fm_meta_get_test "$w" worktree)" = "$new" ] || fail "returned: the task record names $(fm_meta_get_test "$w" worktree)"
  [ ! -e "$(dirname "$old")/.fm-slot-owner" ] || fail "returned: the old slot is still claimed"

  w=$(interrupted_release_world resume-still-leased '[{"name":"3","path":"@OLD@","status":"leased","lease_holder":"lane"}]')
  old=$(fm_meta_get_test "$w" worktree)
  out=$(run_park "$w" resume lane --trigger "new comments" 2>&1) || fail "leased: resume failed: $out"
  [ ! -s "$w/treehouse.log" ] || ! grep -q '^get \|^lease ' "$w/treehouse.log" || fail "leased: a lease or get call ran: $(cat "$w/treehouse.log")"
  [ "$(fm_meta_get_test "$w" worktree)" = "$old" ] || fail "leased: the task record left the leased copy"

  w=$(interrupted_release_world resume-foreign-lease '[{"name":"3","path":"@OLD@","status":"leased","lease_holder":"other-task"}]')
  old=$(fm_meta_get_test "$w" worktree); new=$(new_for "$w")
  out=$(run_park "$w" resume lane --trigger "new comments" 2>&1) || fail "foreign: resume failed: $out"
  grep -qx "get --lease --lease-holder lane" "$w/treehouse.log" || fail "foreign: no new lease"
  [ "$(fm_meta_get_test "$w" worktree)" = "$new" ] || fail "foreign: relaunched in $(fm_meta_get_test "$w" worktree)"

  local mode
  for mode in failing invalid missing; do
    w=$(interrupted_release_world "resume-status-$mode" '[{"name":"9","path":"/elsewhere","status":"available","lease_holder":""}]')
    old=$(fm_meta_get_test "$w" worktree)
    case "$mode" in
      failing) printf '%s\n' '#!/usr/bin/env bash' "printf '%s\\n' \"\$*\" >> $w/treehouse.log" "[ \"\${1:-}\" = status ] && exit 1" 'exit 0' > "$w/fakebin/treehouse" ;;
      invalid) printf 'not json\n' > "$w/treehouse.status.json" ;;
    esac
    rc=0
    out=$(run_park "$w" resume lane --trigger "new comments" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "$mode: resume succeeded: $out"
    case "$out" in *"$old"*) ;; *) fail "$mode: the report does not name the copy: $out" ;; esac
    ! grep -q '^get \|^lease \|^return ' "$w/treehouse.log" || fail "$mode: a lease, get or return call ran: $(cat "$w/treehouse.log")"
    ! grep -q " relaunch " "$w/control.log" || fail "$mode: a relaunch ran"
    grep -qx task=lane "$(dirname "$old")/.fm-slot-owner" || fail "$mode: the claim changed"
    [ "$(fm_meta_get_test "$w" worktree)" = "$old" ] || fail "$mode: the task record changed"
    grep -q '^resume_error=' "$w/state/lane.review-park" || fail "$mode: resume_error is not set"
  done
  pass "resume reuses an owned copy only while Treehouse leases it to the task, and stops with nothing changed when the lease cannot be read"
}

test_failed_hand_resume_of_a_pending_park_keeps_the_error_through_the_next_tick() {
  local w out gen
  w=$(make_world pending-resume-fail "$GH_URL"); gh_fixture "$w/gh.1.json"; park_world "$w"
  printf 'pending=1\n' >> "$w/state/lane.review-park"
  gen=$(grep '^spawn_gen=' "$w/state/lane.review-park")
  : > "$w/control.fail"
  out=$(run_park "$w" resume lane --trigger "hand" 2>&1) && fail "pending: resume succeeded: $out"
  ! grep -q '^pending=' "$w/state/lane.review-park" || fail "pending: the failed resume left pending"
  grep -q '^resume_error=' "$w/state/lane.review-park" || fail "pending: resume_error missing"
  gh_fixture "$w/gh.1.json" 'rollup="FAILURE"'
  rm -f "$w/control.log"
  out=$(run_park "$w" tick 2>&1)
  [ -z "$out" ] && [ ! -e "$w/control.log" ] || fail "pending: the tick acted: $out"
  grep -q '^resume_error=' "$w/state/lane.review-park" || fail "pending: the tick dropped resume_error"
  grep -qx "$gen" "$w/state/lane.review-park" || fail "pending: spawn_gen changed"
  case "$(crew_state "$w")" in *blocked*) ;; *) fail "pending: crew state: $(crew_state "$w")" ;; esac
  rm -f "$w/control.fail"
  out=$(run_park "$w" resume lane --trigger "hand again" 2>&1) || fail "pending: the later resume failed: $out"
  [ ! -e "$w/state/lane.review-park" ] || fail "pending: the later resume kept the record"
  pass "a failed hand resume of a pending park keeps resume_error through the next tick, and a later resume relaunches"
}

test_a_release_whose_return_is_not_fully_recorded_reads_as_paused_and_resumes() {
  local w head new later out state real_mktemp
  later=$(date -u -v+1H +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)
  w=$(release_world release-unrecorded "$GH_URL")
  head=$(cat "$w/head")
  new=$(cat "$w/treehouse.next")
  real_mktemp=$(command -v mktemp)
  cat > "$w/fakebin/mktemp" <<SH
#!/usr/bin/env bash
case "\$*" in *.review-park.*)
  if grep -q '^return ' "$w/treehouse.log" 2>/dev/null && [ ! -e "$w/mktemp.failed" ]; then : > "$w/mktemp.failed"; exit 1; fi ;;
esac
exec "$real_mktemp" "\$@"
SH
  chmod +x "$w/fakebin/mktemp"
  gh_fixture "$w/gh.1.json"
  run_park "$w" park lane >/dev/null 2>&1 || true
  [ -e "$w/mktemp.failed" ] || fail "unrecorded: the first slot_released save did not fail"
  grep -qx 'slot_releasing=1' "$w/state/lane.review-park" || fail "unrecorded: slot_releasing is gone"
  ! grep -q '^slot_released=' "$w/state/lane.review-park" || fail "unrecorded: slot_released was written"
  [ ! -d "$(fm_meta_get_test "$w" worktree)" ] || fail "unrecorded: the recorded copy exists"
  state=$(crew_state "$w")
  case "$state" in *"paused"*"review-park"*"return is in progress or not fully recorded"*"relaunches on review activity"*) ;; *) fail "unrecorded: crew state: $state" ;; esac
  case "$state" in *"worktree gone"*|*"copy returned"*|*"in a new copy"*) fail "unrecorded: crew state claims too much: $state" ;; esac
  gh_fixture "$w/gh.1.json" comments="[{\"author\":{\"login\":\"carol\",\"__typename\":\"User\"},\"createdAt\":\"$later\",\"updatedAt\":\"$later\"}]"
  out=$(tick_and_report "$w" unrecorded)
  case "$out" in "relaunched lane: PR $GH_URL - new comments from carol") ;; *) fail "unrecorded: tick output: $out" ;; esac
  [ "$(fm_meta_get_test "$w" worktree)" = "$new" ] || fail "unrecorded: the task record names $(fm_meta_get_test "$w" worktree), not the new copy"
  [ "$(git -C "$new" symbolic-ref --short HEAD)" = fm/lane ] && [ "$(git -C "$new" rev-parse HEAD)" = "$head" ] \
    || fail "unrecorded: resume did not put fm/lane at the parked head in the new copy"
  pass "a release whose return was not fully recorded reads as paused on review, never as a gone worktree, and resumes in a new copy"
}

test_a_lane_with_no_release_marker_and_no_copy_still_reads_worktree_gone() {
  local w out
  w=$(make_world park-no-marker "$GH_URL")
  gh_fixture "$w/gh.1.json"
  run_park "$w" park lane >/dev/null 2>&1 || fail "no-marker: park failed"
  ! grep -q '^slot_release' "$w/state/lane.review-park" || fail "no-marker: the record has a release marker"
  sed -i.bak "s|^worktree=.*|worktree=$w/no-such-copy|" "$w/state/lane.meta"
  out=$(crew_state "$w")
  case "$out" in *"unknown"*"worktree gone"*) ;; *) fail "no-marker: crew state: $out" ;; esac
  pass "a parked lane with no release marker and no copy still reads as a gone worktree"
}

test_release_flag_off_keeps_the_copy() {
  local w head old out
  w=$(release_world release-off "$GH_URL")
  rm -f "$w/config/park-release-slot"
  head=$(cat "$w/head")
  old=$(fm_meta_get_test "$w" worktree)
  gh_fixture "$w/gh.1.json"
  out=$(run_park "$w" park lane 2>&1) || fail "release-off: park failed: $out"
  [ "$out" = "parked lane: PR $GH_URL clean at ${head:0:12}; agent stopped" ] || fail "release-off: park output: $out"
  ! grep -q '^return ' "$w/treehouse.log" || fail "release-off: the slot was returned without the flag"
  [ "$(fm_meta_get_test "$w" worktree)" = "$old" ] || fail "release-off: the task record lost its copy"
  ! grep -q '^slot_released=' "$w/state/lane.review-park" || fail "release-off: the record notes a release"
  [ -e "$old/.claude/settings.local.json" ] || fail "release-off: the hook wiring was removed"
  [ "$(git -C "$old" symbolic-ref --short HEAD)" = fm/lane ] || fail "release-off: the branch was detached"
  pass "without config/park-release-slot a parked lane keeps its leased copy untouched"
}

test_release_keeps_the_copy_when_it_cannot_be_returned_safely() {
  local w old out
  w=$(make_world release-tmux "$GH_URL")
  : > "$w/config/park-release-slot"
  old=$(fm_meta_get_test "$w" worktree)
  gh_fixture "$w/gh.1.json"
  out=$(run_park "$w" park lane 2>&1) || fail "release-tmux: park failed: $out"
  case "$out" in *"; agent stopped; copy kept because a tmux relaunch cannot start in another copy") ;; *) fail "release-tmux: park output: $out" ;; esac
  ! grep -q '^return ' "$w/treehouse.log" || fail "release-tmux: a tmux slot was returned"
  [ "$(fm_meta_get_test "$w" worktree)" = "$old" ] || fail "release-tmux: the task record lost its copy"

  w=$(release_world release-return-fails "$GH_URL")
  : > "$w/treehouse.return.fail"
  old=$(fm_meta_get_test "$w" worktree)
  gh_fixture "$w/gh.1.json"
  out=$(run_park "$w" park lane 2>&1) || fail "return-fails: park failed: $out"
  case "$out" in *"; agent stopped; copy kept because treehouse return failed: a foreign process remains") ;; *) fail "return-fails: park output: $out" ;; esac
  [ "$(fm_meta_get_test "$w" worktree)" = "$old" ] || fail "return-fails: the task record lost its copy"
  ! grep -q '^slot_released=' "$w/state/lane.review-park" || fail "return-fails: the record notes a release"
  [ "$(git -C "$old" symbolic-ref --short HEAD)" = fm/lane ] || fail "return-fails: the branch was not checked out again"
  [ -e "$(dirname "$old")/.fm-slot-owner" ] || fail "return-fails: the owner claim was dropped"
  pass "a release a tmux relaunch cannot follow, or one treehouse refuses, leaves the lane parked in its copy on its branch"
}

# A rex lane parked without the release flag, then opted in, so only a tick's
# detached release can return its copy.
parked_then_opted_in_world() {  # <name>
  local w
  w=$(release_world "$1" "$GH_URL")
  rm -f "$w/config/park-release-slot"
  gh_fixture "$w/gh.1.json"
  run_park "$w" park lane >/dev/null 2>&1 || fail "$1: park failed"
  : > "$w/config/park-release-slot"
  printf '%s\n' "$w"
}

assert_copy_kept() {  # <world> <label> <old-copy>
  ! grep -q '^return ' "$1/treehouse.log" || fail "$2: the slot was returned: $(cat "$1/treehouse.log")"
  [ "$(fm_meta_get_test "$1" worktree)" = "$3" ] || fail "$2: the task record lost its copy"
  [ -e "$3/.claude/settings.local.json" ] || fail "$2: the hook wiring was removed"
  [ "$(git -C "$3" symbolic-ref --short HEAD)" = fm/lane ] || fail "$2: the branch was detached"
  ! grep -q '^slot_released=\|^slot_releasing=' "$1/state/lane.review-park" || fail "$2: the record notes a release"
}

test_release_waits_for_a_confirmed_stopped_agent_and_a_free_control_lock() {
  local w old out holder
  w=$(parked_then_opted_in_world release-agent-check)
  old=$(fm_meta_get_test "$w" worktree)
  : > "$w/agent.alive"
  out=$(tick_and_report "$w" agent-running)
  case "$out" in "release-kept lane: PR $GH_URL: copy kept because the recorded endpoint's agent is not confirmed stopped (alive)") ;; *) fail "agent-running: report: $out" ;; esac
  assert_copy_kept "$w" agent-running "$old"

  sleep 3; rm -f "$w"/state/.review-park-report-*
  rm -f "$w/agent.alive"; : > "$w/rex.unreadable"
  out=$(tick_and_report "$w" agent-unknown)
  case "$out" in "release-kept lane: PR $GH_URL: copy kept because the recorded endpoint's agent is not confirmed stopped (unknown)") ;; *) fail "agent-unknown: report: $out" ;; esac
  assert_copy_kept "$w" agent-unknown "$old"

  sleep 3; rm -f "$w"/state/.review-park-report-*
  rm -f "$w/rex.unreadable"
  ( # shellcheck source=/dev/null
    . "$ROOT/bin/fm-wake-lib.sh"; fm_lock_try_acquire "$w/state/.control-lane.lock" && sleep 20 ) &
  holder=$!
  for _ in $(seq 1 50); do [ -e "$w/state/.control-lane.lock" ] && break; sleep 0.1; done
  sleep 2
  run_park "$w" tick >/dev/null 2>&1
  sleep 2
  ! compgen -G "$w/state/.review-park-report-*" >/dev/null || fail "control-lock: a release reported while the control lock was held"
  assert_copy_kept "$w" control-lock "$old"
  kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true
  rm -rf "$w/state/.control-lane.lock"
  out=$(tick_and_report "$w" stopped)
  [ "$out" = "released lane: PR $GH_URL: copy returned to the pool" ] || fail "stopped: tick output: $out"
  grep -qx "return --force --if-lease-holder lane $old" "$w/treehouse.log" || fail "stopped: no return call: $(cat "$w/treehouse.log")"
  pass "a tick's release keeps the copy while the agent reads alive or unreadable or the control lock is busy, and returns it once the agent is stopped"
}

test_park_keeps_the_copy_when_the_agent_is_relaunched_or_the_control_lock_is_busy() {
  local w old out holder
  w=$(release_world park-guard "$GH_URL")
  old=$(fm_meta_get_test "$w" worktree)
  gh_fixture "$w/gh.1.json"
  : > "$w/control.relaunch-after-exit"
  out=$(run_park "$w" park lane 2>&1) || fail "relaunched: park failed: $out"
  case "$out" in *"agent stopped; copy kept because the recorded endpoint's agent is not confirmed stopped (alive)") ;; *) fail "relaunched: output: $out" ;; esac
  assert_copy_kept "$w" relaunched "$old"

  w=$(release_world park-guard-busy "$GH_URL")
  old=$(fm_meta_get_test "$w" worktree)
  gh_fixture "$w/gh.1.json"
  ( # shellcheck source=/dev/null
    . "$ROOT/bin/fm-wake-lib.sh"; fm_lock_try_acquire "$w/state/.control-lane.lock" && sleep 20 ) &
  holder=$!
  for _ in $(seq 1 50); do [ -e "$w/state/.control-lane.lock" ] && break; sleep 0.1; done
  out=$(run_park "$w" park lane 2>&1) || fail "busy: park failed: $out"
  case "$out" in *"agent stopped; copy kept because the task's control lock is busy") ;; *) fail "busy: output: $out" ;; esac
  assert_copy_kept "$w" busy "$old"
  kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true
  pass "park keeps the copy, wiring and branch when the agent was relaunched after the stop or the control lock is busy"
}

test_a_relaunch_since_the_park_cancels_the_release() {
  local w old out
  w=$(parked_then_opted_in_world regen-tick)
  old=$(fm_meta_get_test "$w" worktree)
  grep -qx 'spawn_gen=gen-1' "$w/state/lane.review-park" || fail "tick: park did not save spawn_gen"
  sed -i.bak 's/^spawn_gen=.*/spawn_gen=gen-2/' "$w/state/lane.meta"
  out=$(tick_and_report "$w" regen-tick)
  case "$out" in "release-kept lane: PR $GH_URL: copy kept because the worker was spawned or relaunched since the park"*) ;; *) fail "tick: report: $out" ;; esac
  assert_copy_kept "$w" regen-tick "$old"
  [ -e "$w/state/lane.review-park" ] || fail "tick: the park record was deleted"

  w=$(release_world regen-park "$GH_URL")
  old=$(fm_meta_get_test "$w" worktree)
  gh_fixture "$w/gh.1.json"
  : > "$w/control.regen-after-exit"
  out=$(run_park "$w" park lane 2>&1) || fail "park: failed: $out"
  case "$out" in *"agent stopped; copy kept because the worker was spawned or relaunched since the park"*) ;; *) fail "park: output: $out" ;; esac
  assert_copy_kept "$w" regen-park "$old"

  w=$(release_world regen-settle "$GH_URL")
  sed -i.bak 's/^backend=rex$/backend=herdr/' "$w/state/lane.meta"
  # shellcheck disable=SC2016
  printf '#!/usr/bin/env bash\n[ "${1:-} ${2:-}" = "status --json" ] || exit 1\necho "{\\"server\\":{\\"running\\":false}}"\n' > "$w/fakebin/herdr"
  chmod +x "$w/fakebin/herdr"
  old=$(fm_meta_get_test "$w" worktree)
  gh_fixture "$w/gh.1.json"
  kill_park_during_stop "$w"
  rm -f "$w/config/park-release-slot"
  run_park "$w" tick >/dev/null 2>&1
  ! grep -q '^pending=' "$w/state/lane.review-park" || fail "settle: the record was not promoted"
  grep -qx 'spawn_gen=gen-1' "$w/state/lane.review-park" || fail "settle: the saved spawn_gen was not kept"
  sed -i.bak 's/^spawn_gen=.*/spawn_gen=gen-2/' "$w/state/lane.meta"
  : > "$w/config/park-release-slot"
  out=$(tick_and_report "$w" settle)
  case "$out" in "release-kept lane: PR $GH_URL: copy kept because the worker was spawned or relaunched since the park"*) ;; *) fail "settle: report: $out" ;; esac
  assert_copy_kept "$w" regen-settle "$old"

  w=$(parked_then_opted_in_world regen-missing)
  old=$(fm_meta_get_test "$w" worktree)
  sed -i.bak '/^spawn_gen=/d' "$w/state/lane.review-park"
  out=$(tick_and_report "$w" missing-park)
  case "$out" in "release-kept lane: "*"spawn_gen is missing") ;; *) fail "missing-park: report: $out" ;; esac
  assert_copy_kept "$w" missing-park "$old"
  w=$(parked_then_opted_in_world regen-missing-task)
  old=$(fm_meta_get_test "$w" worktree)
  sed -i.bak '/^spawn_gen=/d' "$w/state/lane.meta"
  out=$(tick_and_report "$w" missing-task)
  case "$out" in "release-kept lane: "*"spawn_gen is missing") ;; *) fail "missing-task: report: $out" ;; esac
  assert_copy_kept "$w" missing-task "$old"
  pass "a changed or missing spawn_gen refuses the release in a tick, in park and after settle_pending"
}

test_release_keeps_the_copy_unless_the_ship_branch_is_at_the_parked_head() {
  local w old new head out later real_git real_mktemp
  later=$(date -u -v+1H +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)

  w=$(release_world ship-other-branch "$GH_URL")
  old=$(fm_meta_get_test "$w" worktree)
  head=$(cat "$w/head")
  git -C "$old" checkout -q -b other
  git -C "$w/project" branch -f fm/lane main
  gh_fixture "$w/gh.1.json"
  out=$(run_park "$w" park lane 2>&1) || fail "other-branch: park failed: $out"
  case "$out" in *"agent stopped; copy kept because the copy is on other, not its ship branch fm/lane") ;; *) fail "other-branch: output: $out" ;; esac
  ! grep -q '^return ' "$w/treehouse.log" || fail "other-branch: the slot was returned"
  [ "$(git -C "$old" symbolic-ref --short HEAD)" = other ] || fail "other-branch: HEAD moved"
  gh_fixture "$w/gh.1.json" comments="[{\"author\":{\"login\":\"carol\",\"__typename\":\"User\"},\"createdAt\":\"$later\",\"updatedAt\":\"$later\"}]"
  out=$(tick_and_report "$w" other-branch)
  case "$out" in "relaunched lane: PR $GH_URL - new comments from carol") ;; *) fail "other-branch: tick output: $out" ;; esac
  [ "$(fm_meta_get_test "$w" worktree)" = "$old" ] || fail "other-branch: the relaunch left the copy"
  [ "$(git -C "$old" rev-parse HEAD)" = "$head" ] || fail "other-branch: the copy left the PR head"

  w=$(release_world ship-stale-detached "$GH_URL")
  old=$(fm_meta_get_test "$w" worktree)
  head=$(cat "$w/head")
  git -C "$old" checkout -q --detach
  git -C "$w/project" branch -f fm/lane main
  gh_fixture "$w/gh.1.json"
  out=$(run_park "$w" park lane 2>&1) || fail "stale-detached: park failed: $out"
  case "$out" in *"agent stopped; copy kept because the ship branch fm/lane is at "*", not the PR head ${head:0:12}") ;; *) fail "stale-detached: output: $out" ;; esac
  ! grep -q '^return ' "$w/treehouse.log" || fail "stale-detached: the slot was returned"
  [ "$(git -C "$old" rev-parse HEAD)" = "$head" ] || fail "stale-detached: HEAD moved"
  ! git -C "$old" symbolic-ref -q HEAD >/dev/null || fail "stale-detached: HEAD was attached"
  [ "$(git -C "$w/project" rev-parse fm/lane)" = "$(git -C "$w/project" rev-parse main)" ] || fail "stale-detached: the branch moved"

  w=$(release_world ship-same-commit "$GH_URL")
  old=$(fm_meta_get_test "$w" worktree)
  git -C "$old" checkout -q -b other
  gh_fixture "$w/gh.1.json"
  out=$(run_park "$w" park lane 2>&1) || fail "same-commit: park failed: $out"
  case "$out" in *"agent stopped; copy kept because the copy is on other, not its ship branch fm/lane") ;; *) fail "same-commit: output: $out" ;; esac
  ! grep -q '^return ' "$w/treehouse.log" || fail "same-commit: the slot was returned"
  [ "$(git -C "$old" symbolic-ref --short HEAD)" = other ] || fail "same-commit: HEAD moved"

  w=$(release_world ship-branch-missing "$GH_URL")
  old=$(fm_meta_get_test "$w" worktree)
  head=$(cat "$w/head")
  new=$(cat "$w/treehouse.next")
  git -C "$old" checkout -q --detach
  git -C "$w/project" branch -D fm/lane >/dev/null
  gh_fixture "$w/gh.1.json"
  out=$(run_park "$w" park lane 2>&1) || fail "branch-missing: park failed: $out"
  [ "$out" = "parked lane: PR $GH_URL clean at ${head:0:12}; agent stopped; copy returned to the pool" ] || fail "branch-missing: output: $out"
  gh_fixture "$w/gh.1.json" comments="[{\"author\":{\"login\":\"carol\",\"__typename\":\"User\"},\"createdAt\":\"$later\",\"updatedAt\":\"$later\"}]"
  out=$(tick_and_report "$w" branch-missing)
  case "$out" in "relaunched lane: PR $GH_URL - new comments from carol") ;; *) fail "branch-missing: tick output: $out" ;; esac
  [ "$(git -C "$new" symbolic-ref --short HEAD)" = fm/lane ] && [ "$(git -C "$new" rev-parse HEAD)" = "$head" ] \
    || fail "branch-missing: resume did not create fm/lane at the parked head"

  w=$(release_world ship-mark-fails "$GH_URL")
  old=$(fm_meta_get_test "$w" worktree)
  real_git=$(command -v git)
  real_mktemp=$(command -v mktemp)
  cat > "$w/fakebin/git" <<SH
#!/usr/bin/env bash
case " \$* " in *" --detach "*) : > "$w/detached.flag" ;; esac
exec "$real_git" "\$@"
SH
  cat > "$w/fakebin/mktemp" <<SH
#!/usr/bin/env bash
case "\$*" in *.review-park.*) [ ! -e "$w/detached.flag" ] || exit 1 ;; esac
exec "$real_mktemp" "\$@"
SH
  chmod +x "$w/fakebin/git" "$w/fakebin/mktemp"
  gh_fixture "$w/gh.1.json"
  out=$(run_park "$w" park lane 2>&1) || true
  case "$out" in *"the park record could not be marked as releasing"*) ;; *) fail "mark-fails: output: $out" ;; esac
  ! grep -q '^return ' "$w/treehouse.log" || fail "mark-fails: the slot was returned"
  [ "$(git -C "$old" symbolic-ref --short HEAD)" = fm/lane ] || fail "mark-fails: the branch was not checked out again"
  pass "a release keeps the copy unless it is on its ship branch with that branch at the parked head, and undoes the detach when it cannot be recorded"
}

test_release_retries_on_later_ticks() {
  local w old out
  w=$(release_world release-retry "$GH_URL")
  : > "$w/treehouse.return.fail"
  old=$(fm_meta_get_test "$w" worktree)
  gh_fixture "$w/gh.1.json"
  run_park "$w" park lane >/dev/null 2>&1 || fail "retry: park failed"
  ! grep -q '^slot_released=' "$w/state/lane.review-park" || fail "retry: the first release succeeded"
  out=$(tick_and_report "$w" retry-refused)
  case "$out" in "release-kept lane: PR $GH_URL: copy kept because treehouse return failed: a foreign process remains") ;; *) fail "retry: refusal report: $out" ;; esac
  sleep 2
  out=$(run_park "$w" tick 2>&1)
  [ -z "$out" ] || fail "retry: the same refusal was reported again: $out"
  sleep 2
  rm -f "$w/treehouse.return.fail"
  out=$(tick_and_report "$w" retry)
  [ "$out" = "released lane: PR $GH_URL: copy returned to the pool" ] || fail "retry: tick output: $out"
  grep -qx slot_released=1 "$w/state/lane.review-park" || fail "retry: a later tick did not return the slot"
  grep -qx "return --force --if-lease-holder lane $old" "$w/treehouse.log" || fail "retry: no return call: $(cat "$w/treehouse.log")"
  [ "$(fm_meta_get_test "$w" worktree)" = "$w/state/lane.released-copy" ] || fail "retry: the task record still names the copy"

  w=$(release_world release-settled "$GH_URL")
  sed -i.bak 's/^backend=rex$/backend=herdr/' "$w/state/lane.meta"
  # shellcheck disable=SC2016
  printf '#!/usr/bin/env bash\n[ "${1:-} ${2:-}" = "status --json" ] || exit 1\necho "{\\"server\\":{\\"running\\":false}}"\n' > "$w/fakebin/herdr"
  chmod +x "$w/fakebin/herdr"
  old=$(fm_meta_get_test "$w" worktree)
  gh_fixture "$w/gh.1.json"
  kill_park_during_stop "$w"
  grep -qx 'pending=1' "$w/state/lane.review-park" || fail "settled: no pending park record"
  out=$(tick_and_report "$w" settled)
  [ "$out" = "released lane: PR $GH_URL: copy returned to the pool" ] || fail "settled: tick output: $out"
  ! grep -q '^pending=' "$w/state/lane.review-park" || fail "settled: the record was not promoted"
  grep -qx slot_released=1 "$w/state/lane.review-park" || fail "settled: the settled park kept its slot"
  grep -qx "return --force --if-lease-holder lane $old" "$w/treehouse.log" || fail "settled: no return call: $(cat "$w/treehouse.log")"
  pass "a refused release is reported once and retried by detached releases on later ticks, and a park settled by a tick returns its slot"
}

test_due_rebase_relaunches_only_with_release_flag() {
  local w
  w=$(make_world trig-rebase "$GH_URL"); : > "$w/config/park-release-slot"
  gh_fixture "$w/gh.1.json"; park_world "$w"
  gh_fixture "$w/gh.1.json" mss=BEHIND
  expect_relaunch "$w" rebase "the branch is behind its base and needs a rebase"
  pass "with config/park-release-slot a parked branch that fell behind its base relaunches for the due rebase"
}

test_project_lock_contention_waits_and_a_later_tick_relaunches() {
  local w head new lock out
  w=$(release_world release-lock-busy "$GH_URL")
  head=$(cat "$w/head")
  new=$(cat "$w/treehouse.next")
  gh_fixture "$w/gh.1.json"; park_world "$w"
  gh_fixture "$w/gh.1.json" 'rollup="FAILURE"'
  lock=$(FM_HOME="$w" fm_treehouse_project_lock_path "$w/project")
  fm_lock_try_acquire "$lock" || fail "lock-busy: the test could not take the project lock"
  out=$(FM_PARK_LOCK_SECS=1 tick_and_report "$w" lock-busy)
  fm_lock_release "$lock"
  case "$out" in "relaunch-waiting lane: PR $GH_URL (checks are failing on ${head:0:12}): no free copy yet, retrying on each tick: another slot allocation or return holds the project") ;; *) fail "lock-busy: tick output: $out" ;; esac
  ! grep -q '^resume_error=' "$w/state/lane.review-park" || fail "lock-busy: the contention was recorded as a failure"
  [ ! -e "$w/control.log" ] || fail "lock-busy: a relaunch ran without a copy"

  out=$(tick_and_report "$w" lock-freed)
  case "$out" in "relaunched lane: PR $GH_URL - checks are failing on "*) ;; *) fail "lock-busy: freed tick output: $out" ;; esac
  [ "$(fm_meta_get_test "$w" worktree)" = "$new" ] || fail "lock-busy: the retry did not record the new copy"
  [ ! -e "$w/state/lane.review-park" ] || fail "lock-busy: park record kept after the relaunch"
  pass "a released lane whose project lock is busy waits instead of failing, and a later tick relaunches it once the lock frees"
}

test_no_free_copy_waits_and_a_later_tick_relaunches_in_a_new_copy() {
  local w head new out
  w=$(release_world release-no-copy "$GH_URL")
  head=$(cat "$w/head")
  new=$(cat "$w/treehouse.next")
  gh_fixture "$w/gh.1.json"; park_world "$w"
  gh_fixture "$w/gh.1.json" 'rollup="FAILURE"'
  : > "$w/treehouse.get.fail"
  out=$(tick_and_report "$w" no-copy)
  [ "$out" = "relaunch-waiting lane: PR $GH_URL (checks are failing on ${head:0:12}): no free copy yet, retrying on each tick: no pool slot could be leased: no worktree is available" ] \
    || fail "no-copy: tick output: $out"
  ! grep -q '^resume_error=' "$w/state/lane.review-park" || fail "no-copy: the wait was recorded as a failure"
  grep -qx slot_released=1 "$w/state/lane.review-park" || fail "no-copy: the record no longer notes the release"
  [ "$(fm_meta_get_test "$w" worktree)" = "$w/state/lane.released-copy" ] || fail "no-copy: the task record names a copy"
  [ ! -e "$w/control.log" ] || fail "no-copy: a relaunch ran without a copy: $(cat "$w/control.log")"
  case "$(crew_state "$w")" in *"paused"*"review-park"*) ;; *) fail "no-copy: crew state: $(crew_state "$w")" ;; esac

  sleep 2
  out=$(run_park "$w" tick 2>&1)
  [ -z "$out" ] || fail "no-copy: the retry tick printed: $out"
  sleep 2
  out=$(run_park "$w" tick 2>&1)
  [ -z "$out" ] || fail "no-copy: the wait was reported again: $out"
  [ ! -e "$w/control.log" ] || fail "no-copy: a retry relaunched without a copy"

  rm -f "$w/treehouse.get.fail"
  git -C "$w/project" branch -q -D fm/lane
  out=$(tick_and_report "$w" no-copy-freed)
  case "$out" in "relaunched lane: PR $GH_URL - checks are failing on "*) ;; *) fail "no-copy: freed tick output: $out" ;; esac
  [ "$(fm_meta_get_test "$w" worktree)" = "$new" ] || fail "no-copy: the retry did not record the new copy"
  [ "$(git -C "$new" symbolic-ref --short HEAD)" = fm/lane ] && [ "$(git -C "$new" rev-parse HEAD)" = "$head" ] \
    || fail "no-copy: the deleted branch was not created again at the parked head"
  head -1 "$w/control.log" | grep -q "^lane relaunch --note-file " || fail "no-copy: no relaunch call: $(cat "$w/control.log")"
  [ ! -e "$w/state/lane.review-park" ] || fail "no-copy: park record kept after the relaunch"
  pass "a released lane with no free copy reports the wait once, and a later tick relaunches it in a new copy once one frees"
}

# A relaunch that takes longer than the whole tick budget still completes: the
# tick only starts it, and nothing bounded by the tick can kill it.
test_slow_relaunch_is_never_cut_short_by_the_tick() {
  local w out
  w=$(make_world tick-slow-relaunch "$GH_URL"); gh_fixture "$w/gh.1.json"; park_world "$w"
  gh_fixture "$w/gh.1.json" 'rollup="FAILURE"'
  printf '#!/usr/bin/env bash\nprintf started > "%s/control.started"\nwhile [ ! -e "%s/control.release" ]; do sleep 0.05; done\nprintf "%%s\\n" "$*" >> "%s/control.log"\n' "$w" "$w" "$w" > "$w/fakebin/fm-control.sh"
  out=$(FM_PARK_TICK_SECS=6 run_park "$w" tick 2>&1)
  [ -z "$out" ] || fail "slow-relaunch: the starting tick printed: $out"
  for _ in $(seq 1 100); do [ -e "$w/control.started" ] && break; sleep 0.1; done
  [ -e "$w/control.started" ] || fail "slow-relaunch: detached action never started"
  # A tick while the relaunch runs leaves the busy lane alone.
  out=$(FM_PARK_TICK_SECS=6 run_park "$w" tick 2>&1)
  [ -z "$out" ] || fail "slow-relaunch: a tick during the relaunch printed: $out"
  : > "$w/control.release"
  wait_report "$w" slow-relaunch
  out=$(FM_PARK_TICK_SECS=6 run_park "$w" tick 2>&1)
  case "$out" in "relaunched lane: PR $GH_URL - checks are failing"*) ;; *) fail "slow-relaunch: report: $out" ;; esac
  [ "$(grep -c ' relaunch ' "$w/control.log")" = 1 ] || fail "slow-relaunch: relaunch calls: $(cat "$w/control.log")"
  [ ! -e "$w/state/lane.review-park" ] || fail "slow-relaunch: the record of a relaunched lane was kept: $(cat "$w/state/lane.review-park")"
  pass "a relaunch slower than the whole tick budget completes once, is never killed, and is reported by the next tick"
}

test_tick_resumes_where_the_last_one_ran_out_of_time() {
  local w out
  w=$(make_world tick-rotate "$GH_URL"); gh_fixture "$w/gh.1.json"; park_world "$w"
  cp "$w/state/lane.meta" "$w/state/lane2.meta"
  cp "$w/state/lane.review-park" "$w/state/lane2.review-park"
  gh_fixture "$w/gh.1.json" 'rollup="FAILURE"'
  # The first lane's read outlasts the whole tick; in the next tick the second
  # lane visited is the slow one, so only the lane that tick starts at relaunches.
  printf 'sleep 8\n' > "$w/gh.1.sh"
  printf 'sleep 8\n' > "$w/gh.3.sh"
  out=$(FM_PARK_TICK_SECS=6 run_park "$w" tick 2>&1)
  [ -z "$out" ] && [ ! -e "$w/control.log" ] || fail "rotate: the slow tick acted: $out"
  FM_PARK_TICK_SECS=6 run_park "$w" tick >/dev/null 2>&1
  wait_report "$w" rotate
  [ "$(grep ' relaunch ' "$w/control.log" | cut -d' ' -f1)" = lane2 ] \
    || fail "rotate: the next tick did not start at the lane the last one never reached: $(grep ' relaunch ' "$w/control.log")"
  [ -e "$w/state/lane.review-park" ] || fail "rotate: the lane read last was relaunched"
  out=$(run_park "$w" tick 2>&1)
  case "$out" in "relaunched lane2: "*) ;; *) fail "rotate: the next tick did not report lane2: $out" ;; esac
  wait_report "$w" rotate-rest
  [ ! -e "$w/state/lane.review-park" ] && [ ! -e "$w/state/lane2.review-park" ] \
    || fail "rotate: a complete tick did not visit every lane: $out"
  pass "a tick that runs out of time resumes at the next unvisited lane, so a slow early lane cannot starve later ones"
}

test_quiet_parked_lane_and_approval_do_not_relaunch() {
  local w later out
  later=$(date -u -v+1H +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)
  w=$(make_world quiet "$GH_URL"); gh_fixture "$w/gh.1.json"; park_world "$w"
  out=$(run_park "$w" tick 2>&1)
  [ -z "$out" ] || fail "quiet: tick printed $out"
  gh_fixture "$w/gh.1.json" extra_reviews=",{\"author\":{\"login\":\"erin\",\"__typename\":\"User\"},\"state\":\"APPROVED\",\"body\":\"\",\"submittedAt\":\"$later\",\"updatedAt\":\"$later\",\"commit\":{\"oid\":\"$(cat "$w/head")\"}}"
  out=$(run_park "$w" tick 2>&1)
  [ -z "$out" ] || fail "approval: tick printed $out"
  [ ! -e "$w/control.log" ] || fail "quiet: a lifecycle call was made: $(cat "$w/control.log")"
  [ -e "$w/state/lane.review-park" ] || fail "quiet: park record lost"
  pass "an unchanged parked PR and a bare approval stay parked silently"
}

test_failed_relaunch_keeps_record_and_stops_retrying() {
  local w out
  w=$(make_world relaunch-fail "$GH_URL"); gh_fixture "$w/gh.1.json"; park_world "$w"
  gh_fixture "$w/gh.1.json" 'rollup="FAILURE"'
  : > "$w/control.fail"
  out=$(tick_and_report "$w" relaunch-fail)
  case "$out" in "relaunch-failed lane: PR $GH_URL (checks are failing"*) ;; *) fail "relaunch-fail: tick output $out" ;; esac
  grep -q '^resume_error=' "$w/state/lane.review-park" || fail "relaunch-fail: record does not note the failure"
  rm -f "$w/control.log"
  out=$(run_park "$w" tick 2>&1)
  [ -z "$out" ] && [ ! -e "$w/control.log" ] || fail "relaunch-fail: tick retried: $out"
  pass "a failed relaunch keeps the park record, reports once, and waits for a manual resume"
}

test_closed_pr_is_reported_once() {
  local w out
  w=$(make_world closed "$GH_URL"); gh_fixture "$w/gh.1.json"; park_world "$w"
  gh_fixture "$w/gh.1.json" state=CLOSED
  out=$(run_park "$w" tick 2>&1)
  [ "$out" = "closed lane: PR $GH_URL was closed without merging; the lane needs a decision" ] || fail "closed: $out"
  out=$(run_park "$w" tick 2>&1)
  [ -z "$out" ] || fail "closed: reported twice: $out"
  [ ! -e "$w/control.log" ] || fail "closed: a lifecycle call was made"

  w=$(make_world closed-default-off "$GL_URL"); gl_fixture "$w" state=closed
  out=$(run_park "$w" tick 2>&1)
  [ -z "$out" ] && [ ! -e "$w/glab.log" ] || fail "closed-default-off: tick acted without opt-in: $out"

  w=$(make_world closed-unparked "$GL_URL"); gl_fixture "$w" state=closed
  : > "$w/config/auto-land"
  out=$(run_park "$w" tick 2>&1)
  [ "$out" = "closed lane: PR $GL_URL was closed without merging; the lane needs a decision" ] || fail "closed-unparked: $out"

  w=$(make_world closed-busy "$GL_URL"); gl_fixture "$w" state=closed
  : > "$w/config/auto-land"
  printf 'v1 gen=gen1 seq=4 state=working source=claude-hook event=Start ts=%s\n' "$(date +%s)" > "$w/state/lane.busy-state"
  out=$(run_park "$w" tick 2>&1)
  [ "$out" = "closed lane: PR $GL_URL was closed without merging; the lane needs a decision" ] || fail "closed-busy: $out"
  [ ! -e "$w/state/lane.review-park" ] && [ ! -e "$w/control.log" ] && [ ! -e "$w/teardown.log" ] \
    || fail "closed-busy: lifecycle action occurred"
  pass "closed-without-merge reporting for unparked lanes requires a feature flag and does not require an idle worker"
}

test_tick_parks_clean_idle_lanes_only_when_opted_in() {
  local w out
  w=$(make_world auto-park "$GL_URL"); gl_fixture "$w"
  out=$(run_park "$w" tick 2>&1)
  [ -z "$out" ] && [ ! -e "$w/control.log" ] || fail "auto-park: tick parked without config/park-on-review: $out"
  : > "$w/config/auto-land"; rm -f "$w/glab.log"
  out=$(run_park "$w" tick 2>&1)
  [ -z "$out" ] || fail "auto-park: unexpected output while auto-land is enabled: $out"
  : > "$w/config/park-on-review"
  gl_fixture "$w" pstatus=running
  out=$(run_park "$w" tick 2>&1)
  [ -z "$out" ] && [ ! -e "$w/control.log" ] || fail "auto-park: parked an unclean lane: $out"
  gl_fixture "$w"
  out=$(tick_and_report "$w" auto-park)
  case "$out" in "parked lane: PR $GL_URL clean at "*) ;; *) fail "auto-park: tick output $out" ;; esac
  [ -e "$w/state/lane.review-park" ] || fail "auto-park: no record"
  pass "tick parks nothing without opt-in, reads nothing when opted out of cleanup too, never parks an unclean lane, and parks a clean idle one under config/park-on-review"
}

test_land_requires_opt_in_but_always_cleans_parked() {
  local w out rc
  w=$(make_world land-off "$GH_URL")
  out=$(run_park "$w" land lane --if-eligible 2>&1)
  [ -z "$out" ] && [ ! -e "$w/teardown.log" ] || fail "land: acted without config/auto-land: $out"
  : > "$w/config/auto-land"
  out=$(run_park "$w" land lane --if-eligible 2>&1)
  [ "$out" = "cleaned up lane: PR $GH_URL merged; lane torn down and its working copy returned" ] || fail "land: $out"
  [ "$(cat "$w/teardown.log")" = lane ] || fail "land: teardown was not called exactly once without --force: $(cat "$w/teardown.log")"

  w=$(make_world land-parked "$GH_URL"); gh_fixture "$w/gh.1.json"; park_world "$w"
  : > "$w/teardown.refuse"
  rc=0; out=$(run_park "$w" land lane --if-eligible 2>&1) || rc=$?
  [ "$rc" = 1 ] || fail "land-refused: exit $rc"
  [ "$out" = "cleanup-refused lane: PR $GH_URL merged; automatic cleanup refused: REFUSED: worktree has work not on any remote and not landed." ] || fail "land-refused: $out"
  pass "merge-time cleanup requires opt-in for unparked lanes and always cleans parked lanes"
}

test_land_queue_fails_when_cleanup_request_cannot_be_written() {
  local w out rc=0
  w=$(make_world land-queue-write-fail "$GH_URL")
  : > "$w/config/auto-land"
  cat > "$w/fakebin/mv" <<SH
#!/usr/bin/env bash
dest=
for arg; do dest=\$arg; done
[ "\$dest" != "$w/state/lane.review-park-land" ] || exit 1
exec /bin/mv "\$@"
SH
  chmod +x "$w/fakebin/mv"
  out=$(run_park "$w" land lane --if-eligible --queue 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "land-queue-write-fail: accepted an unwritable cleanup request: $out"
  [ ! -e "$w/state/lane.review-park-land" ] || fail "land-queue-write-fail: request unexpectedly exists"
  pass "land queue fails when the cleanup request cannot be written"
}

test_land_report_keeps_lost_pool_slot_details() {
  local w out report
  w=$(make_world land-slot-lost "$GH_URL")
  : > "$w/config/auto-land"
  printf 'pr=%s\n' "$GH_URL" > "$w/state/lane.review-park-land"
  cat > "$w/fakebin/fm-teardown.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' 'warning: treehouse return left pool slot 7 (/pool/7) dirty or unverified; the pool lost this slot. Remaining paths:' '  untracked paths:' '  lost.txt'
exit 4
SH
  chmod +x "$w/fakebin/fm-teardown.sh"
  out=$(run_park "$w" tick 2>&1)
  [ -z "$out" ] || fail "land-slot-lost: starting tick printed: $out"
  wait_land_settled "$w" land-slot-lost
  report=$(grep -l 'cleaned up lane:' "$w"/state/.review-park-report-* 2>/dev/null) || fail "land-slot-lost: no saved report"
  grep -q 'pool slot 7' "$report" || fail "land-slot-lost: report omitted lost slot: $(cat "$report")"
  grep -q 'lost.txt' "$report" || fail "land-slot-lost: report omitted leftover path: $(cat "$report")"
  out=$(run_park "$w" tick 2>&1)
  case "$out" in *'pool slot 7'*'lost.txt'*) ;; *) fail "land-slot-lost: tick omitted repair details: $out" ;; esac
  pass "a lost pool slot and its leftover paths survive in the detached land report"
}

# The merge poll's land only starts a detached teardown: it returns at once
# however slow the teardown is, and the next tick reports the outcome, even in
# a home that opted out of everything the tick otherwise watches.
test_detached_land_returns_at_once_and_the_tick_reports_it() {
  local w out
  w=$(make_world land-detached "$GH_URL"); gh_fixture "$w/gh.1.json"; park_world "$w"
  printf '#!/usr/bin/env bash\nprintf started > "%s/teardown.started"\nwhile [ ! -e "%s/teardown.release" ]; do sleep 0.05; done\nprintf "%%s\\n" "$*" >> "%s/teardown.log"\nrm -f "%s/state/lane.review-park" "%s/state/lane.meta"\n' "$w" "$w" "$w" "$w" "$w" > "$w/fakebin/fm-teardown.sh"
  out=$(run_park "$w" land lane --if-eligible --detach 2>&1)
  [ "$out" = "automatic cleanup started" ] || fail "land-detached: $out"
  for _ in $(seq 1 100); do [ -e "$w/teardown.started" ] && break; sleep 0.1; done
  [ -e "$w/teardown.started" ] || fail "land-detached: detached teardown never started"
  [ ! -e "$w/teardown.log" ] || fail "land-detached: teardown completed before release"
  : > "$w/teardown.release"
  wait_land_settled "$w" land-detached
  [ "$(cat "$w/teardown.log")" = lane ] || fail "land-detached: teardown calls: $(cat "$w/teardown.log")"
  out=$(run_park "$w" tick 2>&1)
  [ "$out" = "cleaned up lane: PR $GH_URL merged; lane torn down and its working copy returned" ] || fail "land-detached: report: $out"
  out=$(run_park "$w" tick 2>&1)
  [ -z "$out" ] || fail "land-detached: reported twice: $out"
  pass "a detached merge-time cleanup returns at once, runs its slow teardown to completion, and the next tick reports it once"
}

test_pending_land_recovers_after_watcher_restart() {
  local w out
  w=$(make_world land-recovery "$GH_URL"); gh_fixture "$w/gh.1.json"
  : > "$w/config/auto-land"
  printf 'pr=%s\n' "$GH_URL" > "$w/state/lane.review-park-land"
  cat > "$w/fakebin/fm-teardown.sh" <<SH
#!/usr/bin/env bash
: > "$w/teardown.started"
while [ ! -e "$w/teardown.release" ]; do sleep 0.05; done
echo "Torn down \$1"
SH
  chmod +x "$w/fakebin/fm-teardown.sh"
  out=$(run_park "$w" tick 2>&1)
  [ -z "$out" ] || fail "land-recovery: starting tick printed: $out"
  for _ in $(seq 1 100); do [ -e "$w/teardown.started" ] && break; sleep 0.1; done
  [ -e "$w/teardown.started" ] || fail "land-recovery: cleanup did not start"
  [ -e "$w/state/lane.review-park-land" ] || fail "land-recovery: request removed before cleanup outcome"
  : > "$w/teardown.release"
  wait_land_settled "$w" land-recovery
  out=$(run_park "$w" tick 2>&1)
  [ "$out" = "cleaned up lane: PR $GH_URL merged; lane torn down and its working copy returned" ] || fail "land-recovery: outcome: $out"
  out=$(run_park "$w" tick 2>&1)
  [ -z "$out" ] || fail "land-recovery: outcome reported twice: $out"
  pass "a pending merged-lane cleanup survives watcher restart and reports its outcome once"
}

test_pending_land_retries_after_control_lock_refusal() {
  local w out
  w=$(make_world land-lock-retry "$GH_URL"); gh_fixture "$w/gh.1.json"
  : > "$w/config/auto-land"
  printf 'pr=%s\n' "$GH_URL" > "$w/state/lane.review-park-land"
  cat > "$w/fakebin/fm-teardown.sh" <<SH
#!/usr/bin/env bash
n=\$(cat "$w/teardown.count" 2>/dev/null || echo 0)
n=\$((n + 1)); printf '%s\\n' "\$n" > "$w/teardown.count"
[ "\$n" != 1 ] || { echo 'error: another lifecycle action is already running for task lane; nothing was changed'; exit 1; }
echo "Torn down \$1"
SH
  chmod +x "$w/fakebin/fm-teardown.sh"
  out=$(run_park "$w" tick 2>&1)
  [ -z "$out" ] || fail "land-lock-retry: first tick printed: $out"
  for _ in $(seq 1 100); do [ "$(cat "$w/teardown.count" 2>/dev/null || echo 0)" -ge 1 ] && break; sleep 0.1; done
  [ "$(cat "$w/teardown.count")" = 1 ] || fail "land-lock-retry: first teardown did not run"
  # A tick skips the lane while the first attempt still holds it, and drains
  # any report it published, so tick until the retry runs: every tick must stay
  # silent and the pending request must survive the refusal.
  for _ in $(seq 1 200); do
    [ "$(cat "$w/teardown.count")" = 1 ] || break
    out=$(run_park "$w" tick 2>&1)
    [ -z "$out" ] || fail "land-lock-retry: the lock refusal was reported as an outcome: $out"
    sleep 0.1
  done
  [ "$(cat "$w/teardown.count")" = 2 ] || fail "land-lock-retry: the pending request was never retried"
  wait_land_settled "$w" land-lock-retry
  out=$(run_park "$w" tick 2>&1)
  [ "$out" = "cleaned up lane: PR $GH_URL merged; lane torn down and its working copy returned" ] || fail "land-lock-retry: outcome: $out"
  [ "$(cat "$w/teardown.count")" = 2 ] || fail "land-lock-retry: teardown calls: $(cat "$w/teardown.count")"
  pass "a temporary control-lock refusal stays pending and retries to one reported cleanup outcome"
}

# A cleanup killed partway through its teardown leaves its request behind, so
# the next tick retries it and reports the outcome once.
test_killed_cleanup_is_retried_and_reported_once() {
  local w out pgid
  w=$(make_world land-killed "$GH_URL"); gh_fixture "$w/gh.1.json"
  : > "$w/config/auto-land"
  printf 'pr=%s\n' "$GH_URL" > "$w/state/lane.review-park-land"
  cat > "$w/fakebin/fm-teardown.sh" <<SH
#!/usr/bin/env bash
n=\$(cat "$w/teardown.count" 2>/dev/null || echo 0)
n=\$((n + 1)); printf '%s\\n' "\$n" > "$w/teardown.count"
if [ "\$n" = 1 ]; then
  # Record the detached cleanup's own process group: the nearest ancestor
  # running fm-park.sh run.
  p=\$\$
  while p=\$(ps -o ppid= -p "\$p" | tr -d ' ') && [ "\${p:-1}" -gt 1 ]; do
    case "\$(ps -o command= -p "\$p")" in *"fm-park.sh run lane land"*) ps -o pgid= -p "\$p" | tr -d ' ' > "$w/cleanup.pgid"; break ;; esac
  done
  : > "$w/teardown.started"
  sleep 30
fi
echo "Torn down \$1"
SH
  chmod +x "$w/fakebin/fm-teardown.sh"
  out=$(run_park "$w" tick 2>&1)
  [ -z "$out" ] || fail "land-killed: first tick printed: $out"
  for _ in $(seq 1 100); do [ -e "$w/teardown.started" ] && break; sleep 0.1; done
  pgid=$(cat "$w/cleanup.pgid" 2>/dev/null)
  [ -n "$pgid" ] && [ "$pgid" != "$(ps -o pgid= -p $$ | tr -d ' ')" ] || fail "land-killed: no detached cleanup process group found: '$pgid'"
  kill -KILL -- "-$pgid"
  sleep 0.5
  [ -e "$w/state/lane.review-park-land" ] || fail "land-killed: the killed cleanup lost its request"
  ! compgen -G "$w/state/.review-park-report-*" >/dev/null || fail "land-killed: the killed cleanup published an outcome"
  for _ in $(seq 1 200); do
    [ "$(cat "$w/teardown.count")" = 1 ] || break
    out=$(run_park "$w" tick 2>&1)
    [ -z "$out" ] || fail "land-killed: a retry tick printed: $out"
    sleep 0.1
  done
  [ "$(cat "$w/teardown.count")" = 2 ] || fail "land-killed: the killed cleanup was never retried"
  wait_land_settled "$w" land-killed
  out=$(run_park "$w" tick 2>&1)
  [ "$out" = "cleaned up lane: PR $GH_URL merged; lane torn down and its working copy returned" ] || fail "land-killed: outcome: $out"
  out=$(run_park "$w" tick 2>&1)
  [ -z "$out" ] || fail "land-killed: reported twice: $out"
  pass "a cleanup killed during its teardown keeps its request, and the next tick retries it and reports once"
}

# A cleanup request names the PR that merged. When the lane has since moved on
# to another PR, the request is dropped without tearing anything down.
test_stale_cleanup_request_for_another_pr_is_dropped() {
  local w out
  w=$(make_world land-stale "$GH_URL"); gh_fixture "$w/gh.1.json"
  : > "$w/config/auto-land"
  printf 'pr=%s\n' "$GH_URL" > "$w/state/lane.review-park-land"
  sed -i.bak "s#^pr=.*#pr=${GH_URL%/*}/8#" "$w/state/lane.meta" && rm -f "$w/state/lane.meta.bak"
  out=$(run_park "$w" tick 2>&1)
  [ -z "$out" ] || fail "land-stale: tick printed: $out"
  for _ in $(seq 1 200); do
    [ -e "$w/state/lane.review-park-land" ] || break
    sleep 0.1
  done
  [ ! -e "$w/state/lane.review-park-land" ] || fail "land-stale: the stale request was not dropped within 20s"
  [ ! -e "$w/teardown.log" ] || fail "land-stale: a stale request tore down the lane: $(cat "$w/teardown.log")"
  ! compgen -G "$w/state/.review-park-report-*" >/dev/null || fail "land-stale: a stale request reported: $(cat "$w"/state/.review-park-report-*)"
  out=$(run_park "$w" tick 2>&1)
  [ -z "$out" ] || fail "land-stale: a later tick printed: $out"
  pass "a cleanup request for a PR the lane no longer names is dropped without a teardown or a report"
}

# The tick records its wake before it removes the reports behind it, so a
# failed record loses nothing: the reports stay for the next tick.
test_reports_survive_until_their_wake_is_recorded() {
  local w out report
  w=$(make_world report-durable "$GH_URL")
  report="$w/state/.review-park-report-lane-1-1"
  printf 'cleanup-refused lane: PR %s merged; automatic cleanup refused: REFUSED\n' "$GH_URL" > "$report"
  mkdir "$w/state/.wake-queue"
  out=$(run_park "$w" tick 2>/dev/null)
  [ -z "$out" ] || fail "report-durable: a tick that could not record its wake printed: $out"
  [ -e "$report" ] || fail "report-durable: the report was removed although its wake was not recorded"
  rmdir "$w/state/.wake-queue"
  out=$(run_park "$w" tick 2>&1)
  [ "$out" = "cleanup-refused lane: PR $GH_URL merged; automatic cleanup refused: REFUSED" ] || fail "report-durable: retry: $out"
  [ ! -e "$report" ] || fail "report-durable: the report survived its recorded wake"
  [ "$(awk -F '\t' '$3 == "check" && $4 == "park-on-review"' "$w/state/.wake-queue" | wc -l | tr -d ' ')" = 1 ] \
    || fail "report-durable: wake queue: $(cat "$w/state/.wake-queue")"
  out=$(run_park "$w" tick 2>&1)
  [ -z "$out" ] || fail "report-durable: reported twice: $out"
  pass "an action report survives until the tick has recorded its wake, then is reported once"
}

# A merge-time cleanup that lands while a relaunch of the same lane is under
# way waits for it instead of tearing the lane down mid-relaunch.
test_land_waits_for_an_action_under_way() {
  local w out
  w=$(make_world land-waits "$GH_URL"); gh_fixture "$w/gh.1.json"; park_world "$w"
  gh_fixture "$w/gh.1.json" 'rollup="FAILURE"'
  printf '#!/usr/bin/env bash\nsleep 3\nprintf "%%s\\n" "$*" >> "%s/order.log"\n' "$w" > "$w/fakebin/fm-control.sh"
  printf '#!/usr/bin/env bash\nprintf "teardown\\n" >> "%s/order.log"\n' "$w" > "$w/fakebin/fm-teardown.sh"
  out=$(run_park "$w" tick 2>&1)
  [ -z "$out" ] || fail "land-waits: the starting tick printed: $out"
  for _ in $(seq 1 50); do [ -d "$w/state/.review-park-lane.lock" ] && break; sleep 0.1; done
  [ -d "$w/state/.review-park-lane.lock" ] || fail "land-waits: the relaunch never took the lane lock"
  out=$(run_park "$w" land lane 2>&1)
  case "$out" in "cleaned up lane: "*) ;; *) fail "land-waits: $out" ;; esac
  [ "$(cut -d' ' -f1-2 "$w/order.log" | paste -sd, -)" = "lane relaunch,teardown" ] \
    || fail "land-waits: the teardown did not wait for the relaunch: $(cat "$w/order.log")"
  pass "a merge-time cleanup waits for a relaunch of the same lane that is under way"
}

unset REX_BIN_DIR REX_SERVER REX_BLOCK REX_SESSION

fm_test_run \
  test_github_gate_clean_and_each_unclean_condition \
  test_github_gate_uses_merge_guard_check_supersession \
  test_github_gate_parks_past_named_maintainer_checks \
  test_parked_lane_waiting_on_a_named_maintainer_check_stays_parked \
  test_parked_lane_relaunches_when_a_required_named_check_fails \
  test_github_gate_refuses_until_every_required_check_reports \
  test_github_gate_waits_for_review_bots_or_quiet_window \
  test_gitlab_gate_clean_and_unclean_conditions \
  test_park_stops_agent_records_lane_and_leases_slot \
  test_park_refuses_unsupported_backend_before_side_effects \
  test_park_refuses_when_head_moves_after_the_verdict \
  test_park_refuses_when_the_lane_is_steered_before_the_stop \
  test_park_serializes_final_check_with_inbox_delivery \
  test_park_does_not_hold_metadata_lock_through_control_exit \
  test_interrupted_park_reads_as_parking_and_the_tick_settles_it \
  test_hung_pending_check_ends_within_the_tick \
  test_failed_park_record_write_leaves_the_agent_running \
  test_park_preflight_refusals_leave_the_agent_running \
  test_park_refuses_a_declared_wait_for_the_workers_own_job \
  test_park_refuses_a_job_wait_behind_supervisor_lines \
  test_job_wait_tag_positions \
  test_park_still_parks_a_done_pr_lane_and_a_paused_review_wait \
  test_repark_reuses_its_own_lease_and_refuses_a_foreign_one \
  test_each_relaunch_trigger_relaunches_a_fresh_worker \
  test_edited_comment_beyond_first_hundred_triggers_relaunch \
  test_behind_base_does_not_relaunch \
  test_released_copy_returns_to_the_pool_and_resumes_in_a_new_one \
  test_resume_in_a_secondmate_home_leases_from_the_spawn_pool \
  test_release_keeps_the_task_record_parseable_for_the_merge_poll \
  test_interrupted_release_resumes_in_a_new_copy \
  test_resume_reuses_an_owned_copy_only_while_treehouse_leases_it_to_the_task \
  test_failed_hand_resume_of_a_pending_park_keeps_the_error_through_the_next_tick \
  test_a_release_whose_return_is_not_fully_recorded_reads_as_paused_and_resumes \
  test_a_lane_with_no_release_marker_and_no_copy_still_reads_worktree_gone \
  test_release_flag_off_keeps_the_copy \
  test_release_keeps_the_copy_when_it_cannot_be_returned_safely \
  test_a_relaunch_since_the_park_cancels_the_release \
  test_release_keeps_the_copy_unless_the_ship_branch_is_at_the_parked_head \
  test_release_retries_on_later_ticks \
  test_release_waits_for_a_confirmed_stopped_agent_and_a_free_control_lock \
  test_park_keeps_the_copy_when_the_agent_is_relaunched_or_the_control_lock_is_busy \
  test_due_rebase_relaunches_only_with_release_flag \
  test_project_lock_contention_waits_and_a_later_tick_relaunches \
  test_no_free_copy_waits_and_a_later_tick_relaunches_in_a_new_copy \
  test_slow_relaunch_is_never_cut_short_by_the_tick \
  test_tick_resumes_where_the_last_one_ran_out_of_time \
  test_quiet_parked_lane_and_approval_do_not_relaunch \
  test_failed_relaunch_keeps_record_and_stops_retrying \
  test_closed_pr_is_reported_once \
  test_tick_parks_clean_idle_lanes_only_when_opted_in \
  test_land_requires_opt_in_but_always_cleans_parked \
  test_land_queue_fails_when_cleanup_request_cannot_be_written \
  test_land_report_keeps_lost_pool_slot_details \
  test_detached_land_returns_at_once_and_the_tick_reports_it \
  test_pending_land_recovers_after_watcher_restart \
  test_pending_land_retries_after_control_lock_refusal \
  test_killed_cleanup_is_retried_and_reported_once \
  test_stale_cleanup_request_for_another_pr_is_dropped \
  test_reports_survive_until_their_wake_is_recorded \
  test_land_waits_for_an_action_under_way
