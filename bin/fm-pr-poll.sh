#!/usr/bin/env bash
# Static watcher program for a validated pull request, merge request, or Gerrit
# change poll sidecar.
# It emits exactly one merged line for a merged change, exactly one degraded
# line for a ready change that degraded after its ready report (a failing
# check on GitHub, a failing head pipeline on GitLab), and stays silent
# otherwise, except for a destination recovery notice when task metadata is
# supplied, until its caller records delivery. A failed lookup is never a merge.
# A degraded line names the head or pipeline that degraded, the
# failed jobs with the forge's failure reasons, and the pipeline or check
# URL, so the wake says which test broke without a job-log dig; the watcher
# dedupes one wake per transition on that head/pipeline (bin/fm-watch.sh).
# The provider-tagged identity is data in the sidecar and is never
# interpolated into this source: these bytes are identical for every task.
# Each provider is read through its own standard CLI, gh for GitHub, glab for
# GitLab, gerrit-axi for Gerrit, and tea for Forgejo, so an upstream checkout
# needs no extra tooling to follow GitHub. The other forge branches need jq
# to read state and destination from the same structured response.
# A GitLab poll also emits "ontrain" while the merge request has a merge-train
# car, and a degraded train=dropped line once the car is gone from a still-open
# merge request; the watcher wakes on a drop only after it saw the car.
# Usage: fm-pr-poll.sh --validated|--baseline <provider> <url> <host> <path> <number> <expected-base> [<task-meta>]
#        fm-pr-poll.sh --snapshot <provider> <url> <host> <path> <number>
#        fm-pr-poll.sh --base-unavailable <task-meta>
# Internal watcher cleanup: --retire-secondmate <provider> <url> <host> <path> <number> <task-meta>.
# This requires kind=secondmate and reads merge state only. Its result may retire
# a leftover poll, never publish a task outcome or readiness claim.
# A registered <task>.check.sh takes no arguments and reads its sibling .pr-poll
# identity and task-owned expected_base from .meta (legacy base_branch is accepted).
# This standalone copy sources nothing, so its metadata parser mirrors
# fm_pr_expected_base in bin/fm-pr-lib.sh and refuses unavailable destination proof.
# --snapshot uses the same validated GitHub/GitLab reads for explicit follows
# (bin/fm-pr-follow.sh), returning forge JSON instead of a task wake line.
# It requires config/pr-follow and returns 3 when the read is unavailable.
set -uo pipefail
LC_ALL=C
export LC_ALL

base_refusal_notice() {
  local meta=${1:-} suffix=$2 reason=$3 id marker state
  case "$meta" in *.meta) ;; *) return 1 ;; esac
  id=${meta##*/}
  id=${id%.meta}
  case "$id" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac
  state=${meta%/*}
  [ "$state" != "$meta" ] || state=.
  [ -d "$state" ] && [ ! -L "$state" ] || return 1
  marker=${meta%.meta}.$suffix
  [ ! -e "$marker" ] && [ ! -L "$marker" ] || return 0
  printf 'task %s merge/readiness refused: %s. Follow bin/fm-pr-check.sh recovery steps.\n' "$id" "$reason"
}

base_unavailable_notice() {
  base_refusal_notice "${1:-}" "${2:-pr-base-notified}" 'expected PR base unavailable'
}

matching_destination() { # <base-and-state TSV record>
  local record=$1 actual
  [ "$retirement_only" -eq 0 ] || return 0
  case "$record" in *$'\t'*) ;; *) return 1 ;; esac
  actual=${record%%$'\t'*}
  case "$actual" in ''|-*|*$'\n'*) return 1 ;; esac
  git check-ref-format "refs/heads/$actual" >/dev/null 2>&1 || return 1
  [ "$actual" = "$expected_base" ] && return 0
  [ -z "$meta" ] || base_refusal_notice "$meta" pr-base-notified \
    "expected base $expected_base, actual base $actual"
  return 1
}

meta=
retirement_only=0
# A baseline read returns 3 for unknown checks and 4 for refused destination
# proof; ordinary watcher errors remain silent success.
unknown=0
destination_refused=0
degraded_enabled=0
poll_home=${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}}
[ -e "${FM_CONFIG_OVERRIDE:-$poll_home/config}/pr-degraded-watch" ] && degraded_enabled=1
snapshot=0
if [ "$#" -eq 2 ] && [ "$1" = --base-unavailable ]; then
  base_unavailable_notice "$2" pr-base-parent-notified
  exit "$?"
elif [ "$#" -eq 6 ] && [ "$1" = --snapshot ]; then
  [ -e "${FM_CONFIG_OVERRIDE:-$poll_home/config}/pr-follow" ] || exit 3
  snapshot=1
  unknown=3
  provider=$2
  url=$3
  host=$4
  path=$5
  number=$6
  expected_base=
elif { [ "$#" -eq 7 ] || [ "$#" -eq 8 ]; } && { [ "$1" = --validated ] || [ "$1" = --baseline ]; }; then
  if [ "$1" = --baseline ]; then
    unknown=3
    destination_refused=4
  fi
  provider=$2
  url=$3
  host=$4
  path=$5
  number=$6
  expected_base=$7
  meta=${8:-}
elif [ "$#" -eq 7 ] && [ "$1" = --retire-secondmate ]; then
  provider=$2
  url=$3
  host=$4
  path=$5
  number=$6
  meta=$7
  expected_base=
  [ -f "$meta" ] && [ ! -L "$meta" ] && [ -r "$meta" ] || exit 0
  kind=$(awk -F= '/^kind=/ { n++; value=substr($0,6) }
    END { if (n == 1) print value; else exit 1 }' "$meta") || exit 0
  [ "$kind" = secondmate ] || exit 0
  retirement_only=1
elif [ "$#" -eq 0 ]; then
  case "$0" in
    *.check.sh) data=${0%.check.sh}.pr-poll ;;
    *) exit 0 ;;
  esac

  [ -f "$data" ] && [ ! -L "$data" ] || exit 0
  { exec 3< "$data"; } 2>/dev/null || exit 0
  IFS= read -r provider <&3 || exit 0
  IFS= read -r url <&3 || exit 0
  IFS= read -r host <&3 || exit 0
  IFS= read -r path <&3 || exit 0
  IFS= read -r number <&3 || exit 0
  if IFS= read -r _extra <&3; then
    exit 0
  fi
  exec 3<&-
  meta=${0%.check.sh}.meta
  expected_base=
  if [ -f "$meta" ] && [ ! -L "$meta" ] && [ -r "$meta" ]; then
    expected_base=$(awk -F= '
    /^expected_base=/ { e++; expected=substr($0,15) }
    /^base_branch=/ { b++; named=substr($0,13) }
    END {
      if (e > 1 || b > 1 || (e && expected == "") || (b && named == "")) exit 1
      if (e && b && expected != named) exit 1
      if (e) print expected
      else if (b) print named
      else exit 1
    }' "$meta") || expected_base=
  fi
else
  exit 0
fi

case "$expected_base" in ''|-*|*$'\n'*) expected_base= ;; esac
if [ "$snapshot" -eq 0 ] && [ "$retirement_only" -eq 0 ] && { [ -z "$expected_base" ] || ! git check-ref-format "refs/heads/$expected_base" >/dev/null 2>&1; }; then
  [ -z "$meta" ] || base_unavailable_notice "$meta"
  exit "$destination_refused"
fi

case "$number" in
  [1-9]*) ;;
  *) exit 0 ;;
esac
case "$number" in
  *[!0-9]*) exit 0 ;;
esac

# Every component is revalidated here rather than trusted from the sidecar, and
# the stored URL must then be exactly reconstructible from those components, so
# a doctored sidecar cannot silently address a different project or a differently
# spelled URL. The host is one of those components: a GitHub Enterprise host is
# recorded only by bin/fm-pr-lib.sh after this home named it in
# config/github-hosts, and it is re-checked for shape here like every other
# provider's, because this static body sources nothing and cannot read config.
case "$provider" in
  github)
    [ "${#host}" -ge 1 ] && [ "${#host}" -le 253 ] || exit 0
    case "$host" in
      .*|*.|*..*|*[!a-z0-9.-]*) exit 0 ;;
    esac
    owner=${path%%/*}
    repo=${path#*/}
    [ "${#owner}" -ge 1 ] && [ "${#owner}" -le 39 ] || exit 0
    case "$owner" in
      *[!A-Za-z0-9-]*|-*|*-|*--*) exit 0 ;;
    esac
    [ "${#repo}" -ge 1 ] && [ "${#repo}" -le 100 ] || exit 0
    case "$repo" in
      .|..|*[!A-Za-z0-9._-]*) exit 0 ;;
    esac
    [ "$url" = "https://$host/$owner/$repo/pull/$number" ] || exit 0
    if [ "$snapshot" = 1 ]; then
      GH_HOST=$host gh pr view "$url" --json state,headRefOid,statusCheckRollup,reviewDecision 2>/dev/null || exit 3
      exit 0
    fi
    if [ "$degraded_enabled" != 1 ] || [ "$retirement_only" -eq 1 ]; then
      record=$(GH_HOST=$host gh pr view "$url" --json state,baseRefName \
        -q '[.baseRefName, .state] | @tsv' 2>/dev/null) || exit $unknown
      matching_destination "$record" || exit "$destination_refused"
      [ "${record#*$'\t'}" = MERGED ] && printf '%s\n' merged
      exit 0
    fi
    # One read answers both questions this poll owns: the merged wake it has
    # always owned, and the degraded state firstmate now watches for. The
    # parse runs through gh's own --jq, so no JSON processor is needed here.
    # Any failing check on the rollup counts as degraded because gh's rollup
    # cannot say which checks are required: at the ready report the required
    # checks were green, so a failing one here is a change worth waking for.
    # The degraded line names every failing check with its conclusion and the
    # first one's URL, so the wake says which test broke without a job-log
    # dig. Every error, a non-open state, a pending or green rollup, and an
    # unreadable head all stay silent; only the exact line shape below leaves
    # this branch, and the head is validated here so the watcher's dedupe
    # marker never sees another byte.
    # shellcheck disable=SC2016  # The filter's $f and $r are jq variables, expanded by jq, not the shell.
    record=$(GH_HOST=$host gh pr view "$url" --json state,headRefOid,statusCheckRollup,baseRefName --jq '
      [.baseRefName, (if .state == "MERGED" then
        "merged"
      elif .state == "OPEN"
        and ([.statusCheckRollup[]?
                | select((.conclusion // .state // "") as $r
                         | $r == "FAILURE" or $r == "TIMED_OUT"
                           or $r == "STARTUP_FAILURE" or $r == "ERROR")]
             | length) > 0
      then
        ([.statusCheckRollup[]?
            | select((.conclusion // .state // "") as $r
                     | $r == "FAILURE" or $r == "TIMED_OUT"
                       or $r == "STARTUP_FAILURE" or $r == "ERROR")]) as $f
        | ([$f[] | .detailsUrl // .targetUrl // ""] | .[0] // "") as $u
        | "degraded head=" + (.headRefOid // "")
          + " jobs=" + ([($f[]
              | ((.name // .context // "check") | gsub("[\\n\\r\\t]"; " "))
                + ":" + (((.conclusion // .state // "FAILURE"))
                          | gsub("[\\n\\r\\t]"; " ")))]
            | join(",") | .[:300])
          + (if $u == "" then "" else " url=" + ($u | gsub("[\\n\\r\\t]"; " ")) end)
      else
        ""
      end)] | @tsv' 2>/dev/null) || exit $unknown
    matching_destination "$record" || exit "$destination_refused"
    result=${record#*$'\t'}
    case $result in
      merged)
        printf '%s\n' merged
        ;;
      'degraded head='*)
        case $result in
          *$'\n'*) exit $unknown ;;
        esac
        head=${result#'degraded head='}
        head=${head%% *}
        case $head in
          ''|*[!0-9a-f]*) exit $unknown ;;
        esac
        [ "${#head}" -eq 40 ] || exit $unknown
        [ "${#result}" -le 2000 ] || exit 0
        printf '%s\n' "$result"
        ;;
    esac
    ;;
  gitlab)
    [ "${#host}" -ge 1 ] && [ "${#host}" -le 253 ] || exit 0
    [ "$host" != github.com ] || exit 0
    case "$host" in
      .*|*.|*..*|*[!a-z0-9.-]*) exit 0 ;;
    esac
    [ "${#path}" -ge 3 ] && [ "${#path}" -le 1024 ] || exit 0
    case "$path" in
      /*|*/|*//*) exit 0 ;;
    esac
    # A GitLab project sits under at least one group at no fixed depth, and
    # GitLab reserves the "-" segment as its route separator.
    rest=$path
    segments=0
    while [ -n "$rest" ]; do
      case "$rest" in
        */*) segment=${rest%%/*}; rest=${rest#*/} ;;
        *) segment=$rest; rest= ;;
      esac
      segments=$((segments + 1))
      [ "$segments" -le 20 ] || exit 0
      [ "${#segment}" -ge 1 ] && [ "${#segment}" -le 255 ] || exit 0
      case "$segment" in
        .|..|-*|*.git|*.atom|*[!A-Za-z0-9._-]*) exit 0 ;;
      esac
    done
    [ "$segments" -ge 2 ] || exit 0
    [ "$url" = "https://$host/$path/-/merge_requests/$number" ] || exit 0
    if [ "$snapshot" = 1 ]; then
      GITLAB_HOST=$host glab mr view "$number" -R "https://$host/$path" -F json 2>/dev/null || exit 3
      exit 0
    fi
    if ! command -v jq >/dev/null 2>&1; then
      if [ "$retirement_only" -eq 0 ] && [ -n "$meta" ]; then
        base_refusal_notice "$meta" pr-base-notified \
          'GitLab destination proof unavailable without jq; install jq, then re-arm the watch'
      fi
      exit "$unknown"
    fi
    # glab resolves the instance from the project URL passed to -R, so the host
    # comes from the validated record rather than glab's configured default.
    # It cannot take a merge request URL the way gh does: that form shells out
    # to git for the current repository, and the watcher runs in no repository.
    # Read state and destination from one JSON record; a retarget cannot join
    # a previously matching destination to a later merged state.
    if [ "$degraded_enabled" != 1 ] || [ "$retirement_only" -eq 1 ]; then
      record=$(GITLAB_HOST=$host glab mr view "$number" -R "https://$host/$path" -F json 2>/dev/null \
      | jq -er --argjson retirement "$retirement_only" '
        select((.state | type) == "string")
        | if $retirement == 1 then ["", .state]
          else [(.target_branch | if type == "string" then . else "" end), .state]
          end | @tsv' 2>/dev/null) || exit $unknown
      matching_destination "$record" || exit "$destination_refused"
      [ "${record#*$'\t'}" = merged ] && printf '%s\n' merged
      exit 0
    fi
    # The record is read as JSON through glab's own -F json, the same read the
    # merge path makes, because the rendered view carries no head pipeline
    # state. Only an exact "merged" wakes as a merge. A failing head pipeline
    # on a still-open merge request emits the degraded pipeline line, because
    # a merge train drops a merge request when its pipeline does not succeed.
    # Any other open merge request has its merge-train car read: a present car
    # emits "ontrain"; after a car HTTP 404, a readable train list without the
    # merge request triggers one bounded MR-state re-read. An opened or locked
    # re-read emits a degraded train-drop line; a closed re-read stays silent,
    # and a merged re-read emits "merged". If the re-read fails, the line
    # includes mr_state=unconfirmed so the confirmed drop is not hidden. The
    # watcher wakes only when it last saw the
    # car on the train. Other car or train-list read failures stay silent, as do
    # a pending or green head pipeline and an unreadable initial MR record.
    enc=${path//\//%2F}
    gitlab_detail_read() {  # <api path>
        # Each detail read gets its own hard limit of five seconds, so a hung
        # read is cut rather than holding the poll until the watcher's check
        # timeout kills it before it prints. This body sources nothing, so the
        # limit is the same perl fork-and-kill bound the watcher falls back to
        # for its own checks: the read runs in its own process group, which
        # gets TERM then KILL at the deadline. A bare alarm is not enough,
        # because glab's Go runtime ignores SIGALRM. A TERM, INT, or HUP that
        # stops the poll mid-read, such as the watcher's own check timeout,
        # is passed to that group the same way and the read is reaped before
        # perl exits, so a hung glab never outlives the watcher. Without perl
        # no read can be bounded, so gitlab_failure_detail makes none.
        # shellcheck disable=SC2016  # single quotes are deliberate: Perl expands its own variables.
        GITLAB_HOST=$host perl -e 'my $t = shift; my $pid = fork; exit 1 unless defined $pid; if (!$pid) { setpgrp(0, 0); exec @ARGV or exit 127 } sub stop { kill "TERM", -$pid; select undef, undef, undef, 0.1; kill "KILL", -$pid; waitpid $pid, 0; exit $_[0] } local $SIG{ALRM} = sub { stop(124) }; local $SIG{TERM} = sub { stop(143) }; local $SIG{INT} = sub { stop(130) }; local $SIG{HUP} = sub { stop(129) }; alarm $t; waitpid $pid, 0; exit(($? & 127) ? 128 + ($? & 127) : $? >> 8)' 5 glab api "$1"
    }
    gitlab_failure_detail() {  # <pipeline>; sets detail
        # The degraded line names the failed jobs with their forge failure
        # reasons, following a failed bridge into its child pipeline so the
        # wake says which test broke without a job-log dig. Bounded depth and
        # seen-list keep one misbehaving pipeline graph from looping the
        # read, and every read failure simply shortens the detail: a fetch
        # failure can never be read as a change of state. A read budget -
        # at most four pipelines of two time-limited reads each, and none
        # started once this poll has run ten seconds - keeps a large or slow
        # pipeline graph inside the watcher's check timeout, so the known
        # failure is still emitted with whatever detail the budget allowed
        # rather than killed before it prints. Without perl to bound a read,
        # the failure is emitted with no detail rather than risk one.
        detail=
        command -v perl >/dev/null 2>&1 || return 0
        seen=
        frontier="$1:0"
        depth=0
        detail_pipelines=0
        while [ -n "$frontier" ] && [ "$depth" -lt 3 ]; do
          next=
          for entry in $frontier; do
            current=${entry%%:*}
            proj=${entry#*:}
            case $current$proj in *[!0-9]*) continue ;; esac
            case " $seen " in *" $current "*) continue ;; esac
            # A downstream pipeline may live in another project, so it is read
            # through its own project id when the bridge names one.
            base="projects/$enc"
            [ "$proj" = 0 ] || base="projects/$proj"
            [ "$detail_pipelines" -lt 4 ] && [ "$SECONDS" -lt 10 ] || return 0
            detail_pipelines=$((detail_pipelines + 1))
            seen="$seen $current "
            names=$(gitlab_detail_read "$base/pipelines/$current/jobs?per_page=100" 2>/dev/null \
              | jq -r 'if type == "array" then
                  [.[]
                    | select((.status // "") == "failed")
                    | ((.name // "job") | gsub("[\\n\\r\\t]"; " "))
                      + (if (.failure_reason // "") != ""
                         then ":" + ((.failure_reason // "") | gsub("[\\n\\r\\t]"; " "))
                         else ""
                         end)]
                  | join(",")
                else
                  ""
                end' 2>/dev/null) || names=
            [ -n "$names" ] && detail="$detail${detail:+,}$names"
            children=$(gitlab_detail_read "$base/pipelines/$current/bridges?per_page=100" 2>/dev/null \
              | jq -r 'if type == "array" then
                  [.[]
                    | select((.status // "") == "failed")
                    | select((.downstream_pipeline.id // 0) > 0)
                    | "\(.downstream_pipeline.id):\(if (.downstream_pipeline.project_id | type) == "number" then .downstream_pipeline.project_id else 0 end)"]
                  | join(" ")
                else
                  ""
                end' 2>/dev/null) || children=
            [ -n "$children" ] && next="$next${next:+ }$children"
          done
          frontier=$next
          depth=$((depth + 1))
        done
    }
    raw=$(GITLAB_HOST=$host glab mr view "$number" -R "https://$host/$path" -F json 2>/dev/null) || exit $unknown
    [ -n "$raw" ] || exit $unknown
    record=$(printf '%s' "$raw" | jq -er '
      select((.state | type) == "string")
      | [(.target_branch | if type == "string" then . else "" end), .state] | @tsv' 2>/dev/null) || exit $unknown
    matching_destination "$record" || exit "$destination_refused"
    result=$(printf '%s' "$raw" | jq -r '
      if type == "object"
         and (.state | type) == "string"
         and ((.head_pipeline | type) == "object" or .head_pipeline == null)
      then
        if .state == "merged" then
          "merged"
        elif (.state == "opened" or .state == "locked")
             and (.head_pipeline | type) == "object"
             and (.head_pipeline.status | type) == "string"
             and .head_pipeline.status == "failed"
             and (.head_pipeline.id | type) == "number"
             and .head_pipeline.id > 0
        then
          "degraded pipeline=\(.head_pipeline.id)"
        elif .state == "opened" or .state == "locked" then
          "open \(if (.head_pipeline | type) == "object" and (.head_pipeline.id | type) == "number" then .head_pipeline.id else 0 end) \(.detailed_merge_status // "" | if type == "string" then . else "" end)"
        else
          ""
        end
      else
        error("invalid merge request record")
      end' 2>/dev/null) || exit $unknown
    case $result in
      open\ *)
        reason=${result#open }
        pipeline=${reason%% *}
        reason=${reason#* }
        case $reason in
          *[!a-z_]*) reason= ;;
        esac
        case $pipeline in
          ''|0*|*[!0-9]*) pipeline= ;;
        esac
        [ "${#pipeline}" -le 18 ] || pipeline=
        # stdout is the car record and stderr the CLI's diagnostics: a notice on
        # a good read must not spoil the record, nor noise on a 404 hide it.
        errfile=$(mktemp "${TMPDIR:-/tmp}/fm-pr-poll.XXXXXX") || exit $unknown
        car=$(GITLAB_HOST=$host glab api "projects/$enc/merge_trains/merge_requests/$number" 2>"$errfile")
        car_rc=$?
        car_err=$(cat "$errfile" 2>/dev/null)
        rm -f "$errfile"
        if [ "$car_rc" -eq 0 ]; then
          if printf '%s' "$car" | jq -e 'type == "object" and (.id | type) == "number"' >/dev/null 2>&1; then
            printf '%s\n' ontrain
          elif [ "$unknown" -eq 3 ]; then
            printf '%s\n' train=unknown
          fi
        elif [ "$car_rc" -ne 0 ]; then
          case $car_err in
            *'(HTTP 404)'*) ;;
            *) [ "$unknown" -eq 3 ] && printf '%s\n' train=unknown; exit 0 ;;
          esac
          trains=$(gitlab_detail_read "projects/$enc/merge_trains" 2>/dev/null) || { [ "$unknown" -eq 3 ] && printf '%s\n' train=unknown; exit 0; }
          present=$(printf '%s' "$trains" | jq -er --argjson iid "$number" '
            if type == "array" then
              [ .[].cars[]? | select(.merge_request.iid == $iid) ] | length == 0
            else
              error("invalid merge train list")
            end' 2>/dev/null) || { [ "$unknown" -eq 3 ] && printf '%s\n' train=unknown; exit 0; }
          [ "$present" = true ] || { [ "$unknown" -eq 3 ] && printf '%s\n' train=unknown; exit 0; }
          # A merge can remove the car between the initial MR read and the
          # train-list read. Recheck once, with the same hard read bound, so
          # stale open state cannot turn a merge into a drop wake.
          current=$(gitlab_detail_read "projects/$enc/merge_requests/$number" 2>/dev/null) || current=
          current_record=$(printf '%s' "$current" | jq -er '
            if type == "object" and (.state | type) == "string"
            then [(.target_branch | if type == "string" then . else "" end), .state] | @tsv
            else error("invalid merge request record")
            end' 2>/dev/null) || current_record=
          current_state=unknown
          if [ -n "$current_record" ]; then
            matching_destination "$current_record" || exit "$destination_refused"
            current_state=${current_record#*$'\t'}
          fi
          case $current_state in
            merged) printf '%s\n' merged; exit 0 ;;
            opened|locked) ;;
            closed) exit 0 ;;
            *) current_state=unknown ;;
          esac
          line="degraded train=dropped url=$url"
          [ -z "$reason" ] || line="$line reason=$reason"
          [ -z "$pipeline" ] || line="$line pipeline_url=https://$host/$path/-/pipelines/$pipeline"
          [ "$current_state" != unknown ] || line="$line mr_state=unconfirmed"
          [ "${#line}" -le 2000 ] || exit 0
          printf '%s\n' "$line"
        fi
        exit 0
        ;;
    esac
    case $result in
      merged)
        printf '%s\n' merged
        ;;
      'degraded pipeline='*)
        case $result in
          *$'\n'*) exit 0 ;;
        esac
        pipeline=${result#'degraded pipeline='}
        case $pipeline in
          [1-9]*) ;;
          *) exit 0 ;;
        esac
        case $pipeline in
          *[!0-9]*) exit 0 ;;
        esac
        [ "${#pipeline}" -le 18 ] || exit 0
        gitlab_failure_detail "$pipeline"
        detail=$(printf '%s' "$detail" | head -c 300)
        case $detail in
          *$'\n'*) detail= ;;
        esac
        line="degraded pipeline=$pipeline url=https://$host/$path/-/pipelines/$pipeline"
        [ -z "$detail" ] || line="$line jobs=$detail"
        [ "${#line}" -le 2000 ] || exit 0
        printf '%s\n' "$line"
        if [ "$unknown" -eq 3 ]; then
          baseline_car=$(GITLAB_HOST=$host glab api "projects/$enc/merge_trains/merge_requests/$number" 2>/dev/null) || baseline_car=
          if [ -n "$baseline_car" ] && printf '%s' "$baseline_car" | jq -e 'type == "object" and (.id | type) == "number"' >/dev/null 2>&1; then
            printf '%s\n' ontrain
          else
            baseline_trains=$(gitlab_detail_read "projects/$enc/merge_trains" 2>/dev/null) || baseline_trains=
            baseline_absent=$(printf '%s' "$baseline_trains" | jq -er --argjson iid "$number" '
              if type == "array" then
                [ .[].cars[]? | select(.merge_request.iid == $iid) ] | length == 0
              else
                error("invalid merge train list")
              end' 2>/dev/null) || baseline_absent=false
            if [ "$baseline_absent" = true ]; then
              :
            else
              printf '%s\n' train=unknown
            fi
          fi
        fi
        ;;
    esac
    ;;
  gerrit)
    [ "${#host}" -ge 1 ] && [ "${#host}" -le 253 ] || exit 0
    [ "$host" != github.com ] || exit 0
    case "$host" in
      .*|*.|*..*|*[!a-z0-9.-]*) exit 0 ;;
    esac
    [ "${#path}" -ge 1 ] && [ "${#path}" -le 1024 ] || exit 0
    case "$path" in
      /*|*/|*//*) exit 0 ;;
    esac
    # A Gerrit project name is a path at no fixed depth that needs no enclosing
    # group, so one segment is canonical here where GitLab needs two, and Gerrit
    # reserves no route segment inside it.
    rest=$path
    segments=0
    while [ -n "$rest" ]; do
      case "$rest" in
        */*) segment=${rest%%/*}; rest=${rest#*/} ;;
        *) segment=$rest; rest= ;;
      esac
      segments=$((segments + 1))
      [ "$segments" -le 20 ] || exit 0
      [ "${#segment}" -ge 1 ] && [ "${#segment}" -le 255 ] || exit 0
      case "$segment" in
        .|..|-*|*.git|*[!A-Za-z0-9._-]*) exit 0 ;;
      esac
    done
    [ "$segments" -ge 1 ] || exit 0
    [ "$url" = "https://$host/c/$path/+/$number" ] || exit 0
    # gerrit-axi resolves its server from the current directory's origin remote
    # first, and the watcher runs in no repository, so the host must be passed
    # explicitly from the validated record. Without it the tool has no host to
    # reach and fails before reading anything, and this poll is silent on every
    # failure, so the watch would wait forever on a change it never looked at.
    #
    # The status is read explicitly and is the only thing that can wake this
    # poll. Gerrit's submittability is a different question: a merged change
    # still reports its submit state as OK with nothing blocking it, so reading
    # submittability, a blocked_on list, or vote values would report a merge for
    # an open change that is merely ready to submit.
    #
    # jq selects the one record whose change number matches. A change number is
    # server-global and --host already pins the server, so the number alone
    # names the change. The record's own url field is deliberately not compared
    # against the stored URL: Gerrit composes that field from
    # gerrit.canonicalWebUrl and omits it when that setting is unset, so an
    # equality test would leave a correctly armed watch silent forever on such
    # a server, and this poll has no channel to report that it never matched.
    json=$(gerrit-axi show "$number" --host "$host" --json 2>/dev/null) || exit $unknown
    [ -n "$json" ] || exit $unknown
    record=$(printf '%s' "$json" | jq -r --argjson change "$number" --argjson retirement "$retirement_only" '
      if type == "object" and .ok == true and (.changes | type) == "array" then
        [.changes[] | select((.change | type) == "number" and .change == $change)] as $match
        | if ($match | length) == 1
              and ($match[0].status | type) == "string"
          then [(if $retirement == 1 then "" else ($match[0].branch | if type == "string" then . else "" end) end), $match[0].status] | @tsv
          else error("no exact change record")
          end
      else
        error("invalid gerrit record")
      end' 2>/dev/null) || exit $unknown
    matching_destination "$record" || exit "$destination_refused"
    [ "${record#*$'\t'}" = MERGED ] && printf '%s\n' merged
    ;;
  forgejo)
    [ "${#host}" -ge 1 ] && [ "${#host}" -le 253 ] || exit 0
    [ "$host" != github.com ] || exit 0
    case "$host" in
      .*|*.|*..*|*[!a-z0-9.-]*) exit 0 ;;
    esac
    case "$path" in
      */*/*|/*|*/) exit 0 ;;
    esac
    owner=${path%%/*}
    repo=${path#*/}
    [ "$owner" != "$path" ] || exit 0
    for segment in "$owner" "$repo"; do
      [ "${#segment}" -ge 1 ] && [ "${#segment}" -le 100 ] || exit 0
      case "$segment" in
        .|..|*.git|*[!A-Za-z0-9._-]*) exit 0 ;;
      esac
    done
    [ "$url" = "https://$host/$owner/$repo/pulls/$number" ] || exit 0
    command -v tea >/dev/null 2>&1 || exit 0
    command -v jq >/dev/null 2>&1 || exit 0
    # tea addresses a repo by slug only; the host comes from a named login
    # rather than a URL the way gh and glab take one, so the login registered
    # for this exact host is resolved fresh on every poll rather than trusted
    # from anywhere durable. Refuse to guess when zero or more than one
    # registered login matches, rather than picking one arbitrarily.
    # The list is parsed as JSON, never split on quotes per line, so a login
    # printed as one compact object still matches; this is the same filter
    # bin/fm-pr-lib.sh's fm_pr_forgejo_login applies.
    login=$(
      tea login list --output json 2>/dev/null | jq -er --arg h "$host" '
        if type == "array" then
          [ .[]
            | select(type == "object" and (.name | type) == "string" and (.name | length) > 0
                     and (.url | type) == "string")
            | select((.url
                      | sub("^[A-Za-z][A-Za-z0-9+.-]*://"; "")
                      | sub("[/?#].*$"; "")
                      | sub("^.*@"; "")
                      | sub(":[0-9]+$"; "")) == $h)
            | .name ]
          | if length == 1 then .[0] else error("not exactly one matching login") end
        else
          error("login list is not an array")
        end' 2>/dev/null
    ) || exit $unknown
    [ -n "$login" ] || exit $unknown
    # tea's single-PR view ignores field selection, so the one pull request
    # is read by number from the REST record through "tea api", which keeps
    # the credential inside tea. "tea api" exits 0 on an HTTP error with the
    # error body as output, so only a boolean merged field of true wakes this
    # poll and every other reading stays silent.
    record=$(tea api --login "$login" --repo "$owner/$repo" \
      "/repos/{owner}/{repo}/pulls/$number" 2>/dev/null | jq -r --argjson retirement "$retirement_only" '
        if type == "object" and (.merged | type) == "boolean"
        then [(if $retirement == 1 then "" else (.base.ref | if type == "string" then . else "" end) end), (.merged | tostring)] | @tsv
        else error("invalid pull request record")
        end' 2>/dev/null) || exit $unknown
    matching_destination "$record" || exit "$destination_refused"
    [ "${record#*$'\t'}" = true ] && printf '%s\n' merged
    ;;
  *) exit 0 ;;
esac
exit 0
