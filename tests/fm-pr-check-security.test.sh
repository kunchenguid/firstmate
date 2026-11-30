#!/usr/bin/env bash
# Security and regression tests for canonical PR parsing, static merge polls,
# private atomic artifacts, authenticated custom checks, and teardown cleanup.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-pr-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-check-lib.sh"

PR_CHECK="$ROOT/bin/fm-pr-check.sh"
PR_MERGE="$ROOT/bin/fm-pr-merge.sh"
POLL="$ROOT/bin/fm-pr-poll.sh"
WATCH="$ROOT/bin/fm-watch.sh"
TEARDOWN="$ROOT/bin/fm-teardown.sh"
REGISTER="$ROOT/bin/fm-check-register.sh"
TMP_ROOT=$(fm_test_tmproot fm-pr-check-security)
fm_git_identity fmtest fmtest@example.invalid
FM_TEST_META_EXPECTED_BASE=main
BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
REAL_CP=$(command -v cp)
REAL_MV=$(command -v mv)
REAL_STAT=$(command -v stat)
REAL_CHMOD=$(command -v chmod)
# The merge path reads a merge request's JSON with the real jq, and BASE_PATH is
# deliberately restricted, so a case that needs jq exposes this one rather than
# depending on the host keeping jq in one of those four directories.
REAL_JQ=$(command -v jq) || fail "these tests read glab's JSON with the real jq, which was not found"

ack_watcher_cycle() {  # <state>
  local state=$1 err sequence generation
  err="$state/.test-wake-drain.err"
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-wake-drain.sh" >/dev/null 2> "$err" || return 1
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  rm -f "$err"
  [ -n "$sequence" ] && [ -n "$generation" ] || return 1
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-wake-drain.sh" --ack-through "$sequence" \
    --recovery-generation "$generation"
}

file_mode() {
  if [ "$(uname)" = Darwin ]; then
    /usr/bin/stat -f %Lp "$1"
  else
    stat -c %a "$1"
  fi
}

process_is_live_non_zombie() {
  local pid=$1 stat
  kill -0 "$pid" 2>/dev/null || return 1
  stat=$(ps -p "$pid" -o stat= 2>/dev/null || true)
  case "$stat" in
    Z*) return 1 ;;
  esac
  return 0
}

LINK_KIND=
LINK_TARGET=
LINK_CONTENT=
LINK_MODE=
make_private_symlink() {
  local base=$1 destination=$2 kind=$3
  LINK_KIND=$kind
  LINK_TARGET="$base/target-$kind"
  LINK_CONTENT=
  LINK_MODE=
  case "$kind" in
    regular)
      LINK_CONTENT='external sentinel'
      printf '%s\n' "$LINK_CONTENT" > "$LINK_TARGET"
      chmod 0644 "$LINK_TARGET"
      LINK_MODE=644
      ;;
    dangling)
      rm -f "$LINK_TARGET"
      ;;
    directory)
      mkdir "$LINK_TARGET"
      printf 'outside\n' > "$LINK_TARGET/keep"
      chmod 0755 "$LINK_TARGET"
      LINK_MODE=755
      ;;
    *) fail "unknown symlink fixture kind" ;;
  esac
  ln -s "$LINK_TARGET" "$destination"
}

assert_private_symlink_unchanged() {
  local link=$1
  [ -L "$link" ] || fail "private destination symlink was replaced"
  case "$LINK_KIND" in
    regular)
      [ "$(cat "$LINK_TARGET")" = "$LINK_CONTENT" ] || fail "external regular target content changed"
      [ "$(file_mode "$LINK_TARGET")" = "$LINK_MODE" ] || fail "external regular target mode changed"
      ;;
    dangling)
      [ ! -e "$LINK_TARGET" ] || fail "dangling target was created"
      ;;
    directory)
      [ -f "$LINK_TARGET/keep" ] || fail "external directory target contents changed"
      [ "$(file_mode "$LINK_TARGET")" = "$LINK_MODE" ] || fail "external directory target mode changed"
      ;;
  esac
}

state_snapshot() {
  local state=$1 file
  (
    cd "$state" || exit 1
    find . \( -type f -o -type l \) -print | LC_ALL=C sort | while IFS= read -r file; do
      if [ -L "$file" ]; then
        printf 'link %s %s\n' "$file" "$(readlink "$file")"
      else
        printf 'file %s %s ' "$file" "$(file_mode "$file")"
        shasum -a 256 "$file" | awk '{print $1}'
      fi
    done
  )
}

make_case() {
  local name=$1 dir fakebin fake_root
  dir="$TMP_ROOT/$name"
  fakebin="$dir/fakebin"
  fake_root="$dir/root"
  mkdir -p "$dir/home/state" "$dir/home/data" "$dir/home/config" "$dir/wt" "$fakebin" "$fake_root/bin"
  ln -s "$REAL_JQ" "$fakebin/jq"
  : > "$dir/home/config/pr-degraded-watch"
  git -C "$dir/wt" init -q
  git -C "$dir/wt" commit -q --allow-empty -m init
  git -C "$dir/wt" update-ref refs/remotes/origin/main "$(git -C "$dir/wt" rev-parse HEAD)"
  cat > "$fake_root/bin/fm-guard.sh" <<'SH'
#!/usr/bin/env bash
printf 'guard\n' >> "$FM_TEST_GUARD_LOG"
SH
  chmod +x "$fake_root/bin/fm-guard.sh"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf 'host=%s\n' "${GH_HOST:-}" >> "$FM_TEST_GH_LOG"
printf '%s\n' "$*" >> "$FM_TEST_GH_LOG"
case "${1:-} ${2:-}" in
  "api graphql")
    printf '%s\n' \
      "state=${FM_TEST_GH_GRAPHQL_STATE:-MERGED}" \
      "merged=${FM_TEST_GH_GRAPHQL_MERGED:-true}" \
      "queued=${FM_TEST_GH_GRAPHQL_QUEUED:-false}" \
      'base=main'
    exit 0
    ;;
  "pr view")
    case " $* " in
      *" --json state,baseRefName "*)
        [ "${FM_TEST_BASE_FAIL:-0}" = 0 ] && [ "${FM_TEST_GH_FAIL:-0}" = 0 ] || exit 1
        [ -z "${FM_TEST_GH_STATE_STARTED:-}" ] || : > "$FM_TEST_GH_STATE_STARTED"
        [ "${FM_TEST_GH_SLEEP:-0}" = 0 ] || sleep "$FM_TEST_GH_SLEEP"
        printf '%s\t%s\n' "${FM_TEST_BASE-main}" "${FM_TEST_GH_STATE:-OPEN}"
        exit 0
        ;;
      *" --json baseRefName "*)
        [ "${FM_TEST_BASE_FAIL:-0}" = 0 ] || exit 1
        printf '%s\n' "${FM_TEST_BASE-main}"
        exit 0
        ;;
      *statusCheckRollup*)
        case " $* " in
          *" --jq "*)
            # The static PR poll's combined read: it applies its own filter
            # with the real jq, so the fixture's state and rollup are what a
            # case controls and the filter's verdict is what the poll sees.
            [ "${FM_TEST_GH_FAIL:-0}" = 0 ] && [ "${FM_TEST_BASE_FAIL:-0}" = 0 ] || exit 1
            [ -z "${FM_TEST_GH_STATE_STARTED:-}" ] || : > "$FM_TEST_GH_STATE_STARTED"
            [ "${FM_TEST_GH_SLEEP:-0}" = 0 ] || sleep "$FM_TEST_GH_SLEEP"
            [ -n "${FM_TEST_JQ:-}" ] || exit 1
            rollup=${FM_TEST_GH_ROLLUP:-'[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SUCCESS"}]'}
            "$FM_TEST_JQ" -nr \
              --arg base "${FM_TEST_BASE-main}" \
              --arg state "${FM_TEST_GH_POLL_STATE:-${FM_TEST_GH_STATE:-OPEN}}" \
              --arg head "${FM_TEST_GH_HEAD:-0123456789abcdef0123456789abcdef01234567}" \
              --argjson rollup "$rollup" \
              '{baseRefName:$base,state:$state,headRefOid:$head,statusCheckRollup:$rollup} | '"${@: -1}"
            ;;
          *)
            printf '%s\n' "{\"state\":\"OPEN\",\"isDraft\":false,\"mergeable\":\"MERGEABLE\",\"mergeStateStatus\":\"CLEAN\",\"headRefOid\":\"${FM_TEST_GH_HEAD:-0123456789abcdef0123456789abcdef01234567}\",\"baseRefName\":\"main\",\"statusCheckRollup\":[{\"__typename\":\"CheckRun\",\"name\":\"ci\",\"status\":\"COMPLETED\",\"conclusion\":\"SUCCESS\"}]}"
            ;;
        esac
        exit 0
        ;;
      *" --json isDraft "*)
        case "$*" in *"${FM_TEST_GH_SLOW_URL:-no-slow-url}"*) sleep "${FM_TEST_GH_SLOW_SECONDS:-30}" ;; esac
        printf '%s\n' "{\"isDraft\":${FM_TEST_GH_DRAFT:-false}}"
        exit 0
        ;;
      *headRefOid,reviewDecision*)
        printf '%s\n' "{\"headRefOid\":\"${FM_TEST_GH_HEAD:-0123456789abcdef0123456789abcdef01234567}\",\"reviewDecision\":\"APPROVED\"}"
        exit 0
        ;;
    esac
    ;;
  "pr merge")
    [ -z "${FM_TEST_GH_MERGE_HOOK:-}" ] || "$FM_TEST_GH_MERGE_HOOK"
    exit 0
    ;;
esac
case " $* " in
  *" api repos/"*"/issues/"*"/comments?per_page=100 "*|*" api repos/"*"/pulls/"*"/reviews?per_page=100 "*|*" api repos/"*"/pulls/"*"/comments?per_page=100 "*)
    printf '%s\n' '[[]]'
    ;;
  *" api repos/"*"/commits/"*"/check-runs?filter=all&per_page=100 "*)
    printf '%s\n' '[{"check_runs":[]}]'
    ;;
  *" api repos/"*"/commits/"*"/statuses?per_page=100 "*)
    printf '%s\n' '[[]]'
    ;;
  *" api --paginate repos/"*"/rules/branches/"*merge_queue*)
    ;;
  *" api --paginate repos/"*"/rules/branches/"*)
    printf '%s\n' '[]'
    ;;
  *" api repos/"*"/branches/"*)
    printf '%s\n' '{"name":"main","protected":false}'
    ;;
  *" api repos/"*"/pulls/"*)
    printf '%s\n' "{\"state\":\"open\",\"user\":{\"login\":\"author\"},\"head\":{\"sha\":\"${FM_TEST_GH_HEAD:-0123456789abcdef0123456789abcdef01234567}\"},\"draft\":false,\"mergeable\":true,\"merged_at\":null}"
    ;;
  *" api repos/"*)
    printf '%s\n' '{"permissions":{"push":false}}'
    ;;
  *" headRefOid "*) printf '%s\n' "${FM_TEST_GH_HEAD:-0123456789abcdef0123456789abcdef01234567}" ;;
  *" state "*)
    [ "${FM_TEST_GH_FAIL:-0}" = 0 ] || exit 1
    [ -z "${FM_TEST_GH_STATE_STARTED:-}" ] || : > "$FM_TEST_GH_STATE_STARTED"
    [ "${FM_TEST_GH_SLEEP:-0}" = 0 ] || sleep "$FM_TEST_GH_SLEEP"
    printf '%s\n' "${FM_TEST_GH_STATE:-OPEN}"
    ;;
esac
SH
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_AXI_LOG"
case "${1:-} ${2:-}" in
  "pr view")
    [ "$#" -eq 5 ] && [ "${4:-}" = --repo ] || exit 2
    printf 'pull_request:\n  number: %s\n  state: %s\n' "$3" "${FM_TEST_GH_MERGE_STATE:-merged}"
    ;;
esac
exit "${FM_TEST_GH_AXI_RC:-0}"
SH
  # The poll and the merge path both read the merge request as JSON
  # (-F json), so that form serves one JSON record whose state and head
  # pipeline a case controls; the degraded detail fetch reads the failed
  # jobs of a pipeline and its failed bridges through the same CLI.
  cat > "$fakebin/glab" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GLAB_LOG"
[ "${FM_TEST_GLAB_FAIL:-0}" = 0 ] || exit 1
[ "${FM_TEST_GLAB_SLEEP:-0}" = 0 ] || sleep "$FM_TEST_GLAB_SLEEP"
case " $* " in
  *" api "*) [ "${FM_TEST_GLAB_STDERR_NOTICE:-0}" = 0 ] || printf '%s\n' 'A new version of glab is available' >&2 ;;
esac
case " $* " in
  *" -F json "*)
    if [ -n "${FM_TEST_GLAB_RAW:-}" ]; then
      printf '%s\n' "$FM_TEST_GLAB_RAW"
      exit 0
    fi
    # The arming probe records, at each record read, whether task-a's poll
    # was already published and whether its control lock was held.
    if [ -n "${FM_TEST_GLAB_ARMING_PROBE:-}" ]; then
      probe=published=no
      [ ! -e "$FM_TEST_GLAB_ARMING_PROBE/task-a.check.sh" ] || probe=published=yes
      if [ -e "$FM_TEST_GLAB_ARMING_PROBE/.control-task-a.lock" ]; then
        probe="$probe locked=yes"
      else
        probe="$probe locked=no"
      fi
      printf '%s\n' "$probe" >> "$FM_TEST_GLAB_LOG.probe"
    fi
    [ -z "${FM_TEST_GLAB_STATE_AFTER:-}" ] || [ ! -e "$FM_TEST_GLAB_LOG.train" ] || FM_TEST_GLAB_STATE=$FM_TEST_GLAB_STATE_AFTER
    printf '%s\n' "{\"target_branch\":\"${FM_TEST_BASE-main}\",\"state\":\"${FM_TEST_GLAB_STATE:-opened}\",\"detailed_merge_status\":\"${FM_TEST_GLAB_DETAIL:-mergeable}\",\"sha\":\"${FM_TEST_GLAB_HEAD-11568153bd75a30fd956da9ba7c1172ae556ada7}\",\"head_pipeline\":{\"id\":${FM_TEST_GLAB_PIPELINE_ID:-941},\"status\":\"${FM_TEST_GLAB_PIPELINE:-success}\",\"sha\":\"37cf1cd139d2810616986b103feb45fead258fe4\"}}"
    ;;
  *" api "*)
    [ "${FM_TEST_GLAB_API_FAIL:-0}" = 0 ] || exit 1
    # A hung detail read that ignores SIGALRM the way glab's Go runtime does,
    # so only a real kill can cut it.
    case "${FM_TEST_GLAB_DETAIL_HANG:-0}:$*" in
      1:*pipelines/*) printf '%s\n' "$$" > "$FM_TEST_GLAB_LOG.hangpid"; trap '' ALRM; exec sleep 60 ;;
    esac
    case "$*" in
      *merge_trains/merge_requests/*)
        : > "$FM_TEST_GLAB_LOG.train"
        case "${FM_TEST_GLAB_TRAIN:-}" in
          car) printf '%s\n' '{"id":5,"status":"idle"}' ;;
          gone) printf '%s\n' '{"message":"404 Not found"}'; printf '%s\n' 'glab: 404 Not Found (HTTP 404)' >&2; exit 1 ;;
          fail) printf '%s\n' 'glab: 500 (HTTP 500)' >&2; exit 1 ;;
          neterr) printf '%s\n' 'glab: Get "https://gitlab.example/api/v4/projects/group%2Fproj404/merge_trains/merge_requests/1404": i/o timeout' >&2; exit 1 ;;
          *) printf '%s\n' 'glab: 404 Not Found (HTTP 404)' >&2; exit 1 ;;
        esac
        ;;
      *merge_trains)
        if [ -n "${FM_TEST_GLAB_TRAINS+x}" ]; then
          printf '%s\n' "$FM_TEST_GLAB_TRAINS"
        elif [ "${FM_TEST_GLAB_TRAIN:-}" = gone ]; then
          printf '%s\n' '[]'
        else
          printf '%s\n' '[{"cars":[{"merge_request":{"iid":7}}]}]'
        fi
        ;;
      *merge_requests/*)
        [ "${FM_TEST_GLAB_RECHECK_FAIL:-0}" = 0 ] || exit 1
        state=${FM_TEST_GLAB_STATE:-opened}
        [ -z "${FM_TEST_GLAB_STATE_AFTER:-}" ] || [ ! -e "$FM_TEST_GLAB_LOG.train" ] || state=$FM_TEST_GLAB_STATE_AFTER
        printf '%s\n' "{\"target_branch\":\"${FM_TEST_BASE_AFTER-${FM_TEST_BASE-main}}\",\"state\":\"$state\"}"
        ;;
      *pipelines/77/jobs*)
        # A child pipeline in another project is served only under that
        # project's own path.
        case "${FM_TEST_GLAB_CHILD_PROJECT:-}:$*" in
          :*|*:*"projects/$FM_TEST_GLAB_CHILD_PROJECT/pipelines/77/"*) printf '%s\n' "${FM_TEST_GLAB_CHILD_JOBS:-[]}" ;;
          *) printf '%s\n' '[]' ;;
        esac
        ;;
      *pipelines/*bridges*) printf '%s\n' "${FM_TEST_GLAB_BRIDGES:-[]}" ;;
      *pipelines/*jobs*) printf '%s\n' "${FM_TEST_GLAB_JOBS:-[]}" ;;
      *) printf '%s\n' '[]' ;;
    esac
    ;;
  *)
    printf 'title:\tfixture merge request\nstate:\t%s\nauthor:\tsomeone\n' "${FM_TEST_GLAB_STATE:-opened}"
    ;;
esac
SH
  # gerrit-axi, reproducing the real CLI's contract: one JSON record on stdout
  # and exit 0 on success, and a non-zero exit with no stdout on any failure.
  # Immutable show -> changeRow -> JSON contract, including branch:
  # https://github.com/slnkjthien/gerrit-axi/blob/64544117b66ec4445f3c0b3cef36f752228952a8/src/axi/commands.js#L512
  # https://github.com/slnkjthien/gerrit-axi/blob/64544117b66ec4445f3c0b3cef36f752228952a8/src/axi/records.js#L87
  # https://github.com/slnkjthien/gerrit-axi/blob/64544117b66ec4445f3c0b3cef36f752228952a8/src/axi/main.js#L162
  # https://github.com/slnkjthien/gerrit-axi/blob/64544117b66ec4445f3c0b3cef36f752228952a8/src/axi/output.js#L49
  # Missing branch normalizes to an empty string:
  # https://github.com/slnkjthien/gerrit-axi/blob/64544117b66ec4445f3c0b3cef36f752228952a8/src/core/changes.js#L337
  # Its defaults are the real server's readings for an OPEN change, and the
  # submit fields are settable independently of the status so a case can build
  # the reading a merged change and a merely submittable change share.
  cat > "$fakebin/gerrit-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GERRIT_AXI_LOG"
[ "${FM_TEST_GERRIT_FAIL:-0}" = 0 ] || exit 1
if [ -n "${FM_TEST_GERRIT_RAW:-}" ]; then
  printf '%s\n' "$FM_TEST_GERRIT_RAW"
  exit 0
fi
change=${FM_TEST_GERRIT_CHANGE:-${2:-0}}
printf '{"ok":true,"op":"show","count":1,"missing":[],"changes":[{"change":%s,"subject":%s,"project":"p","branch":"%s","status":"%s","wip":false,"submit":"%s","submittable":%s,"blocked_on":"%s","patch_set":1,"revision":"%s","url":"%s"}]}\n' \
  "$change" \
  "${FM_TEST_GERRIT_SUBJECT:-\"fixture change\"}" \
  "${FM_TEST_BASE-main}" \
  "${FM_TEST_GERRIT_STATUS:-NEW}" \
  "${FM_TEST_GERRIT_SUBMIT:-NOT_READY}" \
  "${FM_TEST_GERRIT_SUBMITTABLE:-false}" \
  "${FM_TEST_GERRIT_BLOCKED_ON:-Code-Review}" \
  "${FM_TEST_GERRIT_REVISION:-5f07a68436929a527ddc7abadc8ef1abceae40ed}" \
  "${FM_TEST_GERRIT_URL:-https://gerrit.example/c/group/apps/console/+/4201}"
SH
  # no-mistakes, answering only `axi status` the way the real CLI does from a
  # worker copy: a run object, then its branch_sync block. By default the run's
  # result is the copy's own passed HEAD and custody is returned; a case
  # overrides the outcome, the pipeline head, the next action, or makes the read
  # fail.
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
[ -z "${FM_TEST_NM_LOG:-}" ] || printf '%s\n' "$*" >> "$FM_TEST_NM_LOG"
[ "${1:-} ${2:-}" = "axi status" ] || exit 2
[ "${FM_TEST_NM_FAIL:-0}" = 0 ] || exit 1
head=$(git rev-parse HEAD 2>/dev/null) || exit 1
pipeline=${FM_TEST_NM_PIPELINE_HEAD:-$head}
printf 'run:\n  id: "RUNFIXTURE"\n  branch: fm/task\n  status: completed\n  head_sha: %s\noutcome: %s\n' \
  "$pipeline" "${FM_TEST_NM_OUTCOME-passed}"
printf 'branch_sync:\n  state: %s\n  local:\n    head: %s\n  pipeline:\n    current_head: %s\n' \
  "${FM_TEST_NM_SYNC_STATE:-synchronized}" "$head" "$pipeline"
if [ -n "${FM_TEST_NM_NEXT_ACTION:-}" ]; then
  printf '  next_action:\n    code: %s\n    command: no-mistakes axi status\n' "$FM_TEST_NM_NEXT_ACTION"
fi
SH
  chmod +x "$fakebin/gh" "$fakebin/gh-axi" "$fakebin/glab" "$fakebin/gerrit-axi"
  chmod +x "$fakebin/no-mistakes"
  : > "$dir/gh.log"
  : > "$dir/gh-axi.log"
  : > "$dir/glab.log"
  : > "$dir/gerrit-axi.log"
  : > "$dir/guard.log"
  printf '%s\n' "$dir"
}

write_task_meta() {
  local dir=$1 id=${2:-task-a} base=${3:-main}
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" \
    "endpoint_task_id=$id" \
    "worktree=$dir/wt" \
    "project=$dir/project" \
    "kind=ship" \
    "mode=no-mistakes" \
    "expected_base=$base"
}

# Gives the case's copy the remotes origin and backup, both served by
# fakebin/git-remote-probe, and a named head that no ref outside the copy holds.
# Each fetch appends a line to FM_TEST_REMOTE_LOG, sleeps FM_TEST_REMOTE_SLEEP
# seconds (default 0), and fails.
add_probe_remotes() {  # <dir>
  local dir=$1
  cat > "$dir/fakebin/git-remote-probe" <<'SH'
#!/bin/sh
printf 'fetch %s\n' "$1" >> "$FM_TEST_REMOTE_LOG"
sleep "${FM_TEST_REMOTE_SLEEP:-0}"
exit 1
SH
  chmod +x "$dir/fakebin/git-remote-probe"
  git -C "$dir/wt" remote add origin probe::origin
  git -C "$dir/wt" remote add backup probe::backup
  git -C "$dir/wt" commit -q --allow-empty -m 'named head only in the copy'
}

# Extra "field=value" arguments are written before pr=, because
# fm_pr_metadata_identity_parse rejects an unrecognised line after it.
write_poll_meta() {
  local state=$1 id=$2 url=$3 case_dir
  case_dir=$(cd "$state/../.." && pwd)
  shift 3
  fm_write_meta "$state/$id.meta" \
    "window=fm-$id" \
    "worktree=$case_dir/wt" \
    "expected_base=main" \
    "$@" \
    "pr=$url"
}


run_check_entry() {
  local dir=$1
  shift
  FM_ROOT_OVERRIDE="$dir/root" FM_HOME="$dir/home" FM_CONFIG_OVERRIDE="$dir/home/config" \
    FM_TEST_GUARD_LOG="$dir/guard.log" FM_TEST_GH_LOG="$dir/gh.log" \
    FM_TEST_GH_AXI_LOG="$dir/gh-axi.log" FM_TEST_GLAB_LOG="$dir/glab.log" \
    FM_TEST_GERRIT_AXI_LOG="$dir/gerrit-axi.log" FM_TEST_JQ="$REAL_JQ" \
    PATH="$dir/fakebin:$BASE_PATH" \
    "$PR_CHECK" "$@"
}

run_merge_entry() {
  local dir=$1
  shift
  FM_ROOT_OVERRIDE="$dir/root" FM_HOME="$dir/home" FM_CONFIG_OVERRIDE="$dir/home/config" \
    FM_TEST_GUARD_LOG="$dir/guard.log" FM_TEST_GH_LOG="$dir/gh.log" \
    FM_TEST_GH_AXI_LOG="$dir/gh-axi.log" FM_TEST_GLAB_LOG="$dir/glab.log" \
    FM_TEST_GERRIT_AXI_LOG="$dir/gerrit-axi.log" FM_TEST_JQ="$REAL_JQ" \
    PATH="$dir/fakebin:$BASE_PATH" \
    "$PR_MERGE" "$@"
}

test_expected_destination_refuses_registration() {
  local dir out rc
  dir=$(make_case expected-destination)
  write_task_meta "$dir" task-a release/integration
  out=$(run_check_entry "$dir" task-a https://github.com/o/r/pull/1 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a PR on main armed for a task expecting release/integration"
  assert_contains "$out" 'release/integration' 'refusal must name the expected base'
  assert_contains "$out" 'main' 'refusal must name the actual base'
  assert_absent "$dir/home/state/task-a.pr-poll" 'wrong-base PR published a poll'
  pass "registration refuses a PR on the wrong destination"
}

# shellcheck disable=SC2016 # Literal rejected URL bytes are parser test data.
INVALID_URLS=(
  'https://gitlab.com/single/-/merge_requests/1'
  'https://gitlab.com/g/p/-/merge_requests/0'
  'https://gitlab.com/g/p/-/merge_requests/01'
  'https://GitLab.com/g/p/-/merge_requests/1'
  'https://gitlab.com:443/g/p/-/merge_requests/1'
  'https://user@gitlab.com/g/p/-/merge_requests/1'
  'https://gitlab.com/g/p/-/merge_requests/1/'
  'https://gitlab.com/-/p/-/merge_requests/1'
  'https://gitlab.com/g/p.git/-/merge_requests/1'
  'https://gitlab.com/g/p.atom/-/merge_requests/1'
  'https://gitlab.com/g/p/-/merge_requests/1?x=1'
  'https://gitlab.com/g/p/-/merge_requests/1#note'
  'https://gitlab.com/g/p/-/issues/1'
  'https://gitlab.com//p/-/merge_requests/1'
  'https://.gitlab.com/g/p/-/merge_requests/1'
  'https://gitlab.com./g/p/-/merge_requests/1'
  'http://gitlab.com/g/p/-/merge_requests/1'
  'https://gerrit.example/c/proj/+/0'
  'https://gerrit.example/c/proj/+/01'
  'https://gerrit.example/c/proj/+/1/'
  'https://gerrit.example/c/proj/+/1/2'
  'https://gerrit.example/c/proj/+/1?x=1'
  'https://gerrit.example/c/proj/+/1#c'
  'https://gerrit.example/c/proj/+/1/+/2'
  'https://gerrit.example/c//+/1'
  'https://gerrit.example/c/proj//+/1'
  'https://gerrit.example/c/proj.git/+/1'
  'https://gerrit.example/c/-proj/+/1'
  'https://gerrit.example/c/a/-b/+/1'
  'https://gerrit.example/c/./+/1'
  'https://gerrit.example/c/a/../+/1'
  'https://gerrit.example/proj/+/1'
  'https://gerrit.example/c/proj/1'
  'https://gerrit.example/#/c/proj/+/1'
  'https://GERRIT.example/c/proj/+/1'
  'https://gerrit.example:8443/c/proj/+/1'
  'https://user@gerrit.example/c/proj/+/1'
  'https://.gerrit.example/c/proj/+/1'
  'https://gerrit.example./c/proj/+/1'
  'http://gerrit.example/c/proj/+/1'
  'https://github.com/c/proj/+/1'
  'https://gerrit.example/c/proj/+/1 '
  'https://github.com/o/r/pull/1/'
  ' https://github.com/o/r/pull/1'
  'https://github.com/o/r/pull/1 '
  'https://github.com/o /r/pull/1'
  $'https://github.com/o/r/pull/1\t'
  $'https://github.com/o/r/pull/1\r'
  $'https://github.com/o/r/pull/1\nnext'
  $'https://github.com/o/r/pull/1\r\nnext'
  $'https://github.com/o/r/pull/1\001'
  $'https://github.com/o/r/pull/1\033'
  $'https://github.com/o/r/pull/1\177'
  'https://user@github.com/o/r/pull/1'
  'https://user:pass@github.com/o/r/pull/1'
  'https://github.com:443/o/r/pull/1'
  'https://github.com/o%2Fr/pull/1'
  'https://github.com/o/r%2Fz/pull/1'
  'https://github.com/o/r/pull/1%3Fq'
  'https://github.com/o/r/pull/1%23f'
  'https://github.com/o/r/pull/1%24x'
  'https://github.com/o/r/pull/1%28x%29'
  'https://github.com/o/r/pull/1%60x'
  'https://github.com/o/r/pull/1%0D'
  'https://github.com/o/r/pull/1%0A'
  'https://github.com/o/r/pull/1%252Fz'
  'https://github.com//r/pull/1'
  'https://github.com/o//pull/1'
  'https://github.com/o/r//1'
  'https://github.com/o/r/1'
  'https://github.com/o/r/pull/'
  'https://github.com/-owner/r/pull/1'
  'https://github.com/owner-/r/pull/1'
  'https://github.com/owner--name/r/pull/1'
  'https://github.com/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/r/pull/1'
  'https://github.com/o/./pull/1'
  'https://github.com/o/../pull/1'
  'https://github.com/o/r+z/pull/1'
  'https://github.com/o/r/pull/+1'
  'https://github.com/o/r/pull/0'
  'https://github.com/o/r/pull/-1'
  'https://github.com/o/r/pull/01'
  'https://github.com/o/r/pull/0x1'
  'https://github.com/o/r/pull/1e2'
  'https://github.com/o/r/pull/1.0'
  'https://github.com/o/r/issues/1'
  'https://github.com/o/r/x/pull/1'
  'https://github.com/o/r/pull/1/files'
  'https://github.com/o/r/pull/1?q=x'
  'https://github.com/o/r/pull/1#f'
  'https://github.com.evil/o/r/pull/1'
  'https://evilgithub.com/o/r/pull/1'
  'https://gıthub.com/o/r/pull/1'
  'https://xn--gthub-3va.com/o/r/pull/1'
  'http://github.com/o/r/pull/1'
  'ssh://github.com/o/r/pull/1'
  'git://github.com/o/r/pull/1'
  'file://github.com/o/r/pull/1'
  '//github.com/o/r/pull/1'
  'HTTPS://github.com/o/r/pull/1'
  'https://GitHub.com/o/r/pull/1'
  'https://github.com/o$/r/pull/1'
  'https://github.com/o(/r/pull/1'
  'https://github.com/o)/r/pull/1'
  'https://github.com/o`/r/pull/1'
  'https://github.com/o/r`/pull/1'
  'https://github.com/o/r/pull/1`'
  "https://github.com/o/'r'/pull/1"
  'https://github.com/o/"r"/pull/1'
  'https://github.com/o/'\''"r"'\''/pull/1'
  "https://github.com/o/r/pull/1'"
  'https://github.com/o/r/pull/1"'
)

# shellcheck disable=SC2016 # Literal shell syntax is task-ID test data.
INVALID_IDS=(
  '../escape'
  'a/b'
  '.'
  '..'
  '.task'
  'task a'
  $'task\ta'
  $'task\na'
  'task*'
  "task'a"
  'task"a'
  'task;a'
  'task$a'
)

# shellcheck disable=SC2016 # Literal shell syntax is task-ID test data.
UNSAFE_LIFECYCLE_IDS=(
  '../escape'
  'a/b'
  '.'
  '..'
  '.task'
  'task a'
  $'task\ta'
  $'task\na'
  'task*'
  "task'a"
  'task"a'
  'task;a'
  'task$a'
)

test_parser_matrix() {
  local id row url owner repo number
  while IFS='|' read -r url owner repo number; do
    [ -n "$url" ] || continue
    fm_pr_url_parse "$url" || fail "parser rejected canonical URL"
    [ "$FM_PR_URL" = "$url" ] || fail "parser changed canonical URL"
    [ "$FM_PR_OWNER" = "$owner" ] || fail "parser returned wrong owner"
    [ "$FM_PR_REPO" = "$repo" ] || fail "parser returned wrong repository"
    [ "$FM_PR_NUMBER" = "$number" ] || fail "parser returned wrong PR number"
  done <<'EOF'
https://github.com/a/b/pull/1|a|b|1
https://github.com/my-org/repo/pull/42|my-org|repo|42
https://github.com/Owner/repo-name_with.parts/pull/123456|Owner|repo-name_with.parts|123456
EOF
  while IFS='|' read -r url host path number; do
    [ -n "$url" ] || continue
    fm_pr_url_parse "$url" || fail "parser rejected a canonical merge request URL"
    [ "$FM_PR_PROVIDER" = gitlab ] || fail "parser did not tag a merge request URL as gitlab"
    [ "$FM_PR_URL" = "$url" ] || fail "parser changed a canonical merge request URL"
    [ "$FM_PR_HOST" = "$host" ] || fail "parser returned wrong GitLab host"
    [ "$FM_PR_PATH" = "$path" ] || fail "parser returned wrong GitLab project path"
    [ "$FM_PR_NUMBER" = "$number" ] || fail "parser returned wrong merge request number"
    [ -z "$FM_PR_OWNER" ] && [ -z "$FM_PR_REPO" ] \
      || fail "parser set GitHub owner/repository for a merge request URL"
  done <<'EOF'
https://gitlab.com/group/project/-/merge_requests/1|gitlab.com|group/project|1
https://gitlab.com/group/sub/deep/project/-/merge_requests/42|gitlab.com|group/sub/deep/project|42
https://gitlab.example.co.uk/g/p/-/merge_requests/7|gitlab.example.co.uk|g/p|7
https://code.internal/team/tools/ci-runner/-/merge_requests/123456|code.internal|team/tools/ci-runner|123456
EOF
  # A Gerrit project is one nested name, so the whole path is the identity and
  # is never flattened into an owner/repository pair that cannot address it.
  while IFS='|' read -r url host path number; do
    [ -n "$url" ] || continue
    fm_pr_url_parse "$url" || fail "parser rejected a canonical Gerrit change URL"
    [ "$FM_PR_PROVIDER" = gerrit ] || fail "parser did not tag a Gerrit change URL as gerrit"
    [ "$FM_PR_URL" = "$url" ] || fail "parser changed a canonical Gerrit change URL"
    [ "$FM_PR_HOST" = "$host" ] || fail "parser returned wrong Gerrit host"
    [ "$FM_PR_PATH" = "$path" ] || fail "parser returned wrong Gerrit project path"
    [ "$FM_PR_NUMBER" = "$number" ] || fail "parser returned wrong Gerrit change number"
    [ -z "$FM_PR_OWNER" ] && [ -z "$FM_PR_REPO" ] \
      || fail "parser set GitHub owner/repository for a Gerrit change URL"
  done <<'EOF'
https://review.internal/c/group/apps/console/+/4201|review.internal|group/apps/console|4201
https://gerrit.example/c/proj/+/1|gerrit.example|proj|1
https://gerrit.example.co.uk/c/a/b/c/d/+/42|gerrit.example.co.uk|a/b/c/d|42
https://review.internal/c/All-Projects/+/123456|review.internal|All-Projects|123456
EOF
  while IFS='|' read -r url host owner repo number; do
    [ -n "$url" ] || continue
    fm_pr_url_parse "$url" || fail "parser rejected a canonical Forgejo pull request URL"
    [ "$FM_PR_PROVIDER" = forgejo ] || fail "parser did not tag a plural-pulls URL as forgejo"
    [ "$FM_PR_URL" = "$url" ] || fail "parser changed a canonical Forgejo pull request URL"
    [ "$FM_PR_HOST" = "$host" ] || fail "parser returned wrong Forgejo host"
    [ "$FM_PR_PATH" = "$owner/$repo" ] || fail "parser returned wrong Forgejo project path"
    [ "$FM_PR_OWNER" = "$owner" ] || fail "parser returned wrong Forgejo owner"
    [ "$FM_PR_REPO" = "$repo" ] || fail "parser returned wrong Forgejo repository"
    [ "$FM_PR_NUMBER" = "$number" ] || fail "parser returned wrong Forgejo pull request number"
  done <<'EOF'
https://git.example.com/fixture/fixture-repo/pulls/1|git.example.com|fixture|fixture-repo|1
https://code.internal/my-org/repo.name_with-parts/pulls/123456|code.internal|my-org|repo.name_with-parts|123456
EOF
  # A Forgejo-shaped URL on github.com is refused (anti-spoofing, mirroring
  # fm_pr_forge_host_valid's refusal of github.com), and neither GitHub's
  # singular "pull" nor GitLab's "/-/merge_requests/" is accepted as forgejo.
  for row in \
    'https://github.com/fixture/fixture-repo/pulls/1' \
    'https://git.example.com/fixture/fixture-repo/pull/1' \
    'https://git.example.com/group/sub/project/pulls/1'
  do
    ! fm_pr_url_parse "$row" || fail "parser accepted a URL that must not resolve as forgejo: $row"
  done
  fm_pr_url_parse https://github.com/a/b/pull/1 || fail "parser rejected canonical URL"
  [ "$FM_PR_PROVIDER" = github ] || fail "parser did not tag a pull request URL as github"
  [ "$FM_PR_HOST" = github.com ] || fail "parser returned wrong GitHub host"
  [ "$FM_PR_PATH" = a/b ] || fail "parser returned wrong GitHub project path"
  for row in "${INVALID_URLS[@]}"; do
    ! fm_pr_url_parse "$row" || fail "parser accepted a rejected raw-byte URL class"
  done
  for id in -task task- task--a Task-a task_a task.a; do
    fm_pr_task_id_valid "$id" || fail "task ID validator rejected a safe lifecycle-compatible slug"
  done
  fm_task_id_creation_valid _noncanonical \
    || fail "creation validator rejected a task ID after its reserved namespace moved"
  id=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  fm_pr_task_id_valid "$id" || fail "operational validator rejected a path-safe legacy task ID"
  ! fm_task_id_creation_valid "$id" || fail "creation validator accepted an overlong task ID"
  pass "raw-byte parser accepts canonical URLs and rejects the complete adversarial matrix"
}

test_invalid_entrypoints_have_zero_side_effects() {
  local dir before after value rc
  dir=$(make_case invalid-entrypoints)
  write_task_meta "$dir"
  printf 'existing-check\n' > "$dir/home/state/task-a.check.sh"
  printf 'existing-data\n' > "$dir/home/state/task-a.pr-poll"
  chmod 0600 "$dir/home/state/task-a.check.sh" "$dir/home/state/task-a.pr-poll"

  for value in "${INVALID_URLS[@]}"; do
    before=$(state_snapshot "$dir/home/state")
    set +e
    run_check_entry "$dir" task-a "$value" > "$dir/stdout" 2> "$dir/stderr"
    rc=$?
    set -e
    [ "$rc" -ne 0 ] || fail "direct entrypoint accepted invalid URL"
    [ "$(cat "$dir/stderr")" = 'error: invalid PR check request' ] || fail "direct invalid URL diagnostic was not fixed"
    after=$(state_snapshot "$dir/home/state")
    [ "$after" = "$before" ] || fail "direct invalid URL changed prior state"
  done

  for value in "${INVALID_IDS[@]}"; do
    before=$(state_snapshot "$dir/home/state")
    set +e
    run_check_entry "$dir" "$value" https://github.com/o/r/pull/1 > "$dir/stdout" 2> "$dir/stderr"
    rc=$?
    set -e
    [ "$rc" -ne 0 ] || fail "direct entrypoint accepted invalid task ID"
    after=$(state_snapshot "$dir/home/state")
    [ "$after" = "$before" ] || fail "invalid task ID changed state or traversed a path"
  done

  for value in "${INVALID_URLS[@]}"; do
    before=$(state_snapshot "$dir/home/state")
    set +e
    run_merge_entry "$dir" task-a "$value" > "$dir/stdout" 2> "$dir/stderr"
    rc=$?
    set -e
    [ "$rc" -ne 0 ] || fail "merge entrypoint accepted invalid URL"
    [ "$(cat "$dir/stderr")" = 'error: invalid PR merge request' ] || fail "merge invalid URL diagnostic was not fixed"
    after=$(state_snapshot "$dir/home/state")
    [ "$after" = "$before" ] || fail "merge invalid URL changed prior state"
  done

  for value in "${INVALID_IDS[@]}"; do
    before=$(state_snapshot "$dir/home/state")
    set +e
    run_merge_entry "$dir" "$value" https://github.com/o/r/pull/1 > "$dir/stdout" 2> "$dir/stderr"
    rc=$?
    set -e
    [ "$rc" -ne 0 ] || fail "merge entrypoint accepted invalid task ID"
    after=$(state_snapshot "$dir/home/state")
    [ "$after" = "$before" ] || fail "merge invalid task ID changed state"
  done

  for value in "${UNSAFE_LIFECYCLE_IDS[@]}"; do
    before=$(state_snapshot "$dir/home/state")
    set +e
    FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/root" FM_TEST_GUARD_LOG="$dir/guard.log" \
      "$TEARDOWN" "$value" --force > "$dir/stdout" 2> "$dir/stderr"
    rc=$?
    set -e
    [ "$rc" -ne 0 ] || fail "teardown accepted invalid task ID"
    [ "$(cat "$dir/stderr")" = 'error: invalid teardown request' ] \
      || fail "teardown invalid task ID diagnostic was not fixed"
    after=$(state_snapshot "$dir/home/state")
    [ "$after" = "$before" ] || fail "teardown invalid task ID changed state"
  done

  set +e
  run_check_entry "$dir" > /dev/null 2> "$dir/stderr"; rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "direct entrypoint accepted zero arguments"
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/1 extra > /dev/null 2> "$dir/stderr"; rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "direct entrypoint accepted extra arguments"
  set +e
  run_merge_entry "$dir" > /dev/null 2> "$dir/stderr"; rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "merge entrypoint accepted zero arguments"

  [ ! -s "$dir/gh.log" ] || fail "invalid direct or merge data called gh"
  [ ! -s "$dir/gh-axi.log" ] || fail "invalid direct or merge data called gh-axi"
  [ ! -s "$dir/guard.log" ] || fail "invalid direct or merge data called the guard"
  [ ! -e "$TMP_ROOT/escape.check.sh" ] || fail "task traversal wrote outside state"
  pass "PR and teardown entrypoints reject invalid arguments before every side effect"
}

# A draft cannot be merged, so arming a merge poll on one would wait for an event
# that cannot occur. Only a positive draft reading refuses, and it refuses before
# anything is recorded or armed; a ready or unreadable one arms as before.
test_draft_pull_request_is_not_armed() {
  local dir rc
  dir=$(make_case draft-refused)
  write_task_meta "$dir"
  cp "$dir/home/state/task-a.meta" "$dir/meta.before"
  set +e
  FM_TEST_GH_DRAFT=true run_check_entry "$dir" task-a https://github.com/o/r/pull/9 \
    > "$dir/stdout" 2> "$dir/stderr"; rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "arming accepted a draft pull request"
  grep -qi 'draft' "$dir/stderr" || fail "the refusal did not name the draft state"
  grep -qF 'https://github.com/o/r/pull/9' "$dir/stderr" || fail "the refusal did not name the pull request"
  cmp -s "$dir/meta.before" "$dir/home/state/task-a.meta" || fail "a refused draft changed the task metadata"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "a refused draft armed a poll"
  [ ! -e "$dir/home/state/task-a.pr-poll" ] || fail "a refused draft wrote a poll sidecar"
  [ ! -s "$dir/guard.log" ] || fail "a refused draft reached the guard"

  dir=$(make_case draft-cleared)
  write_task_meta "$dir"
  FM_TEST_GH_DRAFT=false run_check_entry "$dir" task-a https://github.com/o/r/pull/9 \
    > "$dir/stdout" 2> "$dir/stderr" || fail "arming refused a pull request that is not a draft"
  grep -qxF 'pr=https://github.com/o/r/pull/9' "$dir/home/state/task-a.meta" \
    || fail "a non-draft pull request was not recorded"
  [ -f "$dir/home/state/task-a.check.sh" ] || fail "a non-draft pull request was not armed"

  dir=$(make_case draft-unreadable)
  write_task_meta "$dir"
  FM_TEST_GH_DRAFT=null run_check_entry "$dir" task-a https://github.com/o/r/pull/9 \
    > "$dir/stdout" 2> "$dir/stderr" || fail "an unreadable draft state blocked arming"
  [ -f "$dir/home/state/task-a.check.sh" ] || fail "an unreadable draft state was not armed"
  pass "arming refuses a draft pull request, naming it, and arms a ready or unreadable one"
}

# A secondmate is a persistent worker, not a delivery lane: it never owns a
# pull request of its own. A URL relayed onto its status channel belongs to a
# task in the mate's own home, which arms its own watch, so arming one here is
# refused before anything is recorded - a poll on the mate would otherwise mark
# the merge notified and queue the mate itself for teardown as landed work.
test_secondmate_record_refuses_a_pr_watch() {
  local dir rc
  dir=$(make_case secondmate-refuses-watch)
  fm_write_meta "$dir/home/state/domain.meta" \
    'window=session:fm-domain' \
    "worktree=$dir/secondmate-home" \
    "project=$dir/project" \
    'kind=secondmate' \
    'mode=secondmate' \
    'backend=tmux' \
    "home=$dir/secondmate-home"
  mkdir -p "$dir/secondmate-home"
  cp "$dir/home/state/domain.meta" "$dir/meta.before"
  set +e
  run_check_entry "$dir" domain https://github.com/o/r/pull/9 \
    > "$dir/stdout" 2> "$dir/stderr"; rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "a merge watch was armed on a secondmate record"
  grep -qi 'secondmate' "$dir/stderr" || fail "the refusal did not name the record's kind"
  grep -qF 'https://github.com/o/r/pull/9' "$dir/stderr" \
    || fail "the refusal did not name the pull request it refused"
  cmp -s "$dir/meta.before" "$dir/home/state/domain.meta" \
    || fail "the refusal changed secondmate metadata"
  [ ! -e "$dir/home/state/domain.check.sh" ] || fail "the refusal armed a poll on a secondmate"
  [ ! -e "$dir/home/state/domain.pr-poll" ] || fail "the refusal wrote a poll sidecar on a secondmate"
  [ ! -s "$dir/gh.log" ] || fail "the refusal reached the forge"
  [ ! -s "$dir/guard.log" ] || fail "the refusal reached the guard"
  pass "fm-pr-check refuses to record a PR or arm a merge watch on a secondmate record"
}

# With no forge-reported head (gh cannot supply one), the named head is the
# worker copy's HEAD, and a HEAD that exists only there is refused.
test_unpushed_named_head_refuses_registration() {
  local dir sha
  dir=$(make_case unpushed-named-head)
  write_task_meta "$dir"
  git -C "$dir/wt" commit -q --allow-empty -m 'only in the copy'
  sha=$(git -C "$dir/wt" rev-parse HEAD)
  FM_TEST_GH_HEAD=unavailable run_check_entry "$dir" task-a https://github.com/o/r/pull/4 \
    > "$dir/stdout" 2> "$dir/stderr" && fail "unpushed PR head was registered"
  grep -Fq "named head $sha is unreachable outside the worker copy" "$dir/stderr" \
    || fail "refusal did not name the unreachable head: $(cat "$dir/stderr")"
  ! grep -q '^pr=' "$dir/home/state/task-a.meta" || fail "unpushed PR head still recorded pr="
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "unpushed PR head still armed a poll"
  pass "fm-pr-check refuses to register a PR whose named head is only in the worker copy"
}

# A direct-PR worker pushes from its own copy: the forge still reports the
# head pushed when the PR opened, but a later fix committed only in the copy
# is the named head, so registration is refused.
test_direct_pr_unpushed_commit_refuses_registration() {
  local dir pushed later
  dir=$(make_case direct-pr-unpushed)
  fm_write_meta "$dir/home/state/task-a.meta" \
    "window=firstmate:fm-task-a" "endpoint_task_id=task-a" "worktree=$dir/wt" \
    "project=$dir/project" "kind=ship" "mode=direct-PR" "expected_base=main"
  pushed=$(git -C "$dir/wt" rev-parse HEAD)
  git -C "$dir/wt" commit -q --allow-empty -m 'fix only in the copy'
  later=$(git -C "$dir/wt" rev-parse HEAD)
  FM_TEST_GH_HEAD=$pushed run_check_entry "$dir" task-a https://github.com/o/r/pull/4 \
    > "$dir/stdout" 2> "$dir/stderr" && fail "direct-PR head with an unpushed later commit was registered"
  grep -Fq "named head $later is unreachable outside the worker copy" "$dir/stderr" \
    || fail "direct-PR refusal did not name the unpushed commit: $(cat "$dir/stderr")"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "direct-PR unpushed commit still armed a poll"
  pass "fm-pr-check refuses a direct-PR registration while a later commit is only in the copy"
}

# bin/fm-pr-merge.sh re-records through fm-pr-check.sh (FM_PR_CHECK_MERGE=1).
# A GitLab merge request records no pr_head, so that re-record's gate reads the
# copy's own refs: it refreshes them first, accepting a head origin holds
# through the no-mistakes gate clone that the copy never fetched, and still
# refuses a head that only the copy and the local gate mirror hold.
test_merge_rerecord_refreshes_before_refusing() {
  local dir state origin sha url
  dir=$(make_case merge-rerecord-refresh)
  state="$dir/home/state"
  origin="$dir/origin.git"
  url=https://gitlab.example/group/project/-/merge_requests/4
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  write_task_meta "$dir"
  git init -q --bare "$origin"
  git -C "$dir/wt" remote add origin "file://$origin"
  git -C "$dir/wt" commit -q --allow-empty -m 'fix the pipeline validates'
  sha=$(git -C "$dir/wt" rev-parse HEAD)
  git -C "$dir/wt" update-ref refs/remotes/no-mistakes/fm/task-a "$sha"

  FM_PR_CHECK_MERGE=1 run_check_entry "$dir" task-a "$url" > "$dir/stdout" 2> "$dir/stderr" \
    && fail "the merge-time re-record registered an unpushed head"
  grep -Fq "named head $sha is unreachable outside the worker copy" "$dir/stderr" \
    || fail "the merge-time refusal did not name the unpushed head: $(cat "$dir/stderr")"
  ! grep -q '^pr=' "$state/task-a.meta" || fail "the refused merge-time re-record recorded pr="

  # The pipeline pushes from its own gate clone, so origin holds the head while
  # the copy's remote-tracking refs do not.
  git -C "$origin" fetch -q "$dir/wt" "HEAD:refs/heads/fm/task-a"
  ! git -C "$dir/wt" rev-parse -q --verify refs/remotes/origin/fm/task-a >/dev/null \
    || fail "fixture: the copy already tracks origin's branch"
  FM_PR_CHECK_MERGE=1 run_check_entry "$dir" task-a "$url" > "$dir/stdout" 2> "$dir/stderr" \
    || fail "the merge-time re-record refused a head origin holds: $(cat "$dir/stderr")"
  grep -qxF "pr=$url" "$state/task-a.meta" || fail "the merge-time re-record did not record pr="
  [ "$(git -C "$dir/wt" rev-parse refs/remotes/origin/fm/task-a)" = "$sha" ] \
    || fail "the merge-time re-record did not leave origin's head in the copy's refs"
  pass "the merge-time re-record refreshes before refusing: origin's unfetched head is accepted, an unpushed one refused"
}

# A PR a task reported on a canonical ready line is recorded by the scan, so its
# merge monitoring never waits on the supervisor running this command by hand.
# A URL without the "PR " prefix is prose, a scout never delivers a PR, and a
# recorded PR the status log never named is left alone.
test_scan_records_a_pr_reported_in_a_done_line() {
  local dir state out
  dir=$(make_case scan-records-reported-pr)
  state="$dir/home/state"
  write_task_meta "$dir" task-a
  printf '%s\n' \
    'working [at=1]: rebasing the PR branch' \
    'done [at=2]: PR https://github.com/o/r/pull/7 checks green' > "$state/task-a.status"
  write_task_meta "$dir" task-prose
  printf '%s\n' 'done [at=2]: opened https://github.com/o/r/pull/8' > "$state/task-prose.status"
  fm_write_meta "$state/task-scout.meta" 'window=firstmate:fm-task-scout' 'endpoint_task_id=task-scout' \
    "worktree=$dir/wt" "project=$dir/project" 'kind=scout'
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/10 reviewed' > "$state/task-scout.status"
  write_poll_meta "$state" task-held https://github.com/o/r/pull/11
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/12 checks green' > "$state/task-held.status"
  cp "$state/task-held.meta" "$dir/held.before"

  out=$(run_check_entry "$dir" scan 2> "$dir/stderr") || fail "the scan failed: $(cat "$dir/stderr")"
  [ -z "$out" ] || fail "a scan that recorded everything printed: $out"
  grep -qxF 'pr=https://github.com/o/r/pull/7' "$state/task-a.meta" \
    || fail "the PR named in a done line was not recorded"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "the reported PR's merge poll was not armed"
  ! grep -q '^pr=' "$state/task-prose.meta" || fail "a URL without the PR prefix was recorded"
  [ ! -e "$state/task-prose.check.sh" ] || fail "a URL without the PR prefix armed a poll"
  ! grep -q '^pr=' "$state/task-scout.meta" || fail "a scout's PR mention was recorded"
  [ ! -e "$state/task-scout.check.sh" ] || fail "a scout's PR mention armed a poll"
  cmp -s "$dir/held.before" "$state/task-held.meta" || fail "a task with a recorded PR was recorded again"
  pass "the scan records the PR a done line reports and leaves prose, scouts and recorded PRs alone"
}

# A refused registration is reported once per task and PR, and later scans keep
# retrying silently, so a draft marked ready afterwards is recorded unaided.
test_scan_reports_a_refusal_once_and_retries() {
  local dir state out
  dir=$(make_case scan-refusal-once)
  state="$dir/home/state"
  write_task_meta "$dir"
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/9 checks green' > "$state/task-a.status"

  out=$(FM_TEST_GH_DRAFT=true run_check_entry "$dir" scan 2> "$dir/stderr") \
    || fail "the scan failed: $(cat "$dir/stderr")"
  [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 1 ] || fail "a refusal did not print exactly one line: $out"
  case "$out" in
    'task-a reported https://github.com/o/r/pull/9 in a done line, but it was not recorded: '*draft*) ;;
    *) fail "the refusal line did not name the task, the PR and the reason: $out" ;;
  esac
  ! grep -q '^pr=' "$state/task-a.meta" || fail "a refused draft was recorded"

  out=$(FM_TEST_GH_DRAFT=true run_check_entry "$dir" scan 2> "$dir/stderr") \
    || fail "the repeated scan failed: $(cat "$dir/stderr")"
  [ -z "$out" ] || fail "the same refusal was reported twice: $out"

  out=$(FM_TEST_GH_DRAFT=false run_check_entry "$dir" scan 2> "$dir/stderr") \
    || fail "the retry scan failed: $(cat "$dir/stderr")"
  [ -z "$out" ] || fail "a successful retry printed: $out"
  grep -qxF 'pr=https://github.com/o/r/pull/9' "$state/task-a.meta" \
    || fail "the PR was not recorded once it left draft"
  [ ! -e "$state/task-a.pr-register-refused" ] || fail "a recorded PR kept its refusal marker"
  pass "the scan reports a refused registration once and records the PR on a later retry"
}

# A refused task whose draft is now ready is recorded within two sweeps even
# when a hanging registration sorts ahead of it and takes the first sweep.
test_scan_retries_refused_task_behind_a_hanging_registration() {
  local dir state
  dir=$(make_case scan-refused-behind-hang)
  state="$dir/home/state"
  write_task_meta "$dir" task-a
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/9 checks green' > "$state/task-a.status"
  write_task_meta "$dir" task-b
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/20 checks green' > "$state/task-b.status"
  printf '%s\n' 'https://github.com/o/r/pull/20' > "$state/task-b.pr-register-refused"

  FM_CHECK_TIMEOUT=15 FM_TEST_GH_SLOW_URL=pull/9 run_check_entry "$dir" scan > /dev/null 2> "$dir/stderr" \
    || fail "the first scan failed: $(cat "$dir/stderr")"
  FM_CHECK_TIMEOUT=15 FM_TEST_GH_SLOW_URL=pull/9 run_check_entry "$dir" scan > /dev/null 2> "$dir/stderr" \
    || fail "the second scan failed: $(cat "$dir/stderr")"
  grep -qxF 'pr=https://github.com/o/r/pull/20' "$state/task-b.meta" \
    || fail "a refused task was starved by a hanging registration"
  [ ! -e "$state/task-b.pr-register-refused" ] || fail "a recorded PR kept its refusal marker"
  pass "the scan retries a refused task within two sweeps despite a hanging registration"
}

# A registration that hangs takes the whole budget of one sweep, and the next
# sweep starts with a different task, so a later report is still recorded.
test_scan_rotates_past_a_hanging_registration() {
  local dir state
  dir=$(make_case scan-rotates-past-hang)
  state="$dir/home/state"
  write_task_meta "$dir" task-a
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/9 checks green' > "$state/task-a.status"
  write_task_meta "$dir" task-b
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/20 checks green' > "$state/task-b.status"

  FM_CHECK_TIMEOUT=15 FM_TEST_GH_SLOW_URL=pull/9 run_check_entry "$dir" scan > /dev/null 2> "$dir/stderr" \
    || fail "the first scan failed: $(cat "$dir/stderr")"
  FM_CHECK_TIMEOUT=15 FM_TEST_GH_SLOW_URL=pull/9 run_check_entry "$dir" scan > /dev/null 2> "$dir/stderr" \
    || fail "the second scan failed: $(cat "$dir/stderr")"
  grep -qxF 'pr=https://github.com/o/r/pull/20' "$state/task-b.meta" \
    || fail "a hanging registration starved a later report on every sweep"
  pass "the scan starts a later sweep at a different task so a hanging registration cannot starve it"
}

# A scan registration's remote-ref refresh, every remote together, ends inside
# the scan's own budget, so remotes that hang cannot get the registration cut:
# the refusal is printed once and marked instead of retried silently on every
# sweep. Once the refresh's time has passed the sweep starts no other task, so
# that task opens the next sweep and gets its own bounded refresh.
test_scan_bounds_the_remote_refresh_by_its_budget() {
  local dir state sha out
  dir=$(make_case scan-refresh-hang)
  state="$dir/home/state"
  write_task_meta "$dir" task-a
  write_task_meta "$dir" task-b
  add_probe_remotes "$dir"
  sha=$(git -C "$dir/wt" rev-parse HEAD)
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/9 checks green' > "$state/task-a.status"
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/20 checks green' > "$state/task-b.status"

  out=$(FM_CHECK_TIMEOUT=16 FM_TEST_GH_HEAD=unavailable FM_TEST_REMOTE_SLEEP=60 FM_TEST_REMOTE_LOG="$dir/remote.log" \
    run_check_entry "$dir" scan 2> "$dir/stderr") || fail "the scan failed: $(cat "$dir/stderr")"
  [ -s "$dir/remote.log" ] || fail "the scan's registration did not refresh the copy's remotes"
  [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 1 ] || fail "a sweep behind hanging remotes did not report exactly one task: $out"
  case "$out" in
    "task-a reported https://github.com/o/r/pull/9 in a done line, but it was not recorded: named head $sha is unreachable outside the worker copy; could not refresh remote: "*) ;;
    *) fail "the refusal behind hanging remotes was not reported: $out" ;;
  esac
  [ "$(cat "$state/task-a.pr-register-refused")" = https://github.com/o/r/pull/9 ] \
    || fail "the refusal behind hanging remotes was not marked as reported"
  [ ! -e "$state/task-b.pr-register-refused" ] || fail "a task started after the refresh time had passed was refused"

  rm -f "$dir/remote.log"
  out=$(FM_CHECK_TIMEOUT=16 FM_TEST_GH_HEAD=unavailable FM_TEST_REMOTE_SLEEP=60 FM_TEST_REMOTE_LOG="$dir/remote.log" \
    run_check_entry "$dir" scan 2> "$dir/stderr") || fail "the second scan failed: $(cat "$dir/stderr")"
  [ -s "$dir/remote.log" ] || fail "the task that opened the next sweep got no refresh"
  case "$out" in
    "task-b reported https://github.com/o/r/pull/20 in a done line, but it was not recorded: named head $sha is unreachable outside the worker copy; could not refresh remote: "*) ;;
    *) fail "the next sweep did not open with the task the previous one never started: $out" ;;
  esac
  [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 1 ] || fail "the next sweep reported more than one task: $out"
  pass "a scan bounds its registrations' remote refresh by its budget and hands the next sweep to the task it never started"
}

# A task whose pr= was written but whose poll was never published (the
# registration was cut between the two) is retried, so its merge is still watched.
test_scan_publishes_a_missing_poll_for_a_recorded_pr() {
  local dir state
  dir=$(make_case scan-missing-poll)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/7 'kind=ship' 'mode=no-mistakes'
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/7 checks green' > "$state/task-a.status"

  run_check_entry "$dir" scan > /dev/null 2> "$dir/stderr" || fail "the scan failed: $(cat "$dir/stderr")"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "a recorded PR without a poll was not armed"
  pass "the scan publishes the poll of a task whose pr= has none"
}

# A merged PR's poll is retired on purpose; the scan must not re-arm it.
test_scan_does_not_rearm_a_retired_merged_poll() {
  local dir state
  dir=$(make_case scan-retired-merge)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/7 'kind=ship' 'mode=no-mistakes'
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/7 checks green' > "$state/task-a.status"
  fm_pr_poll_merge_mark_notified "$state" task-a github github.com o/r 7 || fail "could not write the merge marker"

  run_check_entry "$dir" scan > /dev/null 2> "$dir/stderr" || fail "the scan failed: $(cat "$dir/stderr")"
  if fm_pr_poll_artifacts_valid "$state" task-a "$POLL"; then
    fail "the scan re-armed the poll of a merged task"
  fi
  pass "the scan leaves a merged task's retired poll alone"
}

# A merge marker for an older PR must not hide a newer recorded PR with no poll.
test_scan_arms_a_replacement_pr_despite_an_old_merge_marker() {
  local dir state
  dir=$(make_case scan-old-marker-new-pr)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/9 'kind=ship' 'mode=no-mistakes'
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/9 checks green' > "$state/task-a.status"
  fm_pr_poll_merge_mark_notified "$state" task-a github github.com o/r 7 || fail "could not write the merge marker"

  run_check_entry "$dir" scan > /dev/null 2> "$dir/stderr" || fail "the scan failed: $(cat "$dir/stderr")"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" \
    || fail "an older PR's merge marker hid the replacement PR's missing poll"
  pass "the scan arms a replacement PR despite an older PR's merge marker"
}

# A PR the supervisor records while a scan registration is in flight is kept.
test_scan_does_not_overwrite_a_pr_recorded_meanwhile() {
  local dir state
  dir=$(make_case scan-keeps-concurrent-pr)
  state="$dir/home/state"
  write_task_meta "$dir" task-a
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/20 checks green' > "$state/task-a.status"

  FM_CHECK_TIMEOUT=60 FM_TEST_GH_SLOW_URL=pull/20 FM_TEST_GH_SLOW_SECONDS=3 \
    run_check_entry "$dir" scan > /dev/null 2> "$dir/stderr" &
  sleep 1
  write_poll_meta "$state" task-a https://github.com/o/r/pull/21 'kind=ship' 'mode=no-mistakes'
  wait $! || fail "the scan failed: $(cat "$dir/stderr")"
  grep -qxF 'pr=https://github.com/o/r/pull/21' "$state/task-a.meta" \
    || fail "the scan overwrote a PR recorded while it ran"
  pass "the scan keeps a PR the supervisor recorded during its registration"
}

# Only the newest crew-declared line counts, and only in a ready-report shape:
# prose around the URL, a line that says the PR is not ready, and any later
# working, failed, or PR-less done line each leave nothing to register.
test_scan_ignores_non_canonical_done_lines() {
  local dir state id out
  dir=$(make_case scan-non-canonical)
  state="$dir/home/state"
  write_task_meta "$dir" task-prose
  printf '%s\n' 'done [at=2]: compared against PR https://github.com/o/r/pull/1 checks green' > "$state/task-prose.status"
  write_task_meta "$dir" task-red
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/2 opened, CI still red' > "$state/task-red.status"
  write_task_meta "$dir" task-working
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/3 checks green' 'working [at=3]: fixing review notes' > "$state/task-working.status"
  write_task_meta "$dir" task-failed
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/4 checks green' 'failed [at=3]: the branch went away' > "$state/task-failed.status"
  write_task_meta "$dir" task-later-done
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/5 checks green' 'done [at=3]: cleanup finished' > "$state/task-later-done.status"
  write_task_meta "$dir" task-paused
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/6 checks green' 'paused [at=3]: waiting on a rebase' > "$state/task-paused.status"
  write_task_meta "$dir" task-note
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/7 checks green' 'note [at=3]: the PR is not ready' > "$state/task-note.status"

  out=$(run_check_entry "$dir" scan 2> "$dir/stderr") || fail "the scan failed: $(cat "$dir/stderr")"
  [ -z "$out" ] || fail "a scan with nothing to register printed: $out"
  for id in task-prose task-red task-working task-failed task-later-done task-paused task-note; do
    ! grep -q '^pr=' "$state/$id.meta" || fail "$id registered a PR from a non-canonical line"
    [ ! -e "$state/$id.check.sh" ] || fail "$id armed a poll from a non-canonical line"
  done
  pass "the scan registers nothing from a non-canonical or superseded done line"
}

# A resolved or captain-held line is supervisor bookkeeping rather than
# the crew changing state, so it never withdraws a ready line. Each forge's
# ready shape registers.
test_scan_reads_the_ready_line_past_supervisor_annotations() {
  local dir state
  dir=$(make_case scan-annotations)
  state="$dir/home/state"
  write_task_meta "$dir" task-a
  printf '%s\n' \
    'needs-decision [at=1] [key=k1]: which base?' \
    'done [at=2]: PR https://github.com/o/r/pull/7 checks green' \
    'resolved [at=3] [key=k1]: main' \
    'captain-held [at=5]: review on Monday' > "$state/task-a.status"
  write_task_meta "$dir" task-bare
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/8' > "$state/task-bare.status"
  write_task_meta "$dir" task-gitlab
  printf '%s\n' 'done [at=2]: PR https://gitlab.example/group/project/-/merge_requests/9 checks green' > "$state/task-gitlab.status"

  run_check_entry "$dir" scan > "$dir/stdout" 2> "$dir/stderr" || fail "the scan failed: $(cat "$dir/stderr")"
  grep -qxF 'pr=https://github.com/o/r/pull/7' "$state/task-a.meta" \
    || fail "a supervisor annotation withdrew the ready line: $(cat "$dir/stdout")"
  grep -qxF 'pr=https://github.com/o/r/pull/8' "$state/task-bare.meta" \
    || fail "a bare PR line was not registered: $(cat "$dir/stdout")"
  grep -qxF 'pr=https://gitlab.example/group/project/-/merge_requests/9' "$state/task-gitlab.meta" \
    || fail "a GitLab ready line was not registered: $(cat "$dir/stdout")"
  pass "the scan reads the ready line past supervisor annotations, on each ready shape"
}

# A worker may declare its review wait right after reporting ready. A paused
# line naming only the ready PR keeps that report, while one naming another PR,
# or a later working line, still withdraws it.
test_scan_reads_the_ready_line_past_a_wait_on_the_same_pr() {
  local dir state id
  dir=$(make_case scan-paused-same-pr)
  state="$dir/home/state"
  write_task_meta "$dir" task-same
  printf '%s\n' \
    'done [at=2]: PR https://github.com/o/r/pull/7 checks green' \
    'paused [at=2]: waiting for review on PR https://github.com/o/r/pull/7 until 2026-12-01T00:00Z' \
    'paused [at=93]: still waiting on https://github.com/o/r/pull/7 until 2026-12-02T00:00Z' > "$state/task-same.status"
  write_task_meta "$dir" task-other
  printf '%s\n' \
    'done [at=2]: PR https://github.com/o/r/pull/8 checks green' \
    'paused [at=3]: waiting for review on https://github.com/o/r/pull/9 until 2026-12-01T00:00Z' > "$state/task-other.status"
  write_task_meta "$dir" task-both
  printf '%s\n' \
    'done [at=2]: PR https://github.com/o/r/pull/10 checks green' \
    'paused [at=3]: https://github.com/o/r/pull/10 waits on https://github.com/o/r/pull/11 until 2026-12-01T00:00Z' > "$state/task-both.status"
  write_task_meta "$dir" task-punct
  printf '%s\n' \
    'done [at=2]: PR https://github.com/o/r/pull/13 checks green' \
    'paused [at=3]: run starting for https://github.com/o/r/pull/13, waiting on drive call' \
    'paused [at=4]: waiting for review (https://github.com/o/r/pull/13#issuecomment-1) on "https://github.com/o/r/pull/13".' > "$state/task-punct.status"
  write_task_meta "$dir" task-other-punct
  printf '%s\n' \
    'done [at=2]: PR https://github.com/o/r/pull/14 checks green' \
    'paused [at=3]: https://github.com/o/r/pull/14 waits on https://github.com/o/r/pull/15, until 2026-12-01T00:00Z' > "$state/task-other-punct.status"
  write_task_meta "$dir" task-working
  printf '%s\n' \
    'done [at=2]: PR https://github.com/o/r/pull/12 checks green' \
    'paused [at=3]: waiting for review on https://github.com/o/r/pull/12 until 2026-12-01T00:00Z' \
    'working [at=4]: fixing review notes on https://github.com/o/r/pull/12' > "$state/task-working.status"

  run_check_entry "$dir" scan > "$dir/stdout" 2> "$dir/stderr" || fail "the scan failed: $(cat "$dir/stderr")"
  grep -qxF 'pr=https://github.com/o/r/pull/7' "$state/task-same.meta" \
    || fail "a wait on the same PR withdrew the ready line: $(cat "$dir/stdout")"
  fm_pr_poll_artifacts_valid "$state" task-same "$POLL" || fail "the PR behind a wait on it armed no merge poll"
  grep -qxF 'pr=https://github.com/o/r/pull/13' "$state/task-punct.meta" \
    || fail "a wait naming the same PR beside punctuation withdrew the ready line: $(cat "$dir/stdout")"
  fm_pr_poll_artifacts_valid "$state" task-punct "$POLL" || fail "the PR behind a punctuated wait on it armed no merge poll"
  for id in task-other task-other-punct task-both task-working; do
    ! grep -q '^pr=' "$state/$id.meta" || fail "$id registered a PR a later line withdrew"
    [ ! -e "$state/$id.check.sh" ] || fail "$id armed a poll a later line withdrew"
  done
  pass "the scan reads the ready line past a wait on the same PR, and only that wait"
}

# A lane that closes one PR and opens a replacement moves its watch: the log
# named the old PR and the newest ready line names another.
test_scan_replaces_a_recorded_pr_named_by_an_older_line() {
  local dir state out
  dir=$(make_case scan-replacement)
  state="$dir/home/state"
  write_task_meta "$dir"
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/7 checks green' > "$state/task-a.status"
  run_check_entry "$dir" scan > /dev/null 2> "$dir/stderr" || fail "the first scan failed: $(cat "$dir/stderr")"
  grep -qxF 'pr=https://github.com/o/r/pull/7' "$state/task-a.meta" || fail "the first PR was not recorded"
  printf '%s\n' 'working [at=3]: PR 7 closed, reopening' 'done [at=4]: PR https://github.com/o/r/pull/8 checks green' >> "$state/task-a.status"

  out=$(run_check_entry "$dir" scan 2> "$dir/stderr") || fail "the replacement scan failed: $(cat "$dir/stderr")"
  [ -z "$out" ] || fail "a replacement printed: $out"
  grep -qxF 'pr=https://github.com/o/r/pull/8' "$state/task-a.meta" || fail "the replacement PR did not take over pr="
  [ "$(grep -c '^pr=' "$state/task-a.meta")" = 1 ] || fail "the replacement left two pr= lines"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "the replacement left an invalid poll"
  [ "$FM_PR_DATA_URL" = 'https://github.com/o/r/pull/8' ] || fail "the poll still watches $FM_PR_DATA_URL"
  pass "a replacement PR on a newer ready line takes over pr= and the merge poll"
}

# Only the log proves a line newer than the recorded PR. A pr= the log never
# named is the supervisor's own choice, and a URL that merely starts with the
# recorded one does not name it.
test_scan_failed_replacement_restores_previous_watch() {
  local dir state before
  dir=$(make_case scan-failed-replacement)
  state="$dir/home/state"
  rm -f "$dir/home/config/pr-degraded-watch"
  write_task_meta "$dir"
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/7 checks green' > "$state/task-a.status"
  run_check_entry "$dir" scan > /dev/null 2> "$dir/stderr" || fail "the first scan failed: $(cat "$dir/stderr")"
  grep -qxF 'pr=https://github.com/o/r/pull/7' "$state/task-a.meta" || fail "the first PR was not recorded"
  before=$(poll_artifact_snapshot "$state" task-a)
  printf '%s\n' 'working [at=3]: PR 7 closed, reopening' 'done [at=4]: PR https://github.com/o/r/pull/8 checks green' >> "$state/task-a.status"
  cat > "$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
if [ "${!#}" = "$FM_TEST_FAIL_REG_DEST" ] && [ ! -e "$FM_TEST_FAIL_REG_ONCE" ]; then
  : > "$FM_TEST_FAIL_REG_ONCE"
  exit 1
fi
exec "$FM_TEST_REAL_MV" "$@"
SH
  chmod +x "$dir/fakebin/mv"
  FM_TEST_FAIL_REG_DEST="$state/task-a.pr-poll-registration" \
    FM_TEST_FAIL_REG_ONCE="$dir/fail-once" FM_TEST_REAL_MV="$REAL_MV" \
    run_check_entry "$dir" scan > "$dir/scan.out" 2> "$dir/scan.err"
  [ -e "$dir/fail-once" ] || fail "the publication failure was not forced"
  grep -qxF 'pr=https://github.com/o/r/pull/7' "$state/task-a.meta" || fail "failed replacement lost prior pr=: $(grep '^pr=' "$state/task-a.meta")"
  [ "$(poll_artifact_snapshot "$state" task-a)" = "$before" ] || fail "failed replacement changed prior poll"
  pass "a failed scan replacement restores the previous watch without degraded watching"
}

test_scan_keeps_a_recorded_pr_the_log_never_named() {
  local dir state
  dir=$(make_case scan-keeps-unnamed-pr)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/9 'kind=ship' 'mode=no-mistakes'
  printf '%s\n' \
    'done [at=2]: PR https://github.com/o/r/pull/90 checks green' \
    'done [at=3]: PR https://github.com/o/r/pull/9-checks checks green' \
    'done [at=4]: PR https://github.com/o/r/pull/91 checks green' > "$state/task-a.status"
  cp "$state/task-a.meta" "$dir/meta.before"

  run_check_entry "$dir" scan > /dev/null 2> "$dir/stderr" || fail "the scan failed: $(cat "$dir/stderr")"
  cmp -s "$dir/meta.before" "$state/task-a.meta" || fail "the scan overwrote a pr= the log never named"
  pass "the scan keeps a recorded PR the status log never named"
}

# A merged PR ended the lane's delivery, so a later line does not re-open it.
test_scan_does_not_replace_a_merged_pr() {
  local dir state
  dir=$(make_case scan-merged-not-replaced)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/7 'kind=ship' 'mode=no-mistakes'
  printf '%s\n' \
    'done [at=2]: PR https://github.com/o/r/pull/7 checks green' \
    'done [at=3]: PR https://github.com/o/r/pull/8 checks green' > "$state/task-a.status"
  fm_pr_poll_merge_mark_notified "$state" task-a github github.com o/r 7 || fail "could not write the merge marker"

  run_check_entry "$dir" scan > /dev/null 2> "$dir/stderr" || fail "the scan failed: $(cat "$dir/stderr")"
  grep -qxF 'pr=https://github.com/o/r/pull/7' "$state/task-a.meta" || fail "the scan replaced a merged PR"
  pass "the scan does not replace a PR whose merge was already reported"
}

# A merge record holds the task's merge-notification lock while it writes the
# merge notice, and the scan holds that same lock from its recheck through the
# pr= write, so a replacement can never interleave with the record of the PR it
# replaces. Holding the wake-queue lock stalls the real merge record mid-write
# with that lock held; the scan must wait for it and then leave the merged PR.
test_scan_does_not_replace_a_pr_whose_merge_is_being_recorded() {
  local dir state holder_pid merge_pid scan_pid
  dir=$(make_case scan-merge-race)
  state="$dir/home/state"
  write_task_meta "$dir"
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/7 checks green' > "$state/task-a.status"
  run_check_entry "$dir" scan >/dev/null 2>"$dir/stderr" || fail "the first scan failed: $(cat "$dir/stderr")"
  grep -qxF 'pr=https://github.com/o/r/pull/7' "$state/task-a.meta" || fail "the first scan did not record pull/7"
  printf '%s\n' 'done [at=3]: PR https://github.com/o/r/pull/8 checks green' >> "$state/task-a.status"
  (
    export STATE=$state
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_acquire_wait "$state/.wake-queue.lock" || exit 1
    : > "$dir/queue-held"
    # Bounded, so a failed assertion cannot strand this holder.
    for _ in $(seq 600); do [ ! -e "$dir/queue-release" ] || break; sleep 0.1; done
    fm_lock_release "$state/.wake-queue.lock"
  ) &
  holder_pid=$!
  until [ -e "$dir/queue-held" ]; do
    kill -0 "$holder_pid" 2>/dev/null || fail "could not hold the wake-queue lock"
    sleep 0.1
  done
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-merge-outcome-lib.sh"
    FM_HOME="$dir/home" FM_CONFIG_OVERRIDE="$dir/home/config" \
      fm_merge_outcome_report "$dir/home" "$state" task-a https://github.com/o/r/pull/7 self
  ) >/dev/null 2>"$dir/merge.stderr" &
  merge_pid=$!
  until [ -d "$state/task-a.pr-poll-merge-notified.lock" ]; do
    kill -0 "$merge_pid" 2>/dev/null || fail "the merge record exited before taking its locks: $(cat "$dir/merge.stderr")"
    sleep 0.1
  done
  FM_CHECK_TIMEOUT=60 run_check_entry "$dir" scan >/dev/null 2>"$dir/stderr" &
  scan_pid=$!
  sleep 2
  kill -0 "$scan_pid" 2>/dev/null || fail "the scan did not wait for the merge record holding its lock: $(cat "$dir/stderr")"
  grep -qxF 'pr=https://github.com/o/r/pull/7' "$state/task-a.meta" || fail "the scan replaced pr= while the merge record held its lock"
  : > "$dir/queue-release"
  wait "$holder_pid" || fail "could not release the wake-queue lock"
  wait "$merge_pid" || fail "the merge record failed: $(cat "$dir/merge.stderr")"
  wait "$scan_pid" || fail "the scan failed: $(cat "$dir/stderr")"
  fm_pr_poll_merge_already_notified "$state" task-a github github.com o/r 7 || fail "the merge notice was not recorded"
  grep -qxF 'pr=https://github.com/o/r/pull/7' "$state/task-a.meta" || fail "the merged PR was replaced after its merge record"
  pass "a merge record holding its lock blocks the scan from replacing that PR"
}

test_scan_keeps_the_watch_when_replacement_status_changes_during_reads() {
  local dir state before scan_pid
  dir=$(make_case scan-status-race)
  state="$dir/home/state"
  write_task_meta "$dir"
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/7 checks green' > "$state/task-a.status"
  run_check_entry "$dir" scan >/dev/null 2>"$dir/stderr" || fail "the first scan failed: $(cat "$dir/stderr")"
  printf '%s\n' 'done [at=3]: PR https://github.com/o/r/pull/8 checks green' >> "$state/task-a.status"
  before=$(poll_artifact_snapshot "$state" task-a)

  FM_CHECK_TIMEOUT=60 FM_TEST_GH_SLOW_URL=pull/8 FM_TEST_GH_SLOW_SECONDS=3 \
    run_check_entry "$dir" scan >/dev/null 2>"$dir/stderr" &
  scan_pid=$!
  for _ in $(seq 100); do
    grep -q 'pull/8' "$dir/gh.log" 2>/dev/null && break
    kill -0 "$scan_pid" 2>/dev/null || fail "the scan exited before reading pull/8: $(cat "$dir/stderr")"
    sleep 0.1
  done
  grep -q 'pull/8' "$dir/gh.log" || fail "the scan never started reading pull/8"
  printf '%s\n' 'working: replacement withdrawn' >> "$state/task-a.status"
  wait "$scan_pid" || fail "the scan failed: $(cat "$dir/stderr")"

  grep -qxF 'pr=https://github.com/o/r/pull/7' "$state/task-a.meta" || fail "a withdrawn replacement changed pr="
  [ "$(poll_artifact_snapshot "$state" task-a)" = "$before" ] || fail "a withdrawn replacement changed the pull/7 poll"
  pass "a scan keeps the recorded PR when its ready status is withdrawn during forge reads"
}

# A refused replacement keeps the current watch and reports the refusal, and a
# PR the supervisor records during the replacement outranks it.
test_scan_replacement_keeps_the_watch_it_cannot_take_over() {
  local dir state out
  dir=$(make_case scan-replacement-refused)
  state="$dir/home/state"
  write_task_meta "$dir"
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/7 checks green' > "$state/task-a.status"
  run_check_entry "$dir" scan > /dev/null 2> "$dir/stderr" || fail "the first scan failed: $(cat "$dir/stderr")"
  printf '%s\n' 'done [at=3]: PR https://github.com/o/r/pull/8 checks green' >> "$state/task-a.status"
  out=$(FM_TEST_GH_DRAFT=true run_check_entry "$dir" scan 2> "$dir/stderr") || fail "the scan failed: $(cat "$dir/stderr")"
  case "$out" in
    *'pull/8 in a done line, but it was not recorded: '*draft*) ;;
    *) fail "the refused replacement was not reported: $out" ;;
  esac
  grep -qxF 'pr=https://github.com/o/r/pull/7' "$state/task-a.meta" || fail "a refused replacement changed pr="
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "a refused replacement broke the current poll"

  FM_CHECK_TIMEOUT=60 FM_TEST_GH_SLOW_URL=pull/8 FM_TEST_GH_SLOW_SECONDS=3 \
    run_check_entry "$dir" scan > /dev/null 2> "$dir/stderr" &
  sleep 1
  write_poll_meta "$state" task-a https://github.com/o/r/pull/21 'kind=ship' 'mode=no-mistakes'
  wait $! || fail "the scan failed: $(cat "$dir/stderr")"
  grep -qxF 'pr=https://github.com/o/r/pull/21' "$state/task-a.meta" \
    || fail "a replacement overwrote a PR recorded while it ran"
  pass "a replacement keeps the current watch when refused and yields to a PR recorded meanwhile"
}

# A registration that never finishes publishes that the merge watch could not be
# armed, once per task and PR, while later sweeps keep retrying; a refusal after
# it still reports, and success clears both records.
test_scan_reports_a_timed_out_registration_once_and_retries() {
  local dir state out
  dir=$(make_case scan-timeout-notice)
  state="$dir/home/state"
  write_task_meta "$dir"
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/9 checks green' > "$state/task-a.status"

  out=$(FM_CHECK_TIMEOUT=7 FM_TEST_GH_SLOW_URL=pull/9 run_check_entry "$dir" scan 2> "$dir/stderr") \
    || fail "the scan failed: $(cat "$dir/stderr")"
  case "$out" in
    'task-a reported https://github.com/o/r/pull/9 in a done line, but its PR merge watch could not be armed: registration timed out after '[0-9]*'s, and later sweeps keep retrying') ;;
    *) fail "a timed-out registration did not publish its notice: $out" ;;
  esac
  ! grep -q '^pr=' "$state/task-a.meta" || fail "a timed-out registration recorded the PR"

  out=$(FM_CHECK_TIMEOUT=7 FM_TEST_GH_SLOW_URL=pull/9 run_check_entry "$dir" scan 2> "$dir/stderr") \
    || fail "the repeated scan failed: $(cat "$dir/stderr")"
  [ -z "$out" ] || fail "the same timeout was reported twice: $out"

  out=$(FM_TEST_GH_DRAFT=true run_check_entry "$dir" scan 2> "$dir/stderr") \
    || fail "the refusal scan failed: $(cat "$dir/stderr")"
  case "$out" in
    *'it was not recorded: '*draft*) ;;
    *) fail "an earlier timeout hid a later refusal: $out" ;;
  esac

  out=$(run_check_entry "$dir" scan 2> "$dir/stderr") || fail "the retry scan failed: $(cat "$dir/stderr")"
  [ -z "$out" ] || fail "a successful retry printed: $out"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "the retry did not arm the poll"
  [ ! -e "$state/task-a.pr-register-timed-out" ] || fail "a recorded PR kept its timeout marker"
  [ ! -e "$state/task-a.pr-register-refused" ] || fail "a recorded PR kept its refusal marker"
  pass "a timed-out registration publishes one notice, retries, and clears on success"
}

# The once-only marker means the notice was durably queued: a queue that cannot
# take the wake leaves the notice owed, so a later sweep still delivers it, once.
test_scan_keeps_a_notice_owed_until_its_wake_is_queued() {
  local dir state out reason
  for reason in timeout refusal; do
    dir=$(make_case "scan-notice-owed-$reason")
    state="$dir/home/state"
    write_task_meta "$dir"
    printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/9 checks green' > "$state/task-a.status"
    mkdir "$state/.wake-queue"
    if [ "$reason" = timeout ]; then
      out=$(FM_CHECK_TIMEOUT=7 FM_TEST_GH_SLOW_URL=pull/9 run_check_entry "$dir" scan 2> "$dir/stderr") \
        || fail "the $reason scan failed: $(cat "$dir/stderr")"
    else
      out=$(FM_TEST_GH_DRAFT=true run_check_entry "$dir" scan 2> "$dir/stderr") \
        || fail "the $reason scan failed: $(cat "$dir/stderr")"
    fi
    [ -z "$out" ] || fail "a $reason notice that was not queued was still reported: $out"
    [ ! -e "$state/task-a.pr-register-timed-out" ] && [ ! -e "$state/task-a.pr-register-refused" ] \
      || fail "a $reason notice was marked sent before its wake was queued"

    rmdir "$state/.wake-queue"
    if [ "$reason" = timeout ]; then
      out=$(FM_CHECK_TIMEOUT=7 FM_TEST_GH_SLOW_URL=pull/9 run_check_entry "$dir" scan 2> "$dir/stderr") \
        || fail "the $reason retry failed: $(cat "$dir/stderr")"
    else
      out=$(FM_TEST_GH_DRAFT=true run_check_entry "$dir" scan 2> "$dir/stderr") \
        || fail "the $reason retry failed: $(cat "$dir/stderr")"
    fi
    [ -n "$out" ] || fail "a later sweep did not report the owed $reason notice"
    [ "$(grep -c 'check: pr-register: task-a reported' "$state/.wake-queue")" = 1 ] \
      || fail "the owed $reason notice was not queued once: $(cat "$state/.wake-queue")"
  done
  pass "a timeout or refusal notice stays owed until its wake is durably queued, then is queued once"
}

# The bound can land after the registration installed its cleanup trap, where
# the worker must still report the bound rather than an ordinary failure.
test_scan_reports_a_timeout_during_poll_preparation() {
  local dir state out
  dir=$(make_case scan-timeout-after-trap)
  state="$dir/home/state"
  write_task_meta "$dir"
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/9 checks green' > "$state/task-a.status"
  cat > "$dir/fakebin/cp" <<'SH'
#!/usr/bin/env bash
sleep 30
SH
  chmod +x "$dir/fakebin/cp"

  out=$(FM_CHECK_TIMEOUT=7 run_check_entry "$dir" scan 2> "$dir/stderr") \
    || fail "the scan failed: $(cat "$dir/stderr")"
  case "$out" in
    *'its PR merge watch could not be armed: registration timed out after '*) ;;
    *) fail "a timeout during poll preparation was not reported as one: $out" ;;
  esac
  [ ! -e "$state/task-a.check.sh" ] || fail "a timed-out preparation published a poll"
  ! find "$state" -name '.fm-pr-poll-*' -print | grep . > /dev/null \
    || fail "a timed-out preparation left temporary files"
  pass "a timeout that lands after the cleanup trap is still reported as a timeout"
}

# A scan cut by the watcher's own check bound never reached its own queueing, so
# the watcher queues that cut durably, once, and nothing the scan queued twice.
test_watcher_queues_a_scan_cut_at_the_check_bound() {
  local dir state rc real_sed
  real_sed=$(type -P sed)
  dir=$(make_case watcher-scan-cut)
  state="$dir/home/state"
  : > "$dir/home/config/pr-register-scan"
  write_task_meta "$dir"
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/9 checks green' > "$state/task-a.status"
  add_stop_custom_check "$dir"
  cat > "$dir/fakebin/sed" <<SH
#!/usr/bin/env bash
case "\$*" in *'s/^kind=//p'*) sleep 30 ;; esac
exec "$real_sed" "\$@"
SH
  chmod +x "$dir/fakebin/sed"
  set +e
  FM_TEST_CHECK_TIMEOUT=2 run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "the cut-scan watcher failed: $(cat "$dir/watch.err")"
  [ "$(grep -c 'check: pr-register: timed out after 2s' "$state/.wake-queue")" = 1 ] ||
    fail "a scan cut at the check bound was not queued once: $(cat "$state/.wake-queue" 2>/dev/null)"
  pass "the watcher durably queues a scan cut at its check bound, once"
}

# With config/pr-register-scan present, the watcher's check sweep runs the
# scan, so a reported PR gets its merge poll without the supervisor, and a
# refusal becomes a durable wake. With the flag absent, the sweep is unchanged.
test_watcher_sweep_records_a_reported_pr() {
  local dir state rc
  dir=$(make_case watcher-scan-off)
  state="$dir/home/state"
  write_task_meta "$dir"
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/7 checks green' > "$state/task-a.status"
  add_stop_custom_check "$dir"
  set +e
  run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "the flag-off watcher failed: $(cat "$dir/watch.err")"
  if grep -q '^pr=' "$state/task-a.meta" || [ -e "$state/task-a.check.sh" ]; then
    fail "the watcher sweep registered a PR with config/pr-register-scan absent"
  fi
  if grep -F 'pr-register' "$state/.wake-queue" >/dev/null 2>&1; then
    fail "the watcher sweep queued a pr-register wake with config/pr-register-scan absent"
  fi

  dir=$(make_case watcher-scan-records)
  state="$dir/home/state"
  : > "$dir/home/config/pr-register-scan"
  write_task_meta "$dir"
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/7 checks green' > "$state/task-a.status"
  add_stop_custom_check "$dir"
  set +e
  run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "the watcher failed: $(cat "$dir/watch.err")"
  grep -qxF 'pr=https://github.com/o/r/pull/7' "$state/task-a.meta" \
    || fail "the watcher sweep did not record the reported PR"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "the watcher sweep did not arm the reported PR's merge poll"

  dir=$(make_case watcher-scan-refusal)
  state="$dir/home/state"
  : > "$dir/home/config/pr-register-scan"
  write_task_meta "$dir"
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/9 checks green' > "$state/task-a.status"
  add_stop_custom_check "$dir"
  set +e
  FM_TEST_GH_DRAFT=true run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "the refusal watcher failed: $(cat "$dir/watch.err")"
  grep -F 'check: pr-register: task-a reported https://github.com/o/r/pull/9' "$state/.wake-queue" >/dev/null \
    || fail "the refusal was not queued as a durable wake: $(cat "$state/.wake-queue" 2>/dev/null)"

  dir=$(make_case watcher-scan-timeout)
  state="$dir/home/state"
  : > "$dir/home/config/pr-register-scan"
  write_task_meta "$dir"
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/9 checks green' > "$state/task-a.status"
  add_stop_custom_check "$dir"
  set +e
  FM_CHECK_TIMEOUT=7 FM_TEST_GH_SLOW_URL=pull/9 run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "the timeout watcher failed: $(cat "$dir/watch.err")"
  [ "$(grep -cF 'check: pr-register: task-a reported https://github.com/o/r/pull/9 in a done line, but its PR merge watch could not be armed' "$state/.wake-queue")" = 1 ] \
    || fail "the timeout was not queued as exactly one durable wake: $(cat "$state/.wake-queue" 2>/dev/null)"
  pass "the watcher sweep scans only with config/pr-register-scan present, then records a reported PR and queues a refusal or a timeout"
}

test_valid_recording_and_merge_derivation() {
  local dir expected sidecar count rc
  dir=$(make_case valid-recording)
  write_task_meta "$dir"
  expected=0123456789abcdef0123456789abcdef01234567
  FM_TEST_GH_HEAD=$expected run_check_entry "$dir" task-a https://github.com/my-org/repo_name.with-dots/pull/37 \
    > "$dir/stdout" 2> "$dir/stderr" || fail "valid direct check failed"

  grep -qxF 'pr=https://github.com/my-org/repo_name.with-dots/pull/37' "$dir/home/state/task-a.meta" \
    || fail "canonical pr metadata was not exact"
  grep -qxF "pr_head=$expected" "$dir/home/state/task-a.meta" || fail "PR head metadata was not exact"
  cmp -s "$POLL" "$dir/home/state/task-a.check.sh" || fail "published check was not byte-for-byte static"
  [ "$(file_mode "$dir/home/state/task-a.check.sh")" = 600 ] || fail "published check mode was not 0600"
  [ "$(file_mode "$dir/home/state/task-a.pr-poll")" = 600 ] || fail "published sidecar mode was not 0600"
  [ "$(file_mode "$dir/home/state/task-a.pr-poll-registration")" = 600 ] \
    || fail "published registration mode was not 0600"
  [ "$(fm_pr_file_link_count "$dir/home/state/task-a.check.sh")" = 1 ] \
    && [ "$(fm_pr_file_link_count "$dir/home/state/task-a.pr-poll")" = 1 ] \
    && [ "$(fm_pr_file_link_count "$dir/home/state/task-a.pr-poll-registration")" = 1 ] \
    || fail "published poll artifacts were not single-link files"
  fm_pr_poll_artifacts_valid "$dir/home/state" task-a "$POLL" \
    || fail "published poll provenance or metadata binding was invalid"
  sidecar=$(cat "$dir/home/state/task-a.pr-poll")
  [ "$sidecar" = $'github\nhttps://github.com/my-org/repo_name.with-dots/pull/37\ngithub.com\nmy-org/repo_name.with-dots\n37' ] \
    || fail "published sidecar bytes were not exact"

  FM_TEST_GH_HEAD=$expected run_check_entry "$dir" task-a https://github.com/my-org/repo_name.with-dots/pull/37 \
    >/dev/null 2>/dev/null || fail "valid duplicate check failed"
  count=$(grep -c '^pr=' "$dir/home/state/task-a.meta")
  [ "$count" -eq 1 ] || fail "duplicate pr metadata was appended"
  count=$(grep -c '^pr_head=' "$dir/home/state/task-a.meta")
  [ "$count" -eq 1 ] || fail "duplicate pr_head metadata was appended"

  : > "$dir/gh.log"
  run_merge_entry "$dir" task-a https://github.com/my-org/repo_name.with-dots/pull/37 -- --merge \
    >/dev/null 2>/dev/null || fail "valid merge wrapper failed"
  grep -qxF "pr merge 37 --repo my-org/repo_name.with-dots --match-head-commit $expected --merge" "$dir/gh.log" \
    || fail "merge wrapper did not preserve repository derivation, live head, and method"
  # A merge this home performed leaves its own durable outcome, so the poll's
  # confirmation is no longer the first the captain hears of it. Acknowledge that
  # record before the watcher cycle below, which is what still retires the poll.
  assert_grep 'https://github.com/my-org/repo_name.with-dots/pull/37' "$dir/home/state/.wake-queue" \
    "a merge this home performed left no durable outcome"
  ack_watcher_cycle "$dir/home/state" || fail "merge outcome acknowledgement failed"
  # With the merge already reported, the poll's own detection is a duplicate the
  # watcher absorbs, so this cycle needs its own reason to end.
  add_stop_custom_check "$dir"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/merged-watch.out" 2> "$dir/merged-watch.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "guarded merge poll retirement failed: $(cat "$dir/merged-watch.err")"
  assert_poll_absent "$dir/home/state" task-a
  assert_no_grep "merged-task-a" "$dir/home/state/.wake-queue" \
    "the drained self-merge outcome was republished by its poll"
  grep -qxF 'pr=https://github.com/my-org/repo_name.with-dots/pull/37' "$dir/home/state/task-a.meta" \
    || fail "guarded merge retirement removed pr metadata"
  grep -qxF "pr_head=$expected" "$dir/home/state/task-a.meta" \
    || fail "guarded merge retirement removed pr_head metadata"

  dir=$(make_case newline-head)
  write_task_meta "$dir"
  FM_TEST_GH_HEAD=$'0123456789abcdef0123456789abcdef01234567\nwindow=unexpected' \
    run_check_entry "$dir" task-a https://github.com/o/r/pull/2 >/dev/null 2>/dev/null \
    || fail "valid check with malformed remote head failed"
  assert_no_grep 'pr_head=' "$dir/home/state/task-a.meta" "multiline PR head reached metadata"
  assert_no_grep 'window=unexpected' "$dir/home/state/task-a.meta" "newline metadata key was injected"

  dir=$(make_case lifecycle-compatible-id)
  write_task_meta "$dir" Task_A.1
  run_merge_entry "$dir" Task_A.1 https://github.com/o/r/pull/3 \
    > "$dir/stdout" 2> "$dir/stderr" \
    || fail "safe lifecycle-compatible task ID could not use the PR merge flow"
  fm_pr_poll_artifacts_valid "$dir/home/state" Task_A.1 "$POLL" \
    || fail "safe lifecycle-compatible task ID did not publish an authenticated poll"
  rm -rf "$dir/wt"
  cat > "$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod 0700 "$dir/fakebin/tmux"
  touch "$dir/home/state/.last-watcher-beat"
  FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" PATH="$dir/fakebin:$BASE_PATH" \
    "$TEARDOWN" Task_A.1 --force > "$dir/teardown.out" 2> "$dir/teardown.err" \
    || fail "safe lifecycle-compatible task ID could not be torn down"
  [ ! -e "$dir/home/state/Task_A.1.meta" ] \
    || fail "safe lifecycle-compatible task teardown retained metadata"

  for id in _noncanonical aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; do
    dir=$(make_case "legacy-teardown-${id:0:12}")
    # This record also exercises the PR merge entrypoint below.
    fm_write_meta "$dir/home/state/$id.meta" \
      "window=firstmate:fm-$id" \
      "endpoint_task_id=$id" \
      "worktree=$dir/wt" \
      "project=$dir/project" \
      'kind=ship' \
      'mode=no-mistakes'
    cat > "$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
    chmod 0700 "$dir/fakebin/tmux"
    touch "$dir/home/state/.last-watcher-beat"
    mkdir "$dir/home/state/$id.check.sh"
    set +e
    FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" PATH="$dir/fakebin:$BASE_PATH" \
      "$TEARDOWN" "$id" --force > "$dir/unsafe-teardown.out" 2> "$dir/unsafe-teardown.err"
    rc=$?
    set -e
    [ "$rc" -ne 0 ] || fail "legacy task teardown accepted an unsafe direct artifact"
    [ -e "$dir/home/state/$id.meta" ] \
      || fail "legacy task teardown mutated lifecycle state before artifact refusal"
    [ -d "$dir/home/state/$id.check.sh" ] \
      || fail "legacy task teardown changed the unsafe direct artifact"
    rmdir "$dir/home/state/$id.check.sh"
    FM_HOME="$dir/home" "$ROOT/bin/fm-x-link.sh" "$id" req-legacy \
      --carry-count 0 --carry-ts 1700000000 --carry-platform x --carry-max 280 \
      > "$dir/x-link.out" 2> "$dir/x-link.err" \
      || fail "path-safe legacy task ID could not link an X request"
    run_merge_entry "$dir" "$id" https://github.com/o/r/pull/4 \
      > "$dir/merge.out" 2> "$dir/merge.err" \
      || fail "path-safe legacy task ID could not use the PR merge flow"
    fm_pr_poll_artifacts_valid "$dir/home/state" "$id" "$POLL" \
      || fail "path-safe legacy task ID did not publish an authenticated poll"
    rm -rf "$dir/wt"
    FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" PATH="$dir/fakebin:$BASE_PATH" \
      "$TEARDOWN" "$id" --force > "$dir/teardown.out" 2> "$dir/teardown.err" \
      || fail "legacy path-safe task ID could not be torn down"
    [ ! -e "$dir/home/state/$id.meta" ] || fail "legacy task teardown retained metadata"
  done
  pass "valid direct and merge flows record exact metadata and reject multiline head metadata"
}

# A GitHub Enterprise pull request URL is accepted only for a host this home
# names in config/github-hosts, and the parsed host is carried to every forge
# call on the check, poll, and merge paths. github.com needs no configuration
# and keeps the exact behavior it had before the list existed.
test_github_enterprise_config_resolution() {
  local code_root url
  code_root="$TMP_ROOT/github-enterprise-code-root"
  url=https://leadsonline.ghe.com/Org/repo/pull/7
  mkdir -p "$code_root/bin" "$code_root/config" "$code_root/home/config" "$code_root/override"
  cp "$ROOT/bin/fm-pr-lib.sh" "$code_root/bin/"
  printf 'leadsonline.ghe.com\n' > "$code_root/config/github-hosts"
  printf 'home.ghe.com\n' > "$code_root/home/config/github-hosts"
  printf 'override.ghe.com\n' > "$code_root/override/github-hosts"

  (
    unset FM_HOME FM_CONFIG_OVERRIDE
    # shellcheck source=/dev/null
    . "$code_root/bin/fm-pr-lib.sh" || exit 1
    cd "$TMP_ROOT" || exit 1
    fm_pr_url_parse "$url" || fail "parser ignored the code-root config with both home variables unset"
    [ "$FM_PR_PROVIDER|$FM_PR_HOST|$FM_PR_PATH|$FM_PR_OWNER|$FM_PR_REPO|$FM_PR_NUMBER" \
      = 'github|leadsonline.ghe.com|Org/repo|Org|repo|7' ] \
      || fail "default-home parsing returned the wrong Enterprise identity"

    FM_HOME=
    fm_pr_url_parse "$url" || fail "an empty FM_HOME hid the code-root config"

    # Consumed by the separately analyzed parser library.
    # shellcheck disable=SC2034
    FM_HOME="$code_root/home"
    fm_pr_url_parse https://home.ghe.com/Org/repo/pull/7 \
      || fail "FM_HOME did not override the code-root config"
    ! fm_pr_url_parse "$url" || fail "FM_HOME still accepted a host only named in the code-root config"

    FM_CONFIG_OVERRIDE="$code_root/override"
    fm_pr_url_parse https://override.ghe.com/Org/repo/pull/7 \
      || fail "FM_CONFIG_OVERRIDE did not override FM_HOME"
    ! fm_pr_url_parse https://home.ghe.com/Org/repo/pull/7 \
      || fail "FM_CONFIG_OVERRIDE still accepted a host only named in FM_HOME"
    unset FM_HOME
    fm_pr_url_parse https://override.ghe.com/Org/repo/pull/7 \
      || fail "FM_CONFIG_OVERRIDE required FM_HOME"

    unset FM_CONFIG_OVERRIDE
    fm_pr_url_parse "$url" || fail "parser lost the code-root config after clearing overrides"
  ) || fail "GitHub Enterprise config resolution failed"
  pass "GitHub Enterprise config resolves override, home, then the library code root"
}

test_github_enterprise_hosts() {
  local dir cfg url out sidecar rc
  url=https://leadsonline.ghe.com/Org/repo/pull/7

  cfg="$TMP_ROOT/github-enterprise-config"
  mkdir -p "$cfg"
  printf '# GitHub Enterprise hosts this home uses\nleadsonline.ghe.com\n' > "$cfg/github-hosts"

  # The allowed host keeps GitHub's own owner and repository rules and becomes
  # the recorded host, exactly as a self-hosted GitLab or Forgejo host does.
  out=$(
    FM_CONFIG_OVERRIDE=$cfg
    export FM_CONFIG_OVERRIDE
    fm_pr_url_parse "$url" || exit 1
    printf '%s|%s|%s|%s|%s|%s\n' "$FM_PR_PROVIDER" "$FM_PR_HOST" "$FM_PR_PATH" \
      "$FM_PR_OWNER" "$FM_PR_REPO" "$FM_PR_NUMBER"
  ) || fail "parser refused a GitHub Enterprise URL this home names"
  [ "$out" = 'github|leadsonline.ghe.com|Org/repo|Org|repo|7' ] \
    || fail "parser returned the wrong identity for a GitHub Enterprise URL: $out"

  out=$(
    FM_CONFIG_OVERRIDE=$cfg
    export FM_CONFIG_OVERRIDE
    fm_pr_url_parse https://github.com/o/r/pull/1 || exit 1
    printf '%s|%s\n' "$FM_PR_PROVIDER" "$FM_PR_HOST"
  ) || fail "parser refused github.com once a host list existed"
  [ "$out" = 'github|github.com' ] || fail "github.com identity changed: $out"

  # A look-alike of an allowed host, a different Enterprise host, and a
  # look-alike of github.com all stay refused while the list exists.
  for out in \
    https://leadsonline.ghe.com.evil/Org/repo/pull/7 \
    https://evil-leadsonline.ghe.com/Org/repo/pull/7 \
    https://other.ghe.com/Org/repo/pull/7 \
    https://github.com.evil/o/r/pull/1
  do
    FM_CONFIG_OVERRIDE=$cfg fm_pr_url_parse "$out" \
      && fail "parser accepted a GitHub host the home does not name: $out"
  done
  FM_CONFIG_OVERRIDE="$TMP_ROOT/absent-config" fm_pr_url_parse "$url" \
    && fail "parser accepted a GitHub Enterprise host with no configured host list"

  # Registration records the Enterprise identity and carries its host to every
  # gh read it makes.
  dir=$(make_case github-enterprise)
  write_task_meta "$dir"
  printf 'leadsonline.ghe.com\n' > "$dir/home/config/github-hosts"
  run_check_entry "$dir" task-a "$url" > "$dir/stdout" 2> "$dir/stderr" \
    || fail "check entrypoint refused a configured GitHub Enterprise URL: $(cat "$dir/stderr")"
  grep -qxF "pr=$url" "$dir/home/state/task-a.meta" \
    || fail "canonical GitHub Enterprise pr metadata was not recorded"
  sidecar=$(cat "$dir/home/state/task-a.pr-poll")
  [ "$sidecar" = $'github\nhttps://leadsonline.ghe.com/Org/repo/pull/7\nleadsonline.ghe.com\nOrg/repo\n7' ] \
    || fail "published sidecar did not record the GitHub Enterprise host"
  grep -qxF 'host=leadsonline.ghe.com' "$dir/gh.log" \
    || fail "no registration read addressed the GitHub Enterprise host"
  ! grep -qxF 'host=' "$dir/gh.log" \
    || fail "a registration read addressed github.com for a GitHub Enterprise pull request"
  FM_CONFIG_OVERRIDE="$dir/home/config" \
    fm_pr_poll_artifacts_valid "$dir/home/state" task-a "$POLL" \
    || fail "the recorded GitHub Enterprise poll identity did not re-validate"

  # The static poll reports the merge of that recorded identity.
  out=$(FM_TEST_GH_STATE=MERGED run_poll "$dir")
  [ "$out" = merged ] || fail "static poll did not report a merged GitHub Enterprise pull request"

  # Merging addresses the host too, and keeps addressing only owner and
  # repository in the command itself.
  : > "$dir/gh.log"
  run_merge_entry "$dir" task-a "$url" > "$dir/stdout" 2> "$dir/stderr" \
    || fail "merge entrypoint refused a configured GitHub Enterprise URL: $(cat "$dir/stderr")"
  grep -qxF 'pr merge 7 --repo Org/repo --match-head-commit 0123456789abcdef0123456789abcdef01234567 --squash' \
    "$dir/gh.log" || fail "merge wrapper did not derive owner and repository for a GitHub Enterprise pull request"
  grep -qxF 'host=leadsonline.ghe.com' "$dir/gh.log" \
    || fail "no merge read addressed the GitHub Enterprise host"
  ! grep -qxF 'host=' "$dir/gh.log" \
    || fail "a merge read addressed github.com for a GitHub Enterprise pull request"

  # A host the home does not name is refused before anything is recorded,
  # armed, or asked of the forge.
  dir=$(make_case github-enterprise-unlisted)
  write_task_meta "$dir"
  set +e
  run_check_entry "$dir" task-a "$url" > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "check entrypoint accepted an unlisted GitHub Enterprise host"
  grep -qxF 'error: invalid PR check request' "$dir/stderr" \
    || fail "unlisted GitHub host diagnostic was not the fixed refusal: $(cat "$dir/stderr")"
  assert_no_grep 'pr=' "$dir/home/state/task-a.meta" "an unlisted GitHub host recorded pr metadata"
  [ ! -s "$dir/gh.log" ] || fail "an unlisted GitHub host still reached the forge"

  # github.com keeps its previous shape: the same URL records and merges with no
  # host exported, so every call addresses github.com exactly as before.
  dir=$(make_case github-dotcom-unchanged)
  write_task_meta "$dir"
  run_check_entry "$dir" task-a https://github.com/my-org/repo/pull/37 \
    > "$dir/stdout" 2> "$dir/stderr" \
    || fail "github.com registration broke once the host list existed: $(cat "$dir/stderr")"
  grep -qxF 'pr=https://github.com/my-org/repo/pull/37' "$dir/home/state/task-a.meta" \
    || fail "github.com pr metadata changed"
  [ -s "$dir/gh.log" ] || fail "github.com registration made no forge read"
  ! grep -E '^host=.+' "$dir/gh.log" | grep -qvxF 'host=github.com' \
    || fail "github.com registration exported a host it never needed"
  pass "GitHub Enterprise hosts are accepted only when the home names them and their host reaches every forge call"
}

# Runs one watcher under a hang guard that TERMs it and returns 124 once it has
# used FM_TEST_WATCH_BOUND (default 60) seconds of its own time. The guard pauses while the file named by
# FM_TEST_WATCH_BOUND_PAUSE exists, so a case that holds the watcher on work it
# injects, or makes it wait on concurrent work it started, charges that work's
# duration to itself instead of to the watcher.
# FM_TEST_WATCH_STOP_WHEN names a file whose appearance ends a step meant to
# stay silent: one second of watcher time after it exists the guard TERMs the
# watcher and returns 124, so a silent step proves its poll ran (the caller
# removes the watcher's .last-check and names it here) without spending the
# whole bound, while a wake still exits the watcher with its own status first.
# FM_TEST_CHECK_TIMEOUT sets the per-check timeout for a case that exercises it.
# Otherwise the product default applies: a tighter override silently kills a
# correct poll on a loaded machine, and the watcher then only retries it or
# exits on a later check's wake without the poll's result.
run_watcher_bounded() {
  local home=$1 fakebin=$2 check_interval=${FM_TEST_CHECK_INTERVAL:-0} watch_root=${FM_TEST_WATCH_ROOT:-$ROOT}
  local watch=${FM_TEST_WATCH_SCRIPT:-$WATCH} check_timeout_env=(-u FM_CHECK_TIMEOUT) home_env=("FM_HOME=$home") case_dir
  case_dir=$(dirname "$home")
  [ -z "${FM_TEST_CHECK_TIMEOUT:-}" ] || check_timeout_env=("FM_CHECK_TIMEOUT=$FM_TEST_CHECK_TIMEOUT")
  # FM_TEST_WATCH_HOME_VIA_ROOT=1 reaches the home only through FM_ROOT_OVERRIDE, with FM_HOME unset.
  if [ "${FM_TEST_WATCH_HOME_VIA_ROOT:-0}" = 1 ]; then
    home_env=()
    watch_root=$home
  fi
  shift 2
  perl -MPOSIX=WNOHANG -MTime::HiRes=time,sleep -e 'my $pause=shift; my $left=shift; my $stop=shift; my $pid=fork; die unless defined $pid; if (!$pid) { exec @ARGV } my $last=time; while (waitpid($pid, WNOHANG) == 0) { my $now=time; my $spent=$now - $last; $last=$now; unless (length $pause && -e $pause) { $left -= $spent; $left = 1 if length $stop && -e $stop && $left > 1; $stop = "" if length $stop && -e $stop } if ($left <= 0) { kill "TERM", $pid; waitpid $pid, 0; exit 124 } sleep 0.02 } exit($? >> 8)' \
    "${FM_TEST_WATCH_BOUND_PAUSE:-}" "${FM_TEST_WATCH_BOUND:-60}" "${FM_TEST_WATCH_STOP_WHEN:-}" env -u FM_HOME "${check_timeout_env[@]}" \
      ${home_env[@]+"${home_env[@]}"} FM_ROOT_OVERRIDE="$watch_root" FM_CHECK_INTERVAL="$check_interval" \
      FM_TEST_GH_LOG="$case_dir/gh.log" FM_TEST_GLAB_LOG="$case_dir/glab.log" \
      FM_TEST_GH_AXI_LOG="$case_dir/gh-axi.log" FM_TEST_GERRIT_AXI_LOG="$case_dir/gerrit-axi.log" \
      FM_POLL=0.02 FM_HEARTBEAT=999999 FM_SIGNAL_GRACE=0 FM_TEST_JQ="$REAL_JQ" PATH="$fakebin:$BASE_PATH" "$watch" "$@"
}

test_rejected_metacharacter_bytes_are_inert() {
  local dir family rc before after
  dir=$(make_case rejected-metacharacters)
  write_task_meta "$dir"
  write_poll_meta "$dir/home/state" safe-check https://github.com/o/r/pull/99
  families=(
    'https://github.com/o$/r/pull/1'
    'https://github.com/o(/r/pull/1'
    'https://github.com/o)/r/pull/1'
    'https://github.com/o`/r/pull/1'
  )
  for family in "${families[@]}"; do
    rm -f "$dir/home/state/task-a.check.sh" "$dir/home/state/task-a.pr-poll"
    set +e
    run_check_entry "$dir" task-a "$family" > /dev/null 2> "$dir/stderr"
    rc=$?
    set -e
    [ "$rc" -ne 0 ] || fail "rejected metacharacter byte was accepted"
    [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "rejected input left a runnable task check"
    [ ! -e "$dir/home/state/task-a.pr-poll" ] || fail "rejected input left a sidecar"
    fm_pr_poll_prepare "$dir/home/state" safe-check github https://github.com/o/r/pull/99 github.com o/r 99 "$POLL" \
      || fail "could not prepare bounded watcher poll"
    fm_pr_poll_publish_prepared || fail "could not publish bounded watcher poll"

    set +e
    FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err"
    rc=$?
    set -e
    [ "$rc" -eq 0 ] || fail "bounded watcher did not complete through the authenticated poll"
    rm -f "$dir/home/state/.last-check"
  done

  FM_TEST_GH_STATE=OPEN run_check_entry "$dir" task-a https://github.com/o/r/pull/1 >/dev/null 2>/dev/null \
    || fail "could not seed a prior valid static poll"
  before=$(state_snapshot "$dir/home/state")
  set +e
  run_check_entry "$dir" task-a "${families[0]}" >/dev/null 2>/dev/null
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "rejected replacement was accepted"
  after=$(state_snapshot "$dir/home/state")
  [ "$after" = "$before" ] || fail "rejected replacement changed a prior valid static poll"
  pass "rejected metacharacter bytes remain inert at generation and watcher time"
}

make_poll_fixture() {
  local dir=$1
  cp "$POLL" "$dir/home/state/task-a.check.sh"
  printf '%s\n%s\n%s\n%s\n%s\n' \
    github https://github.com/o/r/pull/1 github.com o/r 1 > "$dir/home/state/task-a.pr-poll"
  chmod 0600 "$dir/home/state/task-a.check.sh" "$dir/home/state/task-a.pr-poll"
}

run_poll() {
  local dir=$1
  FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GLAB_LOG="$dir/glab.log" \
    FM_TEST_GERRIT_AXI_LOG="$dir/gerrit-axi.log" FM_TEST_JQ="$REAL_JQ" \
    PATH="$dir/fakebin:$BASE_PATH" \
    bash "$dir/home/state/task-a.check.sh"
}

assert_destination_poll_refusal() { # <output> <actual-base> <provider>
  local out=$1 actual=$2 provider=$3
  if [ -n "$actual" ]; then
    assert_contains "$out" 'task task-a merge/readiness refused' "$provider retarget lost recovery notice"
    assert_contains "$out" "expected base main, actual base $actual" "$provider retarget lost destination names"
    assert_contains "$out" 'bin/fm-pr-check.sh recovery steps' "$provider retarget lost recovery pointer"
    [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 1 ] || fail "$provider retarget emitted multiple lines"
  else
    [ -z "$out" ] || fail "$provider missing destination emitted a claim"
  fi
}

test_static_poll_contract() {
  local dir state out rc
  dir=$(make_case poll-contract)
  write_task_meta "$dir"
  make_poll_fixture "$dir"

  for state in OPEN CLOSED EMPTY MALFORMED; do
    case "$state" in
      EMPTY) value= ;;
      MALFORMED) value='not-a-state' ;;
      *) value=$state ;;
    esac
    out=$(FM_TEST_GH_STATE="$value" run_poll "$dir")
    [ -z "$out" ] || fail "static poll emitted for non-merged state"
  done
  out=$(FM_TEST_GH_STATE=MERGED run_poll "$dir")
  [ "$out" = merged ] || fail "static poll did not emit exactly one merged line"
  mv "$dir/home/state/task-a.meta" "$dir/home/state/task-a.meta.missing"
  out=$(FM_TEST_GH_STATE=MERGED run_poll "$dir")
  assert_contains "$out" 'task task-a merge/readiness refused' 'missing metadata did not produce a refusal'
  assert_contains "$out" 'bin/fm-pr-check.sh recovery steps' 'missing metadata lost its recovery pointer'
  assert_absent "$dir/home/state/task-a.pr-base-notified" 'static poll marked an unqueued notice delivered'
  out=$(FM_TEST_GH_STATE=MERGED run_poll "$dir")
  assert_contains "$out" 'task task-a merge/readiness refused' 'static poll suppressed its unqueued missing-metadata notice'
  mv "$dir/home/state/task-a.meta.missing" "$dir/home/state/task-a.meta"
  out=$(FM_TEST_GH_FAIL=1 run_poll "$dir")
  [ -z "$out" ] || fail "static poll emitted after gh failure"

  mv "$dir/home/state/task-a.pr-poll" "$dir/home/state/task-a.pr-poll.missing"
  out=$(run_poll "$dir")
  [ -z "$out" ] || fail "static poll emitted with missing sidecar"
  mv "$dir/home/state/task-a.pr-poll.missing" "$dir/home/state/task-a.pr-poll"
  printf '%s\n%s\n%s\n%s\n%s\n%s\n' github https://github.com/o/r/pull/1 github.com o/r 1 extra > "$dir/home/state/task-a.pr-poll"
  out=$(FM_TEST_GH_STATE=MERGED run_poll "$dir")
  [ -z "$out" ] || fail "static poll emitted with multiline sidecar"
  printf '%s\n%s\n%s\n%s\n%s\n' github https://github.com/o/r/pull/1x github.com o/r 1x > "$dir/home/state/task-a.pr-poll"
  out=$(FM_TEST_GH_STATE=MERGED run_poll "$dir")
  [ -z "$out" ] || fail "static poll emitted with malformed numeric data"

  make_poll_fixture "$dir"
  set +e
  out=$(FM_STATE_OVERRIDE="$dir/home/state" FM_CHECK_TIMEOUT=1 FM_TEST_GH_LOG="$dir/gh.log" \
    FM_TEST_GH_SLEEP=3 PATH="$dir/fakebin:$BASE_PATH" \
    bash -c '. "$1"; run_check "$2"' bash "$WATCH" "$dir/home/state/task-a.check.sh")
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "watcher run_check timeout wrapper failed"
  [ -z "$out" ] || fail "timed-out static poll emitted output"

  write_poll_meta "$dir/home/state" task-a https://github.com/o/r/pull/1
  fm_pr_poll_prepare "$dir/home/state" task-a github https://github.com/o/r/pull/1 github.com o/r 1 "$POLL" \
    || fail "could not prepare authenticated watcher poll"
  fm_pr_poll_publish_prepared || fail "could not publish authenticated watcher poll"
  rm -f "$dir/home/state/.last-check"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "watcher did not surface merged poll"
  [ "$(grep -c '^check: .*: merged$' "$dir/watch.out")" -eq 1 ] || fail "watcher did not convert merged output into exactly one wake"
  pass "static poll emits only exact merges or one missing-base notice and remains watcher-bounded"
}

test_degraded_watch_opt_in_absent_preserves_merged_only_behavior() {
  local dir state out url
  url=https://github.com/o/r/pull/1
  dir=$(make_case degraded-opt-in-absent-github)
  state="$dir/home/state"
  rm -f "$dir/home/config/pr-degraded-watch"
  write_task_meta "$dir"
  make_poll_fixture "$dir"
  : > "$dir/gh.log"
  out=$(FM_TEST_GH_ROLLUP='[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"}]' run_poll "$dir")
  [ -z "$out" ] || fail "flag-absent GitHub poll emitted a degraded line"
  grep -qF 'pr view https://github.com/o/r/pull/1 --json state' "$dir/gh.log" \
    || fail "flag-absent GitHub poll did not use the merged-only query"
  ! grep -q 'statusCheckRollup' "$dir/gh.log" || fail "flag-absent GitHub poll requested rollup data"

  rm -f "$state/task-a.check.sh" "$state/task-a.pr-poll"
  write_poll_meta "$state" task-a "$url"
  fm_pr_poll_prepare "$state" task-a github "$url" github.com o/r 1 "$POLL" \
    || fail "could not prepare flag-absent GitHub poll"
  fm_pr_poll_publish_prepared || fail "could not publish flag-absent GitHub poll"
  add_stop_custom_check "$dir"
  : > "$dir/gh.log"
  FM_TEST_GH_ROLLUP='[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"}]' \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/github-watch.out" 2> "$dir/github-watch.err" \
    || fail "flag-absent GitHub watcher failed: $(cat "$dir/github-watch.err")"
  ! grep -q 'degraded after ready' "$dir/github-watch.out" || fail "flag-absent GitHub watcher woke on degradation"
  ! grep -q 'statusCheckRollup' "$dir/gh.log" || fail "flag-absent GitHub watcher made an extra rollup read"

  dir=$(make_case degraded-opt-in-absent-gitlab)
  state="$dir/home/state"
  rm -f "$dir/home/config/pr-degraded-watch"
  write_poll_meta "$state" task-a https://gitlab.example/group/subgroup/project/-/merge_requests/7
  fm_pr_poll_prepare "$state" task-a gitlab \
    https://gitlab.example/group/subgroup/project/-/merge_requests/7 \
    gitlab.example group/subgroup/project 7 "$POLL" \
    || fail "could not prepare flag-absent GitLab poll"
  fm_pr_poll_publish_prepared || fail "could not publish flag-absent GitLab poll"
  : > "$dir/glab.log"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed run_poll "$dir")
  [ -z "$out" ] || fail "flag-absent GitLab poll emitted a degraded line"
  grep -qF 'mr view 7 -R https://gitlab.example/group/subgroup/project' "$dir/glab.log" \
    || fail "flag-absent GitLab poll did not use the merged-only query"
  grep -qF -- '-F json' "$dir/glab.log" || fail "flag-absent GitLab poll did not read destination proof"
  ! grep -qE '( api .*merge_trains|api .*pipelines)' "$dir/glab.log" \
    || fail "flag-absent GitLab poll made an extra pipeline or train read"
  add_stop_custom_check "$dir"
  : > "$dir/glab.log"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/gitlab-watch.out" 2> "$dir/gitlab-watch.err" \
    || fail "flag-absent GitLab watcher failed: $(cat "$dir/gitlab-watch.err")"
  ! grep -qE 'degraded after ready|ontrain' "$dir/gitlab-watch.out" \
    || fail "flag-absent GitLab watcher processed an opt-in result"
  ! grep -qE '( api .*merge_trains|api .*pipelines)' "$dir/glab.log" \
    || fail "flag-absent GitLab watcher made an extra pipeline or train read"

  dir=$(make_case degraded-opt-in-absent-registration)
  rm -f "$dir/home/config/pr-degraded-watch"
  write_task_meta "$dir" task-a
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    run_check_entry "$dir" task-a https://gitlab.example/group/subgroup/project/-/merge_requests/7 \
      > "$dir/register.out" 2> "$dir/register.err" \
    || fail "flag-absent GitLab registration failed: $(cat "$dir/register.err")"
  [ "$(wc -l < "$dir/glab.log" | tr -d ' ')" = 1 ] \
    || fail "flag-absent registration performed a read beyond destination proof"
  [ -e "$dir/home/state/task-a.check.sh" ] || fail "flag-absent registration did not preserve the merged poll"
  pass "degraded wake reads are opt-in; absent flag keeps GitHub and GitLab polls merged-only, silent, and baseline-free"
}

test_degraded_watch_flag_refreshes_each_sweep() {
  local dir state url pid i
  dir=$(make_case degraded-watch-flag-refresh)
  state="$dir/home/state"
  url=https://github.com/o/r/pull/1
  write_task_meta "$dir" task-a
  FM_TEST_GH_STATE=OPEN run_check_entry "$dir" task-a "$url" >/dev/null 2>/dev/null \
    || fail "could not seed the opt-in PR watch"
  rm -f "$dir/home/config/pr-degraded-watch" "$state/.last-check"
  FM_TEST_WATCH_BOUND=30 \
    FM_TEST_GH_ROLLUP='[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"}]' \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err" &
  pid=$!
  i=0
  while [ "$i" -lt 1000 ] && [ ! -e "$state/.last-check" ]; do sleep 0.01; i=$((i + 1)); done
  [ -e "$state/.last-check" ] || fail "watcher did not finish its first disabled sweep: $(cat "$dir/watch.err") $(cat "$dir/watch.out") $(cat "$dir/gh.log")"
  : > "$dir/home/config/pr-degraded-watch"
  wait "$pid" || fail "watcher failed after the opt-in flag was enabled: $(cat "$dir/watch.err") $(cat "$dir/watch.out")"
  [ "$(grep -c 'degraded after ready' "$dir/watch.out")" -eq 1 ] \
    || fail "watcher did not refresh opt-in before its next sweep: $(cat "$dir/watch.out")"
  ! grep -q 'check: task-a.check.sh:' "$dir/watch.out" \
    || fail "disabled degraded result fell through to a generic wake: $(cat "$dir/watch.out")"
  pass "watcher refreshes the degraded-watch flag each sweep and drops disabled poll results"
}

test_degraded_watch_flag_in_an_overridden_home() {
  local dir home state code url failing new_head
  dir=$(make_case degraded-overridden-home)
  home="$dir/home"
  state="$home/state"
  code="$dir/code"
  url=https://github.com/o/r/pull/1
  failing='[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"}]'
  new_head=fedcba9876543210fedcba9876543210fedcba98
  # The opt-in flag exists only in a home reached through FM_ROOT_OVERRIDE
  # with FM_HOME unset; the code checkout the scripts run from has none.
  mkdir -p "$code/config" "$home/bin"
  cp -R "$ROOT/bin" "$code/bin"
  cp "$dir/root/bin/fm-guard.sh" "$home/bin/fm-guard.sh"
  write_task_meta "$dir" task-a
  env -u FM_HOME -u FM_CONFIG_OVERRIDE FM_ROOT_OVERRIDE="$home" \
    FM_TEST_GUARD_LOG="$dir/guard.log" FM_TEST_GH_LOG="$dir/gh.log" \
    FM_TEST_GH_AXI_LOG="$dir/gh-axi.log" FM_TEST_GLAB_LOG="$dir/glab.log" \
    FM_TEST_GERRIT_AXI_LOG="$dir/gerrit-axi.log" FM_TEST_JQ="$REAL_JQ" \
    FM_TEST_GH_ROLLUP="$failing" PATH="$dir/fakebin:$BASE_PATH" \
    "$code/bin/fm-pr-check.sh" task-a "$url" > "$dir/register.out" 2> "$dir/register.err" \
    || fail "registration in an overridden home failed: $(cat "$dir/register.err")"
  [ -f "$state/task-a.pr-poll-degraded" ] \
    || fail "the registration baseline read ignored the overridden home's flag: $(cat "$dir/gh.log")"
  rm -f "$state/.last-check"
  FM_TEST_WATCH_HOME_VIA_ROOT=1 FM_TEST_WATCH_SCRIPT="$code/bin/fm-watch.sh" \
    FM_TEST_WATCH_STOP_WHEN="$state/.last-check" FM_TEST_GH_ROLLUP="$failing" \
    run_watcher_bounded "$home" "$dir/fakebin" > "$dir/watch-1.out" 2> "$dir/watch-1.err" || true
  [ "$(grep -c 'degraded after ready' "$dir/watch-1.out")" -eq 0 ] \
    || fail "watcher in an overridden home woke for a head already failing at registration: $(cat "$dir/watch-1.out")"
  ack_watcher_cycle "$state" || fail "overridden-home baseline cycle acknowledgement failed"
  rm -f "$state/.last-check"
  FM_TEST_WATCH_HOME_VIA_ROOT=1 FM_TEST_WATCH_SCRIPT="$code/bin/fm-watch.sh" \
    FM_TEST_GH_HEAD="$new_head" FM_TEST_GH_ROLLUP="$failing" \
    run_watcher_bounded "$home" "$dir/fakebin" > "$dir/watch-2.out" 2> "$dir/watch-2.err" || true
  [ "$(grep -c "degraded after ready: degraded head=$new_head" "$dir/watch-2.out")" -eq 1 ] \
    || fail "watcher's validated poll ignored the overridden home's flag: $(cat "$dir/watch-2.out") $(cat "$dir/watch-2.err")"
  pass "a degraded-watch flag only in a home reached through FM_ROOT_OVERRIDE arms the baseline and wakes"
}

test_github_degraded_poll() {
  local dir out
  dir=$(make_case github-degraded-poll)
  write_task_meta "$dir"
  make_poll_fixture "$dir"

  # A failing check after the ready report emits exactly one degraded line
  # naming the head; the same line for every failing conclusion shape.
  for shape in \
    'CheckRun|FAILURE' \
    'CheckRun|TIMED_OUT' \
    'CheckRun|STARTUP_FAILURE' \
    'StatusContext|FAILURE' \
    'StatusContext|ERROR'; do
    typename=${shape%%|*}
    verdict=${shape#*|}
    if [ "$typename" = CheckRun ]; then
      rollup="[{\"__typename\":\"CheckRun\",\"name\":\"ci\",\"status\":\"COMPLETED\",\"conclusion\":\"$verdict\"}]"
    else
      rollup="[{\"__typename\":\"StatusContext\",\"context\":\"ci\",\"state\":\"$verdict\"}]"
    fi
    out=$(FM_TEST_GH_ROLLUP="$rollup" run_poll "$dir")
    [ "$out" = "degraded head=0123456789abcdef0123456789abcdef01234567 jobs=ci:$verdict" ] \
      || fail "GitHub poll did not emit exactly one degraded line for rollup $rollup: $out"
  done
  out=$(FM_TEST_GH_ROLLUP='[{"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"SUCCESS"},{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"}]' run_poll "$dir")
  [ "$out" = 'degraded head=0123456789abcdef0123456789abcdef01234567 jobs=ci:FAILURE' ] \
    || fail "GitHub poll did not skip a green check beside a failing one: $out"
  out=$(FM_TEST_GH_ROLLUP='[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE","detailsUrl":"https://ci.example/run/1"},{"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"TIMED_OUT"}]' run_poll "$dir")
  [ "$out" = 'degraded head=0123456789abcdef0123456789abcdef01234567 jobs=ci:FAILURE,lint:TIMED_OUT url=https://ci.example/run/1' ] \
    || fail "GitHub poll did not name every failing check and the first check's URL: $out"

  # A merged, pending, skipped, or green rollup, a non-open pull request, an
  # unreadable head, and a gh failure all stay silent.
  for rollup in \
    '[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SUCCESS"}]' \
    '[{"__typename":"CheckRun","name":"ci","status":"IN_PROGRESS","conclusion":null}]' \
    '[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SKIPPED"}]' \
    '[]'; do
    out=$(FM_TEST_GH_ROLLUP="$rollup" run_poll "$dir")
    [ -z "$out" ] || fail "GitHub poll emitted for a non-failing rollup $rollup"
  done
  out=$(FM_TEST_GH_POLL_STATE=MERGED FM_TEST_GH_ROLLUP='[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"}]' run_poll "$dir")
  [ "$out" = merged ] || fail "GitHub poll did not keep the merged wake unchanged"
  out=$(FM_TEST_GH_POLL_STATE=CLOSED FM_TEST_GH_ROLLUP='[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"}]' run_poll "$dir")
  [ -z "$out" ] || fail "GitHub poll emitted a degraded line for a closed pull request"
  out=$(FM_TEST_GH_HEAD=not-a-head FM_TEST_GH_ROLLUP='[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"}]' run_poll "$dir")
  [ -z "$out" ] || fail "GitHub poll emitted a degraded line for an unreadable head"
  out=$(FM_TEST_GH_FAIL=1 run_poll "$dir")
  [ -z "$out" ] || fail "GitHub poll emitted after a gh failure"
  pass "GitHub poll emits one degraded line per failing rollup and stays silent otherwise"
}

test_degraded_poll_wakes_once_per_transition() {
  local dir state out rc url
  dir=$(make_case degraded-dedupe)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  url=https://gitlab.example/group/subgroup/project/-/merge_requests/7

  # The identity the poll emits is the only thing the dedupe marker may hold.
  fm_pr_poll_degraded_identity_valid 'head=0123456789abcdef0123456789abcdef01234567' \
    || fail "the identity validator rejected a GitHub head"
  fm_pr_poll_degraded_identity_valid 'pipeline=941' \
    || fail "the identity validator rejected a GitLab pipeline"
  for identity in 'head=0123456789abcdef0123456789abcdef0123456' 'head=0123456789ABCDEF0123456789abcdef01234567' \
    'head=' 'pipeline=0' 'pipeline=00941' 'pipeline=941x' 'pipeline=' 'merged' 'degraded' \
    'head=0123456789abcdef0123456789abcdef01234567
injected'; do
    fm_pr_poll_degraded_identity_valid "$identity" 2>/dev/null \
      && fail "the identity validator accepted $identity"
  done

  write_poll_meta "$state" task-a "$url"
  fm_pr_poll_prepare "$state" task-a gitlab "$url" gitlab.example group/subgroup/project 7 "$POLL" \
    || fail "could not prepare the degraded dedupe poll"
  fm_pr_poll_publish_prepared || fail "could not publish the degraded dedupe poll"

  rm -f "$state/.last-check"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-1.out" 2> "$dir/watch-1.err"
  rc=$?
  [ "$rc" -eq 0 ] || fail "bounded watcher did not complete through the degraded poll"
  [ "$(grep -c 'degraded after ready: degraded pipeline=941' "$dir/watch-1.out")" -eq 1 ] \
    || fail "watcher did not convert the degraded poll into exactly one wake"
  [ -f "$state/task-a.pr-poll-degraded" ] || fail "degraded dedupe marker missing after the wake"
  ack_watcher_cycle "$state" || fail "degraded wake acknowledgement failed"

  # The same degraded head/pipeline on a later poll stays silent.
  rm -f "$state/.last-check"
  set +e
  rc=0
  FM_TEST_WATCH_STOP_WHEN="$state/.last-check" FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-2.out" 2> "$dir/watch-2.err" || rc=$?
  set -e
  [ "$rc" -eq 124 ] || fail "watcher ended before its bound on a step meant to stay silent (watch-2): rc=$rc"
  [ "$(grep -c 'degraded after ready' "$dir/watch-2.out")" -eq 0 ] \
    || fail "watcher woke again for the same degraded transition"
  ack_watcher_cycle "$state" || fail "duplicate cycle acknowledgement failed"

  # A new failing pipeline is a new transition and wakes again.
  rm -f "$state/.last-check"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_PIPELINE_ID=942 \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-3.out" 2> "$dir/watch-3.err"
  rc=$?
  [ "$rc" -eq 0 ] || fail "bounded watcher did not complete through a changed degraded poll"
  [ "$(grep -c 'degraded after ready: degraded pipeline=942' "$dir/watch-3.out")" -eq 1 ] \
    || fail "watcher did not wake again for a changed degraded pipeline"
  ack_watcher_cycle "$state" || fail "changed degraded wake acknowledgement failed"

  # A merge-train drop wakes only after the car was seen on the train, once
  # per drop, and a re-queue arms the next drop.
  rm -f "$state/task-a.pr-poll-degraded"
  rm -f "$state/.last-check"
  set +e
  rc=0
  FM_TEST_WATCH_STOP_WHEN="$state/.last-check" FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_TRAIN=gone \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-4.out" 2> "$dir/watch-4.err" || rc=$?
  set -e
  [ "$rc" -eq 124 ] || fail "watcher ended before its bound on a step meant to stay silent (watch-4): rc=$rc"
  [ "$(grep -c 'degraded after ready' "$dir/watch-4.out")" -eq 0 ] \
    || fail "watcher woke for a drop it never saw on the train"
  grep -F 'reported a train drop it never saw on the train' "$state/.watch-triage.log" >/dev/null \
    || fail "the unseen-drop step never polled the drop"
  ack_watcher_cycle "$state" || fail "unseen drop cycle acknowledgement failed"
  rm -f "$state/.last-check"
  set +e
  rc=0
  FM_TEST_WATCH_STOP_WHEN="$state/.last-check" FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_TRAIN=car \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-5.out" 2> "$dir/watch-5.err" || rc=$?
  set -e
  [ "$rc" -eq 124 ] || fail "watcher ended before its bound on a step meant to stay silent (watch-5): rc=$rc"
  [ "$(grep -c 'degraded after ready' "$dir/watch-5.out")" -eq 0 ] \
    || fail "watcher woke for a merge request that is on its train"
  ack_watcher_cycle "$state" || fail "on-train cycle acknowledgement failed"
  rm -f "$state/.last-check"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_TRAIN=gone FM_TEST_GLAB_DETAIL=need_rebase \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-6.out" 2> "$dir/watch-6.err"
  [ "$(grep -c 'degraded after ready: degraded train=dropped url=.* reason=need_rebase' "$dir/watch-6.out")" -eq 1 ] \
    || fail "watcher did not wake once for a train drop"
  ack_watcher_cycle "$state" || fail "drop cycle acknowledgement failed"
  rm -f "$state/.last-check"
  set +e
  rc=0
  FM_TEST_WATCH_STOP_WHEN="$state/.last-check" FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_TRAIN=gone \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-7.out" 2> "$dir/watch-7.err" || rc=$?
  set -e
  [ "$rc" -eq 124 ] || fail "watcher ended before its bound on a step meant to stay silent (watch-7): rc=$rc"
  [ "$(grep -c 'degraded after ready' "$dir/watch-7.out")" -eq 0 ] \
    || fail "watcher woke again for the same train drop"
  ack_watcher_cycle "$state" || fail "repeat drop cycle acknowledgement failed"
  rm -f "$state/.last-check"
  set +e
  rc=0
  FM_TEST_WATCH_STOP_WHEN="$state/.last-check" FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_TRAIN=car \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-8.out" 2> "$dir/watch-8.err" || rc=$?
  set -e
  [ "$rc" -eq 124 ] || fail "watcher ended before its bound on a step meant to stay silent (watch-8): rc=$rc"
  ack_watcher_cycle "$state" || fail "re-queue cycle acknowledgement failed"
  rm -f "$state/.last-check"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_TRAIN=gone \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-9.out" 2> "$dir/watch-9.err"
  [ "$(grep -c 'degraded after ready: degraded train=dropped' "$dir/watch-9.out")" -eq 1 ] \
    || fail "watcher did not wake for a second drop after a re-queue"
  pass "a degraded ready PR wakes once per head/pipeline transition and stays silent on a repeat"
}

test_degraded_wake_survives_an_unsaved_marker() {
  local dir state rc url
  dir=$(make_case degraded-unsaved-marker)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  url=https://gitlab.example/group/subgroup/project/-/merge_requests/7
  write_poll_meta "$state" task-a "$url"
  fm_pr_poll_prepare "$state" task-a gitlab "$url" gitlab.example group/subgroup/project 7 "$POLL" \
    || fail "could not prepare the unsaved-marker poll"
  fm_pr_poll_publish_prepared || fail "could not publish the unsaved-marker poll"
  # A directory where the marker belongs makes the marker save fail after
  # the poll reported a new degraded transition.
  mkdir "$state/task-a.pr-poll-degraded"
  rm -f "$state/.last-check"
  set +e
  rc=0
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-1.out" 2> "$dir/watch-1.err" || rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "watcher reported success although the degraded marker could not be saved"
  [ "$(grep -c 'degraded after ready: degraded pipeline=941' "$state/.wake-queue" 2>/dev/null || true)" = 1 ] \
    || fail "a degraded transition whose marker could not be saved was not queued as a wake"
  pass "a degraded wake is queued before its dedupe marker, so a failed marker save never silences it"
}
test_degraded_baseline_rechecks_destination_before_registration() {
  local scenario dir state replies rc out base check_fail
  # Issue #3103: a later baseline read must not register/report ready using
  # only the destination proof from the first read. Unknown checks with a
  # matching destination remain allowed. Drive both through the public CLIs.
  for scenario in retarget missing matching unknown; do
    dir=$(make_case "degraded-baseline-destination-$scenario")
    state="$dir/home/state"
    replies="$state/parent-replies.status"
    seed_secondmate_home "$dir"
    write_task_meta "$dir" task-a
    mv "$dir/fakebin/gh" "$dir/fakebin/gh-before-retarget"
    cat > "$dir/fakebin/gh" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *statusCheckRollup*" --jq "*) export FM_TEST_BASE=${FM_TEST_BASE_AFTER-main} ;;
esac
exec "$(dirname "$0")/gh-before-retarget" "$@"
SH
    chmod +x "$dir/fakebin/gh"
    case "$scenario" in
      retarget) base=other ;;
      missing) base= ;;
      *) base=main ;;
    esac
    check_fail=0
    [ "$scenario" != unknown ] || check_fail=1
    rc=0
    FM_TEST_BASE_AFTER="$base" FM_TEST_GH_FAIL="$check_fail" \
      run_check_entry "$dir" task-a https://github.com/o/r/pull/1 \
      > "$dir/register.out" 2> "$dir/register.err" || rc=$?
    assert_grep '--json baseRefName ' "$dir/gh.log" 'registration skipped its initial destination proof'
    assert_grep '--json state,headRefOid,statusCheckRollup,baseRefName --jq' "$dir/gh.log" 'registration never reached the later baseline read'
    case "$scenario" in
      retarget|missing)
        [ "$rc" -ne 0 ] || fail "$scenario baseline destination registered a PR"
        assert_no_regex '^pr=' "$state/task-a.meta" "$scenario baseline destination recorded pr="
        assert_absent "$state/task-a.check.sh" "$scenario baseline destination published a poll"
        assert_absent "$state/task-a.pr-poll" "$scenario baseline destination published a sidecar"
        [ ! -s "$replies" ] || fail "$scenario baseline destination reported ready to the parent"
        ;;
      *)
        [ "$rc" = 0 ] || fail "$scenario checks with a matching destination refused registration"
        assert_grep 'pr=https://github.com/o/r/pull/1' "$state/task-a.meta" "$scenario matching destination did not record the PR"
        assert_present "$state/task-a.check.sh" "$scenario matching destination did not publish a poll"
        assert_grep 'child task-a PR ready:' "$replies" "$scenario matching destination did not report ready"
        ;;
    esac
    assert_absent "$state/.control-task-a.lock" "$scenario baseline left the control lock held"
    rc=0
    out=$(FM_HOME="$dir/home" FM_TEST_BASE_AFTER="$base" \
      FM_TEST_GH_FAIL="$check_fail" \
      FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_JQ="$REAL_JQ" PATH="$dir/fakebin:$BASE_PATH" \
      bash "$POLL" --baseline github https://github.com/o/r/pull/1 github.com o/r 1 main) || rc=$?
    case "$scenario" in
      retarget|missing) [ "$rc" = 4 ] || fail "$scenario destination baseline did not return status 4: $rc" ;;
      unknown) [ "$rc" = 3 ] || fail "unknown checks lost status 3: $rc" ;;
      matching) [ "$rc" = 0 ] || fail "matching destination baseline failed: $rc" ;;
    esac
    [ -z "$out" ] || fail "$scenario baseline emitted an unexpected claim: $out"
  done
  pass 'a later missing or retargeted baseline destination refuses registration while matching unknown checks still arm'
}

test_arming_baselines_an_already_degraded_change() {
  local dir state url url1 fail_env value
  dir=$(make_case degraded-baseline)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  url=https://gitlab.example/group/subgroup/project/-/merge_requests/7
  write_task_meta "$dir" task-a
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url" >/dev/null 2>&1 \
    || fail "arming a GitLab watch with a failed head pipeline failed"
  [ -f "$state/task-a.pr-poll-degraded" ] || fail "arming did not baseline the already failing pipeline"
  rm -f "$state/.last-check"
  FM_TEST_WATCH_STOP_WHEN="$state/.last-check" FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-1.out" 2> "$dir/watch-1.err" || true
  [ "$(grep -c 'degraded after ready' "$dir/watch-1.out")" -eq 0 ] \
    || fail "watcher woke for a pipeline that was already failing at the ready report"
  ack_watcher_cycle "$state" || fail "baseline cycle acknowledgement failed"
  rm -f "$state/.last-check"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_PIPELINE_ID=942 \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-2.out" 2> "$dir/watch-2.err" || true
  [ "$(grep -c 'degraded after ready: degraded pipeline=942' "$dir/watch-2.out")" -eq 1 ] \
    || fail "watcher did not wake for a pipeline that failed after the ready report"
  pass "arming baselines an already degraded change so only a later failure wakes"

  # The baseline is read before the poll is published and under the task's
  # control lock, so a watcher read can never fall between the two.
  dir=$(make_case degraded-baseline-order)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  write_task_meta "$dir" task-a
  FM_TEST_GLAB_ARMING_PROBE="$state" FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url" >/dev/null 2>&1 \
    || fail "arming a GitLab watch for the baseline order failed"
  # Destination preflights may read before locking; exactly one baseline read
  # must be last, under the control lock, and every read must precede publication.
  if [ "$(tail -1 "$dir/glab.log.probe")" = 'published=no locked=yes' ] \
    && [ "$(grep -c '^published=no locked=yes$' "$dir/glab.log.probe")" = 1 ] \
    && ! grep -vE '^published=no locked=(no|yes)$' "$dir/glab.log.probe" >/dev/null; then
    :
  else
    fail "the arming baseline was not read before publishing under the control lock: $(cat "$dir/glab.log.probe")"
  fi
  [ -f "$state/task-a.check.sh" ] || fail "arming did not publish the poll after its baseline"
  [ ! -e "$state/.control-task-a.lock" ] || fail "arming left the task's control lock held"
  fm_pr_poll_degraded_already_notified "$state" task-a gitlab gitlab.example group/subgroup/project 7 pipeline=941 \
    || fail "arming did not record the failing pipeline as its baseline"

  # Re-arming on a green change replaces the previous watch's marker.
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url" >/dev/null 2>&1 \
    || fail "re-arming a GitLab watch on a green change failed"
  [ ! -e "$state/task-a.pr-poll-degraded" ] || fail "re-arming on a green change kept the previous watch's marker"

  # A merge request already on its merge train at arming records that, so a
  # drop before the watcher's first poll still wakes once.
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url" >/dev/null 2>&1 \
    || fail "arming a GitLab watch on a merge train failed"
  fm_pr_poll_degraded_already_notified "$state" task-a gitlab gitlab.example group/subgroup/project 7 train=on \
    || fail "arming did not record a merge request already on its train"
  rm -f "$state/.last-check"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_PIPELINE_ID=943 FM_TEST_GLAB_TRAIN=car \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-failed.out" 2> "$dir/watch-failed.err" || true
  [ "$(grep -c 'degraded after ready: degraded pipeline=943' "$dir/watch-failed.out")" -eq 1 ] \
    || fail "watcher did not wake for a pipeline failure while on train"
  ack_watcher_cycle "$state" || fail "pipeline-failure wake acknowledgement failed"
  rm -f "$state/.last-check"
  FM_TEST_WATCH_STOP_WHEN="$state/.last-check" FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=car \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-recovered.out" 2> "$dir/watch-recovered.err" || true
  ack_watcher_cycle "$state" || fail "recovery poll cycle acknowledgement failed"
  rm -f "$state/.last-check"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=gone \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-1.out" 2> "$dir/watch-1.err" || true
  [ "$(grep -c 'degraded after ready: degraded train=dropped' "$dir/watch-1.out")" -eq 1 ] \
    || fail "watcher did not wake for a merge request dropped from the train it was on at arming"
  pass "arming records its baseline, including an on-train merge request, before publishing the poll"

  # A stalled baseline read fails registration and leaves no lock or poll.
  dir=$(make_case degraded-baseline-timeout)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  write_task_meta "$dir" task-a
  if FM_CHECK_TIMEOUT=1 FM_TEST_GLAB_SLEEP=3 FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
      run_check_entry "$dir" task-a "$url" >/dev/null 2>"$dir/timeout.err"; then
    fail "arming succeeded although its baseline read timed out"
  fi
  grep -q 'baseline read.*timed out' "$dir/timeout.err" || fail "arming did not name the timed-out baseline read"
  [ ! -e "$state/.control-task-a.lock" ] || fail "a timed-out baseline read left the control lock held"
  [ ! -e "$state/task-a.check.sh" ] || fail "a timed-out baseline read published a poll"
  pass "a stalled baseline read fails arming without a lock or poll"

  # A stalled re-arm to another PR leaves the task armed on the previous one.
  dir=$(make_case degraded-rearm-timeout)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  write_task_meta "$dir" task-a
  url1=https://gitlab.example/group/subgroup/project/-/merge_requests/1
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success run_check_entry "$dir" task-a "$url1" >/dev/null 2>&1 \
    || fail "arming the first GitLab watch failed"
  if FM_CHECK_TIMEOUT=1 FM_TEST_GLAB_SLEEP=3 FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success \
      run_check_entry "$dir" task-a "$url" >/dev/null 2>"$dir/rearm.err"; then
    fail "re-arming succeeded although its baseline read timed out"
  fi
  grep -q "^pr=$url1\$" "$state/task-a.meta" || fail "a failed re-arm replaced the task's PR metadata"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" \
    || fail "a failed re-arm left the previous poll no longer matching its metadata"
  [ ! -e "$state/.control-task-a.lock" ] || fail "a failed re-arm left the control lock held"
  pass "a stalled re-arm leaves the previous watch and metadata intact"

  # Destination proof is required even when a degradation baseline is unknown.
  dir=$(make_case degraded-baseline-unreadable)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  write_task_meta "$dir" task-a
  if FM_TEST_GLAB_FAIL=1 run_check_entry "$dir" task-a "$url" >/dev/null 2>"$dir/unreadable.err"; then
    fail "arming accepted an unreadable destination"
  fi
  [ ! -e "$state/task-a.check.sh" ] || fail "an unreadable destination published a poll"
  FM_TEST_GLAB_RAW='{"target_branch":"main","state":"opened","head_pipeline":false}' \
    run_check_entry "$dir" task-a "$url" >/dev/null 2>"$dir/unreadable.err" \
    || fail "arming failed although the unreadable baseline should be unknown"
  [ ! -e "$state/.control-task-a.lock" ] || fail "an unreadable baseline read left the control lock held"
  [ -e "$state/task-a.check.sh" ] || fail "an unreadable baseline read did not publish a poll"
  for fail_env in FM_TEST_GLAB_API_FAIL FM_TEST_GLAB_TRAIN; do
    rm -f "$state/task-a.check.sh" "$state/task-a.pr-poll-degraded"
    if [ "$fail_env" = FM_TEST_GLAB_TRAIN ]; then value=fail; else value=1; fi
    if (export "$fail_env=$value" FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success
      [ "$fail_env" = FM_TEST_GLAB_TRAIN ] || export FM_TEST_GLAB_TRAIN=car
      run_check_entry "$dir" task-a "$url" >/dev/null 2>"$dir/unreadable.err"); then
      fail "arming accepted an unknown merge-train baseline ($fail_env)"
    fi
    [ ! -f "$state/task-a.check.sh" ] || fail "an unknown train baseline published a poll ($fail_env)"
  done
  rm -f "$state/task-a.check.sh"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url" >/dev/null 2>&1 \
    || fail "arming an on-train merge request failed"
  [ -f "$state/task-a.pr-poll-train" ] || fail "arming did not persist the train baseline"
  if FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=fail \
    run_check_entry "$dir" task-a "$url" >/dev/null 2>&1; then
    fail "re-arming accepted an unreadable merge-train baseline"
  fi
  grep -q '^train=on$' "$state/task-a.pr-poll-train" \
    || fail "an unreadable train re-arm cleared the previous train baseline"
  rm -f "$state/task-a.check.sh"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success run_check_entry "$dir" task-a "$url1" >/dev/null 2>&1 \
    || fail "arming the first GitLab watch for the unreadable case failed"
  FM_TEST_GLAB_RAW='{"target_branch":"main","state":"opened","head_pipeline":false}' \
    run_check_entry "$dir" task-a "$url" >/dev/null 2>&1 \
    || fail "re-arming failed although an unreadable baseline should be unknown"
  grep -q "^pr=$url\$" "$state/task-a.meta" || fail "an unreadable re-arm did not publish the new PR metadata"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" \
    || fail "an unreadable re-arm left the new poll mismatched with its metadata"
  dir=$(make_case degraded-baseline-unreadable-gh)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  write_task_meta "$dir" task-a
  FM_TEST_GH_FAIL=1 run_check_entry "$dir" task-a https://github.com/o/r/pull/9 >/dev/null 2>"$dir/unreadable.err" \
    || fail "arming failed although an unreadable baseline should be unknown"
  [ -e "$state/task-a.check.sh" ] || fail "an unreadable GitHub baseline read did not publish a poll"
  pass "an unreadable baseline read permits arming with an unknown baseline"

  # The merge-time re-record requires destination proof but does not read a
  # degradation baseline, so unreadable pipeline data leaves its marker intact.
  dir=$(make_case degraded-baseline-merge-record)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  write_task_meta "$dir" task-a
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url" >/dev/null 2>&1 \
    || fail "arming a GitLab watch with a failed head pipeline failed before the merge-time re-record"
  "$REAL_CP" "$state/task-a.pr-poll-degraded" "$dir/marker.before"
  : > "$dir/glab.log"
  FM_PR_CHECK_MERGE=1 FM_TEST_GLAB_RAW='{"target_branch":"main","state":"opened","head_pipeline":false}' \
    run_check_entry "$dir" task-a "$url" >/dev/null 2>"$dir/merge-record.err" \
    || fail "the merge-time re-record failed on an unreadable forge: $(cat "$dir/merge-record.err")"
  [ "$(wc -l < "$dir/glab.log" | tr -d ' ')" = 1 ] \
    || fail "the merge-time re-record read beyond destination proof: $(cat "$dir/glab.log")"
  cmp -s "$dir/marker.before" "$state/task-a.pr-poll-degraded" \
    || fail "the merge-time re-record changed the watch's degraded marker"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "the merge-time re-record did not republish a valid poll"
  pass "the merge-time re-record skips the baseline read and keeps the watch's marker"
}

test_rearm_failure_after_partial_publish_restores_watch_identities() {
  local dir state url1 url2 artifact before rc
  dir=$(make_case rearm-partial-publish-rollback)
  state="$dir/home/state"
  url1=https://gitlab.example/group/subgroup/project/-/merge_requests/1
  url2=https://gitlab.example/group/subgroup/project/-/merge_requests/2
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  write_task_meta "$dir" task-a
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url1" >/dev/null 2> "$dir/initial.err" \
    || fail "could not publish initial watched MR: $(cat "$dir/initial.err")"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "initial watch was invalid"
  for artifact in task-a.meta task-a.pr-poll-degraded task-a.pr-poll-train task-a.check.sh task-a.pr-poll task-a.pr-poll-registration; do
    [ -e "$state/$artifact" ] || fail "initial watch omitted $artifact"
    printf '%s %s\n' "$artifact" "$(fm_pr_file_identity "$state/$artifact")" >> "$dir/identities.before"
  done
  cat > "$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
if [ "${!#}" = "$FM_TEST_FAIL_REG_DEST" ] && [ ! -e "$FM_TEST_FAIL_REG_ONCE" ]; then
  : > "$FM_TEST_FAIL_REG_ONCE"
  exit 1
fi
exec "$FM_TEST_REAL_MV" "$@"
SH
  chmod +x "$dir/fakebin/mv"
  set +e
  FM_TEST_FAIL_REG_DEST="$state/task-a.pr-poll-registration" \
    FM_TEST_FAIL_REG_ONCE="$dir/fail-once" FM_TEST_REAL_MV="$REAL_MV" \
    FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url2" > "$dir/rearm.out" 2> "$dir/rearm.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "re-arm succeeded despite the forced registration publication failure"
  [ -e "$dir/fail-once" ] || fail "publication failure was not forced after a file had been published"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" \
    || fail "the previous watch failed artifact validation after partial publication: $(cat "$dir/rearm.err")"
  for artifact in task-a.meta task-a.pr-poll-degraded task-a.pr-poll-train task-a.check.sh task-a.pr-poll task-a.pr-poll-registration; do
    before=$(awk -v a="$artifact" '$1 == a { print $2 }' "$dir/identities.before")
    [ "$(fm_pr_file_identity "$state/$artifact")" = "$before" ] \
      || fail "rollback changed the registered identity for $artifact"
    [ "$(fm_pr_file_link_count "$state/$artifact")" = 1 ] \
      || fail "rollback left a non-single-link artifact: $artifact"
  done
  pass "partial poll publication failure restores the prior watch and registered file identities"
}

test_term_during_pr_baseline_move_restores_registration() {
  local dir state url1 url2 artifact before pid i rc
  dir=$(make_case term-during-pr-baseline-move)
  state="$dir/home/state"
  url1=https://gitlab.example/group/subgroup/project/-/merge_requests/1
  url2=https://gitlab.example/group/subgroup/project/-/merge_requests/2
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  write_task_meta "$dir" task-a
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url1" >/dev/null 2>/dev/null \
    || fail "could not seed the original PR registration"
  for artifact in task-a.meta task-a.pr-poll-degraded task-a.pr-poll-train task-a.check.sh task-a.pr-poll task-a.pr-poll-registration; do
    before=$(fm_pr_file_identity "$state/$artifact")
    printf '%s %s\n' "$artifact" "$before" >> "$dir/identities.before"
  done
  cat > "$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
case "${!#}" in
  */.fm-pr-baseline.*/task-a.meta)
    "$FM_TEST_REAL_MV" "$@" || exit 1
    : > "$FM_TEST_BASELINE_MOVE_STARTED"
    while [ ! -e "$FM_TEST_BASELINE_MOVE_RELEASE" ]; do sleep 0.01; done
    exit 0
    ;;
esac
exec "$FM_TEST_REAL_MV" "$@"
SH
  chmod +x "$dir/fakebin/mv"
  FM_ROOT_OVERRIDE="$dir/root" FM_HOME="$dir/home" FM_CONFIG_OVERRIDE="$dir/home/config" \
    FM_TEST_GUARD_LOG="$dir/guard.log" FM_TEST_GH_LOG="$dir/gh.log" \
    FM_TEST_GH_AXI_LOG="$dir/gh-axi.log" FM_TEST_GLAB_LOG="$dir/glab.log" \
    FM_TEST_GERRIT_AXI_LOG="$dir/gerrit-axi.log" FM_TEST_JQ="$REAL_JQ" \
    FM_TEST_BASELINE_MOVE_STARTED="$dir/move-started" \
    FM_TEST_BASELINE_MOVE_RELEASE="$dir/move-release" FM_TEST_REAL_MV="$REAL_MV" \
    FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success \
    PATH="$dir/fakebin:$BASE_PATH" "$PR_CHECK" task-a "$url2" \
      > "$dir/rearm.out" 2> "$dir/rearm.err" &
  pid=$!
  i=0
  while [ "$i" -lt 300 ] && [ ! -e "$dir/move-started" ]; do sleep 0.01; i=$((i + 1)); done
  [ -e "$dir/move-started" ] || fail "re-arm did not enter baseline preservation"
  kill -TERM "$pid" || fail "could not interrupt re-arm during baseline preservation"
  : > "$dir/move-release"
  set +e
  wait "$pid"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "TERM-interrupted re-arm unexpectedly succeeded"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" \
    || fail "TERM cleanup did not restore a valid prior registration: $(cat "$dir/rearm.err")"
  for artifact in task-a.meta task-a.pr-poll-degraded task-a.pr-poll-train task-a.check.sh task-a.pr-poll task-a.pr-poll-registration; do
    before=$(awk -v a="$artifact" '$1 == a { print $2 }' "$dir/identities.before")
    [ "$(fm_pr_file_identity "$state/$artifact")" = "$before" ] \
      || fail "TERM cleanup changed the old registered identity for $artifact"
  done
  pass "TERM during PR registration restores the old poll and its registered identities"
}

test_atomic_interruption_leaves_no_partial_artifact() {
  local dir rc
  dir=$(make_case interrupted-write)
  write_task_meta "$dir"
  cat > "$dir/fakebin/cp" <<SH
#!/usr/bin/env bash
'$REAL_CP' "\$@" || exit 1
kill -TERM "\$PPID"
exit 0
SH
  chmod +x "$dir/fakebin/cp"

  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/1 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "interrupted publication unexpectedly succeeded"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "interrupted publication left a runnable check"
  [ ! -e "$dir/home/state/task-a.pr-poll" ] || fail "interrupted publication left a sidecar"
  [ ! -e "$dir/home/state/task-a.pr-poll-registration" ] \
    || fail "interrupted publication left a registration"
  ! find "$dir/home/state" -name '.fm-pr-poll-*' -print | grep . >/dev/null \
    || fail "interrupted publication left temporary files"
  assert_no_grep 'pr=' "$dir/home/state/task-a.meta" "interrupted preparation changed metadata"
  pass "interrupted atomic preparation cleans private temporaries and publishes nothing"
}

test_concurrent_watcher_sees_only_complete_publication() {
  local n dir direct_pid direct_rc watch_pid rc i id
  # Arming also registers the contributions observer, and the watcher runs one
  # cycle's checks in name order. This task sorts first, so the watcher reaches
  # the poll under test, and stops on it, before that unrelated observer.
  id=a-task
  n=1
  while [ "$n" -le 3 ]; do
    dir=$(make_case "concurrent-$n")
    write_task_meta "$dir" "$id"
    cat > "$dir/fakebin/cp" <<SH
#!/usr/bin/env bash
'$REAL_CP' "\$@" || exit 1
sleep 0.3
SH
    chmod +x "$dir/fakebin/cp"

    FM_TEST_GH_HEAD=0123456789abcdef0123456789abcdef01234567 \
      run_check_entry "$dir" "$id" https://github.com/o/r/pull/1 > "$dir/direct.out" 2> "$dir/direct.err" &
    direct_pid=$!
    i=0
    while [ "$i" -lt 100 ] && ! find "$dir/home/state" -name '.fm-pr-poll-check.*' -print | grep . >/dev/null; do
      sleep 0.01
      i=$((i + 1))
    done
    [ "$i" -lt 100 ] || fail "atomic publication did not reach staged check"

    # The watcher runs while publication is still in flight, and its hang
    # guard is not charged for the time it spends waiting on that publication.
    : > "$dir/direct-in-flight"
    FM_TEST_WATCH_BOUND_PAUSE="$dir/direct-in-flight" FM_TEST_GH_STATE=MERGED \
      run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err" &
    watch_pid=$!
    direct_rc=0
    wait "$direct_pid" || direct_rc=$?
    rm -f "$dir/direct-in-flight"
    rc=0
    wait "$watch_pid" || rc=$?
    [ "$direct_rc" -eq 0 ] || fail "concurrent direct arming failed"
    [ "$rc" -eq 0 ] || fail "concurrent watcher did not complete (rc=$rc): $(cat "$dir/watch.err")"
    grep -q '^check: .*: merged$' "$dir/watch.out" || fail "concurrent watcher never saw complete poll"
    [ ! -s "$dir/watch.err" ] || fail "concurrent watcher observed a partial artifact error"
    if [ -e "$dir/home/state/$id.check.sh" ]; then
      cmp -s "$POLL" "$dir/home/state/$id.check.sh" || fail "concurrent publication check bytes changed"
      [ "$(file_mode "$dir/home/state/$id.check.sh")" = 600 ] || fail "concurrent check mode was not private"
      [ "$(file_mode "$dir/home/state/$id.pr-poll")" = 600 ] || fail "concurrent sidecar mode was not private"
      [ "$(file_mode "$dir/home/state/$id.pr-poll-registration")" = 600 ] \
        || fail "concurrent registration mode was not private"
      fm_pr_poll_artifacts_valid "$dir/home/state" "$id" "$POLL" \
        || fail "concurrent publication did not leave canonical provenance"
    else
      assert_poll_absent "$dir/home/state" "$id"
    fi
    n=$((n + 1))
  done
  pass "concurrent watchers observe only complete private poll publications"
}

test_poll_publication_refuses_unsafe_destinations() {
  local artifact kind dir state destination
  for artifact in task-a.pr-poll task-a.pr-poll-registration task-a.check.sh; do
    for kind in regular dangling directory; do
      dir=$(make_case "poll-path-${artifact//./-}-$kind")
      state="$dir/home/state"
      fm_pr_poll_prepare "$state" task-a github https://github.com/o/r/pull/1 github.com o/r 1 "$POLL" \
        || fail "could not stage poll symlink refusal fixture"
      destination="$state/$artifact"
      make_private_symlink "$dir" "$destination" "$kind"
      if fm_pr_poll_publish_prepared; then
        fail "poll publication accepted a private destination symlink"
      fi
      fm_pr_poll_cleanup
      assert_private_symlink_unchanged "$destination"
      [ ! -e "$state/task-a.pr-poll" ] || [ "$artifact" = task-a.pr-poll ] \
        || fail "check destination refusal published the sidecar"
    done

    dir=$(make_case "poll-path-${artifact//./-}-direct-directory")
    state="$dir/home/state"
    fm_pr_poll_prepare "$state" task-a github https://github.com/o/r/pull/1 github.com o/r 1 "$POLL" \
      || fail "could not stage poll directory refusal fixture"
    destination="$state/$artifact"
    mkdir "$destination"
    if fm_pr_poll_publish_prepared; then
      fail "poll publication accepted a directory destination"
    fi
    fm_pr_poll_cleanup
    [ -d "$destination" ] || fail "poll publication replaced a directory destination"
    [ -z "$(find "$destination" -mindepth 1 -maxdepth 1 -print)" ] \
      || fail "poll publication wrote inside a directory destination"
  done
  pass "poll publication paths refuse symlinks and directories"
}

test_live_artifact_single_link_and_privacy_validation() {
  local artifact dir state alias rc
  for artifact in check.sh pr-poll pr-poll-registration; do
    dir=$(make_case "single-link-live-${artifact//./-}")
    state="$dir/home/state"
    write_task_meta "$dir"
    run_check_entry "$dir" task-a https://github.com/o/r/pull/10 >/dev/null 2>/dev/null \
      || fail "could not publish $artifact hard-link fixture"
    fm_pr_poll_artifacts_valid "$state" task-a "$POLL" \
      || fail "$artifact fixture was not initially authenticated"
    alias="$dir/$artifact.alias"
    ln "$state/task-a.$artifact" "$alias"
    if [ "$artifact" = pr-poll ]; then
      printf '%s\n%s\n%s\n%s\n' https://github.com/o/r/pull/11 o r 11 > "$alias"
    fi
    ! fm_pr_poll_artifacts_valid "$state" task-a "$POLL" \
      || fail "$artifact hard link remained authenticated"
    [ -e "$alias" ] || fail "$artifact hard-link refusal removed the external alias"
  done

  dir=$(make_case single-link-custom-check-registration)
  state="$dir/home/state"
  printf '#!/usr/bin/env bash\nprintf "custom-ready\\n"\n' > "$state/custom.check.sh"
  chmod 0700 "$state/custom.check.sh"
  alias="$dir/custom-check.alias"
  ln "$state/custom.check.sh" "$alias"
  set +e
  FM_HOME="$dir/home" "$REGISTER" custom > "$dir/register.out" 2> "$dir/register.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "custom check registration accepted a hard-linked source"
  [ ! -e "$state/custom.check-trust" ] || fail "rejected hard-linked custom check received a trust record"
  rm -f "$alias"
  FM_HOME="$dir/home" "$REGISTER" custom >/dev/null \
    || fail "could not register the custom check single-link fixture"
  ln "$state/custom.check.sh" "$alias"
  ! fm_custom_check_registered "$state" custom \
    || fail "registered custom check remained authenticated after source hard-linking"
  ! fm_custom_check_snapshot_prepare "$state" custom \
    || fail "watcher snapshot accepted a hard-linked custom check source"
  fm_custom_check_snapshot_cleanup
  rm -f "$alias"
  alias="$dir/custom-trust.alias"
  ln "$state/custom.check-trust" "$alias"
  ! fm_custom_check_registered "$state" custom \
    || fail "hard-linked custom check trust remained authenticated"
  ! fm_custom_check_snapshot_prepare "$state" custom \
    || fail "watcher snapshot accepted a hard-linked custom check trust record"
  fm_custom_check_snapshot_cleanup
  [ -e "$alias" ] || fail "custom-check hard-link refusal removed the external alias"

  dir=$(make_case private-custom-check-source)
  state="$dir/home/state"
  printf '#!/usr/bin/env bash\nprintf "custom-ready\\n"\n' > "$state/custom.check.sh"
  chmod 0755 "$state/custom.check.sh"
  set +e
  FM_HOME="$dir/home" "$REGISTER" custom > "$dir/register.out" 2> "$dir/register.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "custom check registration accepted a non-private source"
  [ ! -e "$state/custom.check-trust" ] || fail "non-private custom check received a trust record"
  chmod 0700 "$state/custom.check.sh"
  FM_HOME="$dir/home" "$REGISTER" custom >/dev/null \
    || fail "could not register private custom check fixture"
  chmod 0755 "$state/custom.check.sh"
  ! fm_custom_check_registered "$state" custom \
    || fail "registered custom check remained authenticated after becoming non-private"
  ! fm_custom_check_snapshot_prepare "$state" custom \
    || fail "watcher snapshot accepted a non-private custom check source"
  fm_custom_check_snapshot_cleanup
  pass "live poll and custom-check artifacts require private single-link files"
}

install_final_publication_fault() {
  local dir=$1
  cat > "$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
last=${!#}
"${FM_TEST_REAL_MV:?}" "$@" || exit $?
[ "$last" = "${FM_TEST_FINAL_PATH:?}" ] || exit 0
case "${FM_TEST_FINAL_ACTION:?}" in
  type)
    rm -f -- "$last"
    ln -s "${FM_TEST_FAULT_LINK_TARGET:?}" "$last"
    ;;
  mode) "${FM_TEST_REAL_CHMOD:?}" 0644 "$last" ;;
  content) printf 'faulted final bytes\n' > "$last" ;;
  device) : > "${FM_TEST_FAULT_GATE:?}" ;;
  *) exit 2 ;;
esac
SH
  cat > "$dir/fakebin/stat" <<'SH'
#!/usr/bin/env bash
last=${!#}
if [ "$last" = "${FM_TEST_FINAL_PATH:-}" ] && [ -e "${FM_TEST_FAULT_GATE:-/nonexistent}" ]; then
  case " $* " in
    *" %d "*) printf '%s\n' 999999; exit 0 ;;
  esac
fi
exec "${FM_TEST_REAL_STAT:?}" "$@"
SH
  chmod +x "$dir/fakebin/mv" "$dir/fakebin/stat"
}

assert_no_final_poll() {
  local state=$1
  [ ! -e "$state/task-a.check.sh" ] && [ ! -L "$state/task-a.check.sh" ] \
    || fail "failed publication left a runnable check name"
  [ ! -e "$state/task-a.pr-poll" ] && [ ! -L "$state/task-a.pr-poll" ] \
    || fail "failed publication left a sidecar name"
  [ ! -e "$state/task-a.pr-poll-registration" ] && [ ! -L "$state/task-a.pr-poll-registration" ] \
    || fail "failed publication left a registration name"
}

test_postrename_poll_validation_revokes_and_retries() {
  local artifact action dir state destination link_target gate
  for artifact in data registration check; do
    for action in type mode device content; do
      # The device fault is injected by a fake stat on PATH; on Darwin the
      # device helper now calls /usr/bin/stat directly, so the fake can never
      # fire there. Skip the device action on Darwin.
      if [ "$action" = device ] && [ "$(uname)" = Darwin ]; then
        continue
      fi
      dir=$(make_case "poll-final-$artifact-$action")
      state="$dir/home/state"
      write_poll_meta "$state" task-a https://github.com/o/r/pull/1
      fm_pr_poll_prepare "$state" task-a github https://github.com/o/r/pull/1 github.com o/r 1 "$POLL" \
        || fail "could not prepare prior poll"
      fm_pr_poll_publish_prepared || fail "could not publish prior poll"
      write_poll_meta "$state" task-a https://github.com/o/r/pull/2
      fm_pr_poll_prepare "$state" task-a github https://github.com/o/r/pull/2 github.com o/r 2 "$POLL" \
        || fail "could not stage replacement poll"
      case "$artifact" in
        data) destination="$state/task-a.pr-poll" ;;
        registration) destination="$state/task-a.pr-poll-registration" ;;
        check) destination="$state/task-a.check.sh" ;;
      esac
      link_target="$dir/external-sentinel"
      gate="$dir/device-fault"
      printf 'external sentinel\n' > "$link_target"
      chmod 0644 "$link_target"
      install_final_publication_fault "$dir"
      if FM_TEST_FINAL_PATH="$destination" FM_TEST_FINAL_ACTION="$action" \
        FM_TEST_FAULT_LINK_TARGET="$link_target" FM_TEST_FAULT_GATE="$gate" \
        FM_TEST_REAL_MV="$REAL_MV" FM_TEST_REAL_STAT="$REAL_STAT" FM_TEST_REAL_CHMOD="$REAL_CHMOD" \
        PATH="$dir/fakebin:$BASE_PATH" fm_pr_poll_publish_prepared; then
        fail "post-rename $artifact $action fault was reported as success"
      fi
      fm_pr_poll_cleanup
      assert_no_final_poll "$state"
      [ "$(cat "$link_target")" = 'external sentinel' ] || fail "poll type fault changed an external target"
      [ "$(file_mode "$link_target")" = 644 ] || fail "poll type fault changed an external target mode"

      fm_pr_poll_prepare "$state" task-a github https://github.com/o/r/pull/2 github.com o/r 2 "$POLL" \
        || fail "could not prepare poll retry"
      PATH="$BASE_PATH" fm_pr_poll_publish_prepared || fail "poll retry did not recover after final validation fault"
      fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "poll retry did not publish a valid pair"
    done
  done
  pass "post-rename poll validation faults revoke both names and allow a clean retry"
}

test_bootstrap_leaves_unauthenticated_checks() {
  local dir state
  dir=$(make_case bootstrap-no-legacy-rewrite)
  state="$dir/home/state"
  fm_write_meta "$state/task-a.meta" \
    'window=fm-task-a' \
    'pr=https://github.com/o/r/pull/11'
  printf 'legacy bytes\n' > "$state/task-a.check.sh"
  chmod 0700 "$state/task-a.check.sh"

  mkdir -p "$dir/home/config"
  printf '%s\n' manual > "$dir/home/config/backlog-backend"
  FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_BOOTSTRAP_NETWORK=skip \
    PATH="$dir/fakebin:$BASE_PATH" \
    "$ROOT/bin/fm-bootstrap.sh" > "$dir/bootstrap.out" 2> "$dir/bootstrap.err" \
    || fail "bootstrap failed after migration retirement"
  [ "$(cat "$state/task-a.check.sh")" = 'legacy bytes' ] \
    || fail "bootstrap rewrote an unauthenticated check after migration retirement"
  assert_no_grep 'PR_CHECK_MIGRATION' "$dir/bootstrap.out" \
    "bootstrap still emitted a retired migration diagnostic on stdout"
  assert_no_grep 'PR_CHECK_MIGRATION' "$dir/bootstrap.err" \
    "bootstrap still emitted a retired migration diagnostic on stderr"
  pass "bootstrap does not rewrite unauthenticated checks or emit retired migration diagnostics"
}

test_custom_snapshot_cleanup_on_signal() {
  local dir state child_pid_file pid child_pid i rc
  dir=$(make_case custom-snapshot-signal)
  state="$dir/home/state"
  child_pid_file="$dir/custom-child.pid"
  # shellcheck disable=SC2016  # The generated child expands $$ when it runs.
  printf '%s\n' '#!/usr/bin/env bash' 'trap "" TERM' \
    'printf "%s\n" "$$" > "$FM_TEST_CUSTOM_CHILD_PID"' 'while :; do sleep 1; done' \
    > "$state/custom.check.sh"
  chmod 0700 "$state/custom.check.sh"
  cat > "$dir/fakebin/timeout" <<'SH'
#!/usr/bin/env bash
shift
"$@" &
child=$!
trap 'kill -TERM "$child" 2>/dev/null; exit 124' TERM
wait "$child"
SH
  chmod 0700 "$dir/fakebin/timeout"
  FM_HOME="$dir/home" "$REGISTER" custom >/dev/null \
    || fail "could not register signal cleanup custom check"

  FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_POLL=0 FM_CHECK_INTERVAL=0 \
    FM_SIGNAL_GRACE=0 FM_TEST_CUSTOM_CHILD_PID="$child_pid_file" \
    PATH="$dir/fakebin:$BASE_PATH" "$WATCH" \
    > "$dir/watch.out" 2> "$dir/watch.err" &
  pid=$!
  i=0
  while [ "$i" -lt 100 ]; do
    [ -s "$child_pid_file" ] && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.02
    i=$((i + 1))
  done
  [ -s "$child_pid_file" ] || fail "watcher did not start the custom check child"
  find "$state" -maxdepth 1 -name '.fm-custom-check.*' -print | grep . >/dev/null \
    || fail "watcher did not create the custom check snapshot"
  child_pid=$(cat "$child_pid_file")
  kill -TERM "$pid" 2>/dev/null || fail "could not signal watcher during custom check"
  i=0
  while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 100 ]; do
    sleep 0.02
    i=$((i + 1))
  done
  if kill -0 "$pid" 2>/dev/null; then
    kill -KILL "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "signaled watcher did not exit promptly"
  fi
  rc=0
  wait "$pid" || rc=$?
  [ "$rc" -ne 0 ] || fail "signaled watcher exited successfully"
  ! kill -0 "$child_pid" 2>/dev/null || fail "signaled watcher left the custom check child running"
  ! find "$state" -maxdepth 1 -name '.fm-custom-check.*' -print | grep . >/dev/null \
    || fail "signaled watcher left a private custom check snapshot"
  ! find "$state" -maxdepth 1 -name '.fm-check-output.*' -print | grep . >/dev/null \
    || fail "signaled watcher left a private check output file"
  [ ! -e "$state/.watch.lock/pid" ] || fail "signaled watcher left its singleton lock"
  pass "watcher signals promptly stop custom checks and clean private state"
}

test_returned_custom_check_descendants_are_drained() {
  local backend dir state fakebin ready direct_done child_pid_file child_pid check rc force_fallback
  for backend in installed-timeout fallback-timeout; do
    dir=$(make_case "returned-custom-descendant-$backend")
    state="$dir/home/state"
    fakebin="$dir/fakebin"
    ready="$dir/descendant-ready"
    direct_done="$dir/direct-check-done"
    child_pid_file="$dir/descendant.pid"
    # The descendant ignores TERM and never exits on its own while this case's
    # directory exists, so its absence can only mean the watcher drained it.
    cat > "$state/custom.check.sh" <<'SH'
#!/usr/bin/env bash
perl -e '$SIG{TERM}="IGNORE"; open my $ready, ">", $ENV{FM_TEST_DESCENDANT_READY} or die $!; print {$ready} "ready\n"; close $ready; select undef, undef, undef, 0.2 while -d $ENV{FM_TEST_DESCENDANT_HOLD}' &
printf '%s\n' "$!" > "$FM_TEST_DESCENDANT_PID"
while [ ! -s "$FM_TEST_DESCENDANT_READY" ]; do sleep 0.01; done
: > "$FM_TEST_DIRECT_DONE"
SH
    # The watcher runs this check next in the same cycle, only after it has
    # finished with the returned one, so its wake both records whether the
    # descendant outlived that drain and stops the watcher.
    cat > "$state/z-drain-witness.check.sh" <<'SH'
#!/usr/bin/env bash
case "$(ps -o stat= -p "$(cat "$FM_TEST_DESCENDANT_PID")" 2>/dev/null)" in
  ''|Z*) printf 'descendant drained\n' ;;
  *) printf 'descendant alive\n' ;;
esac
SH
    for check in custom z-drain-witness; do
      chmod 0700 "$state/$check.check.sh"
      FM_HOME="$dir/home" "$REGISTER" "$check" >/dev/null \
        || fail "could not register $backend returned-descendant $check check"
    done
    if [ "$backend" = installed-timeout ]; then
      cat > "$fakebin/timeout" <<'SH'
#!/usr/bin/env bash
shift
exec "$@"
SH
      chmod 0700 "$fakebin/timeout"
      force_fallback=0
    else
      rm -f "$fakebin/timeout" "$fakebin/gtimeout"
      force_fallback=1
    fi

    rc=0
    FM_TEST_CHECK_TIMEOUT=10 FM_CHECK_FORCE_FALLBACK="$force_fallback" \
      FM_TEST_DESCENDANT_READY="$ready" FM_TEST_DESCENDANT_HOLD="$dir" \
      FM_TEST_DESCENDANT_PID="$child_pid_file" FM_TEST_DIRECT_DONE="$direct_done" \
      run_watcher_bounded "$dir/home" "$fakebin" > "$dir/watch.out" 2> "$dir/watch.err" || rc=$?
    child_pid=$(cat "$child_pid_file" 2>/dev/null || true)
    if [ -n "$child_pid" ] && process_is_live_non_zombie "$child_pid"; then
      kill -KILL "$child_pid" 2>/dev/null || true
      fail "$backend watcher left a returned check descendant alive"
    fi
    [ "$rc" -eq 0 ] \
      || fail "$backend watcher did not stop after the direct check returned (rc=$rc): $(cat "$dir/watch.err")"
    [ -s "$ready" ] && [ -n "$child_pid" ] && [ -e "$direct_done" ] \
      || fail "$backend watcher did not complete the direct custom check"
    grep -qxF "check: $state/z-drain-witness.check.sh: descendant drained" "$dir/watch.out" \
      || fail "$backend watcher moved past a returned check before draining its descendant: $(cat "$dir/watch.out")"
    ! find "$state" -maxdepth 1 -name '.fm-custom-check.*' -print | grep . >/dev/null \
      || fail "$backend watcher left a private custom check snapshot"
    ! find "$state" -maxdepth 1 -name '.fm-check-output.*' -print | grep . >/dev/null \
      || fail "$backend watcher left a private check output file"
    [ ! -e "$state/.watch.lock/pid" ] || fail "$backend watcher left its singleton lock"
  done
  pass "returned custom check descendants are drained on installed and fallback timeout paths"
}

test_timed_out_custom_check_surfaces_with_partial_output() {
  local backend dir state rc force_fallback
  for backend in installed-timeout fallback-timeout; do
    dir=$(make_case "timed-out-custom-check-$backend")
    state="$dir/home/state"
    cat > "$state/custom.check.sh" <<'SH'
#!/usr/bin/env bash
printf 'finding before the cut\n'
sleep 30
printf 'finding after the cut\n'
SH
    chmod 0700 "$state/custom.check.sh"
    FM_HOME="$dir/home" "$REGISTER" custom >/dev/null || fail "could not register $backend timed-out check"
    force_fallback=0
    [ "$backend" = installed-timeout ] || force_fallback=1

    rc=0
    FM_TEST_CHECK_TIMEOUT=1 FM_CHECK_FORCE_FALLBACK="$force_fallback" \
      run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err" || rc=$?
    [ "$rc" -eq 0 ] || fail "$backend watcher did not stop on the timed-out check (rc=$rc): $(cat "$dir/watch.err")"
    grep -qxF "check: $state/custom.check.sh: finding before the cut timed out after 1s" "$dir/watch.out" \
      || fail "$backend watcher dropped earlier output or the timeout from its one wake line: $(cat "$dir/watch.out")"
    ! grep -qF 'finding after the cut' "$dir/watch.out" || fail "$backend watcher let the check run past its timeout"
  done
  pass "a timed-out custom check surfaces its timeout and earlier output on installed and fallback timeout paths"
}

test_teardown_removes_poll_artifacts() {
  local dir fakebin artifact counterpart rc
  dir=$(make_case teardown-cleanup)
  fakebin="$dir/fakebin"
  fm_write_meta "$dir/home/state/task-a.meta" \
    'window=firstmate:fm-task-a' \
    'endpoint_task_id=task-a' \
    "worktree=$dir/missing-worktree" \
    "project=$dir/project" \
    'kind=ship' \
    'mode=local-only'
  printf 'check\n' > "$dir/home/state/task-a.check.sh"
  printf 'data\n' > "$dir/home/state/task-a.pr-poll"
  printf 'registration\n' > "$dir/home/state/task-a.pr-poll-registration"
  printf 'degraded\n' > "$dir/home/state/task-a.pr-poll-degraded"
  printf 'trust\n' > "$dir/home/state/task-a.check-trust"
  printf 'https://github.com/o/r/pull/9\n' > "$dir/home/state/task-a.pr-register-refused"
  printf 'https://github.com/o/r/pull/9\n' > "$dir/home/state/task-a.pr-register-timed-out"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fakebin/tmux"
  touch "$dir/home/state/.last-watcher-beat"

  FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" PATH="$fakebin:$BASE_PATH" \
    "$TEARDOWN" task-a --force > "$dir/teardown.out" 2> "$dir/teardown.err" \
    || fail "teardown cleanup fixture failed"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "teardown left the runnable check"
  [ ! -e "$dir/home/state/task-a.pr-poll" ] || fail "teardown left the sidecar"
  [ ! -e "$dir/home/state/task-a.pr-poll-registration" ] || fail "teardown left the PR poll registration"
  [ ! -e "$dir/home/state/task-a.pr-poll-degraded" ] || fail "teardown left the degraded dedupe marker"
  [ ! -e "$dir/home/state/task-a.check-trust" ] || fail "teardown left the custom check registration"
  [ ! -e "$dir/home/state/task-a.pr-register-refused" ] || fail "teardown left the PR registration refusal marker"
  [ ! -e "$dir/home/state/task-a.pr-register-timed-out" ] || fail "teardown left the PR registration timeout marker"

  dir=$(make_case teardown-retirement-receipt)
  fakebin="$dir/fakebin"
  fm_write_meta "$dir/home/state/task-a.meta" \
    'window=firstmate:fm-task-a' \
    'endpoint_task_id=task-a' \
    "worktree=$dir/missing-worktree" \
    "project=$dir/project" \
    'kind=ship' \
    'mode=local-only' \
    'pr=https://github.com/o/r/pull/18'
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/18
  fm_pr_poll_snapshot_capture "$dir/home/state" task-a "$POLL" \
    || fail "could not snapshot teardown receipt fixture"
  fm_pr_poll_retirement_publish "$dir/home/state" task-a "$POLL" merged \
    || fail "could not publish teardown receipt fixture"
  rm -f "$dir/home/state/task-a.check.sh"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fakebin/tmux"
  touch "$dir/home/state/.last-watcher-beat"
  FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" PATH="$fakebin:$BASE_PATH" \
    "$TEARDOWN" task-a --force > "$dir/teardown.out" 2> "$dir/teardown.err" \
    || fail "teardown could not finish a valid crash-left retirement receipt"
  assert_poll_absent "$dir/home/state" task-a
  [ ! -e "$dir/home/state/task-a.meta" ] || fail "receipt-aware teardown left task metadata"

  for artifact in check.sh pr-poll pr-poll-degraded pr-poll-train; do
    dir=$(make_case "teardown-final-directory-${artifact//./-}")
    fakebin="$dir/fakebin"
    fm_write_meta "$dir/home/state/task-a.meta" \
      'window=firstmate:fm-task-a' \
      'endpoint_task_id=task-a' \
      "worktree=$dir/missing-worktree" \
      "project=$dir/project" \
      'kind=ship' \
      'mode=local-only'
    if [ "$artifact" = check.sh ]; then
      counterpart=pr-poll
    else
      counterpart=check.sh
    fi
    mkdir "$dir/home/state/task-a.$artifact"
    printf 'directory sentinel\n' > "$dir/home/state/task-a.$artifact/sentinel"
    printf 'counterpart sentinel\n' > "$dir/home/state/task-a.$counterpart"
    cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_TMUX_LOG:?}"
exit 0
SH
    chmod +x "$fakebin/tmux"
    touch "$dir/home/state/.last-watcher-beat"
    set +e
    FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_FAKE_TMUX_LOG="$dir/tmux.log" \
      PATH="$fakebin:$BASE_PATH" "$TEARDOWN" task-a --force \
      > "$dir/teardown.out" 2> "$dir/teardown.err"
    rc=$?
    set -e
    [ "$rc" -ne 0 ] || fail "teardown accepted a directory-shaped $artifact"
    [ -e "$dir/home/state/task-a.meta" ] || fail "teardown removed metadata before $artifact refusal"
    [ "$(cat "$dir/home/state/task-a.$artifact/sentinel")" = 'directory sentinel' ] \
      || fail "teardown changed the directory-shaped $artifact"
    [ "$(cat "$dir/home/state/task-a.$counterpart")" = 'counterpart sentinel' ] \
      || fail "teardown removed the counterpart before $artifact refusal"
    grep -F 'kill-window' "$dir/tmux.log" >/dev/null 2>&1 \
      && fail "teardown killed the endpoint before $artifact refusal"
  done

  for artifact in pr-poll-degraded pr-poll-train; do
    dir=$(make_case "teardown-symlink-marker-$artifact")
    fm_write_meta "$dir/home/state/task-a.meta" \
      'window=firstmate:fm-task-a' 'endpoint_task_id=task-a' \
      "worktree=$dir/missing-worktree" "project=$dir/project" 'kind=ship' 'mode=local-only'
    printf 'marker target\n' > "$dir/target"
    ln -s "$dir/target" "$dir/home/state/task-a.$artifact"
    cat > "$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_TMUX_LOG:?}"
SH
    chmod +x "$dir/fakebin/tmux"
    set +e
    FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_FAKE_TMUX_LOG="$dir/tmux.log" \
      PATH="$dir/fakebin:$BASE_PATH" "$TEARDOWN" task-a --force \
      > "$dir/teardown.out" 2> "$dir/teardown.err"
    rc=$?
    set -e
    [ "$rc" -ne 0 ] || fail "teardown accepted a symlink-shaped $artifact"
    [ -e "$dir/home/state/task-a.meta" ] || fail "teardown removed metadata before $artifact refusal"
    ! grep -F 'kill-window' "$dir/tmux.log" >/dev/null 2>&1 \
      || fail "teardown killed the endpoint before $artifact refusal"
  done

  pass "teardown refuses unsafe degraded and train markers before lifecycle cleanup"
}

# The Gerrit watch must follow a change exactly as the GitHub watch follows a
# pull request, on any server, and must never turn an unreadable or merely
# submittable change into a merge. Its evidence against a real change is in
# docs/gerrit-change-watch.md; this exercises the same paths hermetically.
test_gerrit_merge_watch() {
  local dir state out rc url value notool entry bindir name tool
  dir=$(make_case gerrit-merge-watch)
  state="$dir/home/state"
  url=https://gerrit.example/c/group/apps/console/+/4201
  # The Gerrit branch reads its status with the real jq, and BASE_PATH is
  # deliberately restricted, so this exposes jq explicitly rather than depending
  # on the host keeping it in one of those four directories.
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"

  write_poll_meta "$state" task-a "$url"
  fm_pr_poll_prepare "$state" task-a gerrit "$url" gerrit.example group/apps/console 4201 "$POLL" \
    || fail "could not prepare a Gerrit poll"
  fm_pr_poll_publish_prepared || fail "could not publish a Gerrit poll"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" \
    || fail "published Gerrit poll provenance or metadata binding was invalid"
  [ "$(cat "$state/task-a.pr-poll")" = "gerrit
$url
gerrit.example
group/apps/console
4201" ] || fail "published Gerrit sidecar bytes were not exact"

  # Only an exact MERGED status wakes firstmate. Every other reading, including
  # an abandoned change, a lowercase spelling, and a changed format, stays
  # silent rather than reporting a merge.
  for value in NEW ABANDONED merged Merged MERGED_LATER '' not-a-status; do
    out=$(FM_TEST_GERRIT_STATUS="$value" run_poll "$dir")
    [ -z "$out" ] || fail "Gerrit poll emitted for status '$value'"
  done

  # Readiness is not merge. A change that is fully submittable - nothing in its
  # blocked_on list, submit OK, submittable true - is exactly what an approved
  # but unsubmitted change looks like, and a merged change reports the same
  # three fields. Only the status separates them, so only the status is read.
  out=$(FM_TEST_GERRIT_STATUS=NEW FM_TEST_GERRIT_SUBMIT=OK \
    FM_TEST_GERRIT_SUBMITTABLE=true FM_TEST_GERRIT_BLOCKED_ON='' run_poll "$dir")
  [ -z "$out" ] || fail "Gerrit poll read a submittable open change as merged"

  out=$(FM_TEST_GERRIT_STATUS=MERGED FM_TEST_GERRIT_SUBMIT=OK \
    FM_TEST_GERRIT_SUBMITTABLE=true FM_TEST_GERRIT_BLOCKED_ON='' run_poll "$dir")
  [ "$out" = merged ] || fail "Gerrit poll did not emit exactly one merged line"
  for value in other ''; do
    out=$(FM_TEST_BASE="$value" FM_TEST_GERRIT_STATUS=MERGED run_poll "$dir")
    assert_destination_poll_refusal "$out" "$value" Gerrit
    write_task_meta "$dir" task-destination
    FM_TEST_BASE="$value" run_check_entry "$dir" task-destination "$url" >/dev/null 2>&1 \
      && fail 'Gerrit wrong or missing destination armed'
  done

  out=$(FM_TEST_GERRIT_FAIL=1 FM_TEST_GERRIT_STATUS=MERGED run_poll "$dir")
  [ -z "$out" ] || fail "Gerrit poll emitted after a gerrit-axi failure"
  out=$(FM_TEST_GERRIT_RAW='not json at all' run_poll "$dir")
  [ -z "$out" ] || fail "Gerrit poll emitted for unparseable output"
  out=$(FM_TEST_GERRIT_RAW='{"ok":false,"error":"unauthenticated"}' run_poll "$dir")
  [ -z "$out" ] || fail "Gerrit poll emitted for a typed error record"
  out=$(FM_TEST_GERRIT_RAW='{"ok":true,"changes":[]}' run_poll "$dir")
  [ -z "$out" ] || fail "Gerrit poll emitted for a record naming no change"

  # A record for some other change can never wake this task's poll, however the
  # server came to return it. The change number is what names the change, and
  # --host is what pins the server.
  out=$(FM_TEST_GERRIT_STATUS=MERGED FM_TEST_GERRIT_CHANGE=4202 run_poll "$dir")
  [ -z "$out" ] || fail "Gerrit poll emitted for another change's record"
  out=$(FM_TEST_GERRIT_RAW='{"ok":true,"op":"show","changes":[{"change":4202,"status":"MERGED","url":null}]}' \
    run_poll "$dir")
  [ -z "$out" ] || fail "Gerrit poll emitted for another change's url-less record"

  # Gerrit composes a change's url field from gerrit.canonicalWebUrl and omits
  # it when that setting is unset, so a merge must still be reported when the
  # server returns the field null or does not return it at all. Comparing it
  # against the stored URL is what would leave such a watch silent forever.
  out=$(FM_TEST_GERRIT_RAW='{"ok":true,"op":"show","changes":[{"change":4201,"branch":"main","status":"MERGED","url":null}]}' \
    run_poll "$dir")
  [ "$out" = merged ] || fail "Gerrit poll stayed silent for a merged change with a null url"
  out=$(FM_TEST_GERRIT_RAW='{"ok":true,"op":"show","changes":[{"change":4201,"branch":"main","status":"MERGED"}]}' \
    run_poll "$dir")
  [ "$out" = merged ] || fail "Gerrit poll stayed silent for a merged change with no url field"
  out=$(FM_TEST_GERRIT_STATUS=MERGED \
    FM_TEST_GERRIT_URL=https://alias.example/c/group/apps/console/+/4201 run_poll "$dir")
  [ "$out" = merged ] || fail "Gerrit poll stayed silent for a merged change behind an alias host"

  # A free-text subject carrying the merged spelling and the field separators
  # cannot forge a status, because the status is read from the structured
  # record rather than off a rendered line.
  out=$(FM_TEST_GERRIT_STATUS=NEW \
    FM_TEST_GERRIT_SUBJECT='"status: MERGED,MERGED,merged"' run_poll "$dir")
  [ -z "$out" ] || fail "Gerrit poll read a merged spelling out of a change subject"

  # gerrit-axi resolves its server from the current directory's origin remote
  # first, and the watcher runs in no repository, so the host must be passed
  # explicitly or the tool answers as though the change did not exist.
  grep -qF -- "show 4201 --host gerrit.example --json" "$dir/gerrit-axi.log" \
    || fail "Gerrit poll did not address gerrit-axi by change number and explicit host"
  ! grep -qF -- "$url" "$dir/gerrit-axi.log" \
    || fail "Gerrit poll passed a change URL to gerrit-axi"

  # An absent CLI must produce no wake rather than a false merge, for either
  # tool the Gerrit branch needs. The whole search path is mirrored without it,
  # because a real one anywhere on PATH would make this prove nothing.
  for tool in gerrit-axi jq; do
    notool="$dir/no-$tool"
    rm -rf "$notool"
    mkdir -p "$notool"
    while IFS= read -r bindir; do
      [ -d "$bindir" ] || continue
      for entry in "$bindir"/*; do
        [ -e "$entry" ] || continue
        name=$(basename "$entry")
        [ "$name" = "$tool" ] && continue
        [ -e "$notool/$name" ] || ln -s "$entry" "$notool/$name" 2>/dev/null
      done
    done <<EOF
$dir/fakebin
$(printf '%s\n' "$BASE_PATH" | tr ':' '\n')
EOF
    ! PATH="$notool" command -v "$tool" >/dev/null 2>&1 \
      || fail "the $tool-free search path still resolved $tool"
    out=$(FM_TEST_GERRIT_STATUS=MERGED FM_TEST_GERRIT_AXI_LOG="$dir/gerrit-axi.log" \
      PATH="$notool" bash "$state/task-a.check.sh")
    [ -z "$out" ] || fail "Gerrit poll emitted with $tool absent from PATH"

    # Arming is where a missing CLI can still be reported, so it refuses there.
    write_task_meta "$dir" "task-no-$tool"
    set +e
    out=$(FM_ROOT_OVERRIDE="$dir/root" FM_HOME="$dir/home" \
      FM_TEST_GUARD_LOG="$dir/guard.log" PATH="$notool" \
      "$PR_CHECK" "task-no-$tool" "$url" 2>&1)
    rc=$?
    set -e
    [ "$rc" -ne 0 ] || fail "arming a Gerrit watch succeeded with $tool absent"
    case "$out" in
      *"requires $tool on PATH"*) ;;
      *) fail "arming a Gerrit watch with $tool absent did not report the missing CLI" ;;
    esac
    [ ! -e "$state/task-no-$tool.check.sh" ] || fail "refused Gerrit arming left a poll armed"
  done

  # A doctored sidecar cannot redirect the poll: the stored parts must rebuild
  # the stored URL exactly.
  printf '%s\n%s\n%s\n%s\n%s\n' gerrit "$url" elsewhere.example group/apps/console 4201 \
    > "$state/task-a.pr-poll"
  out=$(FM_TEST_GERRIT_STATUS=MERGED run_poll "$dir")
  [ -z "$out" ] || fail "Gerrit poll emitted for a sidecar whose host was swapped"
  printf '%s\n%s\n%s\n%s\n%s\n' gerrit "$url" gerrit.example group/apps/other 4201 \
    > "$state/task-a.pr-poll"
  out=$(FM_TEST_GERRIT_STATUS=MERGED run_poll "$dir")
  [ -z "$out" ] || fail "Gerrit poll emitted for a sidecar whose project was swapped"
  printf '%s\n%s\n%s\n%s\n%s\n' gerrit "$url" gerrit.example group/apps/console 4202 \
    > "$state/task-a.pr-poll"
  out=$(FM_TEST_GERRIT_STATUS=MERGED run_poll "$dir")
  [ -z "$out" ] || fail "Gerrit poll emitted for a sidecar whose change number was swapped"

  pass "the Gerrit watch wakes only on an explicit merged status and never on submittability"
}

# Arming a Gerrit watch records the canonical change identity and no pr_head.
# A Gerrit revision names one patch set, and bin/fm-review-diff.sh has no Gerrit
# path to resolve a current head with, so a recorded revision would quietly
# become the reviewed content after the next amend.
test_gerrit_arming_records_no_patch_set_revision() {
  local dir state rc out
  dir=$(make_case gerrit-arming)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"

  write_task_meta "$dir" task-rev
  FM_TEST_GERRIT_REVISION=$(git -C "$dir/wt" rev-parse HEAD) run_check_entry "$dir" task-rev \
    https://gerrit.example/c/group/apps/console/+/4201 >/dev/null \
    || fail "arming a Gerrit watch failed"
  grep -qxF 'pr=https://gerrit.example/c/group/apps/console/+/4201' "$state/task-rev.meta" \
    || fail "arming did not record the canonical Gerrit change URL"
  grep -q '^pr_head=' "$state/task-rev.meta" \
    && fail "arming recorded a Gerrit patch set revision as pr_head"
  [ -e "$state/task-rev.check.sh" ] || fail "arming a Gerrit watch left no poll armed"

  # Submitting a Gerrit change is refused outright, before anything is read or
  # recorded, rather than left as a silently absent provider branch.
  set +e
  out=$(run_merge_entry "$dir" task-rev \
    https://gerrit.example/c/group/apps/console/+/4201 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "the merge path accepted a Gerrit change"
  case "$out" in
    *"does not submit a Gerrit change"*) ;;
    *) fail "the Gerrit merge refusal did not say firstmate does not submit" ;;
  esac
  [ ! -e "$state/task-rev.merge-authority" ] || fail "a refused Gerrit merge recorded merge authority"

  pass "Gerrit arming records no patch set revision and the merge path refuses to submit"
}

# A push to refs/for/ leaves no ref a fetch can see, so a remote-tracking ref
# that holds the worker's HEAD - the no-mistakes gate branch after a pipeline
# run - says nothing about what was published. Arming accepts the named head
# only when a live read shows the change's current patch set carrying that
# HEAD's tree - the squash is a new commit on the server's base, so the tree and
# not the commit names what was published - and refuses otherwise, before
# anything is recorded or armed. Once arming has recorded the change as pr=, a
# later done naming it retains that head/tree proof while rechecking the live
# destination, so a reviewer's rebase or new patch set does not revoke it.
test_gerrit_ready_gate_reads_the_published_tree() {
  local dir state base published other out rc
  dir=$(make_case gerrit-ready-gate)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  base=$(git -C "$dir/wt" rev-parse HEAD)
  printf 'one\n' > "$dir/wt/a"
  git -C "$dir/wt" add a
  git -C "$dir/wt" commit -q -m first
  printf 'two\n' > "$dir/wt/b"
  git -C "$dir/wt" add b
  git -C "$dir/wt" commit -q -m second
  git -C "$dir/wt" update-ref refs/remotes/no-mistakes/fm/task "$(git -C "$dir/wt" rev-parse HEAD)"
  published=$(git -C "$dir/wt" commit-tree "$(git -C "$dir/wt" rev-parse 'HEAD^{tree}')" -p "$base" -m squashed)
  other=$(git -C "$dir/wt" rev-parse HEAD~1)
  [ "$(git -C "$dir/wt" rev-parse "$published^{tree}")" != "$(git -C "$dir/wt" rev-parse "$other^{tree}")" ] \
    || fail "the fixture's two revisions carry the same tree"

  write_task_meta "$dir" task-mismatch
  set +e
  out=$(FM_TEST_GERRIT_REVISION=$other run_check_entry "$dir" task-mismatch \
    https://gerrit.example/c/group/apps/console/+/4201 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "arming accepted a change whose patch set is not this copy's HEAD tree"
  case "$out" in
    *"not the published content"*) ;;
    *) fail "the refusal did not say the change does not carry the named head: $out" ;;
  esac
  grep -q '^pr=' "$state/task-mismatch.meta" && fail "a refused Gerrit arming recorded pr="
  [ ! -e "$state/task-mismatch.check.sh" ] || fail "a refused Gerrit arming armed a poll"

  write_task_meta "$dir" task-unknown
  set +e
  FM_TEST_GERRIT_REVISION=0123456789abcdef0123456789abcdef01234567 run_check_entry "$dir" task-unknown \
    https://gerrit.example/c/group/apps/console/+/4201 >/dev/null 2>&1
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "arming accepted a patch set this copy has never held"

  write_task_meta "$dir" task-unread
  set +e
  FM_TEST_GERRIT_FAIL=1 run_check_entry "$dir" task-unread \
    https://gerrit.example/c/group/apps/console/+/4201 >/dev/null 2>&1
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "arming accepted a change it could not read"

  : > "$dir/gerrit-axi.log"
  write_task_meta "$dir" task-published
  FM_TEST_GERRIT_REVISION=$published run_check_entry "$dir" task-published \
    https://gerrit.example/c/group/apps/console/+/4201 >/dev/null \
    || fail "arming refused a change whose current patch set carries this copy's HEAD tree"
  grep -qF -- "show 4201 --host gerrit.example --json" "$dir/gerrit-axi.log" \
    || fail "the gate did not read the change from its own server"
  [ -e "$state/task-published.check.sh" ] || fail "an accepted Gerrit arming left no poll armed"
  grep -q '^pr_head=' "$state/task-published.meta" \
    && fail "the gate's live revision was recorded as pr_head"

  git -C "$dir/wt" update-ref -d refs/remotes/no-mistakes/fm/task
  : > "$dir/gerrit-axi.log"
  set +e
  out=$(FM_TEST_GERRIT_REVISION=0123456789abcdef0123456789abcdef01234567 \
    FM_TEST_GERRIT_AXI_LOG="$dir/gerrit-axi.log" PATH="$dir/fakebin:$BASE_PATH" \
    bash -c '. "$1/bin/fm-timeout-lib.sh"; . "$1/bin/fm-dod-lib.sh"
      fm_dod_accept_ship_done ship no-mistakes "$2" "$3" "$4" "$5" task-published "$6"' \
    _ "$ROOT" "$dir/wt" "$dir/project" \
    "done: PR https://gerrit.example/c/group/apps/console/+/4201 published for review" \
    "$state" "$state/task-published.meta" 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "a server-side rebase after arming revoked the recorded change's done: $out"
  assert_grep 'show 4201 --host gerrit.example --json' "$dir/gerrit-axi.log" \
    'a done naming the recorded change did not recheck its destination'
  [ "$(wc -l < "$dir/gerrit-axi.log")" -eq 1 ] \
    || fail "a done naming the recorded change reread more than its destination"
  pass "Gerrit arming accepts a published HEAD only by the change's current patch set tree"
}

# On a Gerrit project the pipeline's push is skipped, so a fix round's commits
# stay in its local gate until the worker recovers custody. A worker that
# publishes before recovering has an unfixed HEAD and an unfixed patch set that
# agree, so the published-tree check alone accepts it. A no-mistakes ready
# report on a Gerrit change must therefore also show the copy holds the run's
# result: refused while the run still holds the branch, when HEAD's tree is not
# the pipeline head's, or when the run cannot be read; accepted once recovered,
# even after the publish's Change-Id stamp rewrote the branch's messages.
test_gerrit_nm_ready_gate_requires_recovered_custody() {
  local dir state base unfixed fixed stamped squash elsewhere out rc url line
  dir=$(make_case gerrit-custody-gate)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  url=https://gerrit.example/c/group/apps/console/+/4201
  line="done: PR $url published for review"
  base=$(git -C "$dir/wt" rev-parse HEAD)
  printf 'flawed\n' > "$dir/wt/doc"
  git -C "$dir/wt" add doc
  git -C "$dir/wt" commit -q -m "Document the value"
  unfixed=$(git -C "$dir/wt" rev-parse HEAD)
  # The pipeline's fix commit exists only in its gate: build it in another repo,
  # so this copy does not hold its object, exactly as before recovery.
  elsewhere="$dir/gate-only"
  git clone -q "$dir/wt" "$elsewhere"
  printf 'fixed\n' > "$elsewhere/doc"
  git -C "$elsewhere" commit -q -am "no-mistakes(review): Correct the documented value"
  fixed=$(git -C "$elsewhere" rev-parse HEAD)
  git -C "$dir/wt" cat-file -e "$fixed" 2>/dev/null && fail "the fixture copy already holds the pipeline's fix"

  # Case A from the live test: the server holds the unfixed patch set, which
  # matches the unrecovered HEAD, and the run reports custody unreturned.
  write_task_meta "$dir" task-unrecovered
  set +e
  out=$(FM_TEST_GERRIT_REVISION=$unfixed FM_TEST_NM_PIPELINE_HEAD=$fixed \
    FM_TEST_NM_NEXT_ACTION=recover_custody run_check_entry "$dir" task-unrecovered "$url" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "arming accepted a publish of the head before the pipeline's fixes were recovered"
  case "$out" in
    *"still holds this copy's branch"*) ;;
    *) fail "the refusal did not say the run still holds the branch: $out" ;;
  esac
  grep -q '^pr=' "$state/task-unrecovered.meta" && fail "a refused unrecovered publish recorded pr="
  [ ! -e "$state/task-unrecovered.check.sh" ] || fail "a refused unrecovered publish armed a poll"

  # The same state with no next action reported still refuses on the trees.
  set +e
  out=$(FM_TEST_GERRIT_REVISION=$unfixed FM_TEST_NM_PIPELINE_HEAD=$fixed run_check_entry "$dir" task-unrecovered "$url" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "arming accepted a copy whose HEAD is not the run's result"
  case "$out" in
    *"does not carry the no-mistakes run's result"*) ;;
    *) fail "the refusal did not say the copy lacks the run's result: $out" ;;
  esac

  set +e
  FM_TEST_GERRIT_REVISION=$unfixed FM_TEST_NM_NEXT_ACTION=continue_active_run \
    run_check_entry "$dir" task-unrecovered "$url" >/dev/null 2>&1
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "arming accepted a publish while the run is still active"

  set +e
  out=$(FM_TEST_GERRIT_REVISION=$unfixed FM_TEST_NM_FAIL=1 run_check_entry "$dir" task-unrecovered "$url" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "arming accepted a publish whose no-mistakes run could not be read"
  case "$out" in
    *"could not be read"*) ;;
    *) fail "the refusal did not say the run could not be read: $out" ;;
  esac

  # A failed run whose own head was published has nothing to recover, so the
  # trees agree; its outcome alone refuses it, as does a missing outcome.
  set +e
  out=$(FM_TEST_GERRIT_REVISION=$unfixed FM_TEST_NM_OUTCOME=failed run_check_entry "$dir" task-unrecovered "$url" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "arming accepted a publish of a failed no-mistakes run"
  case "$out" in
    *"has outcome failed, not a pass"*) ;;
    *) fail "the refusal did not name the run's failed outcome: $out" ;;
  esac
  grep -q '^pr=' "$state/task-unrecovered.meta" && fail "a refused failed-run publish recorded pr="
  set +e
  FM_TEST_GERRIT_REVISION=$unfixed FM_TEST_NM_OUTCOME='' run_check_entry "$dir" task-unrecovered "$url" >/dev/null 2>&1
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "arming accepted a publish of a run with no outcome"

  # A published-for-review done whose URL is not a canonical Gerrit change is
  # refused, even though a gate push left HEAD on a remote-tracking ref.
  git -C "$dir/wt" update-ref refs/remotes/no-mistakes/fm/task "$unfixed"
  set +e
  out=$(FM_TEST_GERRIT_REVISION=$unfixed PATH="$dir/fakebin:$BASE_PATH" \
    bash -c '. "$1/bin/fm-timeout-lib.sh"; . "$1/bin/fm-dod-lib.sh"
      fm_dod_accept_ship_done ship no-mistakes "$2" "$3" "$4"' \
    _ "$ROOT" "$dir/wt" "$dir/project" \
    "done: PR https://gerrit.example/r/c/group/apps/console/+/4201/1 published for review" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "the done gate accepted a published-for-review report naming no Gerrit change"
  case "$out" in
    *"canonical https://<host>/c/<project>/+/<number> form"*) ;;
    *) fail "the refusal did not name the canonical Gerrit change form: $out" ;;
  esac
  git -C "$dir/wt" update-ref -d refs/remotes/no-mistakes/fm/task

  # Recovery fast-forwards the copy to the fix; the publish then stamps a
  # Change-Id, rewriting the message but not the tree, and pushes one squash.
  git -C "$dir/wt" fetch -q "$elsewhere" "$fixed"
  git -C "$dir/wt" merge -q --ff-only "$fixed"
  stamped=$(git -C "$dir/wt" commit-tree "$(git -C "$dir/wt" rev-parse 'HEAD^{tree}')" -p "$unfixed" \
    -m "no-mistakes(review): Correct the documented value" -m "Change-Id: I0123456789abcdef0123456789abcdef01234567")
  git -C "$dir/wt" reset -q --hard "$stamped"
  squash=$(git -C "$dir/wt" commit-tree "$(git -C "$dir/wt" rev-parse 'HEAD^{tree}')" -p "$base" -m squashed)
  [ "$stamped" != "$fixed" ] || fail "the fixture's stamped head did not diverge from the pipeline head"

  # The done gate itself, as crew-state and the secondmate ledger call it.
  set +e
  out=$(FM_TEST_GERRIT_REVISION=$squash FM_TEST_NM_PIPELINE_HEAD=$fixed \
    FM_TEST_GERRIT_AXI_LOG="$dir/gerrit-axi.log" PATH="$dir/fakebin:$BASE_PATH" \
    bash -c '. "$1/bin/fm-timeout-lib.sh"; . "$1/bin/fm-dod-lib.sh"
      fm_dod_accept_ship_done ship no-mistakes "$2" "$3" "$4" "$5" task-unrecovered "$6"' \
    _ "$ROOT" "$dir/wt" "$dir/project" "$line" "$state" "$state/task-unrecovered.meta" 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "the done gate refused a recovered, published copy: $out"

  write_task_meta "$dir" task-recovered
  FM_TEST_GERRIT_REVISION=$squash FM_TEST_NM_PIPELINE_HEAD=$fixed run_check_entry "$dir" task-recovered "$url" >/dev/null \
    || fail "arming refused a recovered copy whose squash carries the pipeline's result"
  grep -qxF "pr=$url" "$state/task-recovered.meta" || fail "the recovered publish was not recorded"

  # A direct-PR task never runs the pipeline, so no run is asked about.
  : > "$dir/nm.log"
  write_task_meta "$dir" task-direct
  sed -i.bak 's/^mode=no-mistakes$/mode=direct-PR/' "$state/task-direct.meta" && rm -f "$state/task-direct.meta.bak"
  FM_TEST_GERRIT_REVISION=$squash FM_TEST_NM_FAIL=1 FM_TEST_NM_LOG="$dir/nm.log" \
    run_check_entry "$dir" task-direct "$url" >/dev/null \
    || fail "a direct-PR Gerrit publish was refused over a pipeline it never runs"
  [ ! -s "$dir/nm.log" ] || fail "a direct-PR Gerrit publish consulted no-mistakes"
  pass "a no-mistakes Gerrit ready report requires the pipeline's fixes recovered into the published copy"
}

# The GitLab watch must follow a merge request exactly as the GitHub watch
# follows a pull request, on any instance, and must never turn an unreadable
# merge request into a merge. Its evidence against the public fixture project
# https://gitlab.com/KarotKris/gitlab-merge-watch-fixture is in
# docs/gitlab-merge-watch.md; this exercises the same paths hermetically.
# A Forgejo pull request is followed by number through "tea api" on the one
# login registered for its host. Only a boolean merged field of true wakes the
# poll: tea api exits 0 on an HTTP error with the error body as output, so an
# error body, an unmerged record, a tea failure, and an ambiguous login all
# stay silent, and the read never depends on how many newer pull requests the
# repository has.
test_forgejo_merge_watch() {
  local dir state out url value
  dir=$(make_case forgejo-merge-watch)
  state="$dir/home/state"
  url=https://forgejo.example/o/r/pulls/7
  cat > "$dir/fakebin/tea" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_TEA_LOG"
if [ "${1:-} ${2:-}" = "login list" ]; then
  printf '[\n'
  printf '  {\n    "name": "main",\n    "url": "https://forgejo.example"\n  }'
  if [ -n "${FM_TEST_TEA_SECOND_LOGIN:-}" ]; then
    printf ',\n  {\n    "name": "other",\n    "url": "https://forgejo.example"\n  }'
  fi
  printf '\n]\n'
  exit 0
fi
[ "${1:-}" = api ] || exit 0
[ -z "${FM_TEST_TEA_FAIL:-}" ] || exit 1
case "${FM_TEST_TEA_PULL:-open}" in
  merged) printf '{"state":"closed","merged":true,"base":{"ref":"%s"},"head":{"sha":"abc"}}\n' "${FM_TEST_BASE-main}" ;;
  error) printf '{"message":"The target couldn'"'"'t be found.","url":"x"}\n' ;;
  *) printf '{"state":"open","merged":false,"base":{"ref":"%s"},"head":{"sha":"abc"}}\n' "${FM_TEST_BASE-main}" ;;
esac
SH
  chmod +x "$dir/fakebin/tea"
  ln -sf "$(command -v jq)" "$dir/fakebin/jq"
  : > "$dir/tea.log"

  write_poll_meta "$state" task-a "$url"
  fm_pr_poll_prepare "$state" task-a forgejo "$url" forgejo.example o/r 7 "$POLL" \
    || fail "could not prepare a Forgejo poll"
  fm_pr_poll_publish_prepared || fail "could not publish a Forgejo poll"

  for value in open error; do
    out=$(FM_TEST_TEA_LOG="$dir/tea.log" FM_TEST_TEA_PULL=$value run_poll "$dir")
    [ -z "$out" ] || fail "Forgejo poll emitted for a $value reading"
  done
  out=$(FM_TEST_TEA_LOG="$dir/tea.log" FM_TEST_TEA_PULL=merged FM_TEST_TEA_FAIL=1 run_poll "$dir")
  [ -z "$out" ] || fail "Forgejo poll emitted after a tea failure"
  out=$(FM_TEST_TEA_LOG="$dir/tea.log" FM_TEST_TEA_PULL=merged FM_TEST_TEA_SECOND_LOGIN=1 run_poll "$dir")
  [ -z "$out" ] || fail "Forgejo poll emitted with an ambiguous tea login"
  out=$(FM_TEST_TEA_LOG="$dir/tea.log" FM_TEST_TEA_PULL=merged run_poll "$dir")
  [ "$out" = merged ] || fail "Forgejo poll did not emit exactly one merged line"
  for value in other ''; do
    out=$(FM_TEST_BASE="$value" FM_TEST_TEA_LOG="$dir/tea.log" FM_TEST_TEA_PULL=merged run_poll "$dir")
    assert_destination_poll_refusal "$out" "$value" Forgejo
    write_task_meta "$dir" task-destination
    FM_TEST_BASE="$value" FM_TEST_TEA_LOG="$dir/tea.log" run_check_entry "$dir" task-destination "$url" >/dev/null 2>&1 \
      && fail 'Forgejo wrong or missing destination armed'
  done

  grep -qF -- "api --login main --repo o/r /repos/{owner}/{repo}/pulls/7" "$dir/tea.log" \
    || fail "the poll did not read the one pull request by number on the host's login"
  ! grep -qF -- "pulls list" "$dir/tea.log" \
    || fail "the poll scanned a pull request list instead of reading by number"
  pass "Forgejo poll reads one pull request by number through tea api and wakes only on merged true"
}

# The one tea login for a Forgejo host is found by parsing
# `tea login list --output json` as JSON, never by splitting each line on
# quotes. The pretty-printed fixture below is byte-for-byte what tea 0.14.0
# prints for two logins; the two compact fixtures are the same records with one
# object per line and as one line, the shapes a line-oriented split misread as
# a url equal to the login name, refusing every host. Both the sourced helper
# and the static watcher body, which keeps its own copy of the filter, must
# resolve every shape, strip scheme, port, and path from the url, and refuse
# an ambiguous host.
test_forgejo_login_list_shapes() {
  local dir state out shape url
  dir=$(make_case forgejo-login-shapes)
  state="$dir/home/state"
  cat > "$dir/tea-multiline.json" <<'JSON'
[
  {
    "name": "fixture-one",
    "url": "https://git.example.com",
    "ssh_host": "git.example.com",
    "user": "someone",
    "default": "true"
  },
  {
    "name": "fixture-two",
    "url": "http://code.internal:3000/",
    "ssh_host": "code.internal",
    "user": "other",
    "default": "false"
  }
]
JSON
  jq -c . "$dir/tea-multiline.json" > "$dir/tea-oneline.json"
  { printf '[\n'; jq -c '.[]' "$dir/tea-multiline.json" | sed '1!s/^/,/'; printf ']\n'; } \
    > "$dir/tea-perobject.json"
  [ "$(wc -l < "$dir/tea-oneline.json")" -eq 1 ] || fail "the one-line fixture is not one line"
  grep -q '^{"name":"fixture-one","url":"https://git.example.com"' "$dir/tea-perobject.json" \
    || fail "the per-object fixture does not put a whole login on one line"
  printf '[{"name":"a","url":"https://git.example.com"},{"name":"b","url":"https://git.example.com:3000/x"}]\n' \
    > "$dir/tea-ambiguous.json"
  cat > "$dir/fakebin/tea" <<'SH'
#!/usr/bin/env bash
if [ "${1:-} ${2:-}" = "login list" ]; then
  cat "$FM_TEST_TEA_LOGINS"
  exit 0
fi
[ "${1:-}" = api ] || exit 0
printf '%s\n' "$*" >> "$FM_TEST_TEA_LOG"
printf '{"state":"closed","merged":true,"base":{"ref":"main"},"head":{"sha":"abc"}}\n'
SH
  chmod +x "$dir/fakebin/tea"
  ln -sf "$(command -v jq)" "$dir/fakebin/jq"
  : > "$dir/tea.log"

  url=https://code.internal/o/r/pulls/7
  write_poll_meta "$state" task-a "$url"
  fm_pr_poll_prepare "$state" task-a forgejo "$url" code.internal o/r 7 "$POLL" \
    || fail "could not prepare a Forgejo poll"
  fm_pr_poll_publish_prepared || fail "could not publish a Forgejo poll"

  for shape in multiline oneline perobject; do
    out=$(FM_TEST_TEA_LOGINS="$dir/tea-$shape.json" PATH="$dir/fakebin:$PATH" fm_pr_forgejo_login git.example.com) \
      || fail "$shape: the login helper refused a host with exactly one login"
    [ "$out" = fixture-one ] || fail "$shape: the login helper resolved '$out' for git.example.com"
    out=$(FM_TEST_TEA_LOGINS="$dir/tea-$shape.json" PATH="$dir/fakebin:$PATH" fm_pr_forgejo_login code.internal) \
      || fail "$shape: the login helper refused a url with a port and trailing slash"
    [ "$out" = fixture-two ] || fail "$shape: the login helper resolved '$out' for code.internal"
    ! FM_TEST_TEA_LOGINS="$dir/tea-$shape.json" PATH="$dir/fakebin:$PATH" fm_pr_forgejo_login elsewhere.example >/dev/null \
      || fail "$shape: the login helper resolved a host with no registered login"
    out=$(FM_TEST_TEA_LOGINS="$dir/tea-$shape.json" FM_TEST_TEA_LOG="$dir/tea.log" run_poll "$dir")
    [ "$out" = merged ] || fail "$shape: the static poll did not resolve the login and report the merge"
    grep -qF -- "api --login fixture-two --repo o/r" "$dir/tea.log" \
      || fail "$shape: the static poll did not read through the host's login"
    : > "$dir/tea.log"
  done
  ! FM_TEST_TEA_LOGINS="$dir/tea-ambiguous.json" PATH="$dir/fakebin:$PATH" fm_pr_forgejo_login git.example.com >/dev/null \
    || fail "the login helper picked one of two logins for the same host"
  out=$(FM_TEST_TEA_LOGINS="$dir/tea-ambiguous.json" FM_TEST_TEA_LOG="$dir/tea.log" run_poll "$dir")
  [ -z "$out" ] || fail "the static poll read through an ambiguous login"
  pass "Forgejo login match parses tea's JSON in every line shape, in the helper and the static poll"
}

test_gitlab_merge_watch() {
  local dir state out rc url value noglab nojq noperl entry bindir name wide train started elapsed poll_pid waited hung degraded base_field notice
  dir=$(make_case gitlab-merge-watch)
  state="$dir/home/state"
  # The poll reads the merge request as JSON, so the fixture's search path
  # carries the real jq the way arming requires it.
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  url=https://gitlab.example/group/subgroup/project/-/merge_requests/7

  write_poll_meta "$state" task-a "$url"
  fm_pr_poll_prepare "$state" task-a gitlab "$url" gitlab.example group/subgroup/project 7 "$POLL" \
    || fail "could not prepare a GitLab poll"
  fm_pr_poll_publish_prepared || fail "could not publish a GitLab poll"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" \
    || fail "published GitLab poll provenance or metadata binding was invalid"
  [ "$(cat "$state/task-a.pr-poll")" = "gitlab
$url
gitlab.example
group/subgroup/project
7" ] || fail "published GitLab sidecar bytes were not exact"

  # Only an exact merged state wakes firstmate. Every other reading, including
  # an unreadable merge request and a changed output format, stays silent.
  for value in opened closed locked '' not-a-state MERGED merged-but-not; do
    out=$(FM_TEST_GLAB_STATE="$value" run_poll "$dir")
    [ -z "$out" ] || fail "GitLab poll emitted for a non-merged state"
  done
  out=$(FM_TEST_GLAB_STATE=merged run_poll "$dir")
  [ "$out" = merged ] || fail "GitLab poll did not emit exactly one merged line"
  for value in other ''; do
    out=$(FM_TEST_BASE="$value" FM_TEST_GLAB_STATE=merged run_poll "$dir")
    assert_destination_poll_refusal "$out" "$value" GitLab
    write_task_meta "$dir" task-destination
    FM_TEST_BASE="$value" run_check_entry "$dir" task-destination "$url" >/dev/null 2>&1 \
      && fail 'GitLab wrong or missing destination armed'
  done
  out=$(FM_TEST_GLAB_FAIL=1 run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll emitted after a glab failure"

  # A still-open merge request whose head pipeline failed is the readable
  # trace of a merge train dropping it, and emits exactly one degraded line
  # naming the pipeline and its URL. A green or pending head pipeline, a
  # closed merge request, and a pipeline without a readable id all stay
  # silent.
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed run_poll "$dir")
  [ "$out" = 'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941' ] || fail "GitLab poll did not emit exactly one degraded line for a failed head pipeline: $out"
  out=$(FM_TEST_GLAB_STATE=locked FM_TEST_GLAB_PIPELINE=failed run_poll "$dir")
  [ "$out" = 'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941' ] || fail "GitLab poll did not treat a locked merge request as still open"

  # The degraded line names the failed jobs with their forge failure reasons,
  # following a failed bridge into its child pipeline, and a failed detail
  # fetch only shortens the line.
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    FM_TEST_GLAB_JOBS='[{"name":"ruby","status":"failed","failure_reason":"script_failure"},{"name":"lint","status":"success"}]' \
    run_poll "$dir")
  [ "$out" = 'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941 jobs=ruby:script_failure' ] \
    || fail "GitLab poll did not name the failed job and its reason: $out"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    FM_TEST_GLAB_JOBS='[{"name":"ruby","status":"failed","failure_reason":"script_failure"}]' \
    FM_TEST_GLAB_BRIDGES='[{"name":"child","status":"failed","downstream_pipeline":{"id":77}}]' \
    FM_TEST_GLAB_CHILD_JOBS='[{"name":"e2e test","status":"failed","failure_reason":"script_failure"}]' \
    run_poll "$dir")
  [ "$out" = 'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941 jobs=ruby:script_failure,e2e test:script_failure' ] \
    || fail "GitLab poll did not follow a failed bridge into its child pipeline: $out"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_CHILD_PROJECT=555 \
    FM_TEST_GLAB_JOBS='[{"name":"ruby","status":"failed","failure_reason":"script_failure"}]' \
    FM_TEST_GLAB_BRIDGES='[{"name":"child","status":"failed","downstream_pipeline":{"id":77,"project_id":555}}]' \
    FM_TEST_GLAB_CHILD_JOBS='[{"name":"e2e test","status":"failed","failure_reason":"script_failure"}]' \
    run_poll "$dir")
  [ "$out" = 'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941 jobs=ruby:script_failure,e2e test:script_failure' ] \
    || fail "GitLab poll did not read a cross-project child pipeline through its own project: $out"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    FM_TEST_GLAB_JOBS='[{"name":"ruby","status":"failed","failure_reason":"script_failure\nnewline"}]' \
    run_poll "$dir")
  [ "$out" = 'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941 jobs=ruby:script_failure newline' ] \
    || fail "GitLab poll did not flatten a newline inside a job name: $out"
  # A wide failed pipeline graph spends a bounded detail budget and still
  # emits the known failure with the detail read so far.
  wide='[{"name":"c1","status":"failed","downstream_pipeline":{"id":101}},{"name":"c2","status":"failed","downstream_pipeline":{"id":102}},{"name":"c3","status":"failed","downstream_pipeline":{"id":103}},{"name":"c4","status":"failed","downstream_pipeline":{"id":104}},{"name":"c5","status":"failed","downstream_pipeline":{"id":105}},{"name":"c6","status":"failed","downstream_pipeline":{"id":106}},{"name":"c7","status":"failed","downstream_pipeline":{"id":107}},{"name":"c8","status":"failed","downstream_pipeline":{"id":108}}]'
  for train in '' gone; do
    : > "$dir/glab.log"
    rm -f "$dir/glab.log.train"
    out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE="$([ -n "$train" ] && echo success || echo failed)" \
      FM_TEST_GLAB_TRAIN="$train" FM_TEST_GLAB_BRIDGES="$wide" \
      FM_TEST_GLAB_JOBS='[{"name":"ruby","status":"failed","failure_reason":"script_failure"}]' \
      run_poll "$dir")
    case $out in
      'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941 jobs=ruby:script_failure'*) [ -z "$train" ] || fail "GitLab train drop emitted a pipeline line: $out" ;;
      "degraded train=dropped url=$url reason=mergeable pipeline_url=https://gitlab.example/group/subgroup/project/-/pipelines/941") [ -n "$train" ] || fail "GitLab failed pipeline emitted a train line: $out" ;;
      *) fail "GitLab poll lost the known failure under the detail budget (train=$train): $out" ;;
    esac
    [ "$(grep -c 'api projects/.*/pipelines/' "$dir/glab.log")" -le 8 ] \
      || fail "GitLab detail reads exceeded their budget (train=$train): $(grep -c 'api projects/.*/pipelines/' "$dir/glab.log")"
  done
  # A hung detail read is cut by its own time limit, so both paths still
  # emit the known failure well inside the watcher's 30-second check bound.
  for train in '' gone; do
    rm -f "$dir/glab.log.train"
    started=$SECONDS
    out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE="$([ -n "$train" ] && echo success || echo failed)" \
      FM_TEST_GLAB_TRAIN="$train" FM_TEST_GLAB_DETAIL_HANG=1 run_poll "$dir")
    elapsed=$((SECONDS - started))
    case $out in
      'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941') [ -z "$train" ] || fail "GitLab train drop emitted a pipeline line under a hung detail read: $out" ;;
      "degraded train=dropped url=$url reason=mergeable pipeline_url=https://gitlab.example/group/subgroup/project/-/pipelines/941") [ -n "$train" ] || fail "GitLab failed pipeline emitted a train line under a hung detail read: $out" ;;
      *) fail "GitLab poll lost the known failure under a hung detail read (train=$train): $out" ;;
    esac
    [ "$elapsed" -lt 25 ] || fail "a hung GitLab detail read held the poll ${elapsed}s (train=$train)"
  done
  # A poll stopped mid-read, as the watcher's check timeout stops it with
  # TERM to the poll's process group, takes the hung read's own process
  # group down with it rather than leaving glab running after the watcher.
  rm -f "$dir/glab.log.train" "$dir/glab.log.hangpid"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_DETAIL_HANG=1 \
    FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GLAB_LOG="$dir/glab.log" FM_TEST_JQ="$REAL_JQ" \
    PATH="$dir/fakebin:$BASE_PATH" \
    perl -e 'setpgrp(0, 0) or die "setpgrp: $!"; exec @ARGV or die "exec: $!"' \
    bash "$dir/home/state/task-a.check.sh" > /dev/null 2>&1 &
  poll_pid=$!
  waited=0
  while [ ! -s "$dir/glab.log.hangpid" ] && [ "$waited" -lt 100 ]; do sleep 0.05; waited=$((waited + 1)); done
  hung=$(cat "$dir/glab.log.hangpid" 2>/dev/null)
  if [ -z "$hung" ] || ! kill -0 "$hung" 2>/dev/null; then
    fail "the hung GitLab detail read never started"
  fi
  kill -TERM -- "-$poll_pid" 2>/dev/null
  wait "$poll_pid" 2>/dev/null || true
  waited=0
  while kill -0 "$hung" 2>/dev/null && [ "$waited" -lt 40 ]; do sleep 0.05; waited=$((waited + 1)); done
  if kill -0 "$hung" 2>/dev/null; then
    kill -KILL "$hung" 2>/dev/null
    fail "a stopped GitLab poll left its hung detail read running"
  fi
  rm -f "$dir/glab.log.hangpid"
  # Without perl no detail read can be bounded, so none is made: both paths
  # emit the known failure at once, with no job names, even when every detail
  # read would hang.
  noperl="$dir/noperl"
  mkdir -p "$noperl"
  while IFS= read -r bindir; do
    [ -d "$bindir" ] || continue
    for entry in "$bindir"/*; do
      [ -e "$entry" ] || continue
      name=$(basename "$entry")
      case $name in perl|perl5*) continue ;; esac
      [ -e "$noperl/$name" ] || ln -s "$entry" "$noperl/$name" 2>/dev/null
    done
  done <<EOF
$dir/fakebin
$(printf '%s\n' "$BASE_PATH" | tr ':' '\n')
EOF
  # A scoped assignment clears Bash 3.2's command cache before the lookup;
  # a temporary assignment can still resolve a previously cached perl.
  ! (PATH="$noperl"; command -v perl) >/dev/null 2>&1 \
    || fail "the perl-free search path still resolved perl"
  for train in '' gone; do
    rm -f "$dir/glab.log.train"
    : > "$dir/glab.log"
    started=$SECONDS
    out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE="$([ -n "$train" ] && echo success || echo failed)" \
      FM_TEST_GLAB_TRAIN="$train" FM_TEST_GLAB_DETAIL_HANG=1 FM_TEST_GLAB_LOG="$dir/glab.log" \
      FM_TEST_JQ="$REAL_JQ" PATH="$noperl" bash "$dir/home/state/task-a.check.sh")
    elapsed=$((SECONDS - started))
    case $out in
      'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941') [ -z "$train" ] || fail "GitLab train drop emitted a pipeline line without perl: $out" ;;
      '') [ -n "$train" ] || fail "GitLab pipeline failure was lost without perl: $out" ;;
      *) fail "GitLab poll emitted an unbounded train drop without perl (train=$train): $out" ;;
    esac
    ! grep -q 'api projects/.*/pipelines/' "$dir/glab.log" \
      || fail "GitLab poll made an unbounded detail read without perl (train=$train)"
    [ "$elapsed" -lt 10 ] || fail "GitLab poll without perl took ${elapsed}s (train=$train)"
  done
  rm -f "$dir/glab.log.train"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    FM_TEST_GLAB_API_FAIL=1 run_poll "$dir")
  [ "$out" = 'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941' ] \
    || fail "GitLab poll lost the degraded wake when only the detail fetch failed: $out"
  for pipeline in success running pending canceled ''; do
    out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE="$pipeline" run_poll "$dir")
    [ -z "$out" ] || fail "GitLab poll emitted for a non-failed head pipeline"
  done
  out=$(FM_TEST_GLAB_STATE=closed FM_TEST_GLAB_PIPELINE=failed run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll emitted a degraded line for a closed merge request"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_PIPELINE_ID=0 run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll emitted a degraded line for a pipeline without a readable id"

  # A missing-car response is ambiguous and stays silent; only a present car
  # is sufficient evidence for ontrain.
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=car run_poll "$dir")
  [ "$out" = ontrain ] || fail "GitLab poll did not report a merge request on its train: $out"
  out=$(FM_TEST_GLAB_STDERR_NOTICE=1 FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=car run_poll "$dir")
  [ "$out" = ontrain ] || fail "a stderr notice on a good car read spoiled the on-train report: $out"
  out=$(FM_TEST_GLAB_STDERR_NOTICE=1 FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=gone \
    FM_TEST_GLAB_TRAINS='[{"cars":[{"merge_request":{"iid":7}}]}]' run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll treated an ambiguous car-endpoint 404 as a train drop: $out"
  out=$(FM_TEST_GLAB_STATE=locked FM_TEST_GLAB_PIPELINE=canceled FM_TEST_GLAB_TRAIN=gone FM_TEST_GLAB_DETAIL=need_rebase \
    FM_TEST_GLAB_TRAINS='[{"cars":[{"merge_request":{"iid":7}}]}]' run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll treated an ambiguous car-endpoint 404 as a train drop: $out"
  # A train drop names only the pipeline link, so a merge request never on a
  # train costs no pipeline detail reads on each poll.
  : > "$dir/glab.log"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=gone \
    FM_TEST_GLAB_JOBS='[{"name":"ruby","status":"failed","failure_reason":"script_failure"}]' \
    FM_TEST_GLAB_BRIDGES='[{"name":"child","status":"failed","downstream_pipeline":{"id":77}}]' \
    FM_TEST_GLAB_CHILD_JOBS='[{"name":"e2e test","status":"failed","failure_reason":"script_failure"}]' \
    run_poll "$dir")
  [ "$out" = "degraded train=dropped url=$url reason=mergeable pipeline_url=https://gitlab.example/group/subgroup/project/-/pipelines/941" ] \
    || fail "GitLab train drop did not name only the pipeline link: $out"
  ! grep -q 'api projects/.*/pipelines/' "$dir/glab.log" \
    || fail "GitLab train drop read pipeline details: $(cat "$dir/glab.log")"
  rm -f "$dir/glab.log.train"
  out=$(FM_TEST_GLAB_STATE=merged FM_TEST_GLAB_TRAIN=gone FM_TEST_GLAB_TRAINS='[]' run_poll "$dir")
  [ "$out" = merged ] || fail "a merged MR missing from the active train list was not reported as merged: $out"
  rm -f "$dir/glab.log.train"
  : > "$dir/glab.log"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_STATE_AFTER=merged FM_TEST_GLAB_TRAIN=gone run_poll "$dir")
  [ "$out" = merged ] || fail "a merge between the initial MR read and a missing train car was not reported as merged: $out"
  [ "$(grep -F -c 'api projects/group%2Fsubgroup%2Fproject/merge_requests/7' "$dir/glab.log")" -eq 1 ] \
    || fail "the missing-car path did not make exactly one bounded MR-state recheck"
  for value in other ''; do
    rm -f "$dir/glab.log.train"
    out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_STATE_AFTER=merged FM_TEST_BASE_AFTER="$value" FM_TEST_GLAB_TRAIN=gone run_poll "$dir")
    assert_destination_poll_refusal "$out" "$value" 'GitLab train recheck'
  done
  rm -f "$dir/glab.log.train"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_STATE_AFTER=closed FM_TEST_GLAB_TRAIN=gone run_poll "$dir")
  [ -z "$out" ] || fail "a closed MR recheck was reported as a train drop: $out"
  rm -f "$dir/glab.log.train"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_RECHECK_FAIL=1 FM_TEST_GLAB_TRAIN=gone run_poll "$dir")
  [ "$out" = "degraded train=dropped url=$url reason=mergeable pipeline_url=https://gitlab.example/group/subgroup/project/-/pipelines/941 mr_state=unconfirmed" ] \
    || fail "an unreadable MR recheck did not preserve the drop with an unconfirmed state: $out"
  rm -f "$dir/glab.log.train"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_TRAIN=fail run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll emitted after a failed merge-train read"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_TRAIN=neterr run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll read a transport error mentioning 404 as a train drop: $out"
  out=$(FM_TEST_GLAB_STATE=closed FM_TEST_GLAB_TRAIN=gone run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll reported a train drop for a closed merge request"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_TRAIN=gone run_poll "$dir")
  case $out in
    'degraded pipeline=941 '*) ;;
    *) fail "a failed head pipeline did not take precedence over a train drop: $out" ;;
  esac

  # glab is addressed by project URL and merge request number, never by the
  # merge request URL, which the real CLI resolves through the current git
  # repository the watcher does not have.
  grep -qF -- "mr view 7 -R https://gitlab.example/group/subgroup/project" "$dir/glab.log" \
    || fail "GitLab poll did not address glab by project URL and merge request number"
  ! grep -qF -- "$url" "$dir/glab.log" \
    || fail "GitLab poll passed a merge request URL to glab"

  # An absent CLI must produce no wake rather than a false merge. The whole
  # search path is mirrored without glab, because a real glab anywhere on
  # PATH would make this prove nothing.
  noglab="$dir/noglab"
  mkdir -p "$noglab"
  while IFS= read -r bindir; do
    [ -d "$bindir" ] || continue
    for entry in "$bindir"/*; do
      [ -e "$entry" ] || continue
      name=$(basename "$entry")
      [ "$name" = glab ] && continue
      [ -e "$noglab/$name" ] || ln -s "$entry" "$noglab/$name" 2>/dev/null
    done
  done <<EOF
$dir/fakebin
$(printf '%s\n' "$BASE_PATH" | tr ':' '\n')
EOF
  ! PATH="$noglab" command -v glab >/dev/null 2>&1 \
    || fail "the glab-free search path still resolved glab"
  out=$(FM_TEST_GLAB_STATE=merged FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GLAB_LOG="$dir/glab.log" \
    PATH="$noglab" \
    bash "$state/task-a.check.sh")
  [ -z "$out" ] || fail "GitLab poll emitted with glab absent from PATH"

  # A doctored sidecar cannot redirect the poll: the stored parts must rebuild
  # the stored URL exactly.
  printf '%s\n%s\n%s\n%s\n%s\n' gitlab "$url" elsewhere.example group/subgroup/project 7 \
    > "$state/task-a.pr-poll"
  out=$(FM_TEST_GLAB_STATE=merged run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll emitted for a sidecar whose host was swapped"
  printf '%s\n%s\n%s\n%s\n%s\n' gitlab "$url" gitlab.example group/subgroup/other 7 \
    > "$state/task-a.pr-poll"
  out=$(FM_TEST_GLAB_STATE=merged run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll emitted for a sidecar whose project was swapped"

  # Arming is where a missing CLI can still be reported, so it refuses there.
  write_task_meta "$dir" task-b
  set +e
  out=$(FM_ROOT_OVERRIDE="$dir/root" FM_HOME="$dir/home" \
    FM_TEST_GUARD_LOG="$dir/guard.log" PATH="$noglab" \
    "$PR_CHECK" task-b "$url" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "arming a GitLab watch succeeded with glab absent"
  case "$out" in
    *"requires glab on PATH"*) ;;
    *) fail "arming a GitLab watch with glab absent did not report the missing CLI" ;;
  esac
  [ ! -e "$state/task-b.check.sh" ] || fail "refused GitLab arming left a poll armed"

  # The poll reads JSON, so arming refuses without jq the same way, naming the
  # missing tool rather than arming a watch that can only stay silent.
  nojq="$dir/nojq"
  mkdir -p "$nojq"
  while IFS= read -r bindir; do
    [ -d "$bindir" ] || continue
    for entry in "$bindir"/*; do
      [ -e "$entry" ] || continue
      name=$(basename "$entry")
      [ "$name" = jq ] && continue
      [ -e "$nojq/$name" ] || ln -s "$entry" "$nojq/$name" 2>/dev/null
    done
  done <<EOF
$dir/fakebin
$(printf '%s\n' "$BASE_PATH" | tr ':' '\n')
EOF
  ! PATH="$nojq" command -v jq >/dev/null 2>&1 \
    || fail "the jq-free search path still resolved jq"
  printf '%s\n%s\n%s\n%s\n%s\n' gitlab "$url" gitlab.example group/subgroup/project 7 \
    > "$state/task-a.pr-poll"
  notice='task task-a merge/readiness refused: GitLab destination proof unavailable without jq; install jq, then re-arm the watch. Follow bin/fm-pr-check.sh recovery steps.'
  for degraded in 0 1; do
    if [ "$degraded" = 1 ]; then
      : > "$dir/home/config/pr-degraded-watch"
    else
      rm -f "$dir/home/config/pr-degraded-watch"
    fi
    for base_field in base_branch expected_base; do
      fm_write_meta "$state/task-a.meta" "$base_field=main" "pr=$url"
      for value in merged opened; do
        out=$(FM_HOME="$dir/home" FM_TEST_GLAB_STATE="$value" FM_TEST_GLAB_PIPELINE=failed \
          FM_TEST_GLAB_LOG="$dir/glab.log" PATH="$nojq" bash "$state/task-a.check.sh")
        [ "$out" = "$notice" ] \
          || fail "GitLab $base_field poll without jq lost its recovery notice or claimed a state: $out"
        [ ! -e "$state/task-a.pr-base-notified" ] \
          || fail "GitLab poll recorded delivery before its caller delivered the recovery notice"
      done
      out=$(FM_HOME="$dir/home" PATH="$nojq" bash "$POLL" --validated gitlab "$url" \
        gitlab.example group/subgroup/project 7 main "$state/task-a.meta")
      [ "$out" = "$notice" ] || fail "direct GitLab poll without jq lost its recovery notice: $out"
      : > "$state/task-a.pr-base-notified"
      out=$(FM_HOME="$dir/home" FM_TEST_GLAB_STATE=merged FM_TEST_GLAB_LOG="$dir/glab.log" \
        PATH="$nojq" bash "$state/task-a.check.sh")
      [ -z "$out" ] || fail "GitLab poll repeated a delivered recovery notice or claimed a merge: $out"
      rm -f "$state/task-a.pr-base-notified"
      out=$(FM_HOME="$dir/home" FM_TEST_GLAB_STATE=merged run_poll "$dir")
      [ "$out" = merged ] || fail "GitLab $base_field poll did not recover after jq was restored: $out"
    done
  done
  out=$(FM_HOME="$dir/home" PATH="$nojq" bash "$POLL" --validated gitlab "$url" \
    gitlab.example group/subgroup/project 7 main)
  [ -z "$out" ] || fail "metadata-free GitLab poll without jq emitted a claim: $out"
  rc=0
  out=$(FM_HOME="$dir/home" PATH="$nojq" bash "$POLL" --baseline gitlab "$url" \
    gitlab.example group/subgroup/project 7 main) || rc=$?
  [ "$rc" -eq 3 ] && [ -z "$out" ] || fail "GitLab baseline without jq changed its unknown result: rc=$rc $out"
  fm_write_meta "$state/task-a.meta" kind=secondmate "pr=$url"
  out=$(FM_HOME="$dir/home" PATH="$nojq" bash "$POLL" --retire-secondmate gitlab "$url" \
    gitlab.example group/subgroup/project 7 "$state/task-a.meta")
  [ -z "$out" ] || fail "GitLab retirement without jq emitted a task recovery notice: $out"
  write_poll_meta "$state" task-a "$url"
  set +e
  out=$(FM_ROOT_OVERRIDE="$dir/root" FM_HOME="$dir/home" \
    FM_TEST_GUARD_LOG="$dir/guard.log" PATH="$nojq" \
    "$PR_CHECK" task-b "$url" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "arming a GitLab watch succeeded with jq absent"
  case "$out" in
    *"requires jq on PATH"*) ;;
    *) fail "arming a GitLab watch with jq absent did not report the missing tool" ;;
  esac
  [ ! -e "$state/task-b.check.sh" ] || fail "refused GitLab arming left a poll armed"

  # The merge path addresses the forge the URL names, and never the other one.
  # Supply destination proof but no head, so this case reaches the head guard
  # rather than refusing earlier on an unreadable destination.
  write_task_meta "$dir" task-c
  : > "$dir/glab.log"
  set +e
  FM_TEST_GLAB_HEAD='' run_merge_entry "$dir" task-c "$url" >/dev/null 2> "$dir/merge-c.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "merge wrapper merged a GitLab merge request it could not read"
  grep -qF 'could not read the GitLab merge request head commit before merging' "$dir/merge-c.err" \
    || fail "merge wrapper refused for some reason other than the head it could not read"
  [ ! -s "$dir/gh-axi.log" ] || fail "merge wrapper reached the GitHub CLI for a GitLab URL"
  grep -qF "mr view 7 -R https://gitlab.example/group/subgroup/project" "$dir/glab.log" \
    || fail "merge wrapper did not read the merge request through glab at its own instance"
  ! grep -qF ' mr merge ' "$dir/glab.log" \
    || fail "merge wrapper merged despite an unreadable merge request state"

  pass "GitLab merge requests are followed on any instance and never wake falsely"
}

seed_canonical_poll() {
  local dir=$1 id=$2 url=$3 template=${4:-$POLL} state provider host path number
  state="$dir/home/state"
  fm_pr_url_parse "$url" || fail "retirement fixture URL was invalid"
  provider=$FM_PR_PROVIDER
  host=$FM_PR_HOST
  path=$FM_PR_PATH
  number=$FM_PR_NUMBER
  fm_pr_poll_prepare "$state" "$id" "$provider" "$url" "$host" "$path" "$number" "$template" \
    || fail "could not prepare retirement fixture"
  fm_pr_poll_publish_prepared || fail "could not publish retirement fixture"
}

add_stop_custom_check() {
  local dir=$1 state
  state="$dir/home/state"
  printf '#!/usr/bin/env bash\nprintf "stop-cycle\\n"\n' > "$state/z-stop.check.sh"
  chmod 0700 "$state/z-stop.check.sh"
  FM_HOME="$dir/home" "$REGISTER" z-stop >/dev/null \
    || fail "could not register stop-cycle custom check"
}

assert_poll_absent() {
  local state=$1 id=$2 suffix
  for suffix in check.sh pr-poll pr-poll-registration pr-poll-retirement; do
    [ ! -e "$state/$id.$suffix" ] && [ ! -L "$state/$id.$suffix" ] \
      || fail "retired poll left $id.$suffix"
  done
}

poll_artifact_snapshot() {
  local state=$1 id=$2 suffix path
  for suffix in check.sh pr-poll pr-poll-registration pr-poll-retirement meta; do
    path="$state/$id.$suffix"
    [ -e "$path" ] || [ -L "$path" ] || continue
    if [ -L "$path" ]; then
      printf 'link %s %s\n' "$suffix" "$(readlink "$path")"
    elif [ -f "$path" ]; then
      printf 'file %s %s ' "$suffix" "$(file_mode "$path")"
      shasum -a 256 "$path" | awk '{print $1}'
    else
      printf 'other %s\n' "$suffix"
    fi
  done
}

test_merged_poll_retires_once() {
  local dir state rc first second meta_before
  dir=$(make_case merged-retirement-once)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/1
  meta_before=$(cat "$state/task-a.meta")
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/1
  add_stop_custom_check "$dir"

  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-1.out" 2> "$dir/watch-1.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "merged retirement watcher failed: $(cat "$dir/watch-1.err")"
  first=$(cat "$dir/watch-1.out")
  case "$first" in check:*task-a.check.sh:*merged) ;; *) fail "first merged notification was not preserved: $first" ;; esac
  ack_watcher_cycle "$state" || fail "first merged notification handling acknowledgement failed"
  assert_poll_absent "$state" task-a
  [ "$(cat "$state/task-a.meta")" = "$meta_before" ] || fail "merged retirement changed canonical metadata"

  rm -f "$state/.last-check"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-2.out" 2> "$dir/watch-2.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "second watcher cycle failed: $(cat "$dir/watch-2.err")"
  second=$(cat "$dir/watch-2.out")
  case "$second" in check:*z-stop.check.sh:*stop-cycle) ;; *) fail "second cycle did not reach the control check: $second" ;; esac
  ! grep -F 'task-a.check.sh: merged' "$dir/watch-2.out" >/dev/null \
    || fail "retired merged poll executed a second time"
  ! grep "$(printf '\tcheck\ttask-a.check.sh\t')" "$state/.wake-queue" >/dev/null 2>&1 \
    || fail "handled merged notification remained queued after acknowledgement"
  pass "validated merged polls notify once and retire before the next watcher cycle"
}

# A poll's own retirement state is scoped to ONE registration, so it cannot by
# itself catch a poll re-registered for a task whose merge was already
# surfaced (e.g. bin/fm-pr-check.sh re-armed after the fact). The per-task
# merge-notified marker (bin/fm-pr-lib.sh) is what stops that re-registration
# from producing a second main-blocking wake for the identical merge, while a
# genuinely first notification (test_merged_poll_retires_once above) still
# reaches main.
test_merged_poll_reregistration_after_notification_is_absorbed() {
  local dir state rc first
  dir=$(make_case merged-reregistration-absorbed)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/1
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/1
  add_stop_custom_check "$dir"

  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-1.out" 2> "$dir/watch-1.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "first merged watcher cycle failed: $(cat "$dir/watch-1.err")"
  first=$(cat "$dir/watch-1.out")
  case "$first" in check:*task-a.check.sh:*merged) ;; *) fail "first merge confirmation was not delivered: $first" ;; esac
  ack_watcher_cycle "$state" || fail "first merge confirmation acknowledgement failed"
  assert_poll_absent "$state" task-a
  [ -f "$state/task-a.pr-poll-merge-notified" ] || fail "the merge-notified marker was not recorded"

  # Re-registration: fm-pr-check.sh re-armed for a task whose PR is already
  # merged (a fresh check.sh/pr-poll/pr-poll-registration, a distinct
  # retirement identity from the one just retired).
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/1
  rm -f "$state/.last-check"

  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-2.out" 2> "$dir/watch-2.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "second watcher cycle failed: $(cat "$dir/watch-2.err")"
  case "$(cat "$dir/watch-2.out")" in
    check:*z-stop.check.sh:*stop-cycle) ;;
    *) fail "the re-registered duplicate did not fall through to the next check: $(cat "$dir/watch-2.out")" ;;
  esac
  ! grep -F 'task-a.check.sh: merged' "$dir/watch-2.out" >/dev/null \
    || fail "a repeat identical merged poll opened a main-blocking row: $(cat "$dir/watch-2.out")"
  ! grep "$(printf '\tcheck\ttask-a.check.sh\t')" "$state/.wake-queue" >/dev/null 2>&1 \
    || fail "the absorbed duplicate merge notice was queued as a main-blocking row"
  assert_poll_absent "$state" task-a
  pass "a repeat identical merged poll for an already-notified task is absorbed, never queued as a main-blocking row"
}

# The captain merging a PR himself on the forge is the same outcome as a merge
# this home performed: bin/fm-merge-outcome-lib.sh carries both to the parent on
# the one reply channel, so no second watch path exists for the captain's case.
# The poll's own durable row still lands here, because the mate that owns the
# task still has to act on it.
seed_secondmate_home() {  # <dir> [<route>]
  local dir=$1 route=${2:-remote}
  printf '%s\n' mate-x > "$dir/home/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=%s\n' "$route" \
    > "$dir/home/.fm-secondmate-parent"
}

test_merged_poll_retries_a_failed_upward_report() {
  local dir state rc replies url
  url=https://github.com/o/r/pull/1
  dir=$(make_case merged-poll-upward-retry)
  state="$dir/home/state"
  replies="$state/parent-replies.status"
  printf '%s\n' mate-x > "$dir/home/.fm-secondmate-home"
  write_poll_meta "$state" task-a "$url"
  seed_canonical_poll "$dir" task-a "$url"
  add_stop_custom_check "$dir"

  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" \
    > "$dir/watch-1.out" 2> "$dir/watch-1.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "merged-poll-upward-retry: failed report did not keep the watcher loud"
  [ -f "$state/task-a.check.sh" ] \
    || fail "merged-poll-upward-retry: failed report retired its retry poll"
  [ ! -e "$state/task-a.pr-poll-merge-notified" ] \
    || fail "merged-poll-upward-retry: failed report was marked notified"
  [ ! -e "$replies" ] \
    || fail "merged-poll-upward-retry: failed report wrote a parent reply"

  printf 'schema=fm-secondmate-parent.v1\nroute=remote\n' \
    > "$dir/home/.fm-secondmate-parent"
  rm -f "$state/.last-check"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" \
    > "$dir/watch-2.out" 2> "$dir/watch-2.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "merged-poll-upward-retry: retry failed: $(cat "$dir/watch-2.err")"
  if [ ! -e "$replies" ]; then
    ack_watcher_cycle "$state" \
      || fail "merged-poll-upward-retry: recovery acknowledgement failed"
    rm -f "$state/.last-check"
    set +e
    FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" \
      > "$dir/watch-3.out" 2> "$dir/watch-3.err"
    rc=$?
    set -e
    [ "$rc" -eq 0 ] || fail "merged-poll-upward-retry: post-recovery retry failed: $(cat "$dir/watch-3.err")"
  fi
  assert_grep "done [key=merged-task-a]: merged task-a $url" <(sed -E 's/ \[at=[0-9]+\]//' "$replies") \
    "merged-poll-upward-retry: repaired binding did not receive the retry"
  assert_poll_absent "$state" task-a
  pass "a failed upward merge report keeps its poll armed for repair and retry"
}

# A merge this home performed through bin/fm-pr-merge.sh is recorded before the
# poll sees it; the poll absorbs the duplicate notification but still starts the
# lane's merge-time cleanup, detached so even a slow teardown never holds the
# watcher iteration, and the next park tick reports its outcome.
test_self_merged_lane_is_still_cleaned_up_by_the_poll() {
  local dir state url rc
  url=https://github.com/o/r/pull/1
  dir=$(make_case self-merge-cleanup)
  state="$dir/home/state"
  : > "$dir/home/config/auto-land"
  write_task_meta "$dir" task-a
  run_check_entry "$dir" task-a "$url" >/dev/null 2>"$dir/seed.err" \
    || fail "self-merge-cleanup: could not arm merge poll"
  run_merge_entry "$dir" task-a "$url" >"$dir/merge.out" 2>"$dir/merge.err" \
    || fail "self-merge-cleanup: merge entrypoint failed: $(cat "$dir/merge.err")"
  [ -f "$state/task-a.pr-poll-merge-notified" ] \
    || fail "self-merge-cleanup: the merge entrypoint did not record the outcome first"
  printf '#!/usr/bin/env bash\nprintf started > "%s/teardown.started"\nwhile [ ! -e "%s/teardown.release" ]; do sleep 0.05; done\nprintf "%%s\\n" "$*" >> "%s/teardown.log"\n' "$dir" "$dir" "$dir" > "$dir/teardown-stub"
  chmod +x "$dir/teardown-stub"
  retire_contributions_observer "$dir"
  add_stop_custom_check "$dir"
  # The merge entrypoint's queued outcome surfaces as a recovery wake first.
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" >"$dir/recovery.out" 2>"$dir/recovery.err" \
    || fail "self-merge-cleanup: recovery cycle failed: $(cat "$dir/recovery.err")"
  grep -F 'check: rearm-resurface' "$dir/recovery.out" >/dev/null \
    || fail "self-merge-cleanup: the recorded merge did not surface as a recovery wake: $(cat "$dir/recovery.out")"
  ack_watcher_cycle "$state" || fail "self-merge-cleanup: recovery acknowledgement failed"
  rm -f "$state/.last-check"
  set +e
  FM_PARK_TEARDOWN_BIN="$dir/teardown-stub" FM_TEST_GH_STATE=MERGED \
    run_watcher_bounded "$dir/home" "$dir/fakebin" >"$dir/watch.out" 2>"$dir/watch.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "self-merge-cleanup: watcher failed: $(cat "$dir/watch.err")"
  for _ in $(seq 1 200); do [ -e "$dir/teardown.started" ] && break; sleep 0.05; done
  [ -e "$dir/teardown.started" ] \
    || fail "self-merge-cleanup: detached teardown did not start"
  [ ! -e "$dir/teardown.log" ] \
    || fail "self-merge-cleanup: teardown completed before release"
  : > "$dir/teardown.release"
  assert_grep 'stop-cycle' "$dir/watch.out" \
    "self-merge-cleanup: the absorbed duplicate did not fall through to the next check"
  assert_poll_absent "$state" task-a
  for _ in $(seq 1 200); do compgen -G "$state/.review-park-report-*" >/dev/null && break; sleep 0.1; done
  [ "$(cat "$dir/teardown.log" 2>/dev/null)" = task-a ] \
    || fail "self-merge-cleanup: the poll did not clean up the self-merged lane: $(cat "$dir/teardown.log" 2>/dev/null)"
  FM_HOME="$dir/home" "$ROOT/bin/fm-park.sh" tick >"$dir/tick.out" 2>&1 \
    || fail "self-merge-cleanup: the reporting tick failed: $(cat "$dir/tick.out")"
  assert_grep "cleaned up task-a: PR $url merged" "$dir/tick.out" \
    "self-merge-cleanup: the cleanup outcome did not reach the captain"
  pass "a lane merged through bin/fm-pr-merge.sh is still cleaned up when its poll sees the merge"
}

test_merged_poll_stays_armed_when_cleanup_queue_fails() {
  local dir state url rc
  url=https://github.com/o/r/pull/1
  dir=$(make_case merge-queue-failure)
  state="$dir/home/state"
  : > "$dir/home/config/auto-land"
  write_task_meta "$dir" task-a
  run_check_entry "$dir" task-a "$url" >/dev/null 2>"$dir/seed.err" \
    || fail "merge-queue-failure: could not arm merge poll"
  retire_contributions_observer "$dir"
  add_stop_custom_check "$dir"
  run_merge_entry "$dir" task-a "$url" >"$dir/merge.out" 2>"$dir/merge.err" \
    || fail "merge-queue-failure: merge entrypoint failed: $(cat "$dir/merge.err")"
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" \
    >"$dir/recovery.out" 2>"$dir/recovery.err" \
    || fail "merge-queue-failure: recovery cycle failed: $(cat "$dir/recovery.err")"
  grep -F 'check: rearm-resurface' "$dir/recovery.out" >/dev/null \
    || fail "merge-queue-failure: merged result did not surface for recovery"
  ack_watcher_cycle "$state" || fail "merge-queue-failure: recovery acknowledgement failed"
  rm -f "$state/.last-check"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/teardown.log"\n' "$dir" > "$dir/teardown-stub"
  chmod +x "$dir/teardown-stub"
  cat > "$dir/fakebin/mv" <<SH
#!/usr/bin/env bash
dest=\${!#}
[ "\$dest" != "$state/task-a.review-park-land" ] || exit 1
exec /bin/mv "\$@"
SH
  chmod +x "$dir/fakebin/mv"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" \
    >"$dir/watch-failed.out" 2>"$dir/watch-failed.err"
  rc=$?
  set -e
  [ -f "$state/task-a.check.sh" ] \
    || fail "merge-queue-failure: watcher retired poll after queue failure (rc=$rc)"
  [ ! -e "$dir/teardown.log" ] \
    || fail "merge-queue-failure: teardown started without a persisted request"

  ack_watcher_cycle "$state" || fail "merge-queue-failure: failed cycle acknowledgement failed"
  rm -f "$dir/fakebin/mv" "$state/.last-check"
  FM_PARK_TEARDOWN_BIN="$dir/teardown-stub" FM_TEST_GH_STATE=MERGED \
    run_watcher_bounded "$dir/home" "$dir/fakebin" \
    >"$dir/watch-retry.out" 2>"$dir/watch-retry.err" \
    || fail "merge-queue-failure: retry failed: $(cat "$dir/watch-retry.err")"
  assert_poll_absent "$state" task-a
  for _ in $(seq 1 100); do [ -e "$dir/teardown.log" ] && break; sleep 0.1; done
  [ -e "$dir/teardown.log" ] \
    || fail "merge-queue-failure: persisted retry did not start teardown"
  pass "a failed cleanup queue keeps the merged poll armed until cleanup retries"
}

test_self_merge_and_poll_publish_one_outcome() {
  local dir state replies url rc
  url=https://github.com/o/r/pull/1

  # Interleaving one: self publication commits before the poll observes the
  # merge, so the poll absorbs the committed identity without reporting again.
  dir=$(make_case merge-outcome-committed)
  state="$dir/home/state"
  replies="$state/parent-replies.status"
  seed_secondmate_home "$dir"
  write_task_meta "$dir" task-a
  run_check_entry "$dir" task-a "$url" >/dev/null 2>"$dir/seed.err" \
    || fail "merge-outcome-committed: could not arm merge poll"
  run_merge_entry "$dir" task-a "$url" >"$dir/merge.out" 2>"$dir/merge.err" \
    || fail "merge-outcome-committed: merge entrypoint failed: $(cat "$dir/merge.err")"
  add_stop_custom_check "$dir"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" \
    >"$dir/watch.out" 2>"$dir/watch.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] \
    || fail "merge-outcome-committed: watcher failed: $(cat "$dir/watch.err")"
  [ "$(sed -E 's/ \[at=[0-9]+\]//' "$replies" | grep -c -F "done [key=merged-task-a]: merged task-a $url")" -eq 1 ] \
    || fail "merge-outcome-committed: self and poll reports produced duplicate merge outcomes"
  assert_no_grep "check: $state/task-a.check.sh: merged" "$state/.wake-queue" \
    "merge-outcome-committed: absorbed poll published a second outcome"
  assert_poll_absent "$state" task-a

  # Interleaving two: self publication lands but its marker commit fails. After
  # that outcome is drained, the still-armed poll must publish it again rather
  # than treating the interrupted attempt as complete and going silent.
  dir=$(make_case merge-outcome-uncommitted)
  state="$dir/home/state"
  write_task_meta "$dir" task-a
  run_check_entry "$dir" task-a "$url" >/dev/null 2>"$dir/seed.err" \
    || fail "merge-outcome-uncommitted: could not arm merge poll"
  cat >"$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
# Reject only the marker commit, not pid.tmp publication inside its lock.
case "${!#}" in
  *.pr-poll-merge-notified) exit 1 ;;
esac
exec "$FM_TEST_REAL_MV" "$@"
SH
  chmod +x "$dir/fakebin/mv"
  set +e
  FM_TEST_REAL_MV="$REAL_MV" run_merge_entry "$dir" task-a "$url" \
    >"$dir/merge.out" 2>"$dir/merge.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] \
    || fail "merge-outcome-uncommitted: landed merge was reported as failed"
  assert_grep "$url" "$state/.wake-queue" \
    "merge-outcome-uncommitted: interrupted publication emitted no outcome"
  [ ! -e "$state/task-a.pr-poll-merge-notified" ] \
    || fail "merge-outcome-uncommitted: failed marker commit was treated as complete"
  ack_watcher_cycle "$state" \
    || fail "merge-outcome-uncommitted: could not drain the first outcome"
  assert_no_grep "$url" "$state/.wake-queue" \
    "merge-outcome-uncommitted: first outcome remained queued after its drain"
  rm -f "$dir/fakebin/mv" "$state/.last-check"

  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" \
    >"$dir/watch.out" 2>"$dir/watch.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] \
    || fail "merge-outcome-uncommitted: poll retry failed: $(cat "$dir/watch.err")"
  case "$(cat "$dir/watch.out")" in
    check:*task-a.check.sh:*merged) ;;
    *) fail "merge-outcome-uncommitted: poll retry did not re-emit the outcome" ;;
  esac
  assert_grep "$url" "$state/.wake-queue" \
    "merge-outcome-uncommitted: drained outcome was not durably re-emitted"
  fm_pr_poll_merge_already_notified "$state" task-a github github.com o/r 1 \
    || fail "merge-outcome-uncommitted: successful retry did not commit the marker"
  assert_poll_absent "$state" task-a
  pass "staged self-merge and poll interleavings are never silent"
}

test_merged_poll_reports_upward_from_a_secondmate_home_once() {
  local dir state rc replies url
  url=https://github.com/o/r/pull/1
  dir=$(make_case merged-poll-upward)
  state="$dir/home/state"
  replies="$state/parent-replies.status"
  seed_secondmate_home "$dir"
  write_poll_meta "$state" task-a "$url"
  seed_canonical_poll "$dir" task-a "$url"
  add_stop_custom_check "$dir"

  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-1.out" 2> "$dir/watch-1.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "merged-poll-upward: watcher failed: $(cat "$dir/watch-1.err")"
  case "$(cat "$dir/watch-1.out")" in
    check:*task-a.check.sh:*merged) ;;
    *) fail "merged-poll-upward: the poll's own row was lost: $(cat "$dir/watch-1.out")" ;;
  esac
  assert_grep "done [key=merged-task-a]: merged task-a $url" <(sed -E 's/ \[at=[0-9]+\]//' "$replies") \
    "merged-poll-upward: a merge this home did not perform was never reported upward"
  [ "$(grep -c -F "$url" "$replies")" -eq 1 ] \
    || fail "merged-poll-upward: one detected merge produced more than one upward line"
  ack_watcher_cycle "$state" || fail "merged-poll-upward: acknowledgement failed"

  # Re-registered for the same, already-reported merge: the absorbed duplicate
  # must not tell the parent a second time either.
  seed_canonical_poll "$dir" task-a "$url"
  rm -f "$state/.last-check"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-2.out" 2> "$dir/watch-2.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "merged-poll-upward: second watcher cycle failed: $(cat "$dir/watch-2.err")"
  [ "$(grep -c -F "$url" "$replies")" -eq 1 ] \
    || fail "merged-poll-upward: an absorbed duplicate detection reported the merge again"
  pass "a merge detected by the poll is reported upward from a secondmate home exactly once"
}

test_different_merged_pr_for_same_task_is_not_absorbed() {
  local dir state rc
  dir=$(make_case different-merged-pr-not-absorbed)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/1
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/1

  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-1.out" 2> "$dir/watch-1.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "first merged watcher cycle failed: $(cat "$dir/watch-1.err")"
  case "$(cat "$dir/watch-1.out")" in
    check:*task-a.check.sh:*merged) ;;
    *) fail "first PR merge confirmation was not delivered: $(cat "$dir/watch-1.out")" ;;
  esac
  ack_watcher_cycle "$state" || fail "first PR merge confirmation acknowledgement failed"
  assert_poll_absent "$state" task-a

  write_poll_meta "$state" task-a https://github.com/o/r/pull/2
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/2
  rm -f "$state/.last-check"

  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-2.out" 2> "$dir/watch-2.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "different-PR watcher cycle failed: $(cat "$dir/watch-2.err")"
  case "$(cat "$dir/watch-2.out")" in
    check:*task-a.check.sh:*merged) ;;
    *) fail "a different PR merge was absorbed: $(cat "$dir/watch-2.out")" ;;
  esac
  grep -F "$(printf '\tcheck\tmerged-task-a-https://github.com/o/r/pull/2\t')" \
    "$state/.wake-queue" >/dev/null 2>&1 \
    || fail "the different PR merge did not create a main-blocking wake row"
  fm_pr_poll_merge_already_notified "$state" task-a github github.com o/r 2 \
    || fail "the marker was not advanced to the different PR identity"
  ! fm_pr_poll_merge_already_notified "$state" task-a github github.com o/r 1 \
    || fail "the marker still matched the superseded PR identity"
  assert_poll_absent "$state" task-a
  pass "a different merged PR for the same task gets its own first notification"
}

# A secondmate is a persistent worker, never landed work: a merge poll armed
# on its record (bin/fm-pr-check.sh refuses new ones) is residue carrying a
# relayed child's pr=. When that residue reads merged the watcher retires the
# poll silently - no merge outcome, no notified marker, no wake that could put
# the mate itself up for teardown - and leaves every lifecycle artifact whole.
test_persistent_secondmate_retirement_is_poll_only() {
  local dir state meta_before status_before registry_before endpoint_before rc provider url phase out
  for provider in github gitlab gerrit forgejo; do
  dir=$(make_case "merged-retirement-secondmate-$provider")
  state="$dir/home/state"
  case "$provider" in
    github) url=https://github.com/o/r/pull/2 ;;
    gitlab) url=https://gitlab.example/group/project/-/merge_requests/2 ;;
    gerrit) url=https://gerrit.example/c/group/project/+/2 ;;
    forgejo) url=https://forgejo.example/o/r/pulls/2 ;;
  esac
  if [ "$provider" = forgejo ]; then
    cat > "$dir/fakebin/tea" <<'SH'
#!/usr/bin/env bash
[ "${FM_TEST_TEA_FAIL:-0}" = 0 ] || exit 1
if [ "${1:-} ${2:-}" = 'login list' ]; then
  printf '[{"name":"fixture","url":"https://forgejo.example"}]\n'
elif [ "${1:-}" = api ]; then
  if [ "${FM_TEST_TEA_PULL:-open}" = merged ]; then
    printf '{"merged":true}\n'
  else
    printf '{"merged":false}\n'
  fi
fi
SH
    chmod +x "$dir/fakebin/tea"
  fi
  # Real legacy secondmate records predate expected-base state. Do not let the
  # general fixture helper silently give them a ship's destination contract.
  FM_TEST_META_EXPECTED_BASE='' fm_write_meta "$state/domain.meta" \
    'window=session:fm-domain' \
    "worktree=$dir/secondmate-home" \
    "project=$dir/project" \
    'kind=secondmate' \
    'mode=secondmate' \
    'backend=tmux' \
    "home=$dir/secondmate-home" \
    "pr=$url" \
    'pr_head=0123456789abcdef0123456789abcdef01234567'
  ! grep -Eq '^(expected_base|base_branch)=' "$state/domain.meta" \
    || fail 'legacy secondmate fixture unexpectedly has a delivery destination'
  mkdir -p "$dir/secondmate-home"
  printf 'working: persistent endpoint remains healthy\n' > "$state/domain.status"
  printf -- '- domain | scope: test | home: %s\n' "$dir/secondmate-home" > "$dir/home/data/secondmates.md"
  printf 'endpoint-alive\n' > "$dir/endpoint-sentinel"
  meta_before=$(shasum -a 256 "$state/domain.meta")
  status_before=$(shasum -a 256 "$state/domain.status")
  registry_before=$(shasum -a 256 "$dir/home/data/secondmates.md")
  endpoint_before=$(shasum -a 256 "$dir/endpoint-sentinel")
  seed_canonical_poll "$dir" domain "$url"
  add_stop_custom_check "$dir"

  for phase in open unreadable; do
    rc=0
    FM_TEST_GH_STATE=OPEN FM_TEST_GLAB_STATE=opened FM_TEST_GERRIT_STATUS=NEW \
      FM_TEST_GH_FAIL="$([ "$phase" = unreadable ] && printf 1 || printf 0)" \
      FM_TEST_GLAB_FAIL="$([ "$phase" = unreadable ] && printf 1 || printf 0)" \
      FM_TEST_GERRIT_FAIL="$([ "$phase" = unreadable ] && printf 1 || printf 0)" \
      FM_TEST_TEA_FAIL="$([ "$phase" = unreadable ] && printf 1 || printf 0)" \
      run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/$phase.out" 2> "$dir/$phase.err" || rc=$?
    [ "$rc" = 0 ] || fail "$provider secondmate $phase watcher failed"
    assert_grep 'z-stop.check.sh' "$dir/$phase.out" "$provider secondmate $phase poll produced a recovery wake"
    assert_present "$state/domain.pr-poll" "$provider secondmate $phase poll was prematurely retired"
    assert_absent "$state/domain.pr-base-notified" "$provider secondmate $phase poll recorded an unrecoverable base notice"
    assert_no_grep 'domain.check.sh' "$state/.wake-queue" "$provider secondmate $phase poll queued a claim"
    ack_watcher_cycle "$state" || fail 'could not acknowledge secondmate control cycle'
  done
  set +e
  FM_TEST_BASE='' FM_TEST_GH_STATE=MERGED FM_TEST_GLAB_STATE=merged \
    FM_TEST_GERRIT_STATUS=MERGED FM_TEST_TEA_PULL=merged \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "persistent secondmate merged watcher failed: $(cat "$dir/watch.err")"
  case "$(cat "$dir/watch.out")" in
    check:*z-stop.check.sh:*stop-cycle) ;;
    *) fail "a secondmate's merged poll woke the watcher instead of retiring silently: $(cat "$dir/watch.out")" ;;
  esac
  assert_poll_absent "$state" domain
  [ ! -e "$state/domain.pr-poll-merge-notified" ] \
    || fail "a secondmate's retired poll recorded a merge notification"
  ! grep -F 'merged-domain-' "$state/.wake-queue" >/dev/null 2>&1 \
    || fail "a secondmate's merged poll queued a landed-work wake"
  ! grep -F 'domain.check.sh' "$state/.wake-queue" >/dev/null 2>&1 \
    || fail "a secondmate's merged poll queued a check wake"
  [ "$(shasum -a 256 "$state/domain.meta")" = "$meta_before" ] || fail "retirement changed secondmate metadata"
  [ "$(shasum -a 256 "$state/domain.status")" = "$status_before" ] || fail "retirement changed secondmate status"
  [ "$(shasum -a 256 "$dir/home/data/secondmates.md")" = "$registry_before" ] || fail "retirement changed secondmate registry"
  [ "$(shasum -a 256 "$dir/endpoint-sentinel")" = "$endpoint_before" ] || fail "retirement changed secondmate endpoint evidence"
  [ -d "$dir/secondmate-home" ] || fail "retirement removed the persistent secondmate home"
  assert_absent "$state/domain.pr-base-notified" "$provider retirement recorded a base notice"
  done
  dir=$(make_case retirement-only-refuses-ship)
  write_task_meta "$dir"
  out=$(FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_STATE=MERGED PATH="$dir/fakebin:$BASE_PATH" \
    bash "$POLL" --retire-secondmate github https://github.com/o/r/pull/1 github.com o/r 1 "$dir/home/state/task-a.meta")
  [ -z "$out" ] || fail 'ship used the secondmate-only retirement entrypoint'
  [ ! -s "$dir/gh.log" ] || fail 'secondmate-only retirement looked up a ship PR'
  pass "a merged poll on a persistent secondmate retires silently: no outcome, marker, or wake, and every lifecycle artifact preserved"
}

test_retirement_crash_recovery() {
  local dir state rc raw_count drain_count historical_poll

  dir=$(make_case retirement-after-queue)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/3
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/3
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_wake_append check "$2" "$3"' _ \
    "$ROOT/bin/fm-wake-lib.sh" "$state/task-a.check.sh" "check: $state/task-a.check.sh: merged" \
    || fail "could not seed post-queue crash"
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/recovery.out" 2> "$dir/recovery.err" \
    || fail "post-queue crash recovery wake failed: $(cat "$dir/recovery.err")"
  grep -F 'check: rearm-resurface' "$dir/recovery.out" >/dev/null \
    || fail "post-queue crash did not surface its durable recovery first"
  ack_watcher_cycle "$state" || fail "post-queue crash recovery acknowledgement failed"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "post-queue retry watcher failed: $(cat "$dir/watch.err")"
  assert_poll_absent "$state" task-a
  raw_count=$(grep -cF "$(printf '\tcheck\tmerged-task-a-https://github.com/o/r/pull/3\t')" \
    "$state/.wake-queue" || true)
  [ "$raw_count" -eq 1 ] || fail "post-queue retry did not publish exactly one new terminal row"
  FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-wake-drain.sh" > "$dir/drain.out" 2>/dev/null
  drain_count=$(grep -cF "$(printf '\tcheck\tmerged-task-a-https://github.com/o/r/pull/3\t')" \
    "$dir/drain.out" || true)
  [ "$drain_count" -eq 1 ] || fail "same-key crash retry rows did not deduplicate at drain"

  dir=$(make_case retirement-after-receipt)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/4
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/4
  fm_pr_poll_snapshot_capture "$state" task-a "$POLL" || fail "could not snapshot receipt crash fixture"
  fm_pr_poll_retirement_publish "$state" task-a "$POLL" merged || fail "could not publish crash receipt"
  add_stop_custom_check "$dir"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/restart.out" 2> "$dir/restart.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "receipt recovery watcher failed: $(cat "$dir/restart.err")"
  assert_poll_absent "$state" task-a
  ! grep -F 'task-a.check.sh: merged' "$dir/restart.out" >/dev/null || fail "receipt recovery duplicated the terminal wake"

  dir=$(make_case retirement-after-check-removal)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/5
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/5
  fm_pr_poll_snapshot_capture "$state" task-a "$POLL" || fail "could not snapshot partial removal fixture"
  fm_pr_poll_retirement_publish "$state" task-a "$POLL" merged || fail "could not publish partial removal receipt"
  rm -f "$state/task-a.check.sh"
  add_stop_custom_check "$dir"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/restart.out" 2> "$dir/restart.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "post-check-removal restart failed: $(cat "$dir/restart.err")"
  case "$(cat "$dir/restart.out")" in check:*z-stop.check.sh:*stop-cycle) ;; *) fail "post-check-removal restart did not reach the control check" ;; esac
  assert_poll_absent "$state" task-a
  fm_pr_poll_retirement_recover_one "$state" task-a "$POLL" || fail "completed retirement was not idempotent"

  dir=$(make_case retirement-after-registration-removal)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/5
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/5
  fm_pr_poll_snapshot_capture "$state" task-a "$POLL" || fail "could not snapshot sidecar-removal fixture"
  fm_pr_poll_retirement_publish "$state" task-a "$POLL" merged || fail "could not publish sidecar-removal receipt"
  rm -f "$state/task-a.check.sh" "$state/task-a.pr-poll-registration"
  add_stop_custom_check "$dir"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/restart.out" 2> "$dir/restart.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "post-registration-removal restart failed: $(cat "$dir/restart.err")"
  case "$(cat "$dir/restart.out")" in check:*z-stop.check.sh:*stop-cycle) ;; *) fail "post-registration-removal restart did not reach the control check" ;; esac
  assert_poll_absent "$state" task-a

  dir=$(make_case retirement-before-receipt-removal)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/5
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/5
  fm_pr_poll_snapshot_capture "$state" task-a "$POLL" || fail "could not snapshot receipt-only fixture"
  fm_pr_poll_retirement_publish "$state" task-a "$POLL" merged || fail "could not publish receipt-only fixture"
  rm -f "$state/task-a.check.sh" "$state/task-a.pr-poll-registration" "$state/task-a.pr-poll"
  add_stop_custom_check "$dir"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/restart.out" 2> "$dir/restart.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "receipt-only restart failed: $(cat "$dir/restart.err")"
  case "$(cat "$dir/restart.out")" in check:*z-stop.check.sh:*stop-cycle) ;; *) fail "receipt-only restart did not reach the control check" ;; esac
  assert_poll_absent "$state" task-a

  dir=$(make_case retirement-after-template-update)
  state="$dir/home/state"
  historical_poll="$dir/historical-fm-pr-poll.sh"
  cp "$POLL" "$historical_poll"
  printf '\n' >> "$historical_poll"
  chmod 0600 "$historical_poll"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/22
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/22 "$historical_poll"
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_wake_append check "$2" "$3"' _ \
    "$ROOT/bin/fm-wake-lib.sh" "$state/task-a.check.sh" "check: $state/task-a.check.sh: merged" \
    || fail "could not seed pre-update terminal wake"
  fm_pr_poll_snapshot_capture "$state" task-a "$historical_poll" \
    || fail "could not snapshot pre-update retirement fixture"
  fm_pr_poll_retirement_publish "$state" task-a "$historical_poll" merged \
    || fail "could not publish pre-update retirement receipt"
  add_stop_custom_check "$dir"
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/template-recovery.out" 2> "$dir/template-recovery.err" \
    || fail "template-update recovery wake failed: $(cat "$dir/template-recovery.err")"
  grep -F 'check: rearm-resurface' "$dir/template-recovery.out" >/dev/null \
    || fail "template-update recovery did not surface its durable wake first"
  ack_watcher_cycle "$state" || fail "template-update recovery acknowledgement failed"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/restart.out" 2> "$dir/restart.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "template-update recovery watcher failed: $(cat "$dir/restart.err")"
  case "$(cat "$dir/restart.out")" in check:*z-stop.check.sh:*stop-cycle) ;; *) fail "template-update recovery did not reach the control check" ;; esac
  [ ! -s "$dir/gh.log" ] || fail "template-update migration rebuilt and queried the retired poll"
  ! grep "$(printf '\tcheck\ttask-a.check.sh\t')" "$state/.wake-queue" >/dev/null 2>&1 \
    || fail "template-update recovery left the handled terminal wake queued"
  assert_poll_absent "$state" task-a
  pass "queue, receipt, and every fixed-path removal crash point recover without loss or repeated execution"
}

test_external_merge_transition_retires_only_terminal_poll() {
  local dir state before rc label
  dir=$(make_case external-merge-transition)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/19
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/19
  add_stop_custom_check "$dir"
  before=$(poll_artifact_snapshot "$state" task-a)

  for label in open-green open-red closed-unmerged forge-error malformed; do
    rm -f "$state/.last-check"
    set +e
    case "$label" in
      open-green|open-red)
        FM_TEST_GH_STATE=OPEN run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/$label.out" 2> "$dir/$label.err"
        ;;
      closed-unmerged)
        FM_TEST_GH_STATE=CLOSED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/$label.out" 2> "$dir/$label.err"
        ;;
      forge-error)
        FM_TEST_GH_FAIL=1 run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/$label.out" 2> "$dir/$label.err"
        ;;
      malformed)
        FM_TEST_GH_STATE=NOT_A_FORGE_STATE run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/$label.out" 2> "$dir/$label.err"
        ;;
    esac
    rc=$?
    set -e
    [ "$rc" -eq 0 ] || fail "$label watcher cycle failed: $(cat "$dir/$label.err")"
    case "$(cat "$dir/$label.out")" in check:*z-stop.check.sh:*stop-cycle) ;; *) fail "$label did not reach the control check" ;; esac
    [ "$(poll_artifact_snapshot "$state" task-a)" = "$before" ] || fail "$label changed the armed poll"
    ack_watcher_cycle "$state" || fail "$label control wake acknowledgement failed"
  done

  rm -f "$state/z-stop.check.sh" "$state/z-stop.check-trust" "$state/.last-check"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/merged.out" 2> "$dir/merged.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "external merged transition failed: $(cat "$dir/merged.err")"
  case "$(cat "$dir/merged.out")" in check:*task-a.check.sh:*merged) ;; *) fail "external merge did not preserve its notification" ;; esac
  assert_poll_absent "$state" task-a
  pass "open/red, closed-unmerged, malformed, and forge errors remain armed until an exact merged transition"
}

test_retirement_refuses_replacement_and_nonterminal_results() {
  local dir state before rc replacement_check replacement_data replacement_registration replacement_meta
  local historical_poll current_poll
  dir=$(make_case retirement-replacement)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/6
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/6
  fm_pr_poll_snapshot_capture "$state" task-a "$POLL" || fail "could not snapshot replacement fixture"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/7
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/7
  before=$(state_snapshot "$state")
  fm_pr_poll_retirement_publish "$state" task-a "$POLL" merged \
    && fail "stale terminal snapshot retired a replacement poll"
  [ "$(state_snapshot "$state")" = "$before" ] || fail "snapshot mismatch changed replacement artifacts"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "replacement poll was not left canonical"

  fm_pr_poll_snapshot_capture "$state" task-a "$POLL" || fail "could not snapshot nonterminal fixture"
  for result in OPEN CLOSED ERROR 'merged extra'; do
    fm_pr_poll_retirement_publish "$state" task-a "$POLL" "$result" \
      && fail "nonterminal result '$result' received retirement authority"
  done
  [ "$(state_snapshot "$state")" = "$before" ] || fail "nonterminal result changed canonical artifacts"

  printf '# tamper\n' >> "$state/task-a.check.sh"
  before=$(state_snapshot "$state")
  fm_pr_poll_retirement_publish "$state" task-a "$POLL" merged \
    && fail "tampered check received a retirement receipt"
  [ "$(state_snapshot "$state")" = "$before" ] || fail "tampered retirement attempt changed state"

  dir=$(make_case retirement-rearm-race)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/20
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/20
  fm_pr_poll_snapshot_capture "$state" task-a "$POLL" || fail "could not snapshot rearm-race fixture"
  fm_pr_poll_retirement_publish "$state" task-a "$POLL" merged || fail "could not publish rearm-race receipt"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/21
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/21
  replacement_check=$(shasum -a 256 "$state/task-a.check.sh")
  replacement_data=$(shasum -a 256 "$state/task-a.pr-poll")
  replacement_registration=$(shasum -a 256 "$state/task-a.pr-poll-registration")
  replacement_meta=$(shasum -a 256 "$state/task-a.meta")
  fm_pr_poll_retirement_recover_one "$state" task-a "$POLL" || fail "stale receipt did not yield to a canonical replacement"
  [ ! -e "$state/task-a.pr-poll-retirement" ] || fail "stale receipt survived canonical replacement recovery"
  [ "$(shasum -a 256 "$state/task-a.check.sh")" = "$replacement_check" ] || fail "stale receipt changed replacement check"
  [ "$(shasum -a 256 "$state/task-a.pr-poll")" = "$replacement_data" ] || fail "stale receipt changed replacement data"
  [ "$(shasum -a 256 "$state/task-a.pr-poll-registration")" = "$replacement_registration" ] || fail "stale receipt changed replacement registration"
  [ "$(shasum -a 256 "$state/task-a.meta")" = "$replacement_meta" ] || fail "stale receipt changed replacement metadata"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "replacement poll lost canonical provenance"

  dir=$(make_case retirement-template-update-rearm-race)
  state="$dir/home/state"
  historical_poll="$dir/historical-fm-pr-poll.sh"
  current_poll="$dir/current-fm-pr-poll.sh"
  cp "$POLL" "$historical_poll"
  cp "$POLL" "$current_poll"
  printf '\n' >> "$current_poll"
  chmod 0600 "$historical_poll" "$current_poll"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/23
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/23 "$historical_poll"
  fm_pr_poll_snapshot_capture "$state" task-a "$historical_poll" \
    || fail "could not snapshot pre-update rearm fixture"
  fm_pr_poll_retirement_publish "$state" task-a "$historical_poll" merged \
    || fail "could not publish pre-update rearm receipt"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/24
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/24 "$current_poll"
  replacement_check=$(shasum -a 256 "$state/task-a.check.sh")
  replacement_data=$(shasum -a 256 "$state/task-a.pr-poll")
  replacement_registration=$(shasum -a 256 "$state/task-a.pr-poll-registration")
  replacement_meta=$(shasum -a 256 "$state/task-a.meta")
  fm_pr_poll_retirement_recover_one "$state" task-a "$current_poll" \
    || fail "template update blocked stale receipt recovery"
  [ ! -e "$state/task-a.pr-poll-retirement" ] || fail "pre-update receipt survived canonical replacement recovery"
  [ "$(shasum -a 256 "$state/task-a.check.sh")" = "$replacement_check" ] || fail "pre-update receipt changed replacement check"
  [ "$(shasum -a 256 "$state/task-a.pr-poll")" = "$replacement_data" ] || fail "pre-update receipt changed replacement data"
  [ "$(shasum -a 256 "$state/task-a.pr-poll-registration")" = "$replacement_registration" ] || fail "pre-update receipt changed replacement registration"
  [ "$(shasum -a 256 "$state/task-a.meta")" = "$replacement_meta" ] || fail "pre-update receipt changed replacement metadata"
  fm_pr_poll_artifacts_valid "$state" task-a "$current_poll" || fail "updated replacement poll lost canonical provenance"

  dir=$(make_case custom-merged-not-retired)
  state="$dir/home/state"
  printf '#!/usr/bin/env bash\nprintf "merged\\n"\n' > "$state/custom.check.sh"
  chmod 0700 "$state/custom.check.sh"
  FM_HOME="$dir/home" "$REGISTER" custom >/dev/null || fail "could not register merged custom check"
  set +e
  run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/custom.out" 2> "$dir/custom.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "merged custom watcher failed: $(cat "$dir/custom.err")"
  [ -f "$state/custom.check.sh" ] && [ -f "$state/custom.check-trust" ] \
    || fail "custom merged output was retired as a PR poll"
  [ ! -e "$state/custom.pr-poll-retirement" ] || fail "custom check received a PR receipt"
  pass "replacement, nonterminal, tampered, and custom results receive no deletion authority"
}

test_retirement_queue_failure_and_receipt_tampering() {
  local dir state before rc external
  dir=$(make_case retirement-queue-failure)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/8
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/8
  # Fail sequence publication without making the queue itself look non-empty:
  # a directory at .wake-queue would now (correctly) trigger re-arm recovery
  # before the poll runs, so it no longer exercises the terminal append path.
  mkdir "$state/.wake-queue.seq"
  before=$(poll_artifact_snapshot "$state" task-a)
  set +e
  FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_STATE=MERGED \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "watcher retired despite queue publication failure"
  [ -s "$dir/gh.log" ] || fail "queue failure fixture did not reach the authenticated poll"
  [ "$(poll_artifact_snapshot "$state" task-a)" = "$before" ] || fail "queue failure changed poll artifacts"
  [ ! -e "$state/task-a.pr-poll-retirement" ] || fail "queue failure published a receipt"

  dir=$(make_case retirement-receipt-tamper)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/9
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/9
  fm_pr_poll_snapshot_capture "$state" task-a "$POLL" || fail "could not snapshot receipt tamper fixture"
  fm_pr_poll_retirement_publish "$state" task-a "$POLL" merged || fail "could not publish receipt tamper fixture"
  printf 'extra\n' >> "$state/task-a.pr-poll-retirement"
  before=$(state_snapshot "$state")
  fm_pr_poll_retirement_recover_one "$state" task-a "$POLL" \
    && fail "malformed receipt authorized poll deletion"
  [ "$(state_snapshot "$state")" = "$before" ] || fail "malformed receipt changed poll state"
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/10 > "$dir/rearm.out" 2> "$dir/rearm.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "rearm accepted an invalid pending retirement receipt"
  [ "$(cat "$dir/rearm.err")" = 'error: pending PR poll retirement could not be validated' ] \
    || fail "rearm did not report the invalid pending receipt"
  [ "$(state_snapshot "$state")" = "$before" ] || fail "refused rearm changed poll state"

  rm -f "$state/task-a.pr-poll-retirement"
  external="$dir/external-receipt"
  printf 'external\n' > "$external"
  ln -s "$external" "$state/task-a.pr-poll-retirement"
  before=$(state_snapshot "$state")
  fm_pr_poll_retirement_recover_one "$state" task-a "$POLL" \
    && fail "receipt symlink authorized poll deletion"
  [ "$(state_snapshot "$state")" = "$before" ] || fail "receipt symlink changed poll state"
  [ "$(cat "$external")" = external ] || fail "receipt symlink target was changed"
  pass "queue failure and untrusted receipts preserve canonical poll evidence"
}

test_gitlab_merged_poll_retires() {
  local dir state url rc
  dir=$(make_case gitlab-merged-retirement)
  state="$dir/home/state"
  url=https://gitlab.example/group/subgroup/project/-/merge_requests/17
  write_poll_meta "$state" task-a "$url"
  seed_canonical_poll "$dir" task-a "$url"
  set +e
  FM_TEST_GLAB_STATE=merged run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "GitLab merged retirement watcher failed: $(cat "$dir/watch.err")"
  case "$(cat "$dir/watch.out")" in check:*task-a.check.sh:*merged) ;; *) fail "GitLab merged wake was missing" ;; esac
  assert_poll_absent "$state" task-a
  grep -qxF "pr=$url" "$state/task-a.meta" || fail "GitLab retirement removed canonical metadata"
  pass "GitHub and GitLab exact merged results share one retirement path"
}

# --- poll-path merge authority ----------------------------------------------

write_away_record() {  # <dir> [<fm-afk-contract.sh enter args>...]
  local dir=$1
  shift
  FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" \
    "$ROOT/bin/fm-afk-contract.sh" enter "$@" >/dev/null \
    || fail "could not enter an away-posture record"
}

archive_away_record() {  # <dir>
  FM_HOME="$1/home" FM_STATE_OVERRIDE="$1/home/state" \
    "$ROOT/bin/fm-afk-contract.sh" archive >/dev/null \
    || fail "could not archive the away-posture record"
}

# The durable queue is TSV (epoch, sequence, kind, key, payload).
merged_ledger_row() {  # <state> <task-id>
  awk -F'\t' -v prefix="check: merge landed: $2 " \
    'index($5, prefix) == 1 { print $5 }' "$1/.wake-queue"
}

# Arming also registers the contributions observer, whose poll runs a full fleet
# snapshot on every watcher check cycle. No case here exercises it (its own
# suite does), so a case retires it before a bounded merged-poll run instead of
# charging that work to the run's hang guard. Only ever call this while no
# watcher runs, because a check removed mid-cycle is reported as rejected.
retire_contributions_observer() {  # <dir>
  FM_HOME="$1/home" "$ROOT/bin/fm-check-unregister.sh" contributions >/dev/null \
    || fail "could not retire the contributions observer"
}

run_merged_poll_cycle() {  # <dir>
  local dir=$1 rc=0
  retire_contributions_observer "$dir"
  add_stop_custom_check "$dir"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" \
    > "$dir/watch.out" 2> "$dir/watch.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "merged poll watcher failed: $(cat "$dir/watch.err")"
}

queue_merge() {  # <dir> <url>
  local dir=$1 url=$2 rc=0
  set +e
  FM_TEST_GH_GRAPHQL_STATE=OPEN FM_TEST_GH_GRAPHQL_MERGED=false \
    FM_TEST_GH_GRAPHQL_QUEUED=true \
    run_merge_entry "$dir" task-a "$url" > "$dir/merge.out" 2> "$dir/merge.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "queued merge failed: $(cat "$dir/merge.err")"
  assert_grep "is queued" "$dir/merge.out" "the forge did not queue the merge"
  [ -f "$dir/home/state/task-a.merge-authority" ] \
    || fail "the accepted queued merge did not persist its authority"
}

test_merged_poll_row_carries_the_merge_authority() {
  local dir state url expected posture
  url=https://github.com/o/r/pull/1

  # Both a yolo=on task and an ordinary one merge under the record's away
  # authority; the words model retired the per-task grant and the yolo tag.
  for posture in yolo words; do
    dir=$(make_case "queued-merge-authority-$posture")
    state="$dir/home/state"
    write_task_meta "$dir" task-a
    if [ "$posture" = yolo ]; then
      printf 'yolo=on\n' >> "$state/task-a.meta"
      write_away_record "$dir"
    else
      write_away_record "$dir" --words 'merge task-a when green'
    fi
    expected=away
    run_check_entry "$dir" task-a "$url" >/dev/null 2> "$dir/seed.err" \
      || fail "$posture: could not arm the merge poll"
    queue_merge "$dir" "$url"
    archive_away_record "$dir"
    run_merged_poll_cycle "$dir"
    [ "$(merged_ledger_row "$state" task-a)" = "check: merge landed: task-a $url $expected" ] \
      || fail "$posture: archived posture lost persisted authority: $(merged_ledger_row "$state" task-a)"
    [ ! -e "$state/task-a.merge-authority" ] \
      || fail "$posture: published merge left its authority record behind"
  done

  pass "queued merges retain their away authority after captain return"
}

test_merged_poll_row_names_no_authority_when_no_record_grants_one() {
  local dir state url
  url=https://github.com/o/r/pull/1

  dir=$(make_case queued-merge-authority-attended)
  state="$dir/home/state"
  write_task_meta "$dir" task-a
  run_check_entry "$dir" task-a "$url" >/dev/null 2> "$dir/seed.err" \
    || fail "attended: could not arm the merge poll"
  queue_merge "$dir" "$url"
  run_merged_poll_cycle "$dir"
  [ "$(merged_ledger_row "$state" task-a)" = "check: merge landed: task-a $url" ] \
    || fail "attended queued merge was tagged: $(merged_ledger_row "$state" task-a)"

  dir=$(make_case merged-poll-authority-external)
  state="$dir/home/state"
  write_poll_meta "$state" task-a "$url" yolo=on
  write_away_record "$dir"
  seed_canonical_poll "$dir" task-a "$url"
  run_merged_poll_cycle "$dir"
  [ "$(merged_ledger_row "$state" task-a)" = "check: merge landed: task-a $url external" ] \
    || fail "external merge was attributed from live away posture: $(merged_ledger_row "$state" task-a)"
  assert_poll_absent "$state" task-a

  pass "poll distinguishes attended authorization from external landing"
}

test_authority_persistence_refuses_rebound_metadata() {
  local dir state url_a url_b rc
  url_a=https://github.com/o/r/pull/1
  url_b=https://github.com/o/r/pull/2
  dir=$(make_case merge-authority-rebound-metadata)
  state="$dir/home/state"
  write_task_meta "$dir" task-a
  run_check_entry "$dir" task-a "$url_a" >/dev/null 2> "$dir/seed.err" \
    || fail "rebind: could not arm the original poll"
  # The hook runs inside the merge, which holds the task control lock, so it
  # re-records the way a lock holder does rather than waiting on its parent.
  cat > "$dir/rebind.sh" <<SH
#!/usr/bin/env bash
FM_PR_CHECK_MERGE=1 FM_TEST_JQ="$REAL_JQ" "$PR_CHECK" task-a "$url_b" >/dev/null
SH
  chmod +x "$dir/rebind.sh"
  set +e
  FM_TEST_GH_MERGE_HOOK="$dir/rebind.sh" \
    FM_TEST_GH_GRAPHQL_STATE=OPEN FM_TEST_GH_GRAPHQL_MERGED=false \
    FM_TEST_GH_GRAPHQL_QUEUED=true \
    run_merge_entry "$dir" task-a "$url_a" > "$dir/merge.out" 2> "$dir/merge.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "rebind: accepted merge persisted against rebound metadata"
  grep -qxF "pr=$url_b" "$state/task-a.meta" \
    || fail "rebind: merge hook did not replace the canonical identity"
  [ ! -e "$state/task-a.merge-authority" ] \
    || fail "rebind: authority was published for the wrong canonical identity"
  pass "accepted merge authority refuses rebound task metadata"
}

test_authority_persists_before_control_unlock() {
  local dir state url
  url=https://github.com/o/r/pull/1
  dir=$(make_case merge-authority-control-lock)
  state="$dir/home/state"
  write_task_meta "$dir" task-a
  run_check_entry "$dir" task-a "$url" >/dev/null 2> "$dir/seed.err" \
    || fail "control lock: could not arm the merge poll"
  cat > "$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *"task-a.merge-authority "*)
    [ -d "$FM_TEST_CONTROL_LOCK" ] || exit 91
    ;;
esac
exec "$FM_TEST_REAL_MV" "$@"
SH
  chmod +x "$dir/fakebin/mv"
  FM_TEST_CONTROL_LOCK="$state/.control-task-a.lock" FM_TEST_REAL_MV="$REAL_MV" \
    queue_merge "$dir" "$url"
  pass "accepted merge authority persists under the lifecycle lock"
}

test_teardown_cannot_race_authority_consumption() {
  local dir state url watcher_pid rc i
  url=https://github.com/o/r/pull/1
  dir=$(make_case merge-authority-teardown-race)
  state="$dir/home/state"
  fm_write_meta "$state/task-a.meta" \
    'window=firstmate:fm-task-a' \
    'endpoint_task_id=task-a' \
    "worktree=$dir/wt" \
    "project=$dir/project" \
    'kind=ship' \
    'mode=no-mistakes' \
    'yolo=on'
  write_away_record "$dir"
  run_check_entry "$dir" task-a "$url" >/dev/null 2> "$dir/seed.err" \
    || fail "teardown race: could not arm the merge poll"
  queue_merge "$dir" "$url"
  archive_away_record "$dir"
  FM_TEST_GH_STATE_STARTED="$dir/poll-started" FM_TEST_GH_STATE=MERGED \
    FM_TEST_GH_SLEEP=0.5 FM_TEST_CHECK_TIMEOUT=3 \
    run_watcher_bounded "$dir/home" "$dir/fakebin" \
      > "$dir/watch.out" 2> "$dir/watch.err" &
  watcher_pid=$!
  i=0
  while [ ! -e "$dir/poll-started" ]; do
    sleep 0.01
    i=$((i + 1))
    if [ "$i" -ge 500 ]; then
      kill "$watcher_pid" 2>/dev/null || true
      wait "$watcher_pid" 2>/dev/null || true
      fail "teardown race: watcher did not begin its validated poll"
    fi
  done
  set +e
  FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" PATH="$dir/fakebin:$BASE_PATH" \
    "$TEARDOWN" task-a --force > "$dir/teardown.out" 2> "$dir/teardown.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "teardown race: cleanup crossed the active poll transaction"
  [ -f "$state/task-a.merge-authority" ] \
    || fail "teardown race: refused cleanup removed persisted authority"
  rc=0
  wait "$watcher_pid" || rc=$?
  [ "$rc" -eq 0 ] || fail "teardown race: watcher failed with $rc: $(cat "$dir/watch.err")"
  [ "$(merged_ledger_row "$state" task-a)" = "check: merge landed: task-a $url away" ] \
    || fail "teardown race: concurrent cleanup downgraded the merge authority"
  pass "teardown cannot race merged-poll authority consumption"
}

test_authority_retirement_preserves_replacement() {
  local dir state url_a url_b rc merge_pid
  url_a=https://github.com/o/r/pull/1
  url_b=https://github.com/o/r/pull/2
  dir=$(make_case merge-authority-retirement-replacement)
  state="$dir/home/state"
  write_task_meta "$dir" task-a
  run_check_entry "$dir" task-a "$url_a" >/dev/null 2> "$dir/seed.err" \
    || fail "replacement: could not arm the original poll"
  queue_merge "$dir" "$url_a"
  # The replacement runs inside the watcher, whose environment names the real
  # firstmate root, so restore the fixture root every other arming here uses.
  # The watcher holds the task control lock here, so the re-arm re-records the
  # way a lock holder does rather than waiting on its parent.
  cat > "$dir/replace-authority.sh" <<SH
#!/usr/bin/env bash
export FM_ROOT_OVERRIDE="$dir/root" FM_TEST_GUARD_LOG="$dir/guard.log" FM_TEST_JQ="$REAL_JQ"
FM_PR_CHECK_MERGE=1 "$PR_CHECK" task-a "$url_b" >/dev/null
(
  FM_TEST_GH_GRAPHQL_STATE=OPEN FM_TEST_GH_GRAPHQL_MERGED=false \\
  FM_TEST_GH_GRAPHQL_QUEUED=true \\
  "$PR_MERGE" task-a "$url_b" > "$dir/replacement-merge.out" 2> "$dir/replacement-merge.err"
  printf '%s\n' \$? > "$dir/replacement-merge.rc"
) &
printf '%s\n' "\$!" > "$dir/replacement-merge.pid"
SH
  chmod +x "$dir/replace-authority.sh"
  # The watcher is held inside this mv while the replacement re-arms, so that
  # work pauses the watcher's hang guard.
  cat > "$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
"$FM_TEST_REAL_MV" "$@" || exit $?
case " $* " in
  *"task-a.pr-poll-merge-notified "*)
    if [ ! -e "$FM_TEST_REPLACEMENT_RAN" ]; then
      : > "$FM_TEST_REPLACEMENT_RAN"
      : > "$FM_TEST_WATCH_BOUND_PAUSE"
      "$FM_TEST_REPLACEMENT_SCRIPT"
      rm -f "$FM_TEST_WATCH_BOUND_PAUSE"
    fi
    ;;
esac
SH
  chmod +x "$dir/fakebin/mv"
  retire_contributions_observer "$dir"
  add_stop_custom_check "$dir"
  set +e
  FM_TEST_REAL_MV="$REAL_MV" FM_TEST_REPLACEMENT_RAN="$dir/replacement-ran" \
    FM_TEST_REPLACEMENT_SCRIPT="$dir/replace-authority.sh" \
    FM_TEST_WATCH_BOUND_PAUSE="$dir/replacement-in-flight" \
    FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" \
      > "$dir/watch-a.out" 2> "$dir/watch-a.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "replacement: original poll failed: $(cat "$dir/watch-a.err")"
  # The replacement merge was started from inside the watcher, so it is not
  # this shell's child; wait on its recorded process like any merge run here.
  merge_pid=$(cat "$dir/replacement-merge.pid" 2>/dev/null) \
    || fail "replacement: serialized replacement merge was not started"
  while process_is_live_non_zombie "$merge_pid"; do
    sleep 0.01
  done
  [ -e "$dir/replacement-merge.rc" ] || fail "replacement: serialized replacement merge did not finish"
  [ "$(cat "$dir/replacement-merge.rc")" -eq 0 ] \
    || fail "replacement: serialized replacement merge failed: $(cat "$dir/replacement-merge.err")"
  [ -f "$state/task-a.merge-authority" ] \
    || fail "replacement: original poll retirement deleted the replacement authority"
  grep -qxF "pr=$url_b" "$state/task-a.meta" \
    || fail "replacement: replacement poll was not armed"
  ack_watcher_cycle "$state" || fail "replacement: could not acknowledge the original wake"
  rm -f "$dir/fakebin/mv" "$state/.last-check"
  run_merged_poll_cycle "$dir"
  awk -F'\t' -v expected="check: merge landed: task-a $url_b" \
    '$5 == expected { found=1 } END { exit !found }' "$state/.wake-queue" \
    || fail "replacement: replacement merge lost its attended authority"
  pass "poll retirement preserves a replacement authority record"
}

# A volume remount can renumber the state filesystem's st_dev while every inode
# and byte stays put, as APFS does across a reboot. This rewrites a published
# registration's recorded device the way that leaves it, changing no other
# byte. <which> is both, data, or check.
shift_registration_device() {  # <state> <id> [both|data|check]
  local state=$1 id=$2 which=${3:-both} registration device shifted tmp
  registration="$state/$id.pr-poll-registration"
  device=$(fm_pr_file_device "$state") || fail "could not read the state device"
  shifted=$((device + 1))
  tmp=$(mktemp "$state/.test-shifted-registration.XXXXXX") || fail "could not stage a shifted registration"
  awk -v live="$device" -v shifted="$shifted" -v which="$which" '
    (NR == 10 && which != "check") || (NR == 11 && which != "data") { sub("^" live ":", shifted ":") }
    { print }
  ' "$registration" > "$tmp" || fail "could not shift the registration device"
  chmod 0600 "$tmp"
  mv -f -- "$tmp" "$registration"
  case "$which" in
    both|data) [ "$(sed -n 10p "$registration")" = "$shifted:$(fm_pr_file_inode "$state/$id.pr-poll")" ] \
      || fail "shifted fixture did not move only the recorded sidecar device" ;;
  esac
  case "$which" in
    both|check) [ "$(sed -n 11p "$registration")" = "$shifted:$(fm_pr_file_inode "$state/$id.check.sh")" ] \
      || fail "shifted fixture did not move only the recorded check device" ;;
  esac
}

test_registered_poll_survives_template_update_and_relaunch() {
  local scenario dir state historical_poll registration_hash rc
  for scenario in template-update relaunch combined; do
    dir=$(make_case "registered-poll-$scenario")
    state="$dir/home/state"
    historical_poll="$dir/historical-fm-pr-poll.sh"
    if [ "$scenario" = relaunch ]; then
      cp "$POLL" "$historical_poll"
    else
      # An older generation may contain different code. It must never execute:
      # the watcher dispatches the current repository poll with validated data.
      # The stub's whole body is reachable, so a mistaken execution of the
      # registered copy writes the marker, reports a non-merged result, and
      # reaches no forge instead of passing on the current poll's behaviour.
      cat > "$historical_poll" <<SH
#!/usr/bin/env bash
printf 'historical poll executed\\n' > '$dir/sidecar-executed'
printf 'historical-generation\\n'
SH
    fi
    write_poll_meta "$state" task-a https://github.com/o/r/pull/1
    seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/1 "$historical_poll"
    if [ "$scenario" != template-update ]; then
      printf 'control_relaunch_tx=114614.20261024T230110Z.26328\n' >> "$state/task-a.meta"
    fi
    if [ "$scenario" != relaunch ]; then
      ! cmp -s "$POLL" "$state/task-a.check.sh" || fail "$scenario did not change the template"
    fi
    fm_pr_poll_snapshot_capture "$state" task-a "$POLL" \
      || fail "$scenario rejected an intact registered generation"
    fm_pr_poll_snapshot_matches "$state" task-a "$POLL" \
      || fail "$scenario lost its registered snapshot"
    # A cycle that sees no merge must leave the authenticated generation armed
    # instead of revoking it for diverging from the updated template.
    add_stop_custom_check "$dir"
    rc=0
    FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_STATE=OPEN \
      run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-open.out" 2> "$dir/watch-open.err" || rc=$?
    [ "$rc" -eq 0 ] || fail "$scenario open watcher failed: $(cat "$dir/watch-open.err")"
    ! grep -F 'rejected unauthenticated state checks' "$dir/watch-open.out" >/dev/null \
      || fail "$scenario revoked an intact generation before its merge: $(cat "$dir/watch-open.out")"
    case "$(cat "$dir/watch-open.out")" in
      check:*z-stop.check.sh:*stop-cycle) ;;
      *) fail "$scenario open cycle did not reach the control check: $(cat "$dir/watch-open.out")" ;;
    esac
    fm_pr_poll_snapshot_matches "$state" task-a "$POLL" \
      || fail "$scenario disarmed an intact generation before its merge"
    ack_watcher_cycle "$state" || fail "$scenario could not acknowledge the open cycle"
    rm -f "$state/z-stop.check.sh" "$state/z-stop.check-trust" "$state/.last-check" "$dir/gh.log"
    rc=0
    FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_STATE=MERGED \
      run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err" || rc=$?
    [ "$rc" -eq 0 ] || fail "$scenario watcher failed: $(cat "$dir/watch.err")"
    grep -F 'task-a.check.sh: merged' "$dir/watch.out" >/dev/null \
      || fail "$scenario did not detect the merge: $(cat "$dir/watch.out")"
    [ ! -e "$dir/sidecar-executed" ] || fail "$scenario executed state-file code"
    grep -F 'pr view https://github.com/o/r/pull/1 --json state' "$dir/gh.log" >/dev/null \
      || fail "$scenario did not run the repository poll"
    awk -F'\t' -v prefix="check: merge landed: task-a https://github.com/o/r/pull/1" \
      'index($5, prefix) == 1 { found=1 } END { exit !found }' "$state/.wake-queue" \
      || fail "$scenario lost the merge notification: $(merged_ledger_row "$state" task-a)"
    assert_poll_absent "$state" task-a
    # Re-arm the same old generation to test tampering on its original inode.
    seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/1 "$historical_poll"
    registration_hash=$(fm_pr_sha256 "$state/task-a.pr-poll-registration")
    printf '# forged after registration\n' >> "$state/task-a.check.sh"
    ! fm_pr_poll_snapshot_capture "$state" task-a "$POLL" \
      || fail "$scenario accepted a forged check"
    [ "$(fm_pr_sha256 "$state/task-a.pr-poll-registration")" = "$registration_hash" ] \
      || fail "$scenario rewrote trust for a forged check"
  done
  for scenario in unknown-field duplicate-pr; do
    dir=$(make_case "registered-poll-$scenario")
    state="$dir/home/state"
    write_poll_meta "$state" task-a https://github.com/o/r/pull/1
    seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/1
    printf 'control_relaunch_tx=114614.20261024T230110Z.26328\n' >> "$state/task-a.meta"
    case "$scenario" in
      unknown-field) printf 'injected=value\n' >> "$state/task-a.meta" ;;
      duplicate-pr) printf 'pr=https://github.com/o/r/pull/2\n' >> "$state/task-a.meta" ;;
    esac
    ! fm_pr_poll_snapshot_capture "$state" task-a "$POLL" \
      || fail "$scenario accepted forged metadata after the relaunch marker"
  done
  pass "registered generations survive template updates and relaunch metadata without executing sidecar code or trusting forged bytes"
}

test_device_renumbered_poll_stays_armed() {
  local dir state out rc original
  dir=$(make_case device-renumber-merged)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/1
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/1
  shift_registration_device "$state" task-a
  # Assert the divergence so the case cannot pass vacuously: only the recorded
  # device differs, and that alone refuses the strict validation.
  cmp -s "$POLL" "$state/task-a.check.sh" || fail "renumber fixture changed the check bytes"
  [ "$(sed -n 8p "$state/task-a.pr-poll-registration")" = "$(fm_pr_sha256 "$state/task-a.pr-poll")" ] \
    || fail "renumber fixture changed the sidecar hash"
  ! fm_pr_poll_artifacts_valid "$state" task-a "$POLL" \
    || fail "renumber fixture still authenticated before any watcher cycle"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "renumbered poll watcher failed: $(cat "$dir/watch.err")"
  out=$(cat "$dir/watch.out")
  case "$out" in
    *'rejected unauthenticated state checks'*) fail "watcher refused a poll whose only change was a renumbered volume: $out" ;;
  esac
  [ "$(grep -c '^check: .*task-a\.check\.sh: merged$' "$dir/watch.out")" -eq 1 ] \
    || fail "renumbered poll did not surface its merge exactly once: $out"

  dir=$(make_case device-renumber-rerecord)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/1
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/1
  original="$dir/registration.original"
  cp "$state/task-a.pr-poll-registration" "$original"
  shift_registration_device "$state" task-a
  add_stop_custom_check "$dir"
  cat > "$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *"task-a.pr-poll-registration "*)
    [ -d "$FM_TEST_CONTROL_LOCK" ] || exit 91
    [ -d "$FM_TEST_POLL_PUBLISH_LOCK" ] || exit 92
    : > "$FM_TEST_REGISTRATION_RENAMED"
    ;;
esac
exec "$FM_TEST_REAL_MV" "$@"
SH
  chmod +x "$dir/fakebin/mv"
  set +e
  FM_TEST_CONTROL_LOCK="$state/.control-task-a.lock" \
    FM_TEST_POLL_PUBLISH_LOCK="$state/.pr-poll-publish-task-a.lock" FM_TEST_REAL_MV="$REAL_MV" \
    FM_TEST_REGISTRATION_RENAMED="$dir/registration-renamed" \
    FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_STATE=OPEN \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "re-record watcher failed: $(cat "$dir/watch.err")"
  [ -e "$dir/registration-renamed" ] || fail "re-record never replaced the registration under its locks"
  cmp -s "$original" "$state/task-a.pr-poll-registration" \
    || fail "re-recorded registration differs from the one published on the live device"
  [ "$(file_mode "$state/task-a.pr-poll-registration")" = 600 ] || fail "re-recorded registration is not private"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "re-recorded poll is not strictly authenticated"
  grep -F 'pr view https://github.com/o/r/pull/1 --json state' "$dir/gh.log" >/dev/null \
    || fail "re-recorded poll did not run its validated check in the same cycle"
  grep -F 're-recorded PR poll identity for task-a' "$state/.watch-triage.log" >/dev/null \
    || fail "re-record left no triage evidence"
  ! ls "$state"/.fm-pr-poll-registration.* >/dev/null 2>&1 || fail "re-record left a staged registration behind"
  pass "a poll armed before a volume renumber is re-recorded under the control lock and keeps detecting merges"
}

test_device_rerecord_refuses_tampered_artifacts() {
  local mutation dir state out rc registration_sha shifted_device replacement exercised=
  for mutation in swapped-check altered-check swapped-sidecar altered-sidecar altered-template-hash \
    wrong-mode hardlinked-check split-device foreign-device; do
    # A regular file cannot sit on another device than its own directory without
    # a file mount, which Darwin does not offer, and Darwin's device helper reads
    # /usr/bin/stat directly, so no PATH fake can stand in there.
    if [ "$mutation" = foreign-device ] && [ "$(uname)" = Darwin ]; then
      exercised="$exercised (foreign-device not exercisable on Darwin)"
      continue
    fi
    exercised="$exercised $mutation"
    dir=$(make_case "device-rerecord-refuses-$mutation")
    state="$dir/home/state"
    write_poll_meta "$state" task-a https://github.com/o/r/pull/1
    seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/1
    if [ "$mutation" = split-device ]; then
      shift_registration_device "$state" task-a data
    else
      shift_registration_device "$state" task-a
    fi
    shifted_device=$(( $(fm_pr_file_device "$state") + 1 ))
    case "$mutation" in
      swapped-check)
        cp "$POLL" "$state/.swap"
        chmod 0600 "$state/.swap"
        mv -f -- "$state/.swap" "$state/task-a.check.sh"
        ;;
      altered-check) printf '# tampered\n' >> "$state/task-a.check.sh" ;;
      swapped-sidecar)
        cp "$state/task-a.pr-poll" "$state/.swap"
        chmod 0600 "$state/.swap"
        mv -f -- "$state/.swap" "$state/task-a.pr-poll"
        ;;
      altered-sidecar)
        printf '%s\n%s\n%s\n%s\n%s\n' github https://github.com/o/r/pull/2 github.com o/r 2 \
          > "$state/task-a.pr-poll"
        ;;
      altered-template-hash)
        replacement=$(printf 'another template\n' | shasum -a 256 | awk '{print $1}')
        awk -v hash="$replacement" 'NR == 9 { $0 = hash } { print }' \
          "$state/task-a.pr-poll-registration" > "$state/.swap"
        chmod 0600 "$state/.swap"
        mv -f -- "$state/.swap" "$state/task-a.pr-poll-registration"
        ;;
      wrong-mode) chmod 0640 "$state/task-a.check.sh" ;;
      hardlinked-check) ln "$state/task-a.check.sh" "$dir/check.alias" ;;
      split-device) ;;
      foreign-device)
        cat > "$dir/fakebin/stat" <<'SH'
#!/usr/bin/env bash
last=${!#}
if [ "$last" = "$FM_TEST_FOREIGN_PATH" ]; then
  case " $* " in
    *" %d "*) printf '%s\n' "$FM_TEST_FOREIGN_DEVICE"; exit 0 ;;
  esac
fi
exec "$FM_TEST_REAL_STAT" "$@"
SH
        chmod +x "$dir/fakebin/stat"
        ;;
    esac
    ! fm_pr_poll_artifacts_valid "$state" task-a "$POLL" \
      || fail "$mutation fixture was authenticated before any watcher cycle"
    registration_sha=$(fm_pr_sha256 "$state/task-a.pr-poll-registration")
    set +e
    FM_TEST_FOREIGN_PATH="$state/task-a.check.sh" FM_TEST_FOREIGN_DEVICE="$shifted_device" \
      FM_TEST_REAL_STAT="$REAL_STAT" FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_STATE=MERGED \
      run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err"
    rc=$?
    set -e
    [ "$rc" -eq 0 ] || fail "$mutation watcher failed: $(cat "$dir/watch.err")"
    out=$(cat "$dir/watch.out")
    case "$out" in
      "check: rejected unauthenticated state checks:"*"task-a.check.sh"*) ;;
      *) fail "$mutation on a renumbered registration was not refused: $out" ;;
    esac
    [ "$(fm_pr_sha256 "$state/task-a.pr-poll-registration")" = "$registration_sha" ] \
      || fail "$mutation let the watcher re-record the registration"
    ! grep -F -- '--json state' "$dir/gh.log" >/dev/null 2>&1 \
      || fail "$mutation ran the refused poll"
    ! ls "$state"/.fm-pr-poll-registration.* >/dev/null 2>&1 \
      || fail "$mutation left a staged registration behind"
  done

  dir=$(make_case device-rerecord-pending-retirement)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/1
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/1
  shift_registration_device "$state" task-a
  fm_pr_poll_registration_device_shifted "$state" task-a "$POLL" \
    || fail "pending-retirement fixture was not a device shift before its receipt"
  : > "$state/task-a.pr-poll-retirement"
  chmod 0600 "$state/task-a.pr-poll-retirement"
  ! fm_pr_poll_registration_device_shifted "$state" task-a "$POLL" \
    || fail "a pending retirement receipt did not keep its artifacts from being re-recorded"
  ! fm_pr_poll_registration_rerecord_device "$state" task-a "$POLL" \
    || fail "a pending retirement receipt was re-recorded around"
  pass "a renumbered registration is never re-recorded around a tampered artifact:$exercised, or a pending retirement"
}

start_poll_publish_holder() {  # <dir> <state> <id>
  local dir=$1 state=$2 id=$3 i
  PR_POLL_HOLDER_ACQUIRED="$dir/poll-publish-holder-acquired"
  PR_POLL_HOLDER_RELEASE="$dir/poll-publish-holder-release"
  PR_POLL_HOLDER_LOCK="$state/.pr-poll-publish-$id.lock"
  cat > "$dir/poll-publish-holder.sh" <<'SH'
#!/usr/bin/env bash
set -eu
. "$FM_TEST_ROOT/bin/fm-wake-lib.sh"
trap 'fm_lock_release "$FM_TEST_LOCK" || true' EXIT
fm_lock_acquire_wait "$FM_TEST_LOCK"
: > "$FM_TEST_ACQUIRED"
while [ ! -e "$FM_TEST_RELEASE" ]; do sleep 0.01; done
SH
  chmod +x "$dir/poll-publish-holder.sh"
  FM_TEST_ROOT="$ROOT" FM_TEST_LOCK="$PR_POLL_HOLDER_LOCK" \
    FM_TEST_ACQUIRED="$PR_POLL_HOLDER_ACQUIRED" FM_TEST_RELEASE="$PR_POLL_HOLDER_RELEASE" \
    "$dir/poll-publish-holder.sh" &
  PR_POLL_HOLDER_PID=$!
  for i in $(seq 1 100); do
    [ -e "$PR_POLL_HOLDER_ACQUIRED" ] && return 0
    sleep 0.02
  done
  kill "$PR_POLL_HOLDER_PID" 2>/dev/null || true
  wait "$PR_POLL_HOLDER_PID" 2>/dev/null || true
  fail "poll publication holder did not acquire its lock"
}

release_poll_publish_holder() {
  : > "$PR_POLL_HOLDER_RELEASE"
  wait "$PR_POLL_HOLDER_PID" || fail "poll publication holder did not release its lock"
}

test_device_rerecord_serializes_direct_rearm() {
  local dir state url_a url_b i rearm_pid
  url_a=https://github.com/o/r/pull/1
  url_b=https://github.com/o/r/pull/2
  dir=$(make_case device-rerecord-serialized-direct-rearm)
  state="$dir/home/state"
  write_poll_meta "$state" task-a "$url_a"
  seed_canonical_poll "$dir" task-a "$url_a"
  cp "$state/task-a.pr-poll" "$dir/published.pr-poll"
  cp "$state/task-a.pr-poll-registration" "$dir/published.registration"
  cp "$state/task-a.check.sh" "$dir/published.check.sh"
  start_poll_publish_holder "$dir" "$state" task-a
  FM_ROOT_OVERRIDE="$dir/root" FM_HOME="$dir/home" FM_TEST_GUARD_LOG="$dir/guard.log" FM_TEST_JQ="$REAL_JQ" \
    PATH="$dir/fakebin:$BASE_PATH" "$PR_CHECK" task-a "$url_b" > "$dir/rearm.out" 2> "$dir/rearm.err" &
  rearm_pid=$!
  for i in $(seq 1 100); do
    if fm_pr_metadata_identity_parse "$state/task-a.meta" && [ "$FM_PR_META_URL" = "$url_b" ]; then
      break
    fi
    sleep 0.02
  done
  [ "$FM_PR_META_URL" = "$url_b" ] || fail "direct re-arm did not rewrite metadata before publication"
  sleep 1
  process_is_live_non_zombie "$rearm_pid" || fail "direct re-arm did not wait for poll publication"
  cmp -s "$dir/published.pr-poll" "$state/task-a.pr-poll" \
    || fail "blocked direct re-arm replaced the published sidecar"
  cmp -s "$dir/published.registration" "$state/task-a.pr-poll-registration" \
    || fail "blocked direct re-arm replaced the published registration"
  cmp -s "$dir/published.check.sh" "$state/task-a.check.sh" \
    || fail "blocked direct re-arm replaced the published check"
  release_poll_publish_holder
  wait "$rearm_pid" || fail "direct re-arm failed after poll publication release: $(cat "$dir/rearm.err")"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "released direct re-arm did not publish a strict poll"
  [ "$(sed -n 4p "$state/task-a.pr-poll-registration")" = "$url_b" ] \
    || fail "released direct re-arm registration does not name its PR"
  pass "direct re-arm publication waits without replacing an armed poll"
}

test_device_rerecord_serializes_rerecord() {
  local dir state original rc watcher_pid i
  dir=$(make_case device-rerecord-serialized-rerecord)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/1
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/1
  cp "$state/task-a.pr-poll-registration" "$dir/registration.original"
  shift_registration_device "$state" task-a
  original=$(fm_pr_sha256 "$state/task-a.pr-poll-registration")
  add_stop_custom_check "$dir"
  cat > "$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *"task-a.pr-poll-registration "*)
    [ -d "$FM_TEST_CONTROL_LOCK" ] || exit 91
    [ -d "$FM_TEST_POLL_PUBLISH_LOCK" ] || exit 92
    : > "$FM_TEST_REGISTRATION_RENAMED"
    ;;
esac
exec "$FM_TEST_REAL_MV" "$@"
SH
  chmod +x "$dir/fakebin/mv"
  start_poll_publish_holder "$dir" "$state" task-a
  FM_TEST_CONTROL_LOCK="$state/.control-task-a.lock" \
    FM_TEST_POLL_PUBLISH_LOCK="$state/.pr-poll-publish-task-a.lock" \
    FM_TEST_REGISTRATION_RENAMED="$dir/registration-renamed" FM_TEST_REAL_MV="$REAL_MV" \
    FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_STATE=OPEN \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err" &
  watcher_pid=$!
  for i in $(seq 1 100); do
    [ -d "$state/.control-task-a.lock" ] && break
    sleep 0.02
  done
  [ -d "$state/.control-task-a.lock" ] || fail "watcher did not reach its device re-record"
  sleep 1
  process_is_live_non_zombie "$watcher_pid" || fail "watcher did not wait for poll publication"
  [ "$(fm_pr_sha256 "$state/task-a.pr-poll-registration")" = "$original" ] \
    || fail "blocked watcher rewrote a device-shifted registration"
  [ ! -e "$dir/registration-renamed" ] || fail "blocked watcher renamed the registration"
  release_poll_publish_holder
  rc=0
  wait "$watcher_pid" || rc=$?
  [ "$rc" -eq 0 ] || fail "released watcher re-record failed: $(cat "$dir/watch.err")"
  [ -e "$dir/registration-renamed" ] || fail "released watcher did not replace the registration"
  cmp -s "$dir/registration.original" "$state/task-a.pr-poll-registration" \
    || fail "released watcher did not restore the live-device registration"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "released watcher did not strictly authenticate the poll"
  pass "device re-record publication waits without rewriting its registration"
}

test_destination_proof_is_scoped_to_claim() {
  local dir scenario out rc reads url=https://github.com/o/r/pull/1
  for scenario in missing other-pr changed-meta; do
    dir=$(make_case "destination-proof-$scenario")
    write_task_meta "$dir"
    rc=0
    out=$(FM_TEST_GH_LOG="$dir/gh.log" PATH="$dir/fakebin:$BASE_PATH" \
      bash -c '
        . "$1/bin/fm-wake-lib.sh"
        . "$1/bin/fm-dod-lib.sh"
        meta=$2/home/state/task-a.meta
        url=$4
        proof=
        if [ "$3" != missing ]; then
          fm_pr_require_base "$meta" github "$url" github.com o/r 1 proof || exit 2
        fi
        case "$3" in
          other-pr) url=https://github.com/o/r/pull/2 ;;
          changed-meta) printf "proof_revision=changed\n" >> "$meta" ;;
        esac
        export FM_TEST_BASE=other
        fm_dod_accept_ship_done ship no-mistakes "$2/wt" "$2/project" \
          "done: PR $url checks green" "$2/home/state" task-a "$meta" "" "$proof"
      ' _ "$ROOT" "$dir" "$scenario" "$url" 2>&1) || rc=$?
    [ "$rc" = 1 ] || fail "$scenario destination proof bypassed the claim gate: $out"
    assert_contains "$out" 'actual base other' "$scenario proof skipped live destination verification"
    reads=2
    [ "$scenario" != missing ] || reads=1
    [ "$(grep -c -- '--json baseRefName ' "$dir/gh.log")" = "$reads" ] \
      || fail "$scenario proof did not perform the required live read"
  done
  pass 'missing, foreign-PR and changed-metadata proofs retain live destination checks'
}

test_expected_destination_fail_closed_and_retarget() {
  local dir state out value rc
  dir=$(make_case destination-retarget)
  state="$dir/home/state"
  write_task_meta "$dir"
  run_check_entry "$dir" task-a https://github.com/o/r/pull/1 >/dev/null \
    || fail 'matching destination did not arm'
  for value in other ''; do
    out=$(FM_TEST_BASE="$value" run_check_entry "$dir" task-a https://github.com/o/r/pull/1 2>&1); rc=$?
    [ "$rc" -ne 0 ] || fail 'changed or missing live base was accepted'
    out=$(FM_TEST_BASE="$value" FM_TEST_GH_STATE=MERGED run_poll "$dir")
    assert_destination_poll_refusal "$out" "$value" GitHub
  done
  FM_TEST_BASE_FAIL=1 run_check_entry "$dir" task-a https://github.com/o/r/pull/1 >/dev/null 2>&1 \
    && fail 'unreadable live destination armed'
  out=$(FM_TEST_BASE_FAIL=1 FM_TEST_GH_STATE=MERGED run_poll "$dir")
  [ -z "$out" ] || fail 'unreadable destination reported merged'
  out=$(FM_TEST_BASE=other FM_TEST_GH_LOG="$dir/gh.log" PATH="$dir/fakebin:$BASE_PATH" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    . "$1/bin/fm-dod-lib.sh"
    fm_dod_accept_ship_done ship no-mistakes "$2/wt" "$2/project" \
      "done: PR https://github.com/o/r/pull/1 checks green" "$2/home/state" task-a "$2/home/state/task-a.meta"
  ' _ "$ROOT" "$dir" 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail 'recorded ready head bypassed the live destination check'
  assert_contains "$out" 'actual base other' 'readiness refusal lost the live base'

  # A fresh watcher process must re-read the destination even for a poll armed
  # before restart. Its delivered recovery notice proves that the cycle ran.
  retire_contributions_observer "$dir"
  add_stop_custom_check "$dir"
  FM_TEST_BASE=other FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" \
    > "$dir/restart.out" 2> "$dir/restart.err" || fail 'retarget restart cycle failed'
  assert_no_grep 'task-a.check.sh: merged' "$dir/restart.out" 'restart reported a wrong-base merge'
  assert_grep 'expected base main, actual base other' "$state/.wake-queue" 'retarget did not queue its recovery notice'
  assert_present "$state/task-a.pr-base-notified" 'retarget delivery did not record its receipt'
  assert_present "$state/task-a.pr-poll" 'retarget retired the armed poll'
  ack_watcher_cycle "$state" || fail 'could not acknowledge retarget recovery notice'
  FM_TEST_BASE=other FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" \
    > "$dir/retry.out" 2> "$dir/retry.err" || fail 'retarget retry cycle failed'
  assert_grep 'z-stop.check.sh' "$dir/retry.out" 'retarget retry never reached its control check'
  assert_no_grep 'merge/readiness refused' "$state/.wake-queue" 'delivered retarget notice repeated'
  out=$(FM_TEST_BASE=main FM_TEST_GH_STATE=MERGED run_poll "$dir")
  [ "$out" = merged ] || fail 'restored destination did not resume merge observation'

  for value in missing duplicate invalid drift; do
    dir=$(make_case "destination-$value")
    state="$dir/home/state"
    FM_TEST_META_EXPECTED_BASE='' fm_write_meta "$state/task-a.meta" "worktree=$dir/wt" 'kind=ship' 'mode=no-mistakes'
    case "$value" in
      duplicate) printf 'expected_base=main\nexpected_base=main\n' >> "$state/task-a.meta" ;;
      invalid) printf 'expected_base=../main\n' >> "$state/task-a.meta" ;;
      drift) printf 'expected_base=main\nbase_branch=release/integration\n' >> "$state/task-a.meta" ;;
    esac
    rc=0
    out=$(run_check_entry "$dir" task-a https://github.com/o/r/pull/1 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "$value expected destination armed"
    assert_contains "$out" 'The supervising firstmate must recover the originally authorized destination from task-owned launch/brief evidence' 'refusal lost the task-owned recovery source'
    assert_contains "$out" 'never from the current PR or current default branch' 'refusal permits inferring the destination'
    assert_contains "$out" 'Source bin/fm-wake-lib.sh and use fm_meta_lock_path with fm_lock_acquire_wait' 'refusal lost the metadata locking convention'
    assert_contains "$out" 'exactly one valid expected_base=<branch> in state/<id>.meta, keeping any existing base_branch consistent' 'refusal lost the destination metadata repair'
    assert_contains "$out" 'Release the lock with fm_lock_release, then rerun bin/fm-pr-check.sh <id> <PR-URL>' 'refusal lost the existing registration command'
    assert_absent "$state/task-a.pr-poll" "$value destination published a poll"
  done
  dir=$(make_case destination-legacy-named)
  fm_write_meta "$dir/home/state/task-a.meta" "worktree=$dir/wt" 'kind=ship' 'mode=no-mistakes' 'base_branch=main'
  run_check_entry "$dir" task-a https://github.com/o/r/pull/1 >/dev/null \
    || fail 'legacy explicit base was not preserved'
  pass 'destination proof fails closed through readiness, polling, restart, and legacy task records'
}

# The recovery contract requires a receipt only after queue delivery. A failed
# sequence write or a stop after capturing the poll output must leave it pending.
# The oracle is the durable wake row and receipt, not the check's printed text.
test_legacy_notice_retries_failed_delivery() {
  local failure=$1 dir state rc attempt real_rm
  dir=$(make_case "legacy-notice-$failure")
  state="$dir/home/state"
  FM_TEST_META_EXPECTED_BASE='' fm_write_meta "$state/task-a.meta" \
    "worktree=$dir/wt" 'kind=ship' 'mode=direct-PR' 'pr=https://github.com/o/r/pull/1'
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/1
  case "$failure" in
    queue-failure) mkdir "$state/.wake-queue.seq" ;;
    interrupted)
      real_rm=$(command -v rm)
      cat > "$dir/fakebin/rm" <<'SH'
#!/usr/bin/env bash
for file in "$@"; do
  case "$file" in
    */.fm-check-output.*)
      # This is the poll's generated output interface, captured by the watcher.
      if grep -qF 'task task-a merge/readiness refused' "$file" 2>/dev/null; then
        : > "$FM_TEST_NOTICE_STOP_FILE"
        kill -TERM "$PPID"
      fi
      ;;
  esac
done
exec "$FM_TEST_REAL_RM" "$@"
SH
      chmod +x "$dir/fakebin/rm"
      ;;
  esac
  rc=0
  FM_TEST_REAL_RM="${real_rm:-}" FM_TEST_NOTICE_STOP_FILE="$dir/stopped-before-queue" \
    run_watcher_bounded "$dir/home" "$dir/fakebin" \
      > "$dir/failed.out" 2> "$dir/failed.err" || rc=$?
  if [ "$failure" = queue-failure ]; then
    [ "$rc" -ne 0 ] || fail 'failed queue write did not fail the watcher'
    rmdir "$state/.wake-queue.seq"
  else
    assert_present "$dir/stopped-before-queue" 'watcher never reached captured recovery output'
    rm -f -- "$dir/fakebin/rm"
  fi
  assert_no_grep 'task task-a merge/readiness refused' "$state/.wake-queue" 'failed delivery queued a recovery notice'
  assert_absent "$state/task-a.pr-base-notified" "$failure suppressed the undelivered notice"
  assert_absent "$state/task-a.pr-base-parent-notified" 'local failure changed parent suppression'
  assert_present "$state/task-a.pr-poll" 'failed delivery retired the poll'
  for attempt in 1 2; do
    run_watcher_bounded "$dir/home" "$dir/fakebin" \
      > "$dir/retry-$attempt.out" 2> "$dir/retry-$attempt.err" || fail 'delivery retry failed'
    if grep -qF 'task task-a merge/readiness refused' "$state/.wake-queue" 2>/dev/null; then
      break
    fi
    assert_grep 'check: rearm-resurface' "$dir/retry-$attempt.out" 'retry did not deliver or resurface downtime'
    ack_watcher_cycle "$state" || fail 'could not acknowledge downtime recovery'
  done
  [ "$(grep -cF 'task task-a merge/readiness refused' "$state/.wake-queue")" = 1 ] \
    || fail 'retry did not queue exactly one recovery notice'
  assert_present "$state/task-a.pr-base-notified" 'successful retry did not mark delivery'
  ack_watcher_cycle "$state" || fail 'could not acknowledge delivered notice'
  add_stop_custom_check "$dir"
  run_watcher_bounded "$dir/home" "$dir/fakebin" \
    > "$dir/after-success.out" 2> "$dir/after-success.err" || fail 'post-delivery cycle failed'
  assert_grep 'z-stop.check.sh' "$dir/after-success.out" 'post-delivery cycle never reached control check'
  assert_no_grep 'merge/readiness refused' "$state/.wake-queue" 'successful delivery repeated'
  pass "$failure leaves recovery pending until one successful queue write"
}

test_legacy_poll_notices_once_until_rearmed() {
  local dir state surface out
  for surface in standalone watcher; do
    dir=$(make_case "legacy-base-notice-$surface")
    state="$dir/home/state"
    FM_TEST_META_EXPECTED_BASE='' fm_write_meta "$state/task-a.meta" \
      "worktree=$dir/wt" 'kind=ship' 'mode=direct-PR' 'pr=https://github.com/o/r/pull/1'
    seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/1
    if [ "$surface" = standalone ]; then
      out=$(FM_TEST_GH_STATE=MERGED run_poll "$dir")
      assert_contains "$out" 'task task-a merge/readiness refused' 'legacy poll lost the task refusal'
      assert_contains "$out" 'bin/fm-pr-check.sh recovery steps' 'legacy poll lost the recovery pointer'
      [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 1 ] || fail 'legacy poll emitted multiple notice lines'
      [ "$out" != merged ] || fail 'legacy poll claimed a merge'
      assert_absent "$state/task-a.pr-base-notified" 'standalone poll marked an unqueued notice delivered'
      out=$(FM_TEST_GH_STATE=MERGED run_poll "$dir")
      assert_contains "$out" 'task task-a merge/readiness refused' 'standalone poll suppressed its pending notice'
      write_task_meta "$dir"
      run_check_entry "$dir" task-a https://github.com/o/r/pull/1 >/dev/null \
        || fail 'recovery did not re-arm the legacy task'
      out=$(FM_TEST_GH_STATE=MERGED run_poll "$dir")
      [ "$out" = merged ] || fail 're-armed task lost normal merge polling'
      FM_TEST_META_EXPECTED_BASE='' fm_write_meta "$state/task-a.meta" \
        "worktree=$dir/wt" 'kind=ship' 'mode=direct-PR' 'pr=https://github.com/o/r/pull/1'
      out=$(FM_TEST_GH_STATE=MERGED run_poll "$dir")
      assert_contains "$out" 'task task-a merge/readiness refused' 're-arming did not reset the notice'
    else
      FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" \
        > "$dir/first.out" 2> "$dir/first.err" || fail 'legacy poll did not wake the watcher'
      assert_grep 'task task-a merge/readiness refused' "$dir/first.out" 'watcher lost the recovery notice'
      assert_grep 'bin/fm-pr-check.sh recovery steps' "$dir/first.out" 'watcher lost the recovery pointer'
      assert_no_grep 'task-a.check.sh: merged' "$dir/first.out" 'legacy watcher claimed a merge'
      [ "$(grep -c 'task task-a merge/readiness refused' "$state/.wake-queue")" = 1 ] \
        || fail 'watcher did not queue exactly one recovery notice'
      ack_watcher_cycle "$state" || fail 'could not acknowledge the recovery wake'
      add_stop_custom_check "$dir"
      FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" \
        > "$dir/second.out" 2> "$dir/second.err" || fail 'second legacy poll failed'
      assert_grep 'z-stop.check.sh' "$dir/second.out" 'second poll did not reach its control check'
      assert_no_grep 'merge/readiness refused' "$dir/second.out" 'watcher repeated the recovery notice'
      assert_no_grep 'task-a.check.sh: merged' "$dir/second.out" 'second legacy poll claimed a merge'
    fi
    assert_present "$state/task-a.pr-poll" 'missing-base refusal retired the armed poll'
  done
  pass 'legacy polls wake once without merge proof and reset their notice on re-arm'
}

test_legacy_parent_notice_retries_after_delivery() {
  local dir state replies route rc
  for route in local remote; do
    dir=$(make_case "legacy-parent-crash-$route")
    state="$dir/home/state"
    seed_secondmate_home "$dir" "$route"
    replies="$state/parent-replies.status"
    if [ "$route" = local ]; then
      mkdir -p "$dir/parent/state"
      printf 'parent_home=%s\n' "$dir/parent" >> "$dir/home/.fm-secondmate-parent"
      replies="$dir/parent/state/mate-x.status"
    fi
    FM_TEST_META_EXPECTED_BASE='' fm_write_meta "$state/task-a.meta" \
      "worktree=$dir/wt" 'kind=ship' 'mode=direct-PR' 'pr=https://github.com/o/r/pull/1'
    printf 'done: PR https://github.com/o/r/pull/1\n' > "$state/task-a.status"
    # Interrupt immediately after the observable parent append, before its
    # delivery receipt. The retry must converge to one parent blocker.
    cat > "$dir/stop-after-append.sh" <<'SH'
printf() {
  builtin printf "$@" || return
  if [ -s "$FM_TEST_PARENT_REPLIES" ]; then
    : > "$FM_TEST_PARENT_STOPPED"
    kill -TERM "$$"
    exit 143
  fi
}
SH
    rc=0
    FM_HOME="$dir/home" FM_STATE_OVERRIDE="$state" PATH="$dir/fakebin:$BASE_PATH" \
      BASH_ENV="$dir/stop-after-append.sh" FM_TEST_PARENT_REPLIES="$replies" \
      FM_TEST_PARENT_STOPPED="$dir/stopped" \
      bash "$ROOT/bin/fm-inactive-reconcile.sh" report task-a \
      > "$dir/interrupted.out" 2> "$dir/interrupted.err" || rc=$?
    [ "$rc" -ne 0 ] || fail 'parent delivery interruption did not stop reporting'
    assert_present "$dir/stopped" 'report never reached the parent append'
    [ "$(grep -c 'task task-a merge/readiness refused' "$replies")" = 1 ] \
      || fail 'interrupted report did not publish exactly one blocker'
    assert_absent "$state/task-a.pr-base-parent-notified" 'interrupted report wrote a delivery receipt'
    FM_HOME="$dir/home" FM_STATE_OVERRIDE="$state" PATH="$dir/fakebin:$BASE_PATH" \
      bash "$ROOT/bin/fm-inactive-reconcile.sh" report task-a \
      > "$dir/retry.out" 2> "$dir/retry.err" || fail 'parent delivery retry failed'
    [ "$(grep -c 'task task-a merge/readiness refused' "$replies")" = 1 ] \
      || fail 'parent delivery retry duplicated its blocker'
    assert_present "$state/task-a.pr-base-parent-notified" 'retry did not record successful delivery'
  done
  pass 'parent delivery retries reuse one blocker after an append-before-receipt crash'
}

test_legacy_notice_audiences_are_independent() {
  local dir state replies route order cycle note
  for route in local remote; do
    for order in ledger-first watcher-first; do
      dir=$(make_case "legacy-audiences-$route-$order")
      state="$dir/home/state"
      seed_secondmate_home "$dir" "$route"
      replies="$state/parent-replies.status"
      if [ "$route" = local ]; then
        mkdir -p "$dir/parent/state"
        printf 'parent_home=%s\n' "$dir/parent" >> "$dir/home/.fm-secondmate-parent"
        replies="$dir/parent/state/mate-x.status"
      fi
      FM_TEST_META_EXPECTED_BASE='' fm_write_meta "$state/task-a.meta" \
        "worktree=$dir/wt" 'kind=ship' 'mode=direct-PR' 'pr=https://github.com/o/r/pull/1'
      seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/1
      add_stop_custom_check "$dir"
      if [ "$order" = ledger-first ]; then
        note='PR #1'
        printf 'done: %s\n' "$note" > "$state/task-a.status"
      else
        note='opened https://github.com/o/r/pull/1'
        printf 'working: implementing\n' > "$state/task-a.status"
      fi
      FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" \
        > "$dir/first.out" 2> "$dir/first.err" || fail "$route $order first watcher failed"
      assert_grep 'task task-a merge/readiness refused' "$dir/first.out" 'parent report suppressed the local wake'
      assert_no_grep 'task-a.check.sh: merged' "$dir/first.out" 'legacy task claimed a merge'
      [ "$(grep -c 'task task-a merge/readiness refused' "$state/.wake-queue")" = 1 ] \
        || fail 'local audience did not receive exactly one recovery wake'
      if [ "$order" = watcher-first ]; then
        assert_absent "$replies" 'working child unexpectedly produced a parent outcome'
        printf 'done: %s\n' "$note" > "$state/task-a.status"
        mv "$dir/home/.fm-secondmate-parent" "$dir/home/.fm-secondmate-parent.saved"
        if FM_HOME="$dir/home" FM_STATE_OVERRIDE="$state" PATH="$dir/fakebin:$BASE_PATH" \
          "$ROOT/bin/fm-inactive-reconcile.sh" report task-a > "$dir/refused.out" 2> "$dir/refused.err"; then
          fail 'unavailable parent route accepted the refusal report'
        fi
        assert_present "$state/task-a.pr-base-notified" 'parent failure cleared local suppression'
        assert_absent "$state/task-a.pr-base-parent-notified" 'parent failure suppressed its retry'
        mv "$dir/home/.fm-secondmate-parent.saved" "$dir/home/.fm-secondmate-parent"
      fi
      ack_watcher_cycle "$state" || fail 'could not acknowledge the local recovery wake'
      for cycle in second third; do
        FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" \
          > "$dir/$cycle.out" 2> "$dir/$cycle.err" || fail "$route $order $cycle watcher failed"
        assert_grep 'z-stop.check.sh' "$dir/$cycle.out" 'repeat watcher never reached its control check'
        assert_no_grep 'merge/readiness refused' "$dir/$cycle.out" 'local notice repeated'
        assert_no_grep 'task-a.check.sh: merged' "$dir/$cycle.out" 'repeat watcher claimed a merge'
        [ "$(grep -c 'task task-a merge/readiness refused' "$state/.wake-queue")" = 0 ] \
          || fail 'local recovery wake repeated after acknowledgement'
        [ "$(grep -c 'task task-a merge/readiness refused' "$replies")" = 1 ] \
          || fail 'local wake suppressed or duplicated the parent notice'
        grep -Eq '^blocked( \[[^]]*\])*: .*task task-a merge/readiness refused' "$replies" \
          || fail 'parent refusal was not a blocked event'
        assert_no_regex '^done' "$replies" 'legacy task claimed readiness'
        ack_watcher_cycle "$state" || fail 'could not acknowledge the control wake'
      done
      [ ! -s "$dir/gh.log" ] || fail 'missing destination caused a forge read'
      assert_present "$state/task-a.pr-poll" 'refusal retired the poll'
      write_task_meta "$dir"
      run_check_entry "$dir" task-a https://github.com/o/r/pull/1 >/dev/null \
        || fail 'recovery could not re-arm the task'
      assert_absent "$state/task-a.pr-base-notified" 're-arm retained local suppression'
      assert_absent "$state/task-a.pr-base-parent-notified" 're-arm retained parent suppression'
    done
  done
  pass 'legacy watcher and parent notices are independent in either order and reset on re-arm'
}

test_rearm_serializes_base_notice_delivery() {
  local enabled dir state real_rm real_mktemp i rc
  real_rm=$(command -v rm)
  real_mktemp=$(command -v mktemp)
  for enabled in off on; do
    dir=$(make_case "base-notice-rearm-$enabled")
    state="$dir/home/state"
    [ "$enabled" = on ] || rm -f -- "$dir/home/config/pr-degraded-watch"
    write_task_meta "$dir"
    run_check_entry "$dir" task-a https://github.com/o/r/pull/1 >/dev/null \
      || fail 'could not arm the original base-notice poll'
    retire_contributions_observer "$dir"
    printf 'old-parent-receipt\n' > "$state/task-a.pr-base-parent-notified"
    cat > "$dir/fakebin/mktemp" <<'SH'
#!/usr/bin/env bash
for file in "$@"; do
  case "$file" in
    "$FM_TEST_NOTICE_RACE/home/state/.control-task-a.lock.owner."*)
      [ ! -e "$FM_TEST_NOTICE_RACE/poll-captured" ] || : > "$FM_TEST_NOTICE_RACE/rearm-progress"
      ;;
  esac
done
exec "$FM_TEST_REAL_MKTEMP" "$@"
SH
    cat > "$dir/fakebin/rm" <<'SH'
#!/usr/bin/env bash
for file in "$@"; do
  case "$file" in
    */.fm-check-output.*)
      if grep -qF 'task task-a merge/readiness refused' "$file" 2>/dev/null \
        && [ ! -e "$FM_TEST_NOTICE_RACE/poll-captured" ]; then
        : > "$FM_TEST_NOTICE_RACE/poll-captured"
        (
          rc=0
          FM_TEST_BASE=main FM_ROOT_OVERRIDE="$FM_TEST_NOTICE_RACE/root" \
            bash "$FM_TEST_PR_CHECK" task-a https://github.com/o/r/pull/1 \
            > "$FM_TEST_NOTICE_RACE/rearm.out" 2> "$FM_TEST_NOTICE_RACE/rearm.err" || rc=$?
          printf '%s\n' "$rc" > "$FM_TEST_NOTICE_RACE/rearm-exit"
        ) &
        i=0
        while [ ! -e "$FM_TEST_NOTICE_RACE/rearm-progress" ]; do
          [ "$i" -lt 600 ] && [ -d "$FM_TEST_NOTICE_RACE" ] || exit 91
          [ ! -e "$FM_TEST_NOTICE_RACE/rearm-exit" ] || exit 92
          sleep 0.1
          i=$((i + 1))
        done
      fi
      ;;
    */task-a.pr-base-notified)
      "$FM_TEST_REAL_RM" "$@" || exit 93
      : > "$FM_TEST_NOTICE_RACE/rearm-progress"
      exit 0
      ;;
  esac
done
exec "$FM_TEST_REAL_RM" "$@"
SH
    chmod +x "$dir/fakebin/rm" "$dir/fakebin/mktemp"
    rc=0
    FM_TEST_NOTICE_RACE="$dir" FM_TEST_REAL_RM="$real_rm" FM_TEST_REAL_MKTEMP="$real_mktemp" \
      FM_TEST_PR_CHECK="$PR_CHECK" FM_TEST_BASE=other \
      run_watcher_bounded "$dir/home" "$dir/fakebin" \
        > "$dir/watch.out" 2> "$dir/watch.err" || rc=$?
    i=0
    while [ ! -e "$dir/rearm-exit" ] && [ "$i" -lt 600 ]; do
      sleep 0.1
      i=$((i + 1))
    done
    [ "$rc" = 0 ] || fail "base-notice watcher failed: $(cat "$dir/watch.err")"
    assert_present "$dir/rearm-exit" 'concurrent re-arm did not finish'
    [ "$(cat "$dir/rearm-exit")" = 0 ] || fail "concurrent re-arm failed: $(cat "$dir/rearm.err")"
    assert_grep 'expected base main, actual base other' "$state/.wake-queue" 'old poll did not deliver its refusal'
    assert_absent "$state/task-a.pr-base-notified" 'old poll left a stale receipt on the new registration'
    assert_absent "$state/task-a.pr-base-parent-notified" 're-arm retained the old parent receipt'
    assert_absent "$state/.control-task-a.lock" 're-arm left the task control lock held'
    fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail 're-arm lost poll provenance'
    if [ "$enabled" = off ]; then
      assert_no_grep 'statusCheckRollup' "$dir/gh.log" 'default registration read a degraded baseline'
    fi
    rm -f -- "$dir/fakebin/rm" "$dir/fakebin/mktemp"
    retire_contributions_observer "$dir"
    ack_watcher_cycle "$state" || fail 'could not acknowledge the old poll notice'
    FM_TEST_BASE=other run_watcher_bounded "$dir/home" "$dir/fakebin" \
      > "$dir/retry.out" 2> "$dir/retry.err" || fail 'fresh registration did not wake'
    assert_grep 'expected base main, actual base other' "$state/.wake-queue" 'stale receipt suppressed the fresh registration'
    assert_present "$state/task-a.pr-base-notified" 'fresh notice did not record its receipt'
  done
  pass 're-arm serializes base-notice delivery with degraded watching off and on'
}

test_rearm_serializes_base_notice_delivery
test_legacy_notice_retries_failed_delivery queue-failure
test_legacy_notice_retries_failed_delivery interrupted
test_legacy_parent_notice_retries_after_delivery
test_legacy_notice_audiences_are_independent
test_legacy_poll_notices_once_until_rearmed
test_expected_destination_refuses_registration
test_destination_proof_is_scoped_to_claim
test_expected_destination_fail_closed_and_retarget
test_parser_matrix
test_github_enterprise_config_resolution
test_github_enterprise_hosts
test_gitlab_merge_watch
test_degraded_baseline_rechecks_destination_before_registration
test_arming_baselines_an_already_degraded_change
test_forgejo_merge_watch
test_forgejo_login_list_shapes
test_gerrit_merge_watch
test_gerrit_arming_records_no_patch_set_revision
test_gerrit_ready_gate_reads_the_published_tree
test_gerrit_nm_ready_gate_requires_recovered_custody
test_merged_poll_retires_once
test_merged_poll_reregistration_after_notification_is_absorbed
test_merged_poll_retries_a_failed_upward_report
test_self_merged_lane_is_still_cleaned_up_by_the_poll
test_merged_poll_stays_armed_when_cleanup_queue_fails
test_self_merge_and_poll_publish_one_outcome
test_merged_poll_row_carries_the_merge_authority
test_merged_poll_row_names_no_authority_when_no_record_grants_one
test_authority_persistence_refuses_rebound_metadata
test_authority_persists_before_control_unlock
test_teardown_cannot_race_authority_consumption
test_authority_retirement_preserves_replacement
test_merged_poll_reports_upward_from_a_secondmate_home_once
test_different_merged_pr_for_same_task_is_not_absorbed
test_persistent_secondmate_retirement_is_poll_only
test_retirement_crash_recovery
test_external_merge_transition_retires_only_terminal_poll
test_retirement_refuses_replacement_and_nonterminal_results
test_retirement_queue_failure_and_receipt_tampering
test_gitlab_merged_poll_retires
test_invalid_entrypoints_have_zero_side_effects
test_draft_pull_request_is_not_armed
test_secondmate_record_refuses_a_pr_watch
test_unpushed_named_head_refuses_registration
test_direct_pr_unpushed_commit_refuses_registration
test_merge_rerecord_refreshes_before_refusing
test_scan_records_a_pr_reported_in_a_done_line
test_scan_reports_a_refusal_once_and_retries
test_scan_retries_refused_task_behind_a_hanging_registration
test_scan_rotates_past_a_hanging_registration
test_scan_bounds_the_remote_refresh_by_its_budget
test_scan_publishes_a_missing_poll_for_a_recorded_pr
test_scan_does_not_overwrite_a_pr_recorded_meanwhile
test_scan_does_not_rearm_a_retired_merged_poll
test_scan_arms_a_replacement_pr_despite_an_old_merge_marker
test_scan_ignores_non_canonical_done_lines
test_scan_reads_the_ready_line_past_supervisor_annotations
test_scan_reads_the_ready_line_past_a_wait_on_the_same_pr
test_scan_replaces_a_recorded_pr_named_by_an_older_line
test_scan_failed_replacement_restores_previous_watch
test_scan_keeps_a_recorded_pr_the_log_never_named
test_scan_does_not_replace_a_merged_pr
test_scan_does_not_replace_a_pr_whose_merge_is_being_recorded
test_scan_keeps_the_watch_when_replacement_status_changes_during_reads
test_scan_replacement_keeps_the_watch_it_cannot_take_over
test_scan_reports_a_timed_out_registration_once_and_retries
test_scan_keeps_a_notice_owed_until_its_wake_is_queued
test_scan_reports_a_timeout_during_poll_preparation
test_watcher_queues_a_scan_cut_at_the_check_bound
test_watcher_sweep_records_a_reported_pr
test_valid_recording_and_merge_derivation
test_rejected_metacharacter_bytes_are_inert
test_static_poll_contract
test_degraded_watch_opt_in_absent_preserves_merged_only_behavior
test_degraded_watch_flag_refreshes_each_sweep
test_degraded_watch_flag_in_an_overridden_home
test_github_degraded_poll
test_degraded_poll_wakes_once_per_transition
test_degraded_wake_survives_an_unsaved_marker
test_rearm_failure_after_partial_publish_restores_watch_identities
test_term_during_pr_baseline_move_restores_registration
test_atomic_interruption_leaves_no_partial_artifact
test_concurrent_watcher_sees_only_complete_publication
test_poll_publication_refuses_unsafe_destinations
test_live_artifact_single_link_and_privacy_validation
test_registered_poll_survives_template_update_and_relaunch
test_device_renumbered_poll_stays_armed
test_device_rerecord_refuses_tampered_artifacts
test_device_rerecord_serializes_direct_rearm
test_device_rerecord_serializes_rerecord
test_postrename_poll_validation_revokes_and_retries
test_bootstrap_leaves_unauthenticated_checks
test_custom_snapshot_cleanup_on_signal
test_returned_custom_check_descendants_are_drained
test_timed_out_custom_check_surfaces_with_partial_output
test_teardown_removes_poll_artifacts
