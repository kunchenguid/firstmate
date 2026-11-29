#!/usr/bin/env bash
# Implementation and help for `fm-pr-follow.sh watch`.
# Usage: fm-pr-follow.sh watch <url> [--interval <seconds>] [--error-after <polls>]
#        fm-pr-follow.sh watch --task <id> [--repo <https-repository-url>]
#          [--forge github|gitlab] [--branch <head>] [watch options]
#
# Starts with an immediate forge read, then waits --interval seconds (default 120).
# Outputs one `WATCH` line per observed change and exits on MERGED, CLOSED, or
# TASK-CLOSED. Stop the job after READY when only readiness was requested.
# READY means open, not draft, and at least one completed check with none
# failing or pending. GitHub counts only the newest run of each named check, so
# a cancelled run replaced by a rerun does not count; an undated run is never
# treated as replaced. A check is named by its
# workflow and job, so same-named jobs in different workflows are judged apart. GitLab's check is the
# current head pipeline. CHECK-FAILED names the failed checks,
# even if other checks are pending. MERGED includes the forge's merge time and
# commit (unknown if omitted by the forge). This is not a mergeability check.
# After --error-after consecutive unreadable forge polls (default 5), report
# ERROR once for that outage and keep trying. A readable poll resets the streak.
#
# GitHub (including configured Enterprise) and GitLab use gh and glab. Forgejo
# and Gerrit PRs are refused as unsupported. jq is required for all watches.
# A failure that ends the watch after startup is reported as WATCH ERROR.
#
# Task lookup uses pr= in task metadata, then a canonical PR URL anywhere in
# its status log, then an all-states exact branch lookup. A later pr= replaces
# a URL found any other way, and a status-log URL is used only once its head
# branch is the task branch; the newest is tried first, then earlier ones. Once resolved, the URL stays bound even if task
# records disappear. Supply --repo when records may already be gone or
# repository inference cannot identify the forge (only GitHub is inferred);
# records vanishing with no PR bound and no known repository report ERROR.
# --forge is only needed for non-GitHub repositories supplied with --repo.
# --branch overrides the recorded branch (or fm/<id> if none is recorded).
# Multiple PRs for the branch require an exact URL. Only a successful empty
# branch lookup with both task files absent reports TASK-CLOSED.
# TASK lines report blocked, needs-decision and failed entries appended after
# startup, not historical reports. No writes, fleet lock, or config/pr-follow
# are needed. Delivery belongs to the job's owner; this does not queue wakes.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}}"
STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-role-lib.sh
. "$SCRIPT_DIR/fm-role-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

usage() { sed -n '2,/^set -euo pipefail$/s/^# \{0,1\}//p' "$0"; }
fail() { printf 'fm-pr-follow watch: %s\n' "$*" >&2; exit 2; }
stop() { printf 'WATCH ERROR %s\n' "$*"; exit 2; }

# Derive the repository identity with the same parser as a direct PR target.
repo_identity() {
  local probe
  case "$2" in
    github)  probe=$1/pull/1 ;;
    gitlab)  probe=$1/-/merge_requests/1 ;;
    *) return 1 ;;
  esac
  fm_pr_url_parse "$probe" || return 1
  repo_host=$FM_PR_HOST repo_path=$FM_PR_PATH repo_provider=$FM_PR_PROVIDER
}

# Returns 3 for a canonical PR URL on a forge this watch cannot read.
accept_url() {
  fm_pr_url_parse "$1" || return 1
  case "$FM_PR_PROVIDER" in github|gitlab) ;; *) return 3 ;; esac
  url=$FM_PR_URL provider=$FM_PR_PROVIDER host=$FM_PR_HOST path=$FM_PR_PATH number=$FM_PR_NUMBER
  url_source=$2
}

readable_record() { [ -f "$1" ] && [ -r "$1" ] && [ ! -L "$1" ]; }

repo_matches() {
  [ "$1/$2" = "$repo_provider/$repo_host" ] || return 1
  [ "$3" = "$repo_path" ] && return 0
  [ "$1" = github ] && [ "$(printf '%s' "$3" | LC_ALL=C tr '[:upper:]' '[:lower:]')" = \
    "$(printf '%s' "$repo_path" | LC_ALL=C tr '[:upper:]' '[:lower:]')" ]
}

read_task_meta() {
  local line recorded='' project='' rc=0
  readable_record "$meta" || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      pr=*) recorded=${line#pr=} ;;
      branch=*) [ -n "$branch_arg" ] || branch=${line#branch=} ;;
      project=*) project=${line#project=} ;;
    esac
  done < "$meta" 2>/dev/null || return 0
  if [ -n "$recorded" ] && [ "$recorded" != "$url" ]; then
    accept_url "$recorded" meta || rc=$?
    [ "$rc" != 3 ] || stop "$recorded is a $FM_PR_PROVIDER PR; watch supports GitHub and GitLab only"
    [ "$rc" != 0 ] || return 0
  fi
  if [ -z "$url" ] && [ -z "$repo_host" ] && [[ "$project" = /* ]]; then
    local target
    target=$(fm_role_publication_target "$project")
    if [ -n "$target" ]; then repo_identity "https://$target" github || true; fi
  fi
}

# Status content is evidence, never code. Establish a byte cursor even when a
# URL is already recorded, so every later complete actionable line is seen.
read_task_status() {
  local line verb='' token edge LC_ALL=C
  local -a words
  readable_record "$status_file" && _fm_status_read_ident_size "$status_file" || return 0
  if [ "$status_identity" != "$_FM_STAT_IDENTITY" ] || [ "$offset" -gt "$_FM_STAT_SIZE" ]; then
    status_identity=$_FM_STAT_IDENTITY offset=0
  fi
  [ "$offset" -lt "$_FM_STAT_SIZE" ] || return 0
  while IFS= read -r line; do
    offset=$((offset + ${#line} + 1))
    if [ "$first_poll" = 0 ]; then
      status_line_verb "$line" verb
      case "$verb" in
        blocked|needs-decision|failed) jq -Rr '"WATCH TASK " + (gsub("[\u0000-\u001f\u007f-\u009f]"; " ") | .[:400])' <<< "$line" ;;
      esac
    fi
    [ -z "$url" ] && [[ "$line" = *https://* ]] || continue
    read -r -a words <<< "$line"
    for token in "${words[@]}"; do
      token=${token%%#*}
      edge=${token%%[!\(\[\<\"\']*}; token=${token#"$edge"}
      edge=${token##*[!.,\;:\!?\)\]\>\"\']}; token=${token%"$edge"}
      fm_pr_url_parse "$token" || continue
      case "$FM_PR_PROVIDER" in github|gitlab) ;; *) continue ;; esac
      if [ -n "$repo_host" ]; then
        repo_matches "$FM_PR_PROVIDER" "$FM_PR_HOST" "$FM_PR_PATH" || continue
      fi
      log_urls+=("$FM_PR_URL")
    done
  done < <(tail -c "+$((offset + 1))" "$status_file" 2>/dev/null)
  return 0
}

# Bind the newest status-log URL not yet tried; earlier ones stay candidates.
next_log_url() {
  local n=${#log_urls[@]}
  [ "$n" -gt 0 ] || return 0
  accept_url "${log_urls[n-1]}" log
  unset "log_urls[n-1]"
}

# Success emits zero or one canonical candidate. Ambiguity returns 4, distinct
# from a transport or payload error, and is never resolved by list ordering.
lookup_branch() {
  local raw count encoded rows
  case "$repo_provider" in
    github)
      raw=$(GH_HOST=$repo_host fm_run_timed 5 gh pr list --repo "$repo_host/$repo_path" --head "$branch" \
        --state all --limit 100 --json url,headRefName 2>/dev/null </dev/null) || return 1
      rows=$(jq -ce 'select(type == "array" and length < 100) | map({ref:.headRefName,url})' <<< "$raw") || return 1
      ;;
    gitlab)
      encoded=${repo_path//\//%2F}
      raw=$(fm_run_timed 5 glab api --hostname "$repo_host" --method GET --paginate -f "source_branch=$branch" \
        "projects/$encoded/merge_requests?scope=all&per_page=100" 2>/dev/null </dev/null) || return 1
      rows=$(jq -ces 'select(length > 0 and all(.[]; type == "array")) | add | map({ref:.source_branch,url:.web_url})' <<< "$raw") || return 1
      ;;
    *) return 1 ;;
  esac
  rows=$(jq -ce --arg ref "$branch" '
    select(all(.[]; (.ref|type) == "string" and (.url|type) == "string"))
    | map(select(.ref == $ref) | .url) | unique' <<< "$rows") || return 1
  count=$(jq length <<< "$rows") || return 1
  [ "$count" -le 1 ] || return 4
  jq -r '.[0] // ""' <<< "$rows"
}

observe() {
  local raw
  case "$provider" in
    github|gitlab)
      raw=$(fm_run_timed 5 bash "$SCRIPT_DIR/fm-pr-poll.sh" --snapshot "$provider" "$url" "$host" "$path" "$number" </dev/null) || return 1
      ;;
    *) return 1 ;;
  esac
  jq -er --arg provider "$provider" --arg url "$url" --arg branch "$1" '
    def sha: type == "string" and test("^([0-9a-f]{40}|[0-9a-f]{64})$");
    def fail: type == "string" and (ascii_upcase | IN("FAILURE","FAILED","ERROR","CANCELLED","CANCELED","TIMED_OUT","ACTION_REQUIRED","STARTUP_FAILURE"));
    def clean: gsub("[\u0000-\u001f\u007f-\u009f]"; " ");
    def latest_checks: [group_by(.name)[]
      | (.[] | select(.started_at == "")), (map(select(.started_at != "")) | max_by(.started_at) // empty)];
    if $provider == "github" then
      {state:(.state | ascii_downcase),draft:.isDraft,head:.headRefOid,ref:.headRefName,at:.mergedAt,commit:.mergeCommit.oid,
       checks:((if has("statusCheckRollup") and .statusCheckRollup == null then [] else .statusCheckRollup end)
         | if type == "array" then map({name:([.workflowName, (.name // .context // "check")] | map(strings | select(length > 0)) | join("/")),started_at:(.startedAt // .createdAt // ""),
         result:(.conclusion // .state),
         complete:(if has("status") then .status == "COMPLETED" and (.conclusion | type == "string" and length > 0) else .state == "SUCCESS" end)})
         | latest_checks else null end)}
    elif $provider == "gitlab" then
      .sha as $head
      | {state:(if .state == "opened" then "open" else .state end),
         draft:(if has("draft") then .draft else .work_in_progress end),head:$head,ref:.source_branch,at:.merged_at,
         commit:(.merge_commit_sha // .squash_commit_sha),checks:(if has("head_pipeline") then
           [.head_pipeline | select(. != null and .sha == $head) | {name:"pipeline",result:.status,
             complete:(.status | IN("success","skipped"))}] else null end)}
    else error("unsupported provider") end
    | if $branch != "" and .ref != $branch then "FOREIGN"
      elif .state == "merged" then
        "MERGED \($url) at=\((.at | strings | select(test("^[0-9TtZz:.+-]+$"))) // "unknown") commit=\((.commit | select(sha)) // "unknown")"
      elif .state == "closed" then "CLOSED \($url)"
      elif .state == "locked" then "PENDING"
      elif .state != "open" or (.head | sha | not) or (.draft | type) != "boolean" or (.checks | type) != "array" then
        error("incomplete PR observation")
      else
        ([.checks[] | select(.result | fail) | "\(.name):\(.result)" | clean] | unique) as $failures
        | if ($failures | length) > 0 then "CHECK-FAILED \($url) head=\(.head) \(($failures | join(","))[:400])"
          elif .draft == false and (.checks | length) > 0 and all(.checks[]; .complete) then "READY \($url) head=\(.head)"
          else "PENDING" end
      end' <<< "$raw" 2>/dev/null
}

case ${1:-} in
  --help|-h) usage; exit 0 ;;
esac
url='' url_source='' provider='' host='' path='' number='' task='' repo='' repo_host='' repo_path='' repo_provider=''
forge='' branch_arg='' interval=120 error_after=5
while [ "$#" -gt 0 ]; do
  case "$1" in
    --task|--repo|--forge|--branch|--interval|--error-after)
      [ -n "${2:-}" ] || fail "$1 needs a value"
      case "$1" in
        --task) task=$2 ;; --repo) repo=$2 ;; --forge) forge=$2 ;; --branch) branch_arg=$2 ;;
        --interval) interval=$2 ;; --error-after) error_after=$2 ;;
      esac
      shift 2 ;;
    https://*)
      [ -z "$url" ] || fail 'expected one PR URL'
      rc=0; accept_url "$1" arg || rc=$?
      [ "$rc" != 3 ] || fail "$FM_PR_PROVIDER PRs are not supported; watch supports GitHub and GitLab only"
      [ "$rc" = 0 ] || fail 'expected one canonical GitHub PR or GitLab MR URL'
      shift ;;
    *) fail 'invalid arguments; see watch --help' ;;
  esac
done
[[ "$interval" =~ ^[1-9][0-9]{0,8}$ ]] || fail '--interval must be a positive integer'
[[ "$error_after" =~ ^[1-9][0-9]{0,8}$ ]] || fail '--error-after must be a positive integer'
command -v jq >/dev/null || fail 'jq is required'
branch=$branch_arg
if [ -n "$task" ]; then
  if [ -n "$url" ] || ! fm_pr_task_id_valid "$task"; then fail 'use a valid task id or one PR URL, not both'; fi
  meta="$STATE/$task.meta" status_file="$STATE/$task.status"
  if [ -n "$repo" ]; then
    [ "$forge" != forgejo ] || fail 'Forgejo PRs are not supported; watch supports GitHub and GitLab only'
    repo_identity "$repo" "${forge:-github}" || fail 'invalid repository URL or forge; see watch --help'
  else
    [ -z "$forge" ] || fail '--forge requires --repo'
    readable_record "$meta" || readable_record "$status_file" || fail 'task records are absent; supply --repo to look up its branch'
  fi
  [ -z "$branch" ] || git check-ref-format "refs/heads/$branch" || fail 'invalid head branch'
else
  [ -n "$url" ] && [ -z "$repo$forge$branch" ] || fail 'expected a PR URL or --task; see watch --help'
fi

records_gone() { [ ! -e "$meta" ] && [ ! -L "$meta" ] && [ ! -e "$status_file" ] && [ ! -L "$status_file" ]; }

last='' failures=0 offset=0 status_identity='' first_poll=1 log_urls=()
while :; do
  rc=0 want_branch=''
  if [ -n "$task" ]; then
    read_task_meta
    read_task_status
    [ -n "$url" ] || next_log_url
    branch=${branch:-fm/$task}
    if [ "$url_source" != meta ] && ! git check-ref-format "refs/heads/$branch"; then
      stop "task $task records an invalid head branch"
    fi
    first_poll=0
    if [ -z "$url" ] && [ -n "$repo_host" ]; then
      candidate=$(lookup_branch 2>/dev/null) || rc=$?
      [ "$rc" != 4 ] || stop "multiple PRs match task $task branch $branch; watch the exact PR URL"
      if [ "$rc" = 0 ]; then
        if [ -n "$candidate" ]; then
          if ( accept_url "$candidate" branch && repo_matches "$provider" "$host" "$path" ); then
            accept_url "$candidate" branch
          else
            rc=1
          fi
        elif records_gone; then
          printf 'WATCH TASK-CLOSED %s (no PR found)\n' "$task"
          exit 0
        fi
      fi
    elif [ -z "$url" ] && records_gone; then
      stop "task $task records are gone with no PR found and no known repository; rerun with --repo"
    fi
    [ "$url_source" = meta ] || want_branch=$branch
  fi
  current=PENDING
  while [ "$rc" = 0 ] && [ -n "$url" ]; do
    current=$(observe "$want_branch") || rc=$?
    [ "$current" = FOREIGN ] || break
    url='' url_source='' current=PENDING
    next_log_url
  done
  if [ "$rc" = 0 ]; then
    failures=0
    if [ "$current" != "$last" ]; then
      case "$current" in PENDING) ;; *) printf 'WATCH %s\n' "$current" ;; esac
      last=$current
    fi
    case "$current" in MERGED\ *|CLOSED\ *) exit 0 ;; esac
  elif [ "$failures" -lt "$error_after" ]; then
    failures=$((failures + 1))
    if [ "$failures" -eq "$error_after" ]; then
      printf 'WATCH ERROR cannot read %s from %s for %s consecutive polls\n' "${url:-$task}" "${provider:-$repo_provider}" "$error_after"
    fi
  fi
  sleep "$interval"
done
