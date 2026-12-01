#!/usr/bin/env bash
# Record a PR-ready task: store one validated canonical pr=<url> and the forge's
# exact pr_head=<sha> when available, then atomically arm a static merge poll.
# The poll also wakes when a ready pull request or merge request degrades
# after its ready report - a failing check on GitHub, a failed head pipeline
# on GitLab (the readable trace of a merge train dropping the merge request) -
# one wake per head/pipeline transition naming the failed jobs, the forge's
# failure reasons, and the pipeline or check URL, so the worker can be steered
# to fix it; the merged wake itself is unchanged.
# Refuses when bin/fm-dod-lib.sh will not accept the named head as reachable
# outside the worker's disposable copy; in no-mistakes mode a forge-reported
# head is that named head and is already stored on the forge. Registration is
# the gate caller that refreshes the copy's remote-tracking refs before it
# refuses (FM_DOD_REFRESH_REMOTES), because a no-mistakes pipeline pushes from
# its own gate clone and nothing else fetches that push into the copy; the
# fetch also leaves the refs that the gate's other callers read. The
# merge-time re-record (FM_PR_CHECK_MERGE=1) refreshes the same way, while
# bin/fm-pr-merge.sh holds that one task's control lock.
# A GitHub no-mistakes lane whose pipeline writes its pull request text is
# registered only when the live body's pipeline attestation names the live head
# read with it, because a stamp from an earlier head can never pass the
# repository's own required check there and would otherwise read green while it
# cannot land. A
# refused record refuses registration, and an unbound one does too except under
# bin/fm-pr-merge.sh's attended waiver, which records the PR without reporting
# it ready; bin/fm-dod-lib.sh owns that comparison and the full attestation
# stays the forge workflow's business. A pr=manual lane is exempt because its
# pipeline writes no body to attest.
# The published check is a byte-for-byte copy of bin/fm-pr-poll.sh bound by its
# own registration, so a later repository update does not invalidate it; task and
# PR data live only in a private sidecar and are never interpolated into shell
# source.
# A GitHub pull request URL, a GitLab merge request URL, and a Gerrit change URL
# are all accepted, including a merge request or change on a self-hosted
# instance and a GitHub Enterprise pull request on a host this home names in
# config/github-hosts.
# A GitHub pull request the forge reports as a draft is refused, naming the draft
# state and recording and arming nothing: a draft cannot be merged, so a poll armed on it
# would wait for an event that cannot occur while nobody is asked to act.
# Mark the pull request ready for review, then arm again; a lane that keeps a
# draft on purpose declares a wait instead of reporting done. An unreadable
# draft state does not refuse, and the live head read below is optional for
# every lane the no-mistakes readiness guard does not cover; that guard refuses
# a pipeline-managed no-mistakes lane whose live head or body could not be read.
# bin/fm-pr-merge.sh records through this script with FM_PR_CHECK_MERGE=1 and
# skips this refusal, because its own merge-time draft refusal is authoritative.
# That merge-time re-record also skips the degraded baseline read below, so it
# makes no forge read the merge's own live reads would duplicate.
# The recorded pr= also frees the task's place in a declared project capacity
# (bin/fm-project-capacity-lib.sh).
#
# scan records every task whose status reports a PR that nobody recorded, so
# merge monitoring never depends on the supervisor remembering this command.
# bin/fm-watch.sh runs it at the start of each check sweep. A task reports a PR
# only when its newest crew-declared status line (last_crew_status_line in
# bin/fm-classify-lib.sh) is a done: line in a ready shape
# (fm_dod_ready_note_url in bin/fm-dod-lib.sh) naming a supported PR URL, so
# prose around the URL, a line saying the PR is not ready, and any later crew
# line each leave nothing to record. The one later crew line read past is a
# paused: line whose every PR URL is that ready PR and that names it at least
# once, because a worker declares its review wait right after reporting ready.
# Punctuation around a PR URL in that line and a #fragment after it are ignored.
# A candidate is a task record that is not a
# secondmate or scout and has no pr= line, has the reported pr= but no valid
# published poll, or has a pr= that its status log named and the reported PR now
# replaces; a pr= the log never named is the supervisor's own choice and stays,
# and a merged or retired pr= is never replaced. Each candidate is recorded
# through the ordinary path above, so every refusal still applies. A refusal
# queues a check wake and prints one line naming the task, the URL, and the
# reason, once per task and URL (state/<task>.pr-register-refused), and the scan
# retries silently on later sweeps, so a draft later marked ready is recorded
# without help. The wake is queued before the once-only marker is written, so a
# stop between the two repeats a notice rather than losing it. Each sweep
# starts just after the last task the previous sweep attempted
# (state/.pr-check-scan-cursor), so a registration that hangs or is refused
# cannot take the whole budget on every sweep. Registrations
# stop FM_CHECK_TIMEOUT (default 30) minus 5 seconds after the scan starts; a
# registration cut at that bound reports the same way that the PR merge watch
# could not be armed, once per task and URL (state/<task>.pr-register-timed-out),
# and is retried.
# A registration's remote-ref refresh ends 5 seconds before that bound
# (FM_DOD_REFRESH_DEADLINE), so a registration still refused after it reports
# that refusal instead of being cut. Once that time has passed, the sweep
# starts no further registration, so the cursor stays on the last task that
# had a full turn; the first registration of a sweep still runs, and with no
# time left to fetch it decides on the last-known refs.
# Usage: fm-pr-check.sh <task-id> <pr-url>
#        fm-pr-check.sh scan
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DEGRADED_WATCH_ENABLED=0
[ ! -e "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/pr-degraded-watch" ] || DEGRADED_WATCH_ENABLED=1

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-parent-channel-lib.sh
. "$SCRIPT_DIR/fm-parent-channel-lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

pr_check_reported_url() (  # <status-file>
  local line url rest='' n wait word edge named words waits=()
  [ -f "$1" ] && [ ! -L "$1" ] || exit 1
  line=$(last_crew_status_line "$1")
  if [ "$(status_line_verb "$line")" = "${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}" ]; then
    rest=$(mktemp) || exit 1
    trap 'rm -f -- "$rest" "$rest.next"' EXIT
    cp -- "$1" "$rest" || exit 1
    while [ "$(status_line_verb "$line")" = "${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}" ]; do
      waits+=("$(status_line_note "$line")")
      n=$(grep -nFx -- "$line" "$rest" | tail -1 | cut -d: -f1)
      [ -n "$n" ] && head -n "$((n - 1))" "$rest" > "$rest.next" && mv -f -- "$rest.next" "$rest" || exit 1
      line=$(last_crew_status_line "$rest")
    done
  fi
  [ "$(status_line_verb "$line")" = "done" ] || exit 1
  url=$(fm_dod_ready_note_url "$(status_line_note "$line")") || exit 1
  fm_pr_url_parse "$url" || exit 1
  url=$FM_PR_URL
  # A later wait keeps the ready report only when every PR it names is this one.
  if [ -n "$rest" ]; then
    for wait in "${waits[@]}"; do
      [ -n "$wait" ] || exit 1
      named=0
      read -r -a words <<< "$wait"
      for word in "${words[@]}"; do
        word=${word%%#*}
        edge=${word%%[!\(\[\<\"\']*}
        word=${word#"$edge"}
        edge=${word##*[!.,\;:\!?\)\]\>\"\']}
        word=${word%"$edge"}
        fm_pr_url_parse "$word" || continue
        [ "$FM_PR_URL" = "$url" ] || exit 1
        named=1
      done
      [ "$named" = 1 ] || exit 1
    done
  fi
  printf '%s\n' "$url"
)

pr_check_rotate() {  # <last-id>: start the lines on stdin just after the line for last-id, wrapping
  awk -v last="$1" '{ a[NR] = $0; split($0, f, " "); if (f[1] == last) s = NR } END { for (i = 0; i < NR; i++) print a[(i + s) % NR + 1] }'
}

pr_check_pr_retired() {  # <id> <recorded-url>
  [ -n "$2" ] && fm_pr_url_parse "$2" || return 1
  fm_pr_poll_merge_already_notified "$STATE" "$1" "$FM_PR_PROVIDER" "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER" && return 0
  fm_pr_poll_retirement_parse "$STATE/$1.pr-poll-retirement" && [ "$FM_PR_RETIRE_URL" = "$2" ]
}

pr_check_scan() {
  local budget start meta id kind url recorded replaces left refused timed_out marker note line err rc tmp candidates='' cursor_file cursor
  local refresh_deadline attempted now
  budget=${FM_CHECK_TIMEOUT:-30}
  case "$budget" in ''|*[!0-9]*) budget=30 ;; esac
  budget=$((budget - 5))
  start=$(date +%s)
  export FM_HOME FM_STATE_OVERRIDE="$STATE"
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    id=${meta##*/}
    id=${id%.meta}
    fm_pr_task_id_valid "$id" || continue
    kind=$(sed -n 's/^kind=//p' "$meta" | tail -1)
    case "$kind" in secondmate|scout) continue ;; esac
    url=$(pr_check_reported_url "$STATE/$id.status") || continue
    recorded=$(grep '^pr=' "$meta" | tail -1 | cut -d= -f2- || true)
    pr_check_pr_retired "$id" "$recorded" && continue
    replaces=
    if [ "$recorded" = "$url" ]; then
      ! fm_pr_poll_artifacts_valid "$STATE" "$id" "$SCRIPT_DIR/fm-pr-poll.sh" || continue
    elif [ -n "$recorded" ]; then
      fm_dod_status_names_pr "$STATE/$id.status" "$recorded" || continue
      replaces=$recorded
    fi
    candidates="$candidates$id $url $replaces"$'\n'
  done
  cursor_file="$STATE/.pr-check-scan-cursor"
  cursor=$(cat "$cursor_file" 2>/dev/null || true)
  candidates=$(printf '%s' "$candidates" | pr_check_rotate "$cursor")
  refresh_deadline=$((start + budget - 5))
  attempted=0
  while IFS=' ' read -r id url replaces; do
    [ -n "$id" ] || continue
    now=$(date +%s)
    left=$((start + budget - now))
    [ "$left" -gt 0 ] || break
    [ "$attempted" = 0 ] || [ "$now" -lt "$refresh_deadline" ] || break
    attempted=1
    refused="$STATE/$id.pr-register-refused"
    timed_out="$STATE/$id.pr-register-timed-out"
    printf '%s\n' "$id" > "$cursor_file" 2>/dev/null || true
    rc=0
    # The grace lets a registration cut at the bound run its cleanup trap.
    err=$( (fm_exec_timed "$left" 2 env FM_PR_CHECK_SCAN=1 FM_PR_CHECK_SCAN_REPLACES="$replaces" \
      FM_DOD_REFRESH_DEADLINE="$refresh_deadline" \
      bash "$SCRIPT_DIR/fm-pr-check.sh" "$id" "$url") 2>&1 >/dev/null) || rc=$?
    if [ "$rc" -eq 0 ]; then
      rm -f -- "$refused" "$timed_out"
      continue
    fi
    if fm_timed_out "$rc"; then
      marker=$timed_out
      note="its PR merge watch could not be armed: registration timed out after ${left}s, and later sweeps keep retrying"
    else
      marker=$refused
      err=$(printf '%s\n' "$err" | sed -n 's/^error: //p' | head -1)
      note="it was not recorded: ${err:-registration failed}"
    fi
    if [ -f "$marker" ] && [ ! -L "$marker" ] && [ "$(cat "$marker")" = "$url" ]; then
      continue
    fi
    line="$id reported $url in a done line, but $note"
    fm_wake_append check pr-register "check: pr-register: $line" || continue
    if tmp=$(mktemp "$STATE/.pr-register-refused.XXXXXX"); then
      { printf '%s\n' "$url" > "$tmp" && mv -f -- "$tmp" "$marker"; } || rm -f -- "$tmp"
    fi
    printf '%s\n' "$line"
  done <<EOF_SCAN
$candidates
EOF_SCAN
}

if [ "$#" -eq 1 ] && [ "$1" = scan ]; then
  pr_check_scan
  exit 0
fi


if [ "$#" -ne 2 ]; then
  echo "error: invalid PR check request" >&2
  exit 2
fi
ID=$1
RAW_URL=$2
if ! fm_pr_task_id_valid "$ID" || ! fm_pr_url_parse "$RAW_URL"; then
  echo "error: invalid PR check request" >&2
  exit 2
fi
URL=$FM_PR_URL
PROVIDER=$FM_PR_PROVIDER
HOST=$FM_PR_HOST
PROJECT_PATH=$FM_PR_PATH
NUMBER=$FM_PR_NUMBER
# gh and gh-axi address github.com unless told otherwise, so a GitHub Enterprise
# host is exported once here and every forge read this run makes, including the
# bin/fm-dod-lib.sh children, addresses the host the recorded identity names.
# A gitlab, gerrit, or forgejo run keeps its own per-call host handling.
if [ "$PROVIDER" = github ]; then
  fm_pr_github_host_export "$HOST"
fi

# Task-derived paths are constructed only after the canonical ID validation.
META="$STATE/$ID.meta"
if [ ! -f "$META" ] || [ -L "$META" ] || [ "$(fm_pr_file_link_count "$META")" != 1 ]; then
  echo "error: task metadata is unavailable" >&2
  exit 1
fi

# A secondmate is a persistent worker, not a delivery lane: it never owns a
# pull request of its own. A URL reported on its routed status channel belongs
# to a task inside the mate's own home, which records and watches it there;
# arming a merge watch here would queue the mate itself for teardown as landed
# work once that pull request merges.
KIND=$(grep '^kind=' "$META" | tail -1 | cut -d= -f2- || true)
if [ "$KIND" = secondmate ]; then
  echo "error: $ID is a secondmate, not a delivery lane - $URL was reported on its status channel but belongs to a task in the mate's own home, which arms its own merge watch" >&2
  exit 1
fi

# A prior exact merged result may have queued its durable wake immediately
# before interruption.
# Finish only its identity-bound receipt before publishing a replacement poll.
fm_pr_poll_retirement_recover_one "$STATE" "$ID" "$SCRIPT_DIR/fm-pr-poll.sh" || {
  echo "error: pending PR poll retirement could not be validated" >&2
  exit 1
}

# Refuse to arm a watch with no CLI on PATH to read it. The poll is silent on
# every error by design, so a missing CLI would be indistinguishable from a
# change that is never merged. Arming is the one point where that can be
# reported, so the absent tool stops the watch here instead of watching nothing.
# The Gerrit poll also needs jq, because Gerrit's status has to be read out of a
# structured record rather than off a rendered line: the tool's own table prints
# a change's subject before its status, and a subject is free text.
if [ "$PROVIDER" = gitlab ] && ! command -v glab >/dev/null 2>&1; then
  echo "error: watching a GitLab merge request requires glab on PATH" >&2
  exit 1
fi
# The GitLab poll reads the merge request as JSON (glab -F json), the same
# read the merge path makes, because its head pipeline state - the readable
# trace of a merge train dropping the merge request - exists only there. A
# missing jq would leave the poll silent on every read, so arming refuses for
# the same reason it refuses without glab.
if [ "$PROVIDER" = gitlab ] && [ "$DEGRADED_WATCH_ENABLED" = 1 ] && ! command -v jq >/dev/null 2>&1; then
  echo "error: watching a GitLab merge request requires jq on PATH" >&2
  exit 1
fi
if [ "$PROVIDER" = gerrit ]; then
  if ! command -v gerrit-axi >/dev/null 2>&1; then
    echo "error: watching a Gerrit change requires gerrit-axi on PATH" >&2
    exit 1
  fi
  if ! command -v jq >/dev/null 2>&1; then
    echo "error: watching a Gerrit change requires jq on PATH" >&2
    exit 1
  fi
fi

# Refuse to arm a Forgejo watch with no tea or jq on PATH, for the same reason
# as the GitLab and Gerrit cases above. tea also addresses a repo by slug only, resolving the
# host from a named "tea login" rather than from the URL the way gh and glab
# do, so a poll can only ever succeed when exactly one registered login
# matches this host; refuse now rather than watch something that can never
# resolve. This duplicates bin/fm-pr-poll.sh's own login match deliberately:
# that script is a static, standalone watcher body with no sourced
# dependency, so it re-derives the same match at every poll instead of
# trusting a name recorded here.
if [ "$PROVIDER" = forgejo ]; then
  if ! command -v tea >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
    echo "error: watching a Forgejo pull request requires tea and jq on PATH" >&2
    exit 1
  fi
  fm_pr_forgejo_login "$HOST" >/dev/null || {
    echo "error: watching a Forgejo pull request at $HOST requires exactly one 'tea login' registered for that host (see 'tea login list')" >&2
    exit 1
  }
fi

# The draft state is read before anything is recorded or armed. Only a positive
# draft reading refuses, because an unreadable one must not block arming.
if [ "$PROVIDER" = github ] && [ "${FM_PR_CHECK_MERGE:-}" != 1 ] && command -v gh >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
  DRAFT_JSON=$(gh pr view "$URL" --json isDraft 2>/dev/null || true)
  if [ "$(fm_pr_json_draft_state "$DRAFT_JSON")" = true ]; then
    echo "error: $URL is a draft pull request; a draft cannot be merged, so merge monitoring would wait for an event that cannot occur - mark it ready for review and arm again, or declare a wait instead of done if the draft is deliberate" >&2
    exit 1
  fi
fi

"$FM_ROOT/bin/fm-guard.sh" || true

# pr_head is recorded only when the forge's CLI can supply it. gh exposes the
# head commit as a selectable field; plain glab exposes it only inside its JSON
# output, which would need a JSON processor firstmate does not require, and
# tea's single-PR view ignores field selection entirely, so neither a GitLab
# nor a Forgejo task records a pr_head here, and neither does a Gerrit task: a
# Gerrit revision names one patch set, every amend or rebase is a new patch set,
# and bin/fm-review-diff.sh has no Gerrit path to resolve a current head with,
# so a recorded revision would silently become the reviewed content. Both
# consumers already treat it as optional:
# bin/fm-teardown.sh reads the head from the forge at teardown rather than from
# metadata and falls back to its provider-agnostic content check, and
# bin/fm-review-diff.sh fetches a pull request head from the remote when none is
# recorded and otherwise diffs the local branch, which is the current content.
# bin/fm-pr-merge.sh reads a GitLab or Forgejo head live at merge time for the
# same reason, and treats a recorded value that disagrees as stale rather than
# authoritative.
WT=$(grep '^worktree=' "$META" | tail -1 | cut -d= -f2- || true)
# The live head and the live body are read together, in one forge read: the
# attestation guard below decides whether the body names the head the pull
# request holds right now, and a recorded head can itself be stale.
PR_HEAD=
PR_BODY=
if [ "$PROVIDER" = github ] && [ -n "$WT" ] && [ -d "$WT" ] && command -v gh >/dev/null 2>&1; then
  if LIVE_VIEW=$(cd "$WT" && gh pr view "$URL" --json headRefOid,body -q '.headRefOid, .body' 2>/dev/null); then
    REMOTE_HEAD=$(printf '%s\n' "$LIVE_VIEW" | head -1)
    if fm_pr_head_valid "$REMOTE_HEAD"; then
      PR_HEAD=$REMOTE_HEAD
      PR_BODY=$(printf '%s\n' "$LIVE_VIEW" | tail -n +2)
    fi
  fi
fi

MODE=$(grep '^mode=' "$META" | tail -1 | cut -d= -f2- || true)
PROJECT=$(grep '^project=' "$META" | tail -1 | cut -d= -f2- || true)
# The gate is asked about the ready report this task's worker was told to give;
# on a Gerrit change both publishing modes report the same published line.
case "$PROVIDER:$MODE" in
  gerrit:*) DONE_LINE="done: PR $URL published for review" ;;
  *:no-mistakes|*:) DONE_LINE="done: PR $URL checks green" ;;
  *) DONE_LINE="done: PR $URL" ;;
esac
# A GitHub no-mistakes pull request is reported ready only when its live body's
# pipeline attestation names the live head, because the repository's own required
# check refuses a body stamped for any other head and can never pass at a moved
# one.
# Registration is one of that guard's call sites (bin/fm-dod-lib.sh owns it): a
# refused body is refused here exactly as the named-head gate refuses, and an
# unbound reading is its own distinct refusal, never a ready line. The scan
# retries a refused registration on later sweeps, so a body the pipeline
# re-stamps is recorded without help. It applies to a no-mistakes lane only,
# including a legacy record with no mode= line, which the unregistered-project
# default resolves to that same mode: a direct-PR or local-only lane whose pull
# request never ran the pipeline is not newly blocked here. A pr=manual lane is
# exempt for the same reason: its pipeline never writes the body, so an absent
# stamp says nothing about its head. A live head or body this home could not
# read counts as unverified and refuses here, matching the merge preflight's
# fail-closed read: this decision never falls back to a recorded pr_head= or the
# worker copy's HEAD, and the scan reads the body again later.
# Set when the attended waiver below records a readiness this home cannot bind;
# the ready line stays withheld for it, because an unbound readiness is never
# reported ready even when the merge it serves is authorized.
ATTENDED_UNVERIFIED=0
# Readiness registration is GitHub-only by design: only GitHub has the required
# check this home mirrors, and the GitLab and Forgejo merge preflights stay
# refused-only.
if [ "$PROVIDER" = github ] && fm_pr_nm_attestation_applies "$META"; then
  ATTESTATION_RC=0
  fm_dod_nm_attestation_binds "$PR_HEAD" "$PR_BODY" || ATTESTATION_RC=$?
  case "$ATTESTATION_RC" in
    0) ;;
    1)
      echo "error: the pipeline record in the body of $URL does not attest the head it holds ($PR_HEAD), so this pull request cannot pass its repository's own check: $FM_DOD_NM_ATTESTATION_DETAIL" >&2
      exit 1
      ;;
    2)
      # FM_PR_CHECK_ATTENDED_OVERRIDE is set by bin/fm-pr-merge.sh only when the
      # captain's own instruction for this concrete merge is its authority, the
      # same single waiver that merge's preflight honours; it is attended-only
      # and refused while the away-posture record exists. Unverified is
      # otherwise never green and never merged, so an unbound readiness is
      # recorded here only under that instruction, never reported ready, and
      # still refused on every unattended sweep.
      if [ "${FM_PR_CHECK_ATTENDED_OVERRIDE:-0}" = 1 ]; then
        ATTENDED_UNVERIFIED=1
        echo "note: recording $URL for an attended merge although its readiness is unbound: $FM_DOD_NM_ATTESTATION_DETAIL" >&2
      else
        echo "error: the body of $URL does not bind head $PR_HEAD to a passed pipeline run, so this pull request is not reported ready: $FM_DOD_NM_ATTESTATION_DETAIL" >&2
        exit 1
      fi
      ;;
  esac
fi

FM_DOD_REFRESH_REMOTES=1
# A merge-time re-record runs under the control lock bin/fm-pr-merge.sh already
# holds (it exports FM_MERGE_HOLDS_CONTROL_LOCK), so the gate is told to skip
# that lock while still taking the live metadata lock.
if { [ -z "$PR_HEAD" ] || ! fm_dod_forge_head_is_named_head "$MODE"; } \
  && ! GATE_REASON=$(fm_dod_accept_ship_done "${KIND:-ship}" "$MODE" "$WT" "$PROJECT" "$DONE_LINE" "$STATE" "$ID" "$META" \
    "${FM_MERGE_HOLDS_CONTROL_LOCK:+control-locked}"); then
  echo "error: $GATE_REASON" >&2
  exit 1
fi

META_TMP=
BASELINE_BACKUP=
BASELINE_BACKUP_COMPLETE=0
META_LOCK=
META_LOCK_HELD=0
MERGE_NOTICE_LOCK=
MERGE_NOTICE_LOCK_HELD=0
PR_POLL_PUBLISH_LOCK=
PR_POLL_PUBLISH_LOCK_HELD=0
CONTROL_LOCK=
CONTROL_LOCK_HELD=0
pr_check_cleanup() {
  if [ -n "$BASELINE_BACKUP" ] && [ -d "$BASELINE_BACKUP" ] \
    && declare -F restore_baselines >/dev/null; then
    if restore_baselines; then
      rm -rf -- "$BASELINE_BACKUP"
      BASELINE_BACKUP=
    else
      echo "error: could not restore previous PR poll registration; backup retained at $BASELINE_BACKUP" >&2
    fi
  fi
  fm_pr_poll_cleanup
  [ -z "$META_TMP" ] || rm -f -- "$META_TMP"
  if [ "$PR_POLL_PUBLISH_LOCK_HELD" = 1 ]; then
    fm_lock_release "$PR_POLL_PUBLISH_LOCK" || true
    PR_POLL_PUBLISH_LOCK_HELD=0
  fi
  if [ "$CONTROL_LOCK_HELD" = 1 ]; then
    fm_lock_release "$CONTROL_LOCK" || true
    CONTROL_LOCK_HELD=0
  fi
  if [ "$MERGE_NOTICE_LOCK_HELD" = 1 ]; then
    fm_lock_release "$MERGE_NOTICE_LOCK" || true
    MERGE_NOTICE_LOCK_HELD=0
  fi
  if [ "$META_LOCK_HELD" = 1 ]; then
    fm_lock_release "$META_LOCK" || true
    META_LOCK_HELD=0
  fi
}
trap pr_check_cleanup EXIT
trap 'exit 1' HUP INT TERM
fm_pr_poll_prepare "$STATE" "$ID" "$PROVIDER" "$URL" "$HOST" "$PROJECT_PATH" "$NUMBER" "$SCRIPT_DIR/fm-pr-poll.sh" \
  || { echo "error: could not prepare PR poll" >&2; exit 1; }

# The degraded dedupe baseline is the poll's own reading at the ready report:
# a change already degraded is not news, and a merge request already on its
# merge train arms the wake for its drop. It is read first, under the task's
# control lock the watcher holds while it reads and dedupes, and before the
# metadata is rewritten: a stalled or failed read fails registration with the
# task metadata and the previously published poll unchanged. Lock order is
# control -> meta -> publish. A merge-time re-record neither takes the lock
# (bin/fm-pr-merge.sh already holds it) nor reads or rewrites the baseline: it
# records before any forge call, and the marker it leaves is keyed to the PR
# identity, so it can only ever match the PR it was written for.
BASELINE_TRAIN=0
BASELINE_DEGRADED=
if [ "${FM_PR_CHECK_MERGE:-}" != 1 ] && [ "$DEGRADED_WATCH_ENABLED" = 1 ]; then
  CONTROL_LOCK="$STATE/.control-$ID.lock"
  fm_lock_acquire_wait "$CONTROL_LOCK" || exit 1
  CONTROL_LOCK_HELD=1
  # The read runs under the control lock the watcher waits on, so it is
  # bounded by the watcher's own check bound.
  BASELINE_RC=0
  BASELINE=$(fm_run_timed "${FM_CHECK_TIMEOUT:-30}" "$SCRIPT_DIR/fm-pr-poll.sh" --baseline "$PROVIDER" "$URL" "$HOST" "$PROJECT_PATH" "$NUMBER" 2>/dev/null) || BASELINE_RC=$?
  if [ "$BASELINE_RC" != 0 ] && [ "$BASELINE_RC" != 3 ]; then
    if [ "$BASELINE_RC" = 124 ]; then
      echo "error: baseline read of the PR poll timed out" >&2
    else
      echo "error: baseline read of the PR poll failed" >&2
    fi
    exit 1
  fi
  BASELINE_TRAIN_UNKNOWN=0
  while IFS= read -r baseline_line; do
    case $baseline_line in
      ontrain) BASELINE_TRAIN=1 ;;
      train=unknown) BASELINE_TRAIN_UNKNOWN=1 ;;
      'degraded head='*|'degraded pipeline='*)
        BASELINE_DEGRADED=${baseline_line#degraded }
        BASELINE_DEGRADED=${BASELINE_DEGRADED%% *}
        ;;
    esac
  done <<EOF
$BASELINE
EOF
  if [ "$BASELINE_TRAIN_UNKNOWN" = 1 ]; then
    echo "error: merge-train baseline read was inconclusive" >&2
    exit 1
  fi
fi

META_LOCK=$(fm_meta_lock_path "$META") || exit 1
fm_lock_acquire_wait "$META_LOCK"
META_LOCK_HELD=1
[ -f "$META" ] && [ ! -L "$META" ] && [ "$(fm_pr_file_link_count "$META")" = 1 ] \
  || { echo "error: task metadata is unavailable" >&2; exit 1; }
# A scan gathers its candidates before it registers them, so the supervisor may
# have recorded another PR meanwhile; that choice is never overwritten. Only the
# exact pr= the scan chose to replace gives way, and only while its merge is
# unrecorded: the merge-notification lock bin/fm-merge-outcome-lib.sh records a
# merge under is held from that recheck through the pr= write, so a replacement
# never interleaves with the record of the PR it replaces.
if [ "${FM_PR_CHECK_SCAN:-}" = 1 ]; then
  RECORDED_PR=$(grep '^pr=' "$META" | tail -1 | cut -d= -f2- || true)
  if [ -n "${FM_PR_CHECK_SCAN_REPLACES:-}" ] && [ "$RECORDED_PR" = "$FM_PR_CHECK_SCAN_REPLACES" ]; then
    MERGE_NOTICE_LOCK="$STATE/$ID.pr-poll-merge-notified.lock"
    fm_lock_acquire_wait "$MERGE_NOTICE_LOCK"
    MERGE_NOTICE_LOCK_HELD=1
    pr_check_pr_retired "$ID" "$RECORDED_PR" && exit 0
    if [ "$RECORDED_PR" = "${FM_PR_CHECK_SCAN_REPLACES:-}" ]; then
      reported=$(pr_check_reported_url "$STATE/$ID.status") || exit 0
      [ "$reported" = "$URL" ] || exit 0
    fi
  fi
  [ -z "$RECORDED_PR" ] || [ "$RECORDED_PR" = "$URL" ] \
    || [ "$RECORDED_PR" = "${FM_PR_CHECK_SCAN_REPLACES:-}" ] || exit 0
fi
META_DEVICE=$(fm_pr_file_device "$META") || exit 1
STATE_DEVICE=$(fm_pr_file_device "$STATE") || exit 1
[ "$META_DEVICE" = "$STATE_DEVICE" ] || { echo "error: task metadata is unavailable" >&2; exit 1; }
META_TMP=$(mktemp "$STATE/.fm-pr-meta.XXXXXX") || exit 1
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in
    pr=*|pr_head=*) ;;
    *) printf '%s\n' "$line" >> "$META_TMP" || exit 1 ;;
  esac
done < "$META"
printf 'pr=%s\n' "$URL" >> "$META_TMP" || exit 1
[ -z "$PR_HEAD" ] || printf 'pr_head=%s\n' "$PR_HEAD" >> "$META_TMP" || exit 1
chmod 0600 "$META_TMP" || exit 1
fm_pr_private_file_valid "$META_TMP" 600 "$STATE_DEVICE" || exit 1
fm_pr_metadata_identity_parse "$META_TMP" || exit 1
[ "$FM_PR_META_PROVIDER" = "$PROVIDER" ] && [ "$FM_PR_META_URL" = "$URL" ] \
  && [ "$FM_PR_META_HOST" = "$HOST" ] && [ "$FM_PR_META_PATH" = "$PROJECT_PATH" ] \
  && [ "$FM_PR_META_NUMBER" = "$NUMBER" ] || exit 1
fm_pr_regular_destination_on_device_or_absent "$META" "$STATE_DEVICE" || exit 1

# Keep the current registration recoverable until all replacement files commit.
if [ "${FM_PR_CHECK_MERGE:-}" != 1 ] && { [ "$DEGRADED_WATCH_ENABLED" = 1 ] || { [ "${FM_PR_CHECK_SCAN:-}" = 1 ] && [ "${RECORDED_PR:-}" = "${FM_PR_CHECK_SCAN_REPLACES:-}" ] && [ -n "${RECORDED_PR:-}" ]; }; }; then
  BASELINE_BACKUP=$(mktemp -d "$STATE/.fm-pr-baseline.XXXXXX") || exit 1
  restore_baselines() {
    local artifact backup
    for artifact in "$META" "$STATE/$ID.pr-poll-degraded" "$STATE/$ID.pr-poll-train" \
      "$STATE/$ID.check.sh" "$STATE/$ID.pr-poll" "$STATE/$ID.pr-poll-registration"; do
      backup="$BASELINE_BACKUP/$(basename "$artifact")"
      if [ -e "$backup" ]; then
        rm -f -- "$artifact" || return 1
        mv -- "$backup" "$artifact" || return 1
      elif [ "$BASELINE_BACKUP_COMPLETE" = 1 ]; then
        rm -f -- "$artifact" || return 1
      fi
    done
  }
  baseline_failure() {
    exit 1
  }
  for artifact in "$META" "$STATE/$ID.pr-poll-degraded" "$STATE/$ID.pr-poll-train" \
    "$STATE/$ID.check.sh" "$STATE/$ID.pr-poll" "$STATE/$ID.pr-poll-registration"; do
    [ -e "$artifact" ] || [ -L "$artifact" ] || continue
    [ -f "$artifact" ] && [ ! -L "$artifact" ] \
      && [ "$(fm_pr_file_device "$artifact")" = "$STATE_DEVICE" ] \
      && [ "$(fm_pr_file_link_count "$artifact")" = 1 ] || { rm -rf -- "$BASELINE_BACKUP"; exit 1; }
  done
  for artifact in "$META" "$STATE/$ID.pr-poll-degraded" "$STATE/$ID.pr-poll-train"; do
    [ -e "$artifact" ] || [ -L "$artifact" ] || continue
    mv -- "$artifact" "$BASELINE_BACKUP/$(basename "$artifact")" || baseline_failure
  done
fi
mv -f -- "$META_TMP" "$META" || { [ -z "${BASELINE_BACKUP:-}" ] || baseline_failure; exit 1; }
META_TMP=
fm_pr_private_file_valid "$META" 600 "$STATE_DEVICE" || { [ -z "${BASELINE_BACKUP:-}" ] || baseline_failure; exit 1; }
fm_pr_metadata_identity_parse "$META" || { [ -z "${BASELINE_BACKUP:-}" ] || baseline_failure; exit 1; }
[ "$FM_PR_META_PROVIDER" = "$PROVIDER" ] && [ "$FM_PR_META_URL" = "$URL" ] \
  && [ "$FM_PR_META_HOST" = "$HOST" ] && [ "$FM_PR_META_PATH" = "$PROJECT_PATH" ] \
  && [ "$FM_PR_META_NUMBER" = "$NUMBER" ] || { [ -z "${BASELINE_BACKUP:-}" ] || baseline_failure; exit 1; }
if [ "$MERGE_NOTICE_LOCK_HELD" = 1 ]; then
  fm_lock_release "$MERGE_NOTICE_LOCK"
  MERGE_NOTICE_LOCK_HELD=0
fi

PR_POLL_PUBLISH_LOCK="$STATE/.pr-poll-publish-$ID.lock"
fm_lock_acquire_wait "$PR_POLL_PUBLISH_LOCK" || { [ -z "${BASELINE_BACKUP:-}" ] || baseline_failure; exit 1; }
PR_POLL_PUBLISH_LOCK_HELD=1
if [ -n "${BASELINE_BACKUP:-}" ]; then
  for artifact in "$STATE/$ID.check.sh" "$STATE/$ID.pr-poll" "$STATE/$ID.pr-poll-registration"; do
    [ -e "$artifact" ] || [ -L "$artifact" ] || continue
    mv -- "$artifact" "$BASELINE_BACKUP/$(basename "$artifact")" || baseline_failure
  done
  BASELINE_BACKUP_COMPLETE=1
  if [ -n "$BASELINE_DEGRADED" ]; then
    fm_pr_poll_degraded_mark_notified "$STATE" "$ID" \
      "$PROVIDER" "$HOST" "$PROJECT_PATH" "$NUMBER" "$BASELINE_DEGRADED" || baseline_failure
  else
    rm -f -- "$STATE/$ID.pr-poll-degraded" || baseline_failure
  fi
  if [ "${BASELINE_TRAIN:-0}" = 1 ]; then
    fm_pr_poll_degraded_mark_notified "$STATE" "$ID" \
      "$PROVIDER" "$HOST" "$PROJECT_PATH" "$NUMBER" train=on || baseline_failure
  else
    rm -f -- "$STATE/$ID.pr-poll-train" || baseline_failure
  fi
fi
if fm_pr_poll_publish_prepared; then
  fm_lock_release "$PR_POLL_PUBLISH_LOCK" || { [ -z "${BASELINE_BACKUP:-}" ] || baseline_failure; exit 1; }
  PR_POLL_PUBLISH_LOCK_HELD=0
else
  fm_lock_release "$PR_POLL_PUBLISH_LOCK" || { [ -z "${BASELINE_BACKUP:-}" ] || baseline_failure; exit 1; }
  PR_POLL_PUBLISH_LOCK_HELD=0
  echo "error: could not publish PR poll" >&2
  [ -z "${BASELINE_BACKUP:-}" ] || baseline_failure
  exit 1
fi
fm_lock_release "$META_LOCK" || { [ -z "${BASELINE_BACKUP:-}" ] || baseline_failure; exit 1; }
META_LOCK_HELD=0
if [ "$CONTROL_LOCK_HELD" = 1 ]; then
  fm_lock_release "$CONTROL_LOCK" || { [ -z "${BASELINE_BACKUP:-}" ] || baseline_failure; exit 1; }
  CONTROL_LOCK_HELD=0
fi
if [ -n "${BASELINE_BACKUP:-}" ]; then
  OBSOLETE_BASELINE_BACKUP=$BASELINE_BACKUP
  BASELINE_BACKUP=
  BASELINE_BACKUP_COMPLETE=0
  rm -rf -- "$OBSOLETE_BASELINE_BACKUP"
fi
# Opt-in fleet activity ledger (docs/fleet-ledger.md); off costs one file test.
# The merge-time re-record is not a new review-ready PR, so it writes nothing.
[ ! -e "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/fleet-ledger" ] || [ "${FM_PR_CHECK_MERGE:-}" = 1 ] \
  || FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE "$SCRIPT_DIR/fm-fleet-ledger.sh" pr_ready "$ID" "$URL" || true
# The contribution observer uses the same authenticated check mechanism and
# owns verdict freshness, required actors and external feedback separately from
# the exact merged-state poll. Registration is local and performs no forge read.
if command -v jq >/dev/null 2>&1; then
  "$SCRIPT_DIR/fm-contributions.sh" arm >/dev/null \
    || printf 'contributions: observation not armed; coverage is unconfirmed\n' >&2
else
  printf 'contributions: jq unavailable; coverage is unconfirmed\n' >&2
fi
# Opt-in config/ready-after-green: a no-mistakes PR is ready only once the
# child's own status holds the checks-green report naming this exact PR, so a
# PR registered while its checks are pending or failing publishes no ready
# line. The report is read with the same test bin/fm-crew-state.sh uses, so
# text around `PR <url> checks green` does not withhold the line.
# The child's later done line still reaches the parent through
# bin/fm-inactive-reconcile.sh, and registering again after the report
# publishes this line. Only the last done line counts, so a later done that
# does not report green withdraws an earlier one.
fm_pr_check_ready_line_waits_for_green() {
  local note
  [ -e "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/ready-after-green" ] || return 1
  case "$PROVIDER:$PR_MODE" in
    gerrit:*|*:direct-PR|*:local-only) return 1 ;;
  esac
  note=$(grep -E '^done( \[at=[^]]*\])?: ' "$STATE/$ID.status" 2>/dev/null | tail -1 | sed -E 's/^done( \[at=[^]]*\])?: //' || true)
  fm_dod_note_reports_ci_ready "$note" || return 0
  case " $note " in
    *"$URL"[^[:alnum:]]*) return 1 ;;
  esac
  return 0
}

# In a secondmate home the registration itself is a captain-facing fact:
# publish the child's PR-ready line with the canonical URL just recorded, so it
# reaches the parent whether or not the mate model appends anything
# (bin/fm-parent-channel-lib.sh). A main home has no channel and this is a
# silent no-op there. The poll is armed either way; a channel that cannot be
# written is reported as actionable, and bin/fm-inactive-reconcile.sh still
# delivers the child's own ready line on the next supervision poll.
READY_LINE="done [key=child-pr-$ID]: child $ID PR ready: $URL"
PR_MODE=$(grep '^mode=' "$META" | tail -1 | cut -d= -f2- || true)
PR_YOLO=$(grep '^yolo=' "$META" | tail -1 | cut -d= -f2- || true)
[ -z "$PR_MODE" ] || READY_LINE="$READY_LINE mode=$(fm_parent_channel_clean_note "$PR_MODE")"
[ -z "$PR_YOLO" ] || READY_LINE="$READY_LINE yolo=$(fm_parent_channel_clean_note "$PR_YOLO")"
READY_RC=0
# A registration that recorded an unbound readiness under the attended waiver
# publishes no ready line: the PR is recorded for the merge that instruction
# authorizes, but its readiness is not a green claim this home can make.
if [ "$ATTENDED_UNVERIFIED" = 1 ]; then
  :
elif ! fm_pr_check_ready_line_waits_for_green; then
  fm_parent_channel_report "$FM_HOME" "$STATE" "$READY_LINE" || READY_RC=$?
fi
case "$READY_RC" in
  0|1) ;;
  *) printf 'actionable: PR %s is registered but its ready line did not reach the parent channel (rc=%s)\n' "$URL" "$READY_RC" >&2 ;;
esac
printf 'armed: state/%s.check.sh\n' "$ID"
