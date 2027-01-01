#!/usr/bin/env bash
# fm-park.sh - park a ship lane whose PR or MR only awaits human review, watch
# it while its agent is stopped, relaunch a fresh worker on review activity,
# and clean the lane up once the merge poll sees it merged.
#
# Usage:
#   fm-park.sh gate <task-id> [--expect-head <sha>]
#   fm-park.sh park <task-id>
#   fm-park.sh resume <task-id> --trigger <text>
#   fm-park.sh land <task-id> [--if-eligible] [--detach]
#   fm-park.sh tick
#   fm-park.sh list
#   fm-park.sh run <task-id> park|resume|release|land [<args>...]   (internal)
#
# gate is read-only: one fresh forge read of the task's recorded pr= (GitHub
# through one gh GraphQL read, GitLab through glab api for the merge request and
# all pages of its discussions), never a cached verdict. It prints "clean head=<sha>" and
# exits 0, or prints one "unclean: <reason>" line per failing condition and
# exits 3; an unreadable forge, an unsupported provider, or a missing pr= exits 1
# and is never clean. Clean means ready to merge except for a human approval:
#   - open and not a draft;
#   - no conflict, not behind its base, mergeability computed (GitHub mergeable
#     MERGEABLE with mergeStateStatus CLEAN, BLOCKED or HAS_HOOKS; GitLab
#     has_conflicts false with detailed_merge_status mergeable or not_approved);
#   - CI green on the current head (GitHub statusCheckRollup SUCCESS or all
#     checks green under github_checks_not_green in bin/fm-pr-lib.sh, which
#     counts only when the gate read every check: a rollup with more than 100
#     checks or with none falls back to the rollup state;
#     GitLab head_pipeline success with its sha the MR's sha); no
#     CI reported on the current head is not green; on GitHub every check the
#     base branch requires has also reported on the head, read with
#     bin/fm-pr-merge.sh's required-check reading (bin/fm-pr-lib.sh), because
#     the rollup holds only checks that reported; an unreadable requirement
#     is unclean. On GitHub only, a check named exactly in
#     config/park-maintainer-checks (one name per line, # comments) waits on a
#     maintainer: when every check that is not green is named there and the
#     base branch's required checks read and hold none of them, CI reads
#     awaiting_maintainer,
#     which this gate and the relaunch triggers accept as pending. Nothing
#     else reads the list, so bin/fm-pr-merge.sh and away merges still see
#     the check as red;
#   - no changes requested (GitHub reviewDecision; GitLab requested_changes);
#   - zero unresolved review threads, all of them read (a failed GitLab
#     discussions read counts as not all read);
#   - automated reviewers settled: every reviewer bot that has ever posted on
#     the PR has submitted a review bound to the current head (a comment, or a
#     comment edited later, does not prove its review finished), or the quiet
#     window has elapsed since the anchor. The push time is the
#     earliest check suite created on the head commit on GitHub (its committer
#     time only when no check suite exists) and the head pipeline's creation on
#     GitLab; the anchor is the later of that and the newest CI completion on
#     the head, so the window never starts before CI finished. A reviewer bot is a GitHub Bot account or
#     [bot] login, a GitLab group or project access-token bot
#     (group_<n>_bot_..., how CodeRabbit appears on gitlab.com), or a login
#     listed in config/contribution-review-bots. The window is
#     FM_PARK_QUIET_SECS seconds (default 900), so a PR no bot touched parks
#     only after it, never the moment CI turns green.
# With --expect-head, a head other than <sha> is unclean too.
#
# park re-establishes everything itself and accepts no verdict as input. It
# refuses unless: the task is a ship with pr= and an armed merge poll
# (state/<id>.check.sh); its backend can prove a stop and launch a replacement;
# its local copy is clean with HEAD equal to the forge
# head; bin/fm-crew-state.sh reads done or paused and the declared wait is not a
# paused [wait=job] line (the worker's own running job); the agent is idle; the
# steering inbox holds no unhandled message; and the gate is clean. It then
# durably leases a Treehouse slot to the task (treehouse lease, state-only, so a
# later get never hands the copy out and prune never removes it even if the
# endpoint shell dies; bin/fm-teardown.sh's treehouse return releases it),
# evaluates the gate again with --expect-head immediately before the stop,
# acquires the same inbox-delivery lock as fm-send, checks once more that the
# agent is idle, the inbox empty and no job wait declared, writes
# state/<id>.review-park marked pending=1, stops the agent with
# bin/fm-control.sh exit (endpoint, branch, PR, task record, brief, and copy all
# stay), rewrites the record without pending once the stop is confirmed, and
# appends a declared paused: line to the task's status log (reported upward in a
# secondmate home). A refusal before the pending record leaves no record and the
# agent running; a lease already taken stays until teardown, which is harmless.
# A pending record is watched, relaunches on feedback only once its stop is
# confirmed, because a relaunch replaces the agent, and crew state reads it as
# parking. Each tick promotes a pending record to parked once its agent is
# confirmed dead and drops it only if still alive after the stop timeout.
#
# With the config/park-release-slot presence flag (off by default), a park that
# confirmed its stop also returns the copy's Treehouse pool slot, directly or
# through a detached release a later tick starts, so a lane that
# only waits on its reviewer holds no slot. It releases only a pool slot it
# leased above, on a backend whose relaunch can start in another copy
# (bin/fm-control-lib.sh fm_control_backend_relaunch_moves_copy: herdr, rex),
# and only while the copy is clean with untracked files counted, its HEAD is
# still the PR head the gate just verified on the forge, its HEAD is on the
# recorded ship branch (branch=, default fm/<id>) or detached, the ship branch,
# if it exists, is at that head, and its owner claim is this task's or absent.
# A detached HEAD with no ship branch is released, and resume creates the
# branch at the parked head. Under the Treehouse project lock it then removes the
# harness wiring the recorded adapter keeps inside the copy
# (fm_control_harness_wiring_paths), detaches HEAD so the ship branch stays in
# the repository for the next copy, runs treehouse return --force
# --if-lease-holder <id>, drops the owner claim, and rewrites the task record's
# worktree= to the never-created path state/<id>.released-copy, so no record
# names a slot the pool may hand to another task. A refusal before the detach
# leaves HEAD and all refs unchanged. A failure after the detach, in the
# slot_releasing write or in treehouse return, tries to check out the ship
# branch again. Either way the lane stays parked in its copy, and the outcome
# line names why. For a confirmed parked lane that has
# no slot_released and no resume_error, when no relaunch trigger fired, a tick
# only starts the release as a detached lane action (run release, under the lane
# lock); a refusal is reported once per reason and retried on later ticks.
# Park and the detached release share one guard: the release takes without
# waiting the task's control lock that fm-control holds for every lifecycle
# action, keeps it to the end, and refuses unless the task record's spawn_gen
# still equals the one the park saved and the recorded endpoint's agent reads
# dead, so a worker relaunched by fm-control keeps its copy. A relaunch leaves
# the park record, so a changed or missing spawn_gen stays refused until a new
# park saves a new one. A busy
# control lock leaves park keeping the copy and makes a tick retry silently.
# Teardown of a released lane finds
# no copy and cleans up only the record and endpoint.
#
# resume writes a note naming the PR, the parked head and the trigger, then runs
# bin/fm-control.sh relaunch --note-file, which starts a fresh agent of the
# recorded adapter in the same copy on the same branch with its original brief
# plus that note. A released lane first gets a copy again under the project
# lock: treehouse get --lease --lease-holder <id> from the project, an owner
# claim, a checkout of the ship branch (created at the parked head when it is
# gone), and worktree= rewritten to that copy; the relaunch then starts there.
# A retry after a failure reuses a copy the record already names only while
# treehouse status shows it leased to this task; a copy that is no longer leased
# to it loses the claim and is replaced by a new lease, and an unreadable status
# or a missing row fails the relaunch with nothing changed. A working: line superseding the declared wait is appended just
# before the launch, so the fresh worker's own reports always follow it. Success
# removes the park record; failure keeps it with resume_error=, which crew state
# reports as blocked and which stops tick retrying until resume runs by hand.
# The one exception is a released lane whose pool has no free copy: it stays
# parked and released, the wait is reported once (resume_waiting=), and each
# later tick starts the resume again while the trigger is still pending.
#
# land waits for any other park action on the lane to finish, runs
# bin/fm-teardown.sh <task-id> (never --force), so every teardown gate still
# applies, and prints one outcome line naming the lane and its PR. With
# --if-eligible it does nothing unless the lane is eligible for merge-time
# cleanup (land_eligible below: parked, or config/auto-land present). With
# --detach it starts the land as a detached action (below), prints "automatic
# cleanup started", and returns at once; with --queue it only saves the request.
# The request (state/<id>.review-park-land) records the merged PR as pr=, and
# a land holding the lane lock drops a request whose pr= is not the lane's
# current pr= without acting, so a stale request never tears down a lane that
# has moved on to another PR. Only the detached cleanup removes its request,
# after its outcome report is saved (teardown leaves it), so a cleanup killed
# mid-teardown is retried; a request whose task record is gone is dropped by
# the tick. bin/fm-watch.sh runs
# land --if-eligible --detach for every merged lane from its merged-poll path
# after the merge outcome is recorded, also when bin/fm-pr-merge.sh recorded it
# first, which makes the watcher the one owner of a merged lane's teardown.
#
# tick is what bin/fm-watch.sh runs every check interval. With
# neither config/auto-land nor config/park-on-review, and no park record, it exits
# after those file tests. Otherwise, holding state/.review-park-tick.lock (a
# held lock exits silently):
#   - pending merged-lane cleanup requests (state/<id>.review-park-land) are
#     retried when the lane lock is free; outcome reports survive task teardown;
#   - the outcome lines detached actions published since the last tick are
#     collected with this tick's close lines;
#   - each parked lane gets one forge read; a trigger relaunches it, a merge is
#     left to the merge poll, and a close without merge is reported once;
#   - with config/auto-land or config/park-on-review, each other idle ship lane
#     with pr= and an armed merge poll gets one forge read:
#     a close without merge is reported once (marker
#     state/.review-park-closed-<id>), and with config/park-on-review a clean
#     gate parks it.
# Relaunch triggers on a parked lane: the head moved, checks failing, changes
# requested, a merge conflict, any unresolved review thread, or any new
# comment (inline review-thread replies included), review or note created or
# edited after the park (an approval with
# no body is not a comment). A branch merely behind its base is a trigger only
# with config/park-release-slot, where the forge's behind state means a rebase
# is due before the PR can merge. It
# records its outcome and close lines as one check park-on-review wake before
# it removes the reports they came from or marks a close as reported, then
# prints them for the watcher to ring; when the wake cannot be recorded it
# removes and prints nothing, so the next tick retries. A quiet tick prints
# nothing.
#
# A lane action started by tick (park, resume, release) or by the merge poll (land) runs
# detached, as fm-park.sh run, in its own process group with stdio closed, so it
# outlives the watcher iteration that started it and no tick or watcher budget
# can cut it short. It takes the lane's lock itself (state/.review-park-<id>.lock,
# held by every park, resume, release and land), so a lane runs one action at a time and
# tick skips a lane whose lock is held. Its stdout outcome line, if any, is
# published as state/.review-park-report-<id>-<epoch>-<pid> (a park refusal
# prints none), and the next tick reports it.
# Forge reads are bounded by FM_PARK_READ_SECS (default 15). Each lifecycle
# call an action makes (bin/fm-control.sh exit or relaunch, bin/fm-teardown.sh)
# is bounded by FM_PARK_ACTION_SECS (default 900), a hang backstop well above
# the bounded waits those owners keep themselves. A whole tick holds only reads
# and action starts and ends within FM_PARK_TICK_SECS (default 180), well under
# the watcher's stale grace: every read is cut to what the tick has left. A tick
# that runs out of time saves the lane it did not reach
# (state/.review-park-tick-next) and the next tick starts there.
# Parked lanes use only the first half of the tick, reserving the rest for
# unparked lanes.
#
# list prints each parked lane: id, PR, parked head, when it parked, and
# whether its copy went back to the pool.
#
# The record is key=value lines (pr, head, parked_at, slot_leased, spawn_gen,
# the task's spawn_gen when it parked, never refreshed, pending
# until the stop is confirmed, slot_released while the copy is back in the
# pool, slot_releasing from just before the copy is returned until the release
# is fully recorded, so a release cut short is resumed like a released lane;
# a release cut short after slot_releasing is written but before the copy is
# returned is not retried, so that lane keeps its copy until review activity
# relaunches it or someone cleans it up by hand, as without the feature,
# release_refused with the reason a release was last refused,
# resume_waiting while a relaunch waits for a free copy, and resume_error after
# a failed relaunch), mode 0600, published by
# rename.
# GraphQL and jq programs below are literal, not shell expressions.
# shellcheck disable=SC2016
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
export FM_HOME FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG"

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$SCRIPT_DIR/fm-task-inbox-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$SCRIPT_DIR/fm-control-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-parent-channel-lib.sh
. "$SCRIPT_DIR/fm-parent-channel-lib.sh"

# The lifecycle owners this script drives; the overrides exist for tests.
CONTROL_BIN="${FM_PARK_CONTROL_BIN:-$SCRIPT_DIR/fm-control.sh}"
TEARDOWN_BIN="${FM_PARK_TEARDOWN_BIN:-$SCRIPT_DIR/fm-teardown.sh}"
CREW_STATE_BIN="${FM_PARK_CREW_STATE_BIN:-$SCRIPT_DIR/fm-crew-state.sh}"
QUIET_SECS=${FM_PARK_QUIET_SECS:-900}
READ_SECS=${FM_PARK_READ_SECS:-15}
ACTION_SECS=${FM_PARK_ACTION_SECS:-900}
TICK_SECS=${FM_PARK_TICK_SECS:-180}
LOCK_SECS=${FM_PARK_LOCK_SECS:-60}
for v in "$QUIET_SECS" "$READ_SECS" "$ACTION_SECS" "$TICK_SECS" "$LOCK_SECS"; do
  case "$v" in ''|*[!0-9]*) printf 'fm-park: timing overrides must be whole seconds\n' >&2; exit 2 ;; esac
done

usage() { sed -n '2,/^set -eu$/s/^# \{0,1\}//p' "$0"; }
die() { printf 'fm-park: %s\n' "$*" >&2; exit "${2:-1}"; }

LOCKS_HELD=
release_locks() {
  local lock
  for lock in $LOCKS_HELD; do fm_lock_release "$lock" || true; done
  LOCKS_HELD=
}
cleanup() {
  release_locks
  [ -z "${PARK_TMP:-}" ] || rm -rf -- "$PARK_TMP"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
PARK_TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-park.XXXXXX") || die "cannot create a temporary directory"

lock_try() {  # <lock-path>
  fm_lock_try_acquire "$1" || return 1
  LOCKS_HELD="$LOCKS_HELD $1"
}
lock_wait() {  # <lock-path> <max-seconds>
  fm_lock_acquire_wait_max "$1" "$2" || return 1
  LOCKS_HELD="$LOCKS_HELD $1"
}
lock_drop() {  # <lock-path>
  fm_lock_release "$1" || true
  LOCKS_HELD=${LOCKS_HELD// $1/}
}

# The epoch second a tick must end by; empty outside tick.
DEADLINE=
# step_secs <secs> prints that bound cut to what the tick has left, and fails
# once nothing is left.
step_secs() {  # <secs>
  local left
  [ -n "$DEADLINE" ] || { printf '%s\n' "$1"; return 0; }
  left=$(( DEADLINE - $(date +%s) ))
  [ "$left" -gt 0 ] || return 1
  if [ "$left" -lt "$1" ]; then printf '%s\n' "$left"; else printf '%s\n' "$1"; fi
}
lane_lock() { printf '%s/.review-park-%s.lock' "$STATE" "$1"; }

# Succeeds while another park action holds the lane.
lane_busy() {  # <id>
  local lock
  lock=$(lane_lock "$1")
  fm_lock_try_acquire "$lock" || return 0
  fm_lock_release "$lock" || true
  return 1
}

# Starts fm-park.sh run <id> <verb> <args...> detached: its own process group
# (so a bound on the caller's group cannot reach it), nohup, and stdio closed
# (so it holds no pipe of the watcher open), in a subshell that returns at once.
action_start() {  # <id> <verb> <args...>
  ( set -m 2>/dev/null || true
    nohup "$SCRIPT_DIR/fm-park.sh" run "$@" </dev/null >/dev/null 2>&1 & )
}

# Publishes one outcome line for the next tick to report.
report_write() {  # <id> <line>
  local tmp
  tmp=$(mktemp "$STATE/.review-park.XXXXXX") || return 1
  if ! { printf '%s\n' "$2" > "$tmp" && mv -f -- "$tmp" "$STATE/.review-park-report-$1-$(date +%s)-$$"; }; then
    rm -f -- "$tmp"
    return 1
  fi
}

agent_idle() {  # <id>
  local verdict
  verdict=$(fm_busy_classify_meta "$STATE/$1.meta" "$1" "$STATE" 2>/dev/null || true)
  case "$verdict" in idle\ *) return 0 ;; *) return 1 ;; esac
}

# 0 when the worker's newest own declaration is a [wait=job] pause. The overdue
# alert the supervisor writes for the lane, its answer, and captain-held lines
# are not the worker's declarations and are read past.
job_wait_declared() {  # <id>
  local id=$1 line verb key tmp=$PARK_TMP/job-wait
  [ -f "$STATE/$id.status" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    status_line_verb "$line" verb
    case "$verb" in
      "$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT") continue ;;
      blocked)
        _fm_decision_key "$line" "" key || key=
        [ "$key" != "paused-overdue-$id" ] || continue
        ;;
    esac
    printf '%s\n' "$line"
  done < "$STATE/$id.status" > "$tmp" || return 0
  status_is_job_wait "$(status_declared_wait_line "$tmp")"
}

# An idle agent with no instruction waiting for it and no declared wait for its
# own running job; prints the refusal and returns 1 otherwise.
agent_quiet() {  # <id>
  if job_wait_declared "$1"; then
    echo "the worker declared a wait for its own running job (paused [wait=job])"; return 1
  fi
  if find "$STATE/$1.inbox" -maxdepth 1 -name '*.msg' 2>/dev/null | grep -q .; then
    echo "an instruction is waiting in the steering inbox"; return 1
  fi
  agent_idle "$1" || { echo "the agent is not idle ($(fm_busy_classify_meta "$STATE/$1.meta" "$1" "$STATE" 2>/dev/null || echo unknown))"; return 1; }
}

task_id_ok() { [ -n "$1" ] && fm_pr_task_id_valid "$1"; }

record_path() { printf '%s/%s.review-park' "$STATE" "$1"; }
record_get() { fm_meta_get "$(record_path "$1")" "$2"; }

record_write() {  # <id> <key=value>...
  local id=$1 tmp dest
  shift
  dest=$(record_path "$id")
  tmp=$(mktemp "$STATE/.review-park.XXXXXX") || return 1
  if ! { printf '%s\n' "$@" > "$tmp" && chmod 0600 "$tmp" && mv -f -- "$tmp" "$dest"; }; then
    rm -f -- "$tmp"
    return 1
  fi
}

# Rewrites one key of the park record and keeps every other line; an empty
# value drops the key.
record_set() {  # <id> <key> [<value>]
  local id=$1 key=$2 value=${3-} line
  local -a kept=()
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in "$key="*) ;; *) kept+=("$line") ;; esac
  done < "$(record_path "$id")" || return 1
  [ -z "$value" ] || kept+=("$key=$value")
  record_write "$id" "${kept[@]}"
}

# Marks a failed relaunch in one rewrite: resume_error is set and pending is
# dropped, so no record keeps both.
record_resume_failed() {  # <id>
  local id=$1 line
  local -a kept=()
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in pending=*|resume_error=*) ;; *) kept+=("$line") ;; esac
  done < "$(record_path "$id")" || return 1
  record_write "$id" "${kept[@]}" "resume_error=$(date +%s)"
}

released_copy() { printf '%s/%s.released-copy' "$STATE" "$1"; }

# Rewrites the task record's worktree= under its meta lock, in place, so the
# PR fields stay after it as fm_pr_metadata_identity_parse requires.
meta_set_worktree() {  # <id> <path>
  local id=$1 path=$2 meta lock tmp line rc=0 seen=0
  meta="$STATE/$id.meta"
  lock=$(fm_meta_lock_path "$meta") || return 1
  lock_wait "$lock" 60 || return 1
  if tmp=$(mktemp "$STATE/.review-park.XXXXXX"); then
    {
      while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
          worktree=*) printf 'worktree=%s\n' "$path"; seen=1 ;;
          *) printf '%s\n' "$line" ;;
        esac
      done < "$meta" && { [ "$seen" -eq 1 ] || printf 'worktree=%s\n' "$path"; }
    } > "$tmp" && chmod 0600 "$tmp" && mv -f -- "$tmp" "$meta" || rc=1
    rm -f -- "$tmp"
  else
    rc=1
  fi
  lock_drop "$lock"
  return "$rc"
}

status_append() {  # <id> <line>
  printf '%s\n' "$2" >> "$STATE/$1.status"
}

config_names_json() {  # <config-file-name>
  [ -f "$CONFIG/$1" ] || { printf '[]\n'; return 0; }
  jq -Rn '[inputs | gsub("^\\s+|\\s+$"; "") | select(length > 0 and (startswith("#") | not))]' \
    "$CONFIG/$1"
}

# --- forge snapshot ---------------------------------------------------------
# snapshot <pr-url> prints one normalized JSON object, the only input the gate
# and trigger programs read, so both providers share one decision procedure.

GITHUB_QUERY='query($owner:String!,$repo:String!,$number:Int!,$endCursor:String){repository(owner:$owner,name:$repo){pullRequest(number:$number){
  state isDraft headRefOid baseRefName mergeable mergeStateStatus reviewDecision
  commits(last:1){nodes{commit{oid committedDate checkSuites(first:100){nodes{createdAt}} statusCheckRollup{state contexts(first:100){pageInfo{hasNextPage} nodes{__typename ... on CheckRun{name status conclusion startedAt completedAt} ... on StatusContext{context state createdAt}}}}}}}
  reviewThreads(first:100){totalCount nodes{isResolved comments(last:100){totalCount nodes{author{login __typename} createdAt updatedAt}}}}
  reviews(last:100){totalCount nodes{author{login __typename} state body submittedAt updatedAt commit{oid}}}
  comments(first:100,after:$endCursor){totalCount nodes{author{login __typename} createdAt updatedAt} pageInfo{hasNextPage endCursor}}
}}}'

GITHUB_NORMALIZE='
  .data.repository.pullRequest as $p
  | if ($p | type) != "object" then error("no pull request") else . end
  | ($p.commits.nodes[0].commit) as $c
  | if ($c.oid // "") != $p.headRefOid then error("head commit read is incoherent") else . end
  | ($c.statusCheckRollup) as $r
  | (if $r != null and $r.contexts.pageInfo.hasNextPage == false then $waits else [] end) as $waits
  | {
      provider: "github",
      state: ($p.state | ascii_downcase),
      draft: ($p.isDraft == true),
      head: $p.headRefOid,
      merge_status: ($p.mergeStateStatus // "UNKNOWN"),
      conflict: (if $p.mergeable == "CONFLICTING" or $p.mergeStateStatus == "DIRTY" then "conflict"
                 elif $p.mergeStateStatus == "BEHIND" then "behind"
                 elif $p.mergeable == "UNKNOWN" or $p.mergeStateStatus == "UNKNOWN" then "unknown"
                 else "none" end),
      blocked_other: (if ($p.mergeStateStatus // "UNKNOWN") | IN("CLEAN","BLOCKED","HAS_HOOKS","DIRTY","BEHIND","UNKNOWN","DRAFT","UNSTABLE")
                      then null else $p.mergeStateStatus end),
      ci: (if $r == null then "none"
           elif $r.state == "SUCCESS" or ($checks_green and $r.contexts.pageInfo.hasNextPage == false
             and ($r.contexts.nodes | length) > 0) then "success"
           elif ($waits | length) > 0 then "awaiting_maintainer"
           elif ($r.state | IN("FAILURE","ERROR")) then "failure" else "pending" end),
      ci_done_at: ([$r.contexts.nodes[]? | (.completedAt // .createdAt)] | map(select(. != null)) | max),
      pushed_at: ([$c.checkSuites.nodes[]?.createdAt | select(. != null)] | min // $c.committedDate),
      changes_requested: ($p.reviewDecision == "CHANGES_REQUESTED"),
      threads_unresolved: ([$p.reviewThreads.nodes[] | select(.isResolved | not)] | length),
      threads_complete: ($p.reviewThreads.totalCount <= ($p.reviewThreads.nodes | length)),
      comments_complete: (($p.comments.totalCount // -1) <= ($p.comments.nodes | length)
        and $p.comments.pageInfo.hasNextPage == false
        and ($p.reviews.totalCount // -1) <= ($p.reviews.nodes | length)
        and ([$p.reviewThreads.nodes[]? | (.comments.totalCount // -1) <= (.comments.nodes | length)] | all)),
      activity: (
        [$p.comments.nodes[] | {author: (.author.login // "ghost"), bot: (.author.__typename == "Bot"),
          at: .createdAt, touched: (.updatedAt // .createdAt), on_head: false, approval_only: false}]
        + [$p.reviews.nodes[] | {author: (.author.login // "ghost"), bot: (.author.__typename == "Bot"),
          at: .submittedAt, touched: (.updatedAt // .submittedAt), on_head: (.commit.oid == $p.headRefOid),
          approval_only: (.state == "APPROVED" and ((.body // "") | length) == 0)}]
        + [$p.reviewThreads.nodes[].comments.nodes[]? | {author: (.author.login // "ghost"), bot: (.author.__typename == "Bot"),
          at: .createdAt, touched: (.updatedAt // .createdAt), on_head: false, approval_only: false}]
        | map(select(.at != null)))
    }'

# The third input is false when the discussions read failed, so threads_complete
# reports that the same way a truncated GitHub read does.
GITLAB_NORMALIZE='
  .[0] as $mr | .[1] as $d
  | if ($mr | type) != "object" or ($d | type) != "array" then error("invalid merge request read") else . end
  | ($mr.detailed_merge_status // "unchecked") as $s
  | ($mr.head_pipeline | if . != null and .sha == $mr.sha then . else null end) as $hp
  | ($hp.status // null) as $ps
  | {
      provider: "gitlab",
      state: (if $mr.state == "opened" then "open" else $mr.state end),
      draft: (($mr.draft // $mr.work_in_progress // false) == true),
      head: $mr.sha,
      merge_status: $s,
      conflict: (if $mr.has_conflicts == true or ($s | IN("conflict","broken_status")) then "conflict"
                 elif $s == "need_rebase" then "behind"
                 elif ($s | IN("checking","unchecked","preparing","approvals_syncing")) then "unknown"
                 else "none" end),
      blocked_other: (if $s | IN("mergeable","not_approved","conflict","broken_status","need_rebase","checking",
                                 "unchecked","preparing","approvals_syncing","requested_changes","draft_status",
                                 "ci_must_pass","ci_still_running","discussions_not_resolved","not_open")
                      then null else $s end),
      ci: (if $ps == null then "none" elif $ps == "success" then "success"
           elif ($ps | IN("failed","canceled")) then "failure" else "pending" end),
      ci_done_at: ($hp.finished_at // null),
      pushed_at: ($hp.created_at // null),
      changes_requested: ($s == "requested_changes"),
      threads_unresolved: ([$d[].notes[]? | select(.resolvable == true and .resolved != true)] | length),
      threads_complete: (.[2] == true),
      comments_complete: true,
      activity: [$d[] | .notes[]? | select(.system != true)
        | {author: (.author.username // "ghost"), bot: false, at: .created_at,
           touched: (.updated_at // .created_at), on_head: false, approval_only: false}]
    }'

# The required checks of the PR's base branch, as {required, missing} name
# arrays where missing holds those not yet reported on its head, read with the
# same required-check reading bin/fm-pr-merge.sh does; fails when any
# requirement cannot be read.
github_required_unreported() {  # <graphql-json>
  local raw=$1 base head rollup secs out
  base=$(printf '%s' "$raw" | jq -er '.data.repository.pullRequest.baseRefName | select(type == "string" and length > 0)') || return 1
  head=$(printf '%s' "$raw" | jq -r '.data.repository.pullRequest.headRefOid')
  rollup=$(printf '%s' "$raw" | jq -c '{statusCheckRollup: (.data.repository.pullRequest.commits.nodes[0].commit.statusCheckRollup.contexts.nodes // [])}') || return 1
  secs=$(step_secs "$READ_SECS") || return 1
  # shellcheck disable=SC2016
  out=$(fm_run_timed "$secs" bash -c '
    . "$1/fm-pr-lib.sh"
    PR_OWNER=$2 PR_REPO=$3
    github_read_required_contexts "$4" && github_read_required_producers "$5" \
      && printf "%s\n" "$FM_PR_GITHUB_REQUIRED" \
      && github_required_checks_missing "$6" "$FM_PR_GITHUB_REQUIRED" "$FM_PR_GITHUB_PRODUCERS"' \
    _ "$SCRIPT_DIR" "$FM_PR_OWNER" "$FM_PR_REPO" "$base" "$head" "$rollup" 2>/dev/null) || return 1
  printf '%s' "$out" | jq -Rsc 'split("\n") | {required: (.[0] | fromjson | map(.context) | unique),
    missing: (.[1:] | map(select(length > 0)))}'
}

# snapshot <pr-url> [--required]: --required adds required_missing, the GitHub
# required checks not yet reported on the head (null when unreadable), which
# only the gate reads.
snapshot() {  # <pr-url> [--required]
  local url=$1 raw mr discussions enc secs snap required complete rollup red waits
  fm_pr_url_parse "$url" || return 1
  case "$FM_PR_PROVIDER" in
    github)
      command -v gh >/dev/null 2>&1 || return 1
      fm_pr_github_host_export "$FM_PR_HOST"
      secs=$(step_secs "$READ_SECS") || return 1
      raw=$(fm_run_timed "$secs" gh api graphql --paginate --slurp -f query="$GITHUB_QUERY" \
        -F "owner=${FM_PR_PATH%%/*}" -F "repo=${FM_PR_PATH#*/}" -F "number=$FM_PR_NUMBER" 2>/dev/null) || return 1
      raw=$(printf '%s' "$raw" | jq -ce '
        select(type == "array" and length > 0)
        | select(all(.[]; .errors == null and .data.repository.pullRequest != null))
        | map(.data.repository.pullRequest) as $pages
        | select(all($pages[]; .headRefOid == $pages[0].headRefOid))
        | {data:{repository:{pullRequest:($pages[0] + {comments:($pages[0].comments + {
            totalCount:$pages[-1].comments.totalCount,
            pageInfo:$pages[-1].comments.pageInfo,
            nodes:[$pages[] | .comments.nodes[]?]})})}}}' 2>/dev/null) || return 1
      rollup=$(printf '%s' "$raw" | jq -c '{statusCheckRollup: (.data.repository.pullRequest.commits.nodes[0].commit.statusCheckRollup.contexts.nodes // [])}') || return 1
      red=$(github_checks_not_green "$rollup") || return 1
      # The checks not green, when every one is named as waiting on a maintainer.
      waits=$(printf '%s' "$red" | jq -Rsc --argjson named "$(config_names_json park-maintainer-checks)" '
        split("\n") | map(select(length > 0)) | if length > 0 and all(.[]; IN($named[])) then . else [] end') || return 1
      required='{"required":null,"missing":null}'
      if [ "$waits" != "[]" ] || [ "${2-}" = --required ]; then
        required=$(github_required_unreported "$raw") || required='{"required":null,"missing":null}'
      fi
      # A required named check, or an unreadable requirement, keeps every check red
      # for every reader, so a parked lane still wakes on it.
      waits=$(jq -nc --argjson w "$waits" --argjson r "$required" \
        'if ($r.required | type) == "array" and all($w[]; IN($r.required[]) | not) then $w else [] end')
      snap=$(printf '%s' "$raw" | jq -c --argjson checks_green "$([ -z "$red" ] && echo true || echo false)" \
        --argjson waits "$waits" "$GITHUB_NORMALIZE" 2>/dev/null) || return 1
      [ "${2-}" = --required ] || { printf '%s\n' "$snap"; return 0; }
      printf '%s' "$snap" | jq -c --argjson r "$required" '. + {required_missing: $r.missing}'
      ;;
    gitlab)
      command -v glab >/dev/null 2>&1 || return 1
      enc=$(jq -rn --arg p "$FM_PR_PATH" '$p | @uri')
      secs=$(step_secs "$READ_SECS") || return 1
      mr=$(fm_run_timed "$secs" glab api --hostname "$FM_PR_HOST" \
        "projects/$enc/merge_requests/$FM_PR_NUMBER" 2>/dev/null) || return 1
      secs=$(step_secs "$READ_SECS") || return 1
      # A failed merge request read above means the forge is unreadable and
      # retries; a failed discussions read here reports incomplete threads.
      # --paginate prints one JSON array per page; together they are one list.
      if discussions=$(fm_run_timed "$secs" glab api --paginate --hostname "$FM_PR_HOST" \
          "projects/$enc/merge_requests/$FM_PR_NUMBER/discussions?per_page=100" 2>/dev/null) \
        && [ -n "$discussions" ] \
        && discussions=$(printf '%s\n' "$discussions" \
          | jq -cs '[.[] | if type == "array" then .[] else error("invalid discussions page") end]' 2>/dev/null); then
        complete=true
      else
        discussions='[]'
        complete=false
      fi
      printf '%s\n%s\n%s\n' "$mr" "$discussions" "$complete" | jq -cs "$GITLAB_NORMALIZE" 2>/dev/null
      ;;
    *) return 1 ;;
  esac
}

JQ_TIME='def ts: if . == null then null else (try (sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601) catch null) end;'

GATE_PROGRAM="$JQ_TIME"'
  def isbot: .bot or (.author | test("\\[bot\\]$")) or (.author | test("^(group|project)_[0-9]+_bot_"))
    or (.author as $a | any($bots[]; . == $a));
  . as $s
  | ($s.ci | IN("success","awaiting_maintainer")) as $ci_ready
  | ($s.pushed_at | ts) as $pushed
  | ([($s.ci_done_at | ts), $pushed] | map(select(. != null)) | max) as $anchor
  | ([$s.activity[] | select(isbot) | .author] | unique) as $seen
  | (if $anchor == null then null else ($anchor + $quiet - $now) end) as $left
  | ($anchor != null and ($left <= 0 or (($seen | length) > 0
       and all($seen[]; . as $b | any($s.activity[]; .author == $b and .on_head))))) as $settled
  | [
      (if $s.state != "open" then "the PR is \($s.state)" else empty end),
      (if $s.draft then "the PR is a draft" else empty end),
      (if $expect != "" and $s.head != $expect then "the head moved from \($expect[0:12]) to \($s.head[0:12])" else empty end),
      (if $s.conflict == "conflict" then "the PR has merge conflicts"
       elif $s.conflict == "behind" then "the branch is behind its base"
       elif $s.conflict == "unknown" then "mergeability is not computed yet (\($s.merge_status))" else empty end),
      (if $s.blocked_other != null then "the forge reports merge status \($s.blocked_other)" else empty end),
      (if $ci_ready | not then "CI is \($s.ci) on head \($s.head[0:12])" else empty end),
      (if ($s | has("required_missing") | not) then empty
       elif $s.required_missing == null then "the required checks of the base branch could not be read"
       elif ($s.required_missing | length) > 0 then "required check(s) \($s.required_missing | join(", ")) have not reported on head \($s.head[0:12])"
       else empty end),
      (if $s.changes_requested then "changes are requested" else empty end),
      (if $s.threads_unresolved > 0 then "\($s.threads_unresolved) review thread(s) unresolved" else empty end),
      (if ($s.threads_complete | not) then "review threads could not all be read" else empty end),
      (if ($s.comments_complete | not) then "review comments could not all be read" else empty end),
      (if $settled or ($ci_ready | not) then empty
       elif ($seen | length) > 0 then "automated reviewers (\($seen | join(", "))) have not submitted a review of this head; quiet window \($left)s left"
       else "no automated reviewer has submitted a review of this head; quiet window \($left)s left" end)
    ]
  | {clean: (length == 0), head: $s.head, reasons: .}'

TRIGGER_PROGRAM="$JQ_TIME"'
  . as $s
  | {
      state: $s.state,
      triggers: [
        (if $s.head != $head then "the head moved to \($s.head[0:12])" else empty end),
        (if $s.ci == "failure" then "checks are failing on \($s.head[0:12])" else empty end),
        (if $s.changes_requested then "changes were requested" else empty end),
        (if $s.conflict == "conflict" then "the PR has merge conflicts" else empty end),
        (if $rebase and $s.conflict == "behind" then "the branch is behind its base and needs a rebase" else empty end),
        (if $s.threads_unresolved > 0 then "\($s.threads_unresolved) review thread(s) unresolved" else empty end),
        (if ($s.threads_complete | not) then "review threads could not all be read" else empty end),
        (if ($s.comments_complete | not) then "review comments could not all be read" else empty end),
        ([$s.activity[] | select(([.at, .touched] | map(ts // 0) | max) >= $parked and (.approval_only | not)) | .author] | unique
         | if length > 0 then "new comments from \(join(", "))" else empty end)
      ]
    }'

# gate_eval <id> <expect-head> prints the gate result JSON; returns 1 when the
# forge cannot be read.
gate_eval() {  # <id> <expect-head>
  local id=$1 expect=$2 pr snap bots
  pr=$(fm_meta_get "$STATE/$id.meta" pr)
  [ -n "$pr" ] || return 1
  snap=$(snapshot "$pr" --required) || return 1
  [ -n "$snap" ] || return 1
  bots=$(config_names_json contribution-review-bots) || return 1
  printf '%s' "$snap" | jq -c --argjson now "$(date +%s)" --argjson quiet "$QUIET_SECS" \
    --arg expect "$expect" --argjson bots "$bots" "$GATE_PROGRAM"
}

gate_print() {  # <gate-json>; returns 0 clean, 3 unclean
  if [ "$(printf '%s' "$1" | jq -r .clean)" = true ]; then
    printf 'clean head=%s\n' "$(printf '%s' "$1" | jq -r .head)"
    return 0
  fi
  printf '%s' "$1" | jq -r '.reasons[] | "unclean: " + .'
  return 3
}

cmd_gate() {
  local id=${1-} expect='' result
  task_id_ok "$id" || die "usage: fm-park.sh gate <task-id> [--expect-head <sha>]" 2
  shift
  if [ "${1-}" = --expect-head ]; then
    expect=${2-}
    fm_pr_head_valid "$expect" || die "--expect-head needs a full commit sha" 2
  fi
  [ -f "$STATE/$id.meta" ] || die "no task record for $id"
  result=$(gate_eval "$id" "$expect") || die "could not read the PR for $id from its forge"
  gate_print "$result"
}

# --- park ------------------------------------------------------------------

# Local preconditions that make a park reversible: an armed merge poll, a clean
# copy at the forge head, a worker that finished its turn and reported, and no
# instruction waiting for it. Prints the first refusal and returns 1.
park_preflight() {  # <id>
  local id=$1 meta kind pr wt crew secs backend
  meta="$STATE/$id.meta"
  [ -f "$meta" ] || { echo "no task record"; return 1; }
  backend=$(fm_backend_of_meta "$meta")
  if ! fm_control_backend_state_verified "$backend" ||
    ! fm_control_backend_exit_supported "$backend" ||
    ! fm_control_backend_relaunch_supported "$backend"; then
    echo "the ${backend:-unknown} backend cannot stop and relaunch the agent"; return 1
  fi
  kind=$(fm_meta_get "$meta" kind)
  [ "${kind:-ship}" = ship ] || { echo "only a ship lane can park (kind=$kind)"; return 1; }
  pr=$(fm_meta_get "$meta" pr)
  [ -n "$pr" ] || { echo "no PR is recorded (pr=)"; return 1; }
  if ! fm_pr_url_parse "$pr" || { [ "$FM_PR_PROVIDER" != github ] && [ "$FM_PR_PROVIDER" != gitlab ]; }; then
    echo "parking supports GitHub pull requests and GitLab merge requests only"; return 1
  fi
  [ -f "$STATE/$id.check.sh" ] || { echo "no merge poll is armed (run bin/fm-pr-check.sh first)"; return 1; }
  [ ! -e "$(record_path "$id")" ] || { echo "already parked"; return 1; }
  wt=$(fm_meta_get "$meta" worktree)
  [ -n "$wt" ] && [ -d "$wt" ] || { echo "the local copy is missing"; return 1; }
  [ -z "$(git -C "$wt" status --porcelain 2>/dev/null)" ] || { echo "the local copy has uncommitted changes"; return 1; }
  agent_quiet "$id" || return 1
  secs=$(step_secs 60) || { echo "the tick ran out of time"; return 1; }
  crew=$(FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE fm_run_timed "$secs" "$CREW_STATE_BIN" "$id" 2>/dev/null | head -1 || true)
  case "$crew" in
    'state: done '*|'state: paused '*) ;;
    *) echo "the worker has not finished at a ready report (${crew:-crew state unreadable})"; return 1 ;;
  esac
}

# The --root directory of the pool that holds a slot copy, or nothing for the
# default pool: a pool under <root>/.treehouse/<pool> is addressed through <root>.
slot_pool_root() {  # <wt>
  local pool
  pool=$(dirname "$(dirname "$(CDPATH='' cd -- "$1" && pwd -P)")") || return 1
  [ "$(basename "$(dirname "$pool")")" != .treehouse ] || dirname "$(dirname "$pool")"
}

# Prints "<status><TAB><lease holder>" for the pool row of a slot copy, with
# status none when the pool has no row for it; fails when the status cannot be
# read or parsed.
slot_row() {  # <project> <wt>
  local project=$1 wt=$2 secs root real out
  local -a rootarg=()
  real=$(CDPATH='' cd -- "$wt" && pwd -P) || return 1
  root=$(slot_pool_root "$wt") || return 1
  [ -z "$root" ] || rootarg=(--root "$root")
  secs=$(step_secs 60) || return 1
  out=$( (cd "$project" && fm_run_timed "$secs" treehouse status --json ${rootarg[@]+"${rootarg[@]}"}) 2>/dev/null \
    | jq -r --arg p "$real" '[.[] | select(.path == $p)] | first | if . == null then "none\t" else "\(.status)\t\(.lease_holder // "")" end' 2>/dev/null) || return 1
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

# Durable Treehouse lease for a pool slot; prints yes when taken, no when the
# copy is not a Treehouse slot, and fails when a slot cannot be leased.
slot_lease() {  # <id>
  local id=$1 meta project wt slot leased row holder secs root
  local -a rootarg=()
  meta="$STATE/$id.meta"
  project=$(fm_meta_get "$meta" project)
  wt=$(fm_meta_get "$meta" worktree)
  if [ -z "$project" ] || ! fm_treehouse_pool_slot "$project" "$wt"; then
    printf 'no\n'
    return 0
  fi
  # treehouse lease names a slot, resolved against the pool of the repository
  # it runs in, so a pool under a non-default root (<root>/.treehouse/<pool>)
  # is addressed through that root; the printed path is verified either way.
  slot=$(basename "$(dirname "$(CDPATH='' cd -- "$wt" && pwd -P)")")
  root=$(slot_pool_root "$wt") || return 1
  [ -z "$root" ] || rootarg=(--root "$root")
  # A lane parked before and relaunched since still holds its lease, which
  # treehouse lease refuses to take again, so this task's own lease counts.
  row=$(slot_row "$project" "$wt" 2>/dev/null) || row=
  holder=
  [ "${row%%$'\t'*}" != leased ] || holder=${row#*$'\t'}
  if [ "$holder" = "$id" ]; then
    printf 'yes\n'
    return 0
  fi
  secs=$(step_secs 60) || return 1
  leased=$( (cd "$project" && fm_run_timed "$secs" treehouse lease "$slot" --lease-holder "$id" ${rootarg[@]+"${rootarg[@]}"}) 2>/dev/null) || return 1
  [ "$(CDPATH='' cd -- "$leased" 2>/dev/null && pwd -P)" = "$(CDPATH='' cd -- "$wt" && pwd -P)" ] || return 1
  printf 'yes\n'
}

# Gives a parked lane's leased pool slot back to the pool. Returns 1 with the
# reason printed while the copy stays the lane's; returns 0 once the slot is
# returned, printing a warning when the records could not all follow it.
slot_release_locked() {  # <id> <head>
  local id=$1 head=$2 meta project wt backend branch harness lock path dirty local_head out warn='' alive gen current branch_head
  meta="$STATE/$id.meta"
  gen=$(fm_meta_get "$meta" spawn_gen)
  if [ -z "$gen" ] || [ "$gen" != "$(record_get "$id" spawn_gen)" ]; then
    echo "the worker was spawned or relaunched since the park, or its spawn_gen is missing"; return 1
  fi
  project=$(fm_meta_get "$meta" project)
  wt=$(fm_meta_get "$meta" worktree)
  backend=$(fm_backend_of_meta "$meta")
  branch=$(fm_meta_get "$meta" branch)
  [ -n "$branch" ] || branch="fm/$id"
  fm_control_backend_relaunch_moves_copy "$backend" \
    || { echo "a ${backend:-tmux} relaunch cannot start in another copy"; return 1; }
  if [ -z "$project" ] || ! fm_treehouse_pool_slot "$project" "$wt"; then
    echo "the copy is not a Treehouse pool slot"; return 1
  fi
  lock=$(fm_treehouse_project_lock_path "$project") \
    || { echo "the Treehouse project lock could not be resolved"; return 1; }
  lock_wait "$lock" "$LOCK_SECS" || { echo "another slot allocation or return holds the project"; return 1; }
  # shellcheck disable=SC2016  # The inner script expands after bash -c receives positional args.
  alive=$(fm_run_timed "$READ_SECS" bash -c '. "$1"; fm_backend_agent_alive "$2" "$3"' _ "$SCRIPT_DIR/fm-backend.sh" "$backend" "$(fm_backend_target_of_meta "$meta")" 2>/dev/null) || alive=unknown
  if [ "$alive" != dead ]; then
    lock_drop "$lock"; echo "the recorded endpoint's agent is not confirmed stopped (${alive:-unknown})"; return 1
  fi
  fm_treehouse_slot_owner_state "$wt" "$id"
  case "$FM_TREEHOUSE_SLOT_OWNER" in
    mine|absent) ;;
    *) lock_drop "$lock"; echo "the slot's owner claim is not this task's ($FM_TREEHOUSE_SLOT_OWNER)"; return 1 ;;
  esac
  harness=$(fm_control_harness_family "$(fm_meta_get "$meta" harness)") || harness=
  while IFS= read -r path; do
    case "$path" in "$wt"/*) ;; *) continue ;; esac
    git -C "$wt" ls-files --error-unmatch -- "$path" >/dev/null 2>&1 && continue
    rm -f -- "$path"
  done <<EOF
$(fm_control_harness_wiring_paths "$harness" "$wt" "$STATE" "$id" 2>/dev/null)
EOF
  if ! dirty=$(git -C "$wt" status --porcelain --untracked-files=all 2>/dev/null) || [ -n "$dirty" ]; then
    lock_drop "$lock"; echo "the copy has uncommitted or untracked files"; return 1
  fi
  local_head=$(git -C "$wt" rev-parse HEAD 2>/dev/null || true)
  if [ "$local_head" != "$head" ]; then
    lock_drop "$lock"; echo "the copy is at ${local_head:0:12}, not the PR head ${head:0:12}"; return 1
  fi
  current=$(git -C "$wt" symbolic-ref -q --short HEAD 2>/dev/null || true)
  if [ -n "$current" ] && [ "$current" != "$branch" ]; then
    lock_drop "$lock"; echo "the copy is on $current, not its ship branch $branch"; return 1
  fi
  branch_head=$(git -C "$wt" rev-parse -q --verify "refs/heads/$branch^{commit}" 2>/dev/null || true)
  if [ -n "$branch_head" ] && [ "$branch_head" != "$head" ]; then
    lock_drop "$lock"; echo "the ship branch $branch is at ${branch_head:0:12}, not the PR head ${head:0:12}"; return 1
  fi
  git -C "$wt" checkout -q --detach 2>/dev/null \
    || { lock_drop "$lock"; echo "the copy's HEAD could not be detached from $branch"; return 1; }
  if ! record_set "$id" slot_releasing 1; then
    git -C "$wt" checkout -q "$branch" 2>/dev/null || true
    lock_drop "$lock"; echo "the park record could not be marked as releasing"; return 1
  fi
  if ! out=$( (cd "$project" && fm_run_timed "$ACTION_SECS" treehouse return --force --if-lease-holder "$id" "$wt") 2>&1); then
    git -C "$wt" checkout -q "$branch" 2>/dev/null || true
    record_set "$id" slot_releasing "" || true
    lock_drop "$lock"
    echo "treehouse return failed: $(printf '%s\n' "$out" | tail -1)"
    return 1
  fi
  fm_treehouse_slot_owner_release "$wt" "$id"
  record_set "$id" slot_released 1 || warn="its park record could not be marked released"
  meta_set_worktree "$id" "$(released_copy "$id")" \
    || warn="${warn:+$warn; }its task record still names the returned slot $wt"
  [ -n "$warn" ] || record_set "$id" slot_releasing "" || true
  lock_drop "$lock"
  [ -z "$warn" ] || printf 'warning: %s\n' "$warn"
}

# Both callers hold the lane lock. This takes the task's control lock, which
# fm-control holds for every lifecycle action, without waiting, and keeps it
# until the release ends; slot_release_locked then reads the agent state under
# the project lock. Returns 3 with a reason when the control lock is busy.
slot_release() {  # <id> <head>
  local id=$1 rc=0
  lock_try "$STATE/.control-$id.lock" || { echo "the task's control lock is busy"; return 3; }
  slot_release_locked "$id" "$2" || rc=$?
  lock_drop "$STATE/.control-$id.lock"
  return "$rc"
}

# True for a confirmed park that still holds its leased copy and may return it.
release_due() {  # <id>
  local id=$1
  [ -e "$CONFIG/park-release-slot" ] && [ "$(record_get "$id" slot_leased)" = yes ] || return 1
  [ -z "$(record_get "$id" slot_released)" ] && [ -z "$(record_get "$id" slot_releasing)" ] && [ -z "$(record_get "$id" resume_error)" ] && [ -z "$(record_get "$id" pending)" ]
}

# Leases a copy again for a released lane, checks out its ship branch, and
# records it as the task's worktree; prints the copy, or the reason and
# returns 1 (2 when the pool had no free copy or another
# allocation held the project lock). A copy the record already names is reused
# only while Treehouse still leases it to this task, so a retry after a failure
# takes no second slot and a returned copy is never reused. A copy this task
# claims that the pool does not lease to it loses the claim and is replaced by
# a new lease; an unreadable status, or a pool with no row for the copy, fails
# with nothing changed.
slot_reacquire() {  # <id>
  local id=$1 meta project branch head wt lock fresh=0 why='' pool_root get_root=() reuse=0 row

  meta="$STATE/$id.meta"
  project=$(fm_meta_get "$meta" project)
  branch=$(fm_meta_get "$meta" branch)
  [ -n "$branch" ] || branch="fm/$id"
  pool_root=$(fm_treehouse_spawn_root "$FM_HOME") \
    || { echo "could not resolve which Treehouse pool this home's clone of $project uses"; return 1; }
  [ -z "$pool_root" ] || get_root=(--root "$pool_root")
  head=$(record_get "$id" head)
  [ -n "$project" ] && [ -d "$project" ] || { echo "the project $project is missing"; return 1; }
  lock=$(fm_treehouse_project_lock_path "$project") \
    || { echo "the Treehouse project lock could not be resolved"; return 1; }
  lock_wait "$lock" "$LOCK_SECS" || { echo "another slot allocation or return holds the project"; return 2; }
  wt=$(fm_meta_get "$meta" worktree)
  fm_treehouse_slot_owner_state "$wt" "$id"
  if fm_treehouse_pool_slot "$project" "$wt" && [ "$FM_TREEHOUSE_SLOT_OWNER" = mine ]; then
    row=$(slot_row "$project" "$wt" 2>/dev/null) || row=
    case "$row" in
      '')
        lock_drop "$lock"
        echo "the Treehouse status could not be read, so the lease on $wt is unconfirmed"
        return 1 ;;
      "none$(printf '\t')"*)
        lock_drop "$lock"
        echo "Treehouse has no row for $wt, so the lease on it is unconfirmed"
        return 1 ;;
      "leased$(printf '\t')$id") reuse=1 ;;
      *) fm_treehouse_slot_owner_release "$wt" "$id" ;;
    esac
  fi
  if [ "$reuse" = 0 ]; then
    if ! wt=$( (cd "$project" && fm_run_timed "$ACTION_SECS" treehouse get --lease --lease-holder "$id" ${get_root[@]+"${get_root[@]}"}) 2>"$PARK_TMP/get.err"); then
      lock_drop "$lock"
      echo "no pool slot could be leased: $(tail -1 "$PARK_TMP/get.err" 2>/dev/null)"
      return 2
    fi
    fresh=1
    if [ -z "$wt" ] || ! fm_treehouse_pool_slot "$project" "$wt"; then
      why="treehouse get --lease reported '${wt:-nothing}', not a pool slot of $project"
    elif ! fm_treehouse_slot_owner_claim "$wt" "$id" "$FM_HOME"; then
      why="the pool slot $wt could not be claimed"
    fi
  fi
  if [ -z "$why" ] && [ "$(git -C "$wt" symbolic-ref -q --short HEAD 2>/dev/null)" != "$branch" ]; then
    if git -C "$wt" show-ref --verify -q "refs/heads/$branch"; then
      git -C "$wt" checkout -q "$branch" 2>/dev/null || why="the copy could not check out $branch"
    else
      git -C "$wt" checkout -q -b "$branch" "$head" 2>/dev/null || why="the copy could not create $branch at ${head:0:12}"
    fi
  fi
  [ -n "$why" ] || meta_set_worktree "$id" "$wt" || why="the task record could not be pointed at $wt"
  if [ -n "$why" ]; then
    if [ "$fresh" = 1 ] && [ -n "$wt" ] && [ -d "$wt" ]; then
      (cd "$project" && fm_run_timed "$ACTION_SECS" treehouse return --force --if-lease-holder "$id" "$wt") >/dev/null 2>&1 \
        && fm_treehouse_slot_owner_release "$wt" "$id"
    fi
    lock_drop "$lock"
    echo "$why"
    return 1
  fi
  lock_drop "$lock"
  printf '%s\n' "$wt"
}

cmd_park() {
  local id=${1-} why result head local_head pr lease parked_at out rc=0 line inbox_lock copy outcome gen
  task_id_ok "$id" || die "usage: fm-park.sh park <task-id>" 2
  lock_try "$(lane_lock "$id")" || die "another park action holds $id"
  why=$(park_preflight "$id") || die "refusing to park $id: $why"
  result=$(gate_eval "$id" "") || die "refusing to park $id: its PR could not be read from the forge"
  if ! gate_print "$result" > "$PARK_TMP/gate" ; then
    die "refusing to park $id: $(sed 's/^unclean: //' "$PARK_TMP/gate" | paste -sd ';' - | sed 's/;/; /g')" 3
  fi
  head=$(printf '%s' "$result" | jq -r .head)
  local_head=$(git -C "$(fm_meta_get "$STATE/$id.meta" worktree)" rev-parse HEAD 2>/dev/null || true)
  [ "$local_head" = "$head" ] || die "refusing to park $id: the local copy is at ${local_head:0:12}, the PR head is ${head:0:12}"
  pr=$(fm_meta_get "$STATE/$id.meta" pr)
  lease=$(slot_lease "$id") || die "refusing to park $id: its pool slot could not be leased durably"
  # Review activity after this moment relaunches the lane once it is parked.
  parked_at=$(date +%s)
  gen=$(fm_meta_get "$STATE/$id.meta" spawn_gen)
  # The verdict above is already history: read the forge once more, bound to
  # the head just verified, immediately before anything is stopped.
  if ! result=$(gate_eval "$id" "$head") || ! gate_print "$result" > "$PARK_TMP/gate"; then
    die "refusing to park $id: the re-check before stopping was not clean ($(sed 's/^unclean: //' "$PARK_TMP/gate" 2>/dev/null | paste -sd ';' - | sed 's/;/; /g'))" 3
  fi
  inbox_lock=$(fm_task_inbox_delivery_lock_path "$STATE" "$id")
  fm_task_inbox_lock_acquire "$inbox_lock" || die "refusing to park $id: its inbox delivery lock could not be acquired"
  LOCKS_HELD="$LOCKS_HELD $inbox_lock"
  # fm-send takes the same lock before writing, so no new instruction can
  # land between this inbox check and the stop.
  if ! why=$(agent_quiet "$id"); then
    die "refusing to park $id: $why"
  fi
  # Written before the stop and marked pending, so a park that dies after the
  # stop still leaves the lane watched; the next tick settles it.
  record_write "$id" "pr=$pr" "head=$head" "parked_at=$parked_at" "slot_leased=$lease" "spawn_gen=$gen" "pending=1" \
    || die "refusing to park $id: its park record could not be written"
  out=$(FM_HOME=$FM_HOME fm_run_timed "$ACTION_SECS" "$CONTROL_BIN" "$id" exit 2>&1) || rc=$?
  if [ "$rc" -ne 0 ]; then
    die "refusing to park $id: the agent could not be stopped: $(printf '%s\n' "$out" | tail -1); the next tick settles its pending park record"
  fi
  record_write "$id" "pr=$pr" "head=$head" "parked_at=$parked_at" "slot_leased=$lease" "spawn_gen=$gen" \
    || die "$id: the agent was stopped but its park record could not be marked parked; the next tick settles it"
  lock_drop "$inbox_lock"
  copy="agent stopped, relaunches on review activity"
  outcome="agent stopped"
  if [ -e "$CONFIG/park-release-slot" ] && [ "$lease" = yes ]; then
    if why=$(slot_release "$id" "$head"); then
      copy="agent stopped and its copy returned to the pool, relaunches in a new copy on review activity"
      outcome="agent stopped; copy returned to the pool${why:+ ($why)}"
    else
      outcome="agent stopped; copy kept because $why"
    fi
  fi
  line="paused [at=$(date +%s)]: parked on review: PR $pr clean at ${head:0:12}; $copy"
  status_append "$id" "$line"
  fm_parent_channel_report "$FM_HOME" "$STATE" "$line" >/dev/null 2>&1 || true
  printf 'parked %s: PR %s clean at %s; %s\n' "$id" "$pr" "${head:0:12}" "$outcome"
}

# --- resume ----------------------------------------------------------------

cmd_resume() {
  local id=${1-} trigger pr head note out rc=0 rec copy reacquire_rc
  task_id_ok "$id" || die "usage: fm-park.sh resume <task-id> --trigger <text>" 2
  shift
  [ "${1-}" = --trigger ] && [ -n "${2-}" ] || die "usage: fm-park.sh resume <task-id> --trigger <text>" 2
  trigger=$2
  rec=$(record_path "$id")
  [ -f "$rec" ] || die "$id is not parked"
  lock_try "$(lane_lock "$id")" || die "another park action holds $id"
  pr=$(record_get "$id" pr)
  head=$(record_get "$id" head)
  copy="the same local copy"
  if [ "$(record_get "$id" slot_released)" = 1 ] || [ -n "$(record_get "$id" slot_releasing)" ]; then
    reacquire_rc=0
    out=$(slot_reacquire "$id") || reacquire_rc=$?
    if [ "$reacquire_rc" -eq 2 ]; then
      if [ -z "$(record_get "$id" resume_waiting)" ]; then
        record_set "$id" resume_waiting "$(date +%s)" || true
        printf 'relaunch-waiting %s: PR %s (%s): no free copy yet, retrying on each tick: %s\n' "$id" "$pr" "$trigger" "$out"
      fi
      return 1
    elif [ "$reacquire_rc" -ne 0 ]; then
      record_resume_failed "$id" || true
      printf 'relaunch-failed %s: PR %s (%s): no copy to relaunch in: %s\n' "$id" "$pr" "$trigger" "$out"
      return 1
    fi
    record_set "$id" slot_released "" || true
    record_set "$id" slot_releasing "" || true
    copy="a new local copy (the parked one went back to the pool)"
  fi
  note="$PARK_TMP/note"
  {
    printf 'This lane was parked on review: PR %s was clean and ready to merge at head %s, so its previous agent was stopped.\n' "$pr" "$head"
    printf 'You are a fresh agent relaunched in %s on the same branch because: %s.\n' "$copy" "$trigger"
    printf 'Read the PR and its new review activity, address it on this branch, then report again exactly as your instructions define done.\n'
  } > "$note"
  # Written before the launch, so the fresh worker's own reports always follow
  # it; while the record stays, crew state still reads the record, not this.
  status_append "$id" "working [at=$(date +%s)]: relaunched from review park: $trigger"
  out=$(FM_HOME=$FM_HOME fm_run_timed "$ACTION_SECS" "$CONTROL_BIN" "$id" relaunch --note-file "$note" 2>&1) || rc=$?
  if [ "$rc" -ne 0 ]; then
    record_resume_failed "$id" || true
    printf 'relaunch-failed %s: PR %s (%s): %s\n' "$id" "$pr" "$trigger" "$(printf '%s\n' "$out" | tail -1)"
    return 1
  fi
  rm -f -- "$rec"
  printf 'relaunched %s: PR %s - %s\n' "$id" "$pr" "$trigger"
}

# --- release ---------------------------------------------------------------

# Returns a confirmed park's leased copy to the pool. A refusal is reported
# once per reason and retried on later ticks.
cmd_release() {
  local id=${1-} why prev rc
  task_id_ok "$id" || die "usage: fm-park.sh run <task-id> release" 2
  lock_try "$(lane_lock "$id")" || die "another park action holds $id"
  [ -f "$(record_path "$id")" ] && release_due "$id" || return 0
  rc=0
  why=$(slot_release "$id" "$(record_get "$id" head)") || rc=$?
  [ "$rc" -ne 3 ] || return 0
  if [ "$rc" -eq 0 ]; then
    printf 'released %s: PR %s: copy returned to the pool%s\n' "$id" "$(record_get "$id" pr)" "${why:+ ($why)}"
    return 0
  fi
  prev=$(record_get "$id" release_refused)
  [ "$prev" != "$why" ] || return 0
  record_set "$id" release_refused "$why" || true
  printf 'release-kept %s: PR %s: copy kept because %s\n' "$id" "$(record_get "$id" pr)" "$why"
}

# --- land ------------------------------------------------------------------

# Parked lanes always clean up; other lanes require explicit home opt-in.
land_eligible() {  # <id>
  [ -e "$(record_path "$1")" ] || [ -e "$CONFIG/auto-land" ]
}

cmd_land() {
  local id=${1-} eligible=0 detach=0 queue=0 pr out rc=0 why tmp
  task_id_ok "$id" || die "usage: fm-park.sh land <task-id> [--if-eligible] [--detach] [--queue]" 2
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --if-eligible) eligible=1 ;;
      --detach) detach=1 ;;
      --queue) queue=1 ;;
      *) die "usage: fm-park.sh land <task-id> [--if-eligible] [--detach] [--queue]" 2 ;;
    esac
    shift
  done
  [ "$eligible" = 0 ] || land_eligible "$id" || return 0
  [ -f "$STATE/$id.meta" ] || return 0
  if [ "$queue" = 1 ] || [ "$detach" = 1 ]; then
    tmp=$(mktemp "$STATE/.review-park.XXXXXX") || die "cannot create cleanup request"
    if ! { printf 'pr=%s\n' "$(fm_meta_get "$STATE/$id.meta" pr)" > "$tmp" && chmod 0600 "$tmp" \
      && mv -f -- "$tmp" "$STATE/$id.review-park-land"; }; then
      rm -f -- "$tmp"
      die "cannot publish cleanup request"
    fi
    [ "$detach" = 1 ] || return 0
    action_start "$id" land
    printf 'automatic cleanup started\n'
    return 0
  fi
  pr=$(fm_meta_get "$STATE/$id.meta" pr)
  # A park or relaunch under way finishes first; each is bounded by the same
  # backstop, so this wait is too.
  if ! fm_lock_acquire_wait_max "$(lane_lock "$id")" "$ACTION_SECS"; then
    printf 'cleanup-refused %s: PR %s merged; another park action still holds the lane\n' "$id" "$pr"
    return 1
  fi
  LOCKS_HELD="$LOCKS_HELD $(lane_lock "$id")"
  [ -f "$STATE/$id.meta" ] || return 0
  pr=$(fm_meta_get "$STATE/$id.meta" pr)
  if [ -e "$STATE/$id.review-park-land" ] \
    && [ "$(fm_meta_get "$STATE/$id.review-park-land" pr)" != "$pr" ]; then
    rm -f -- "$STATE/$id.review-park-land"
    return 0
  fi
  out=$(FM_HOME=$FM_HOME fm_run_timed "$ACTION_SECS" "$TEARDOWN_BIN" "$id" 2>&1) || rc=$?
  case "$rc" in
    0) printf 'cleaned up %s: PR %s merged; lane torn down and its working copy returned\n' "$id" "$pr" ;;
    4)
      printf 'cleaned up %s: PR %s merged; lane torn down, but its returned pool slot was lost\n' "$id" "$pr"
      printf '%s\n' "$out" | grep -E '^(warning: treehouse return left pool slot |  )' || true
      ;;
    *)
      why=$(printf '%s\n' "$out" | grep -m1 -E 'REFUSED|^error|refus' || printf '%s\n' "$out" | tail -1)
      printf 'cleanup-refused %s: PR %s merged; automatic cleanup refused: %s\n' "$id" "$pr" "$why"
      return 1
      ;;
  esac
}

# --- detached action -------------------------------------------------------

cmd_run() {
  local id=${1-} verb=${2-} out
  task_id_ok "$id" || die "usage: fm-park.sh run <task-id> park|resume|release|land [<args>...]" 2
  case "$verb" in park|resume|release|land) ;; *) die "usage: fm-park.sh run <task-id> park|resume|release|land [<args>...]" 2 ;; esac
  shift 2
  out=$( LOCKS_HELD=; trap release_locks EXIT; "cmd_$verb" "$id" "$@" 2>/dev/null ) || true
  if [ -n "$out" ]; then
    case "$out" in *"another lifecycle action is already running"*|*"another park action still holds"*) return 0 ;; esac
    report_write "$id" "$out" || return 1
    [ "$verb" != land ] || rm -f -- "$STATE/$id.review-park-land"
  elif [ "$verb" = land ] && [ ! -e "$STATE/$id.meta" ]; then
    rm -f -- "$STATE/$id.review-park-land"
  fi
}

# --- tick ------------------------------------------------------------------

# Prints a close once; the tick writes the marker after recording the wake.
closed_once() {  # <id> <pr>
  [ ! -e "$STATE/.review-park-closed-$1" ] || return 0
  printf 'closed %s: PR %s was closed without merging; the lane needs a decision\n' "$1" "$2"
}

watch_parked() {  # <id>
  local id=$1 pr head parked snap result state triggers rebase
  ! lane_busy "$id" || return 0
  if [ -n "$(record_get "$id" pending)" ]; then
    ( LOCKS_HELD=; trap release_locks EXIT; settle_pending "$id" ) || true
    # Relaunching replaces the agent, so wait until the stop is confirmed.
    [ -e "$(record_path "$id")" ] && [ -z "$(record_get "$id" pending)" ] || return 0
  fi
  [ -z "$(record_get "$id" resume_error)" ] || return 0
  pr=$(record_get "$id" pr)
  head=$(record_get "$id" head)
  parked=$(record_get "$id" parked_at)
  case "$parked" in ''|*[!0-9]*) return 0 ;; esac
  snap=$(snapshot "$pr") || return 0
  rebase=false
  [ ! -e "$CONFIG/park-release-slot" ] || rebase=true
  result=$(printf '%s' "$snap" | jq -c --arg head "$head" --argjson parked "$parked" \
    --argjson rebase "$rebase" "$TRIGGER_PROGRAM") || return 0
  state=$(printf '%s' "$result" | jq -r .state)
  case "$state" in
    merged) return 0 ;;
    closed) closed_once "$id" "$pr"; return 0 ;;
  esac
  triggers=$(printf '%s' "$result" | jq -r '.triggers | join("; ")')
  if [ -z "$triggers" ]; then
    ! release_due "$id" || action_start "$id" release
    return 0
  fi
  action_start "$id" resume --trigger "$triggers"
}

watch_unparked() {  # <id>
  local id=$1 meta pr snap state result
  meta="$STATE/$id.meta"
  [ "$(fm_meta_get "$meta" kind)" != secondmate ] || return 0
  pr=$(fm_meta_get "$meta" pr)
  [ -n "$pr" ] && [ -f "$STATE/$id.check.sh" ] || return 0
  [ ! -e "$(record_path "$id")" ] || return 0
  snap=$(snapshot "$pr") || return 0
  state=$(printf '%s' "$snap" | jq -r .state)
  [ "$state" != closed ] || { closed_once "$id" "$pr"; return 0; }
  [ "$state" = open ] && [ -e "$CONFIG/park-on-review" ] || return 0
  ! lane_busy "$id" || return 0
  local idle_secs
  idle_secs=$(step_secs "$READ_SECS") || return 0
  fm_run_timed "$idle_secs" "$SCRIPT_DIR/fm-park.sh" idle-check "$id" >/dev/null 2>&1 || return 0
  result=$(printf '%s' "$snap" | jq -c --argjson now "$(date +%s)" --argjson quiet "$QUIET_SECS" \
    --arg expect "" --argjson bots "$(config_names_json contribution-review-bots)" "$GATE_PROGRAM") || return 0
  [ "$(printf '%s' "$result" | jq -r .clean)" = true ] || return 0
  action_start "$id" park
}

# A pending record stays watched while its agent stop may still be in flight.
# Confirmed dead is promoted to parked; confirmed alive after the stop bound is dropped.
settle_pending() {  # <id>
  local id=$1 meta secs alive parked_at
  lock_try "$(lane_lock "$id")" || return 0
  [ -n "$(record_get "$id" pending)" ] || return 0
  meta="$STATE/$id.meta"
  secs=$(step_secs "$READ_SECS") || return 0
  # shellcheck disable=SC2016  # The inner script expands after bash -c receives positional args.
  alive=$(fm_run_timed "$secs" bash -c '. "$1"; fm_backend_agent_alive "$2" "$3"' _ \
    "$SCRIPT_DIR/fm-backend.sh" "$(fm_backend_of_meta "$meta")" "$(fm_backend_target_of_meta "$meta")" 2>/dev/null) || true
  case "$alive" in
    dead)
      record_write "$id" "pr=$(record_get "$id" pr)" "head=$(record_get "$id" head)" \
        "parked_at=$(record_get "$id" parked_at)" "slot_leased=$(record_get "$id" slot_leased)" "spawn_gen=$(record_get "$id" spawn_gen)" ;;
    alive)
      parked_at=$(record_get "$id" parked_at)
      [[ "$parked_at" =~ ^[0-9]+$ ]] || return 0
      [ "$(( $(date +%s) - parked_at ))" -ge "$ACTION_SECS" ] && rm -f -- "$(record_path "$id")" ;;
  esac
}

# visit_lanes <cursor> <visit> <id>... runs <visit> on each lane, starting at
# the lane saved in <cursor> and wrapping around. When the tick runs out of time
# it saves the next lane there, so a slow early lane cannot starve later ones.
visit_lanes() {  # <cursor> <visit> <id>...
  local cursor=$1 visit=$2 start id
  local -a first=() rest=()
  shift 2
  start=$(cat "$cursor" 2>/dev/null || true)
  for id in "$@"; do
    if [[ "$id" < "$start" ]]; then rest+=("$id"); else first+=("$id"); fi
  done
  for id in ${first[@]+"${first[@]}"} ${rest[@]+"${rest[@]}"}; do
    if [ "$(date +%s)" -ge "$DEADLINE" ]; then
      printf '%s\n' "$id" > "$cursor"
      return 1
    fi
    "$visit" "$id"
  done
  rm -f -- "$cursor"
}

cmd_tick() {
  local rec id meta any=0
  local -a parked=() unparked=()
  for rec in "$STATE"/*.review-park "$STATE"/*.review-park-land "$STATE"/.review-park-report-*; do [ -e "$rec" ] && any=1 && break; done
  [ "$any" = 1 ] || [ -e "$CONFIG/park-on-review" ] || [ -e "$CONFIG/auto-land" ] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  lock_try "$STATE/.review-park-tick.lock" || return 0
  DEADLINE=$(( $(date +%s) + TICK_SECS ))
  local lines='' line
  local -a reports=()
  for rec in "$STATE"/.review-park-report-*; do
    [ -f "$rec" ] || continue
    reports+=("$rec")
    lines+=$(cat -- "$rec")$'\n'
  done
  for rec in "$STATE"/*.review-park-land; do
    [ -e "$rec" ] || continue
    id=$(basename "$rec" .review-park-land)
    fm_pr_task_id_valid "$id" && [ -f "$STATE/$id.meta" ] || { rm -f -- "$rec"; continue; }
    lane_busy "$id" || action_start "$id" land
  done
  for rec in "$STATE"/*.review-park; do
    [ -e "$rec" ] || continue
    id=$(basename "$rec" .review-park)
    fm_pr_task_id_valid "$id" && [ -f "$STATE/$id.meta" ] || continue
    parked+=("$id")
  done
  # Reserve half the tick for unparked lanes; parked forge reads cannot starve them.
  local full_deadline=$DEADLINE
  DEADLINE=$(( $(date +%s) + (TICK_SECS + 1) / 2 ))
  lines+=$(visit_lanes "$STATE/.review-park-tick-next" watch_parked ${parked[@]+"${parked[@]}"})$'\n' || true
  DEADLINE=$full_deadline
  if [ -e "$CONFIG/park-on-review" ] || [ -e "$CONFIG/auto-land" ]; then
    for meta in "$STATE"/*.meta; do
      [ -e "$meta" ] || continue
      id=$(basename "$meta" .meta)
      fm_pr_task_id_valid "$id" || continue
      unparked+=("$id")
    done
    lines+=$(visit_lanes "$STATE/.review-park-tick-next-unparked" watch_unparked ${unparked[@]+"${unparked[@]}"})$'\n' || true
  fi
  lines=$(printf '%s' "$lines" | grep -v '^$') || return 0
  fm_wake_append check park-on-review "check: park-on-review: $(printf '%s\n' "$lines" | paste -sd ';' - | sed 's/;/; /g')" || return 0
  rm -f -- ${reports[@]+"${reports[@]}"}
  while IFS= read -r line; do
    case "$line" in "closed "*:*) line=${line#closed }; : > "$STATE/.review-park-closed-${line%%:*}" ;; esac
  done <<< "$lines"
  printf '%s\n' "$lines"
}

cmd_list() {
  local rec id
  for rec in "$STATE"/*.review-park; do
    [ -e "$rec" ] || continue
    id=$(basename "$rec" .review-park)
    printf '%s\tPR %s\thead %s\tparked %s%s\n' "$id" "$(record_get "$id" pr)" \
      "$(record_get "$id" head | cut -c1-12)" \
      "$(date -u -r "$(record_get "$id" parked_at)" +%Y-%m-%dT%H:%MZ 2>/dev/null || date -u -d "@$(record_get "$id" parked_at)" +%Y-%m-%dT%H:%MZ 2>/dev/null || record_get "$id" parked_at)" \
      "$([ -z "$(record_get "$id" pending)" ] || printf '\tparking; stop not yet confirmed')$([ -z "$(record_get "$id" slot_released)" ] || printf '\tcopy returned to the pool')$([ -z "$(record_get "$id" resume_error)" ] || printf '\trelaunch failed; run fm-park.sh resume by hand')"
  done
}

case "${1:-}" in
  idle-check) shift; agent_idle "${1:?}" ;;
  -h|--help) usage ;;
  gate) shift; cmd_gate "$@" ;;
  park) shift; cmd_park "$@" ;;
  resume) shift; cmd_resume "$@" ;;
  land) shift; cmd_land "$@" ;;
  tick) cmd_tick ;;
  list) cmd_list ;;
  run) shift; cmd_run "$@" ;;
  *) usage >&2; exit 2 ;;
esac
