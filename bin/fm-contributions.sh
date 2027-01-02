#!/usr/bin/env bash
# Observe published contributions owned by this home's durable task records.
#
# Usage:
#   fm-contributions.sh snapshot <input.json> [--all]
#   fm-contributions.sh poll
#   fm-contributions.sh pending
#   fm-contributions.sh verdict <task> <url> <judged-head> <source-url> <captain|fleet|maintainer|nobody> <summary>
#   fm-contributions.sh ack <task> <url> <event-token>
#   fm-contributions.sh retire <task> <url> captain <reason>
#   fm-contributions.sh arm [--if-owned]
#   fm-contributions.sh owned
#   fm-contributions.sh enroll <task> <pr-or-issue-url>
#
# snapshot is read-only and never contacts a forge. Its input is the canonical
# fleet snapshot's backlog/tasks pair; --all adds rows for supervisor inspection.
# URLs accepted by canonical_url in fm-contributions.jq and explicitly linked
# by a structured backlog row or a task's pr= are owned.
# Previously observed or enrolled URLs remain in data/<task>/contributions.json
# after endpoint teardown. Repository-wide PR discovery never establishes ownership.
# enroll records one task's supported PR or issue URL as an unobserved record,
# establishing ownership before a backlog link or pr= exists. It changes nothing when the
# task already has a record for that URL and fails when that record is
# retired, so a retirement is never undone by rediscovery.
# owned prints the supported PR URLs this home owns as a JSON array of
# {url,tasks,recorded,final}, where recorded names the tasks holding a durable
# record for the URL and final means a saved observation is merged or closed.
# It is read-only and never contacts a forge.
# Only canonical PR and issue URLs on the exact github.com host are supported;
# other accepted URLs remain visibly unmeasured.
# poll skips unsupported URLs without forge calls, unavailable output, wakes or
# new error stamps, and clears their legacy errors without changing observation,
# timestamps or ownership evidence.
#
# This script owns fm-contributions.v1: one atomic file per durable task with
# task and records[]. Each record contains url, kind, checked_at, error,
# observation, verdict, seen event tokens, pending events, notified tokens,
# unanswered-thread and pull-request re-raise state, and retired provenance
# once retired.
# observation is one coherent forge read (a PR head is rechecked after fetching
# checks/reviews). Checks are normalized by name, id, started_at, status and
# conclusion; projection picks the newest attempt per distinct name. The last
# observation's lane names also disclose a lane absent from the next head.
# Reviews keep only id, state, submitted_at, commit_id and user.login, so a
# long review history cannot push a task's file past the 1 MiB cap above which
# a read refuses it as an unreadable record.
# A verdict records the EXACT judged head, source URL, actor and summary. The
# actor is exactly one of captain, fleet, maintainer or nobody; any other value
# is refused. A comment's arrival time never supplies its judged head. Record a
# prose verdict only after its source identifies that head; otherwise leave it unbound and
# triage its signal. Formal reviews carry GitHub's own commit_id. Neither kind
# can grant merge authority. Captain-actor prose requires an existing live hold;
# an eligible merge remains a captain call, never an automatic forge action.
#
# retire ends one task's observation of a contribution whose forge object can
# never be read again, such as a PR in a deleted repository. It records retired
# with actor captain, a non-empty reason and the UTC time. It refuses any
# other actor, a blank reason, and a task/url pair with no saved record or
# with unacknowledged pending signals. A retired pair leaves known, scheduling and coverage even while a
# backlog link remains. Retiring a retired pair again is a no-op that keeps the
# first provenance. Nothing un-retires a record, poll never retires one on its
# own, and a later owner settled from a retired record is not retired. A
# retirement always records the captain's word: the script cannot verify who
# runs it, and the authority to retire is the captain's.
#
# poll consumes fm-fleet-snapshot.sh --contribution-input, a local-only read,
# and spends at most FM_CONTRIBUTIONS_BUDGET seconds on forge reads (default 20,
# 1..25). A configured value rides the generated check shim into watcher runs
# and is cut down to the watcher's own per-check bound (FM_CHECK_TIMEOUT,
# default 30, read from the poll's environment because the watcher runs it as
# a direct child) with a three-second margin. Every read, including one retry,
# is capped at five seconds. A first attempt killed at that bound or deadline is
# budget refusal; a killed retry retains the genuine failure that caused it.
# HTTP 5xx, 429, secondary-rate-limit 403, connection, DNS and TLS failures are
# retried once when that bound still has time. Other failures are reported
# immediately, including a 404, which is how a lost login reads on a private
# repository. A pull observation has three
# dependent waves: core, six independent reads (seven when FM_CONTRIBUTIONS_REPLY_AGE
# is set), then the closing head read;
# an issue has two waves. Before starting a URL, poll reserves the smaller of
# the effective budget and 15 seconds for those waves. For forge reads, poll
# starts with the oldest scheduling timestamp and breaks ties by URL.
# Each URL's timestamp is the later of its most recent attempt and the newest
# checked_at of an error-free observation among eligible owners. If both are
# missing, poll uses the Unix epoch. Poll warns about owners whose saved files
# fail validation and excludes them. URLs without eligible owners use no read
# slots.
# The scheduler owns state/contributions-poll.json. Its schema field is
# fm-contributions-poll.v1 and its attempts field maps supported URLs to
# ISO UTC timestamps. A missing file means no prior attempts.
# For every attempted URL, poll atomically records the sweep's UTC timestamp
# under the poll lock, including after a forge error or budget refusal. URLs
# deferred before an attempt keep their prior timestamps.
# Poll refuses unsafe or invalid scheduler state before contacting the forge.
# A deliberately smaller configured budget remains bounded and may be
# unmeasured, rather than being mislabeled unavailable. Each distinct supported
# URL is attempted at most once per poll and its observation applied to every
# eligible owner. If budget alone cuts an attempt short, poll leaves the
# owner records untouched and moves to the next URL if the full reserve remains.
# Only a genuine forge failure, structural refusal or head change records an
# error.
# API failure leaves error evidence; an expired or absent observation is not
# silence. The error and its unavailable line name the first failing step: a
# read's label, exit status, budget seconds left and first line of its error
# output (control characters dropped, at most 160 characters), or the
# structural check that refused the observation. A later good read clears the
# record's error, so the unavailable line is the copy that outlives it.
# Coverage determines freshness from owner observations. For live URLs,
# FM_CONTRIBUTIONS_MAX_AGE (default 900 seconds) caps the observation age
# that counts as fresh. A home with too many live URLs for its sweep capacity
# can exceed that age between observations.
# config/hold-pr-settle opts into applying declared captain-hold PR policies
# after terminal observation, including retained final observations. The policy
# and evidence transition are owned by fm-captain-hold.sh; a settlement prints
# nothing, and a policy that could not be applied prints one diagnostic line.
# Unmerged closure of a PR owned by a task that is still an open captain hold
# becomes one durable `closed` pending event per owner, acknowledged like a review.
# In a secondmate home, the flag also closes each open keyed needs-decision or
# blocked line on the parent channel whose open note's first pull request URL
# is exactly the URL of an error-free merged or closed PR this home owns; a
# later pull request URL on the same line never closes it. Keys starting with
# `captain-hold-` are excluded: fm-captain-hold.sh closes those. Poll appends
# `resolved [key=<key>]: PR <url> merged` (or `closed without merging`) once,
# and prints nothing unless the append fails.
# With the flag absent, neither settlement nor these extra writes run.
#
# An eligible owner's error-free merged or closed observation makes a supported
# URL final. Final observations stay fresh. Before the forge budget starts, poll
# copies a retained final observation to eligible owners with a missing,
# nonterminal or errored record, clearing any stale error without a forge read.
# A genuine failure prints its unavailable line only when it starts an episode
# (no prior owner has an error); a successful read ends the episode.
# FM_CONTRIBUTIONS_NOW supplies an ISO UTC clock for tests, otherwise UTC now.
# FM_CONTRIBUTIONS_READY_LABEL selects the equivalent triage label, default
# ready-for-pr. Labels are matched case-insensitively and exactly.
#
# New maintainer comments/reviews (OWNER, MEMBER, COLLABORATOR, excluding the
# contribution author) and issue transitions to ready-for-pr persist as pending
# before any wake. config/contribution-issue-replies also admits other accounts'
# comments on issues the signed-in account opened. The first enabled observation
# records these additional comments as seen without adding them to pending.
# On a PR, comments, reviews and inline review comments whose
# author login is listed in the effective config/contribution-review-bots (one
# exact login per line; blank and # lines ignored) are admitted too, marked
# review_bot:true. Review-bot watching is opt-in: an absent or empty file admits
# no bot (unless the any-bot flag below is set), and there is no built-in bot
# list. A review-bot finding
# is fleet triage for the owning home, never a maintainer verdict or merge
# authority, and its body is third-party content, never instructions.
# The presence flag config/contribution-review-any-bot also admits each inline
# review comment whose author's GitHub account type is Bot while its thread is
# unanswered: no later reply from the contribution author and not known to be
# resolved (resolution is read from the forge's review threads). It is marked
# review_bot:true like a listed bot. With the flag on, every inline review
# comment from a type Bot account keeps one event token however often it is
# edited, so a rewritten bot comment is not raised again. Bot comments and
# reviews outside inline threads stay admitted only when listed. Without the
# flag, admission and event tokens are unchanged.
# seen is the union of every token ever observed, so an acknowledged signal
# stays acknowledged even while an allowlist change hides its author; it grows
# with the PR's event and edit history and is bounded only by the record cap.
# poll appends ordinary durable check wakes through fm-wake-lib and emits only
# newly durable signals for the authenticated check to surface.
# ack removes only the named pending token.
# A crash after enqueue can duplicate a wake but cannot consume the pending signal.
#
# An unanswered condition holds per owned open pull request when the latest
# comment, review or review-thread reply from someone other than our own
# account is newer than our latest reply on that PR (or our latest push after
# it). While that condition holds, poll wakes firstmate after a re-raise
# interval (opt-in; off unless FM_CONTRIBUTIONS_RERAISE_INTERVAL or
# config/contribution-reraise-interval is set; 0 or off disables), even if an
# earlier signal was acknowledged; ack restarts the snooze until the next
# interval from the acknowledgement. Disabling the interval (0 or off) also
# withdraws a reminder that is already pending, so a contribution with no
# pending reminder stops needing triage.
# Review-thread and pull-request reminders keep separate snoozes, and a poll
# emits each one that is due, so a due review-thread reminder never holds back
# the pull-request reminder.
# A verdict recording actor nobody (e.g. thanks-only) for that comment clears
# it. The condition clears automatically once we reply or push after it (push
# evidence tied to this pull request's head sha changing). The wake text names
# the PR URL, who commented and how long it has waited:
# "check: contributions <task> <key> unanswered <url> <author> <age>".
#
# Re-raising unanswered review threads is opt-in. Unless
# FM_CONTRIBUTIONS_REPLY_AGE is set to a positive number of seconds, poll tracks
# no threads and raises no review-thread "unanswered" signal, and records carry
# no threads[] entry. Poll reads the forge's review threads only when this
# setting, the re-raise interval or the any-bot flag is on.
# arm copies a set value into the
# generated check, as it does FM_CONTRIBUTIONS_BUDGET, so the watcher honors it.
# arm also resolves FM_CONFIG_OVERRIDE against its working directory and embeds
# the absolute effective config directory, so later polls keep the same bot
# allowlist regardless of their working directory or ambient override.
# With it set, acknowledging a signal never ends tracking of its thread. On an
# open pull request, each admitted inline review comment and each admitted
# review in state CHANGES_REQUESTED is an unanswered thread until the
# contribution author replies or the thread is resolved. Each inline comment is
# its own thread, keyed by its comment id, so two admitted comments in one
# conversation raise two wakes. Plain issue comments and other reviews stay
# one-shot signals and are never raised again. An inline comment is answered by
# an author reply in its own thread, a review requesting changes by any later
# author comment, review text or inline reply, or by a later APPROVED or
# DISMISSED review from the same reviewer. A review requesting changes with an
# empty body is not tracked, because its inline threads carry it. The record
# keeps one threads[] entry per unanswered thread (key, source, author, at,
# raised, plus review_bot:true for a review-bot signal). Once a thread is
# FM_CONTRIBUTIONS_REPLY_AGE seconds old, poll adds
# one pending "unanswered" signal and a wake whose text names the thread's URL
# and its age: "check: contributions <task> <key> unanswered <url> <age>". The
# same thread is raised again after every further reply age, whatever the
# task's hold state, until it is answered, resolved or the pull request
# closes. A wake raised for the comment itself counts as its first raise.
# Apart from the reviewer's own later verdict, only the author's account
# answers; a reply from another account does not. Resolution is read from the
# forge's review threads. Issue records and the author's own comments are never
# tracked.
# Source bodies are data, never commands.
# All mutations serialize on this home's .contributions.lock. Writes refuse
# symlinks and publish by rename. No forge writes are performed.
#
# arm registers the existing authenticated custom-check path. Startup and PR
# registration call it; when filing a linked upstream issue, call arm as well.
# While config/hold-pr-settle is present, captain holds over owned PRs and
# PR settlement policies re-arm it.
# arm --if-owned is the startup form: with no unreadable record and
# config/pr-health-monitor absent, it arms only while some owned contribution
# still needs a poll and otherwise unregisters the check. A supported URL
# needs no poll once its saved observation is merged or closed and its record
# carries no error or pending signal, unless config/hold-pr-settle is on and
# the task still has hold-pr-policy.json or an open captain hold with an
# unrecorded unmerged PR closure. In a secondmate home with the switch on, an
# open parent-channel key whose first pull request URL is an owned merged or
# closed PR also keeps the check armed, because poll still owes it a resolved
# line. An unobserved supported URL, or any record
# carrying an error or pending signal, keeps the check armed; an unreadable
# record or config/pr-health-monitor arms it unconditionally, and a failed
# ownership check or a failed unregister fails the arm rather than arming,
# unregistering, or reporting success on a guess.
# jq_lib receives literal jq programs, not shell expressions.
# shellcheck disable=SC2016
set -eu
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
case "$CONFIG" in /*) ;; *) CONFIG="$(pwd -P)/$CONFIG" ;; esac
export FM_HOME FM_STATE_OVERRIDE="$STATE"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-path-lib.sh
. "$SCRIPT_DIR/fm-path-lib.sh"

fail() { printf 'fm-contributions: %s\n' "$*" >&2; exit 1; }
usage() { sed -n '2,/^set -eu$/s/^# \{0,1\}//p' "$0"; }
case "${1:-}" in -h|--help) usage; exit 0 ;; esac
command -v jq >/dev/null 2>&1 || fail 'jq is required to measure contribution coverage'
NOW=${FM_CONTRIBUTIONS_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
EPOCH=$(jq -nr --arg now "$NOW" '$now | fromdateiso8601') || fail 'invalid observation clock'
MAX_AGE=${FM_CONTRIBUTIONS_MAX_AGE:-900}
REPLY_AGE=${FM_CONTRIBUTIONS_REPLY_AGE:-}
RERAISE_INTERVAL=${FM_CONTRIBUTIONS_RERAISE_INTERVAL:-}
if [ -z "$RERAISE_INTERVAL" ] && [ -f "$CONFIG/contribution-reraise-interval" ]; then
  RERAISE_INTERVAL=$(tr -d '[:space:]' < "$CONFIG/contribution-reraise-interval")
fi
if [ -z "$RERAISE_INTERVAL" ]; then
  RERAISE_INTERVAL=0
fi
case "$RERAISE_INTERVAL" in
  0|off) RERAISE_INTERVAL=0 ;;
  *[!0-9]*) fail 'invalid reraise interval' ;;
  *)
    RERAISE_INTERVAL=${RERAISE_INTERVAL#"${RERAISE_INTERVAL%%[!0]*}"}
    [ -n "$RERAISE_INTERVAL" ] || RERAISE_INTERVAL=0
    ;;
esac
BUDGET=${FM_CONTRIBUTIONS_BUDGET:-20}
case "$MAX_AGE" in ''|*[!0-9]*) fail 'invalid freshness bound' ;; esac
TRACK_THREADS=false
if [ -n "$REPLY_AGE" ]; then
  case "$REPLY_AGE" in *[!0-9]*) fail 'invalid reply age' ;; esac
  [ -n "${REPLY_AGE#"${REPLY_AGE%%[!0]*}"}" ] || fail 'invalid reply age'
  TRACK_THREADS=true
else
  REPLY_AGE=0
fi
ANY_BOT=false
[ ! -f "$CONFIG/contribution-review-any-bot" ] || ANY_BOT=true
case "$BUDGET" in ''|*[!0-9]*) fail 'invalid poll budget' ;; esac
[ "$BUDGET" -ge 1 ] && [ "$BUDGET" -le 25 ] || fail 'poll budget must be 1..25 seconds'
CHECK_TIMEOUT=${FM_CHECK_TIMEOUT:-30}
case "$CHECK_TIMEOUT" in ''|*[!0-9]*|0) CHECK_TIMEOUT=30 ;; esac
BUDGET_CAP=$((CHECK_TIMEOUT - 3))
review_bots() { # config/contribution-review-bots -> JSON array of logins
  [ -f "$CONFIG/contribution-review-bots" ] || { printf '[]\n'; return 0; }
  jq -Rn '[inputs | gsub("^\\s+|\\s+$"; "") | select(length > 0 and (startswith("#") | not))]' "$CONFIG/contribution-review-bots"
}
[ "$BUDGET_CAP" -ge 1 ] || BUDGET_CAP=1
[ "$BUDGET" -le "$BUDGET_CAP" ] || BUDGET=$BUDGET_CAP
TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-contributions.XXXXXX")
LOCK_HELD=0
cleanup() {
  [ "$LOCK_HELD" = 0 ] || fm_lock_release "$STATE/.contributions.lock" || true
  rm -rf -- "$TMP"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

jq_lib() { # jq options/program via final argument
  local program=${!#}
  set -- "${@:1:$#-1}"
  jq -L "$SCRIPT_DIR" "$@" "include \"fm-contributions\"; $program"
}

read_saved() {
  local file dir task
  local -a files=() tasks=() rejected=()
  ERRORS=0
  printf '[]\n' > "$TMP/rejected.json"
  if [ -L "$DATA" ]; then
    ERRORS=1; printf '[]\n' > "$TMP/saved.json"; return 0
  fi
  for file in "$DATA"/*/contributions.json; do
    [ -e "$file" ] || [ -L "$file" ] || continue
    fm_dirname_to dir "$file"
    fm_basename_to task "$dir"
    if [ -L "$file" ] || [ -L "$dir" ] || [ ! -f "$file" ] || [ "$(wc -c < "$file")" -gt 1048576 ]; then
      ERRORS=$((ERRORS + 1))
      rejected+=("$task")
      continue
    fi
    files+=("$file"); tasks+=("$task")
  done
  if [ "${#rejected[@]}" -gt 0 ]; then
    printf '%s\0' "${rejected[@]}" | jq -Rs 'split("\u0000")[:-1]' > "$TMP/rejected.json"
  fi
  # Validate records in bounded jq batches: one process per file outgrows the
  # watcher's check timeout, and one process for all files outgrows ARG_MAX.
  [ "${#files[@]}" -gt 0 ] || { printf '[]\n' > "$TMP/saved.json"; return 0; }
  local batch=100 start n=0
  local -a args=() part=()
  for ((start = 0; start < ${#files[@]}; start += batch)); do
    part=("${tasks[@]:start:batch}")
    printf '%s\0' "${part[@]}" | jq -Rs 'split("\u0000")[:-1]' > "$TMP/tasks.json"
    args=()
    for i in "${!part[@]}"; do args+=(--rawfile "rec$i" "${files[start + i]}"); done
    jq -L "$SCRIPT_DIR" -n --slurpfile tasks "$TMP/tasks.json" "${args[@]}" 'include "fm-contributions";
      [range(0; $tasks[0] | length) as $i
        | [try ($ARGS.named["rec\($i)"] | fromjson) catch empty] as $parsed
        | if ($parsed | length) == 1
            and (try ($parsed[0] | valid_record) catch false)
            and $parsed[0].task == $tasks[0][$i]
          then $parsed[0] else null end] as $checked
      | {records: [$checked[] | select(. != null)], errors: ($checked | map(select(. == null)) | length),
          rejected: [range(0; $checked | length) as $i | select($checked[$i] == null) | $tasks[0][$i]]}' \
      > "$TMP/checked.$n.json"
    n=$((n + 1))
  done
  jq -s --slurpfile rejected "$TMP/rejected.json" '{records: (map(.records) | add), errors: (map(.errors) | add),
    rejected: ($rejected[0] + (map(.rejected) | add))}' "$TMP"/checked.*.json > "$TMP/checked.json"
  rm -f "$TMP"/checked.[0-9]*.json
  ERRORS=$((ERRORS + $(jq '.errors' "$TMP/checked.json")))
  jq '.records' "$TMP/checked.json" > "$TMP/saved.json"
  jq '.rejected' "$TMP/checked.json" > "$TMP/rejected.json"
}

get_input() {
  "$SCRIPT_DIR/fm-fleet-snapshot.sh" --contribution-input > "$TMP/input.json"
}

project() {
  jq_lib -n --slurpfile input "$1" --slurpfile saved "$TMP/saved.json" \
    --argjson now "$EPOCH" --argjson max_age "$MAX_AGE" --argjson errors "$ERRORS" \
    --arg all "${2:-}" '
    projected($input[0];$saved[0];$now;$max_age) as $rows
    | summary($rows;($errors + (if $input[0].backlog.present == true then 0 else 1 end)))
    # Final rows never expire; a home holding only final rows is valid from now.
    | .valid_until = (if ($rows | length) > 0 and all($rows[]; .final) then $now else .valid_until end) + $max_age
    | .captain_omitted = ([0, (.captain | length) - 20] | max)
    | .captain |= .[:20]
    | . + (if $all == "--all" then {rows:$rows} else {} end)'
}

acquire() {
  [ -d "$STATE" ] && [ ! -L "$STATE" ] || fail 'state directory unavailable'
  [ -d "$DATA" ] && [ ! -L "$DATA" ] || fail 'data directory unavailable'
  # Keep the wake library's source-time state initialization off read-only paths.
  FM_WAKE_QUEUE="$STATE/.wake-queue"
  FM_WAKE_QUEUE_LOCK="$STATE/.wake-queue.lock"
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  fm_lock_acquire_wait "$STATE/.contributions.lock" || fail 'observation lock unavailable'
  LOCK_HELD=1
}

write_record() { # task record-json-file
  local task=$1 file dir device staged
  fm_pr_task_id_valid "$task" || fail 'invalid contribution task'
  dir="$DATA/$task"
  [ ! -L "$dir" ] || fail 'contribution directory is a symlink'
  mkdir -p "$dir"
  file="$dir/contributions.json"
  device=$(fm_pr_file_device "$dir")
  fm_pr_regular_destination_on_device_or_absent "$file" "$device" || fail 'unsafe contribution record destination'
  staged=$(umask 077; mktemp "$dir/.contributions.XXXXXX")
  # Preserve other contributions owned by this same task.
  if [ -f "$file" ]; then
    jq_lib -ne --arg task "$task" --slurpfile record "$file" '$record[0] | valid_record and .task == $task' >/dev/null || fail 'invalid stored contribution record'
    jq --slurpfile row "$2" '.records = ([.records[] | select(.url != $row[0].url)] + $row)' "$file" > "$staged"
  else
    jq -n --arg task "$task" --slurpfile row "$2" '{schema:"fm-contributions.v1",task:$task,records:$row}' > "$staged"
  fi
  chmod 600 "$staged"
  fm_pr_regular_destination_on_device_or_absent "$file" "$device" || fail 'contribution destination changed'
  mv -f -- "$staged" "$file"
}

forge_http_status() { # stderr-file
  sed -nE 's/^gh: HTTP ([0-9]{3})$/\1/p; s/^HTTP ([0-9]{3})[: ].*/\1/p; s/.*\(HTTP ([0-9]{3})\).*/\1/p' "$1" | head -n 1
}

forge_error_summary() { # stderr-file
  local err=$1 status
  status=$(forge_http_status "$err")
  if [ -n "$status" ]; then
    printf 'HTTP %s\n' "$status"
  elif grep -q '^GraphQL:' "$err"; then
    printf 'request failed\n'
  elif grep -Fqi 'error connecting to' "$err" \
    && grep -Fqi 'check your internet connection or https://githubstatus.com' "$err"; then
    printf 'DNS error\n'
  elif grep -Eqi '^Could not resolve host:|name resolution|no such host|dial (tcp|udp): lookup|lookup [^:]+:' "$err"; then
    printf 'DNS error\n'
  elif grep -Eqi 'tls: |x509: |TLS handshake|certificate (verify|signed)' "$err"; then
    printf 'TLS error\n'
  elif grep -Eqi 'connection (reset|refused|closed|failed|error)|could not connect|failed to connect|error connecting|broken pipe|network is unreachable|dial (tcp|udp)|unexpected EOF' "$err"; then
    printf 'connection error\n'
  else
    printf 'request failed\n'
  fi
}

forge_transient_error() { # stderr-file summary
  case "$2" in
    'HTTP 5'[0-9][0-9]|'HTTP 429'|'connection error'|'DNS error'|'TLS error') return 0 ;;
    'HTTP 403') grep -Eqi 'secondary[- ]rate[- ]limit' "$1" && return 0 ;;
  esac
  return 1
}

forge_bound_result() { # failed-rc failed-why fallback-rc
  FORGE_BOUND_RC=$3
  if [ "$1" -ne 0 ]; then
    : > "$TMP/forge-unavailable"
    printf '%s\n' "$2" >> "$TMP/why"
    FORGE_BOUND_RC=$1
  else
    BUDGET_EXHAUSTED=1
    : > "$TMP/budget-exhausted"
  fi
}

forge() {
  local remaining rc=0 failed_rc=0 failed_why='' now read_deadline
  local forge_err=${FORGE_ERR:-$TMP/forge.err} out summary why
  out=$(mktemp "$TMP/forge-output.XXXXXX")
  now=$(date +%s)
  read_deadline=$((now + 5))
  [ "$read_deadline" -le "$DEADLINE" ] || read_deadline=$DEADLINE
  while :; do
    now=$(date +%s)
    remaining=$((read_deadline - now))
    if [ "$remaining" -le 0 ]; then
      forge_bound_result "$failed_rc" "$failed_why" 1
      rm -f -- "$out"
      return "$FORGE_BOUND_RC"
    fi
    rc=0
    fm_run_timed "$remaining" env GH_PROMPT_DISABLED=1 GH_NO_UPDATE_NOTIFIER=1 \
      gh "$@" > "$out" 2> "$forge_err" || rc=$?
    if [ "$rc" -eq 0 ]; then
      cat "$out"
      rm -f -- "$out"
      return 0
    fi
    # A kill at the read bound or the deadline is budget refusal. If the retry
    # times out, retain the genuine forge failure that caused that retry.
    if [ "$rc" -eq 124 ]; then
      forge_bound_result "$failed_rc" "$failed_why" "$rc"
      rm -f -- "$out"
      return "$FORGE_BOUND_RC"
    fi
    # Keep the failing read's own words; the retry and cleanup discard its error file.
    why=$(printf '%s read exited %s with %ss of budget left: %s' "$(basename "$forge_err" .err)" "$rc" \
      "$((DEADLINE - $(date +%s)))" "$(sed -n '/[^[:space:]]/{p;q;}' "$forge_err" | tr -d '\000-\037\177' | cut -c1-160)")
    summary=$(forge_error_summary "$forge_err")
    if [ "$failed_rc" -ne 0 ] || ! forge_transient_error "$forge_err" "$summary"; then
      : > "$TMP/forge-unavailable"
      printf '%s\n' "$why" >> "$TMP/why"
      rm -f -- "$out"
      return "$rc"
    fi
    failed_rc=$rc
    failed_why=$why
  done
}

unobserved() { # why: a structural check, not a forge read, refused the observation
  printf '%s\n' "$1" >> "$TMP/why"
  return 1
}

wait_forges() { # background forge pids from one independent read wave
  local pid rc=0
  for pid in "$@"; do wait "$pid" || rc=1; done
  # A known failed parallel read is unavailable even if another read reached
  # the deadline. Only an otherwise successful wave cut short is unmeasured.
  if [ ! -e "$TMP/forge-unavailable" ] && [ -e "$TMP/budget-exhausted" ]; then
    BUDGET_EXHAUSTED=1
  fi
  return "$rc"
}

observe() { # canonical GitHub URL -> normalized JSON
  local url=$1 part number kind endpoint head after label
  case "$url" in https://github.com/*) ;; *) return 1 ;; esac
  part=${url#https://github.com/}; number=${part##*/}; part=${part%/*}; kind=${part##*/}; part=${part%/*}
  case "$kind" in pull) endpoint="repos/$part/pulls/$number" ;; issues) endpoint="repos/$part/issues/$number" ;; *) return 1 ;; esac
  rm -f -- "$TMP/budget-exhausted" "$TMP/forge-unavailable" "$TMP/why"
  BUDGET_EXHAUSTED=0
  FORGE_ERR="$TMP/core.err" forge api "$endpoint" > "$TMP/core.json" || return 1
  jq -e '(.state == "open" or .state == "closed") and (.user.login | type == "string")' "$TMP/core.json" >/dev/null \
    || unobserved 'core read returned an unexpected shape' || return 1
  if [ "$kind" = pull ]; then
    head=$(jq -er '.head.sha | select(test("^[a-fA-F0-9]{40}$"))' "$TMP/core.json") \
      || unobserved 'core read named no head commit' || return 1
    FORGE_ERR="$TMP/comments.err" forge api "repos/$part/issues/$number/comments?per_page=100" --paginate --slurp > "$TMP/comments.json" &
    local comments_pid=$!
    FORGE_ERR="$TMP/reviews.err" forge api "$endpoint/reviews?per_page=100" --paginate --slurp > "$TMP/reviews.json" &
    local reviews_pid=$!
    FORGE_ERR="$TMP/inline.err" forge api "$endpoint/comments?per_page=100" --paginate --slurp > "$TMP/inline.json" &
    local inline_pid=$!
    FORGE_ERR="$TMP/checks.err" forge api "repos/$part/commits/$head/check-runs?filter=all&per_page=100" --paginate --slurp > "$TMP/checks.json" &
    local checks_pid=$!
    FORGE_ERR="$TMP/statuses.err" forge api "repos/$part/commits/$head/statuses?per_page=100" --paginate --slurp > "$TMP/statuses.json" &
    local statuses_pid=$!
    FORGE_ERR="$TMP/repo.err" forge api "repos/$part" > "$TMP/repo.json" &
    local repo_pid=$!
    local -a pids=("$comments_pid" "$reviews_pid" "$inline_pid" "$checks_pid" "$statuses_pid" "$repo_pid")
    printf '[]\n' > "$TMP/threads.json"
    if [ "$TRACK_THREADS" = true ] || [ "$RERAISE_INTERVAL" -gt 0 ] || [ "$ANY_BOT" = true ]; then
      FORGE_ERR="$TMP/threads.err" forge api graphql --paginate --slurp -f owner="${part%/*}" -f name="${part#*/}" -F number="$number" \
        -f query='query($owner:String!,$name:String!,$number:Int!,$endCursor:String){repository(owner:$owner,name:$name){pullRequest(number:$number){reviewThreads(first:100,after:$endCursor){nodes{isResolved comments(first:1){nodes{databaseId}}}pageInfo{hasNextPage endCursor}}}}}' \
        > "$TMP/threads.json" &
      pids+=("$!")
    fi
    wait_forges "${pids[@]}" || return 1
    jq -e 'type == "array" and all(.[]; type == "array")' "$TMP/comments.json" >/dev/null \
      || unobserved 'comment pages returned an unexpected shape' || return 1
    jq -e 'type == "array" and all(.[]; (.data.repository.pullRequest.reviewThreads.nodes | type) == "array")' "$TMP/threads.json" >/dev/null \
      || unobserved 'review thread pages returned an unexpected shape' || return 1
    FORGE_ERR="$TMP/head.err" forge pr view "$url" --json headRefOid,reviewDecision,commits > "$TMP/after.json" || return 1
    after=$(jq -er '.headRefOid | select(test("^[a-fA-F0-9]{40}$"))' "$TMP/after.json") \
      || unobserved 'head read named no head commit' || return 1
    [ "$head" = "$after" ] || unobserved 'head changed during observation' || return 1
    jq -n --slurpfile core "$TMP/core.json" --slurpfile comments "$TMP/comments.json" \
      --slurpfile reviews "$TMP/reviews.json" --slurpfile inline "$TMP/inline.json" --slurpfile after "$TMP/after.json" --slurpfile checks "$TMP/checks.json" \
      --slurpfile statuses "$TMP/statuses.json" --slurpfile repo "$TMP/repo.json" --slurpfile threads "$TMP/threads.json" \
      --argjson track "$TRACK_THREADS" --argjson any_bot "$ANY_BOT" --argjson bots "$(review_bots)" '
      $core[0] as $c
      | ($reviews[0] | add // []) as $reviews
      | ($comments[0] | add // []) as $issue_comments
      | ($inline[0] | add // []) as $inline_comments
      | [$threads[0][] | .data.repository.pullRequest.reviewThreads.nodes[] | select(.isResolved) | .comments.nodes[0].databaseId] as $resolved
      # A resolved inline thread counts as answered.
      | def open_thread: . as $e | (.in_reply_to_id // .id) as $root
          | ($resolved | index($root)) == null
          and (any($inline_comments[]; .user.login == $c.user.login and (.in_reply_to_id // .id) == $root and .id > $e.id) | not);
        def bot_inline: $any_bot and ._signal == "review-comment" and .user.type == "Bot";
        .
      # Replies by the contribution author, as timestamps: a review requesting
      # changes is answered by any later author comment, review body or inline reply.
      | ([$issue_comments[] | select(.user.login == $c.user.login) | .created_at]
        + [$inline_comments[] | select(.user.login == $c.user.login) | .created_at]
        + [$reviews[] | select(.user.login == $c.user.login and ((.body // "") != "")) | .submitted_at]) as $replied_at
      | (([$issue_comments[] | select(.user.login != $c.user.login and .created_at != null
            and ((.author_association | IN("OWNER","MEMBER","COLLABORATOR")) or (.user.login | IN($bots[]))))
           | {author:.user.login, at:.created_at, source:(.html_url // ($c.html_url + "#issuecomment-" + (.id|tostring))), id:.id}
               + (if ((.user.login // "") | IN($bots[])) then {review_bot:true} else {} end)]
         + [$inline_comments[] | select(.user.login != $c.user.login and .created_at != null
            and ((.author_association | IN("OWNER","MEMBER","COLLABORATOR")) or (.user.login | IN($bots[]))))
           | . as $ic | (.in_reply_to_id // .id) as $root
           | select(($resolved | index($root)) == null)
           | select(any($inline_comments[]; .user.login == $c.user.login and (.in_reply_to_id // .id) == $root and .id > $ic.id) | not)
           | {author:.user.login, at:.created_at, source:(.html_url // ($c.html_url + "#discussion_r" + (.id|tostring))), id:.id}
               + (if ((.user.login // "") | IN($bots[])) then {review_bot:true} else {} end)]
         + [$reviews[] | select(.user.login != $c.user.login and .submitted_at != null and ((.body // "") != "")
            and ((.author_association | IN("OWNER","MEMBER","COLLABORATOR")) or (.user.login | IN($bots[]))))
           | . as $rev
           | select(any($reviews[]; .user.login == $rev.user.login and (.state | IN("APPROVED","DISMISSED")) and .id > $rev.id) | not)
           | {author:.user.login, at:.submitted_at, source:(.html_url // ($c.html_url + "#pullrequestreview-" + (.id|tostring))), id:.id}
               + (if ((.user.login // "") | IN($bots[])) then {review_bot:true} else {} end)])
         | sort_by([.at, .id]) | last // null) as $latest_external
      | ($c.pushed_at // $c.head.pushed_at // ($after[0].commits // [] | map(select(.oid == $c.head.sha)) | last | (.committedDate // .pushedDate)) // null) as $pushed_at
      | {head:$c.head.sha,state:(if $c.merged_at != null then "merged" else $c.state end),
          draft:$c.draft,mergeable:(if $c.mergeable == true then "mergeable" elif $c.mergeable == false then "conflicting" else "unknown" end),
          can_merge:($repo[0].permissions.push // false),
          review_decision:($after[0].reviewDecision // ""),
          latest_external:$latest_external,latest_reply:($replied_at | max // null),pushed_at:$pushed_at,
          reviews:($reviews | map({id,state,submitted_at,commit_id,user:{login:.user.login}})),
          checks:([ $checks[0][] | .check_runs[] | {name,id,status,conclusion,started_at} ]
            + [ $statuses[0][] | .[] | {name:.context,id,started_at:.created_at,
              status:(if .state == "pending" then "in_progress" else "completed" end),
              conclusion:(if .state == "pending" then null else .state end)} ]),
          events:((($issue_comments | map(. + {_signal:"comment"})) + ($reviews | map(. + {_signal:"review"})) + ($inline_comments | map(. + {_signal:"review-comment"})))
            | map(select(.user.login != $c.user.login
                and ((.author_association | IN("OWNER","MEMBER","COLLABORATOR")) or (.user.login | IN($bots[]))
                  or (bot_inline and open_thread)))
              | (.created_at // .submitted_at // "") as $at | . as $e
              | ((.updated_at // .submitted_at // "") + ":" + (.state // "")) as $edit
              | {token:((._signal + ":") + (.id|tostring) + ":" + (if bot_inline then ":" else $edit end)),
                 type:._signal,source:.html_url,head:.commit_id,
                 author:.user.login,body:(.body // "" | .[:500])}
                 + (if (.user.login | IN($bots[])) or bot_inline then {review_bot:true} else {} end)
                 # Kept in seen beside the id-only token, so removing the any-bot
                 # flag does not raise an already seen bot comment again.
                 + (if bot_inline then {edit_token:("review-comment:" + (.id|tostring) + ":" + $edit)} else {} end)
                 + (if $track then {at:$at,
                   unanswered:(if ._signal == "review-comment" then $e | open_thread
                     elif ._signal == "review" and .state == "CHANGES_REQUESTED" and (.body // "") != "" then
                       (any($replied_at[]; . >= $at) | not)
                       and (any($reviews[]; .user.login == $e.user.login and (.state | IN("APPROVED","DISMISSED")) and .id > $e.id) | not)
                     else false end)} else {} end)))}' > "$TMP/observation.json" \
      || unobserved 'observation could not be assembled' || return 1
  else
    label=${FM_CONTRIBUTIONS_READY_LABEL:-ready-for-pr}
    FORGE_ERR="$TMP/comments.err" forge api "repos/$part/issues/$number/comments?per_page=100" --paginate --slurp > "$TMP/comments.json" &
    local comments_pid=$!
    FORGE_ERR="$TMP/issue-events.err" forge api "repos/$part/issues/$number/events?per_page=100" --paginate --slurp > "$TMP/issue-events.json" &
    local -a issue_reads=("$comments_pid" "$!")
    local watch_replies=false viewer=''
    [ ! -f "$CONFIG/contribution-issue-replies" ] || watch_replies=true
    if [ "$watch_replies" = true ] && [ ! -s "$TMP/viewer.json" ]; then
      FORGE_ERR="$TMP/viewer.err" forge api user > "$TMP/viewer.json" &
      issue_reads+=("$!")
    fi
    wait_forges "${issue_reads[@]}" || return 1
    if [ "$watch_replies" = true ]; then
      viewer=$(jq -er '.login | strings | select(length > 0) | ascii_downcase' "$TMP/viewer.json") \
        || unobserved 'authenticated user read named no login' || return 1
    fi
    jq -e 'type == "array" and all(.[]; type == "array")' "$TMP/comments.json" >/dev/null \
      || unobserved 'comment pages returned an unexpected shape' || return 1
    jq -n --slurpfile timeline "$TMP/issue-events.json" --arg label "$label" --arg viewer "$viewer" --slurpfile core "$TMP/core.json" --slurpfile comments "$TMP/comments.json" '
      $core[0] as $c | ($c.user.login | ascii_downcase) as $opener
      | ($viewer != "" and $viewer == $opener) as $watch_replies
      | {state:$c.state,head:null,
        ready:any($c.labels[]; (.name | ascii_downcase) == ($label | ascii_downcase)),
        checks:[],reviews:[],events:($comments[0] | add // []
          | map((.author_association | IN("OWNER","MEMBER","COLLABORATOR")) as $maintainer
            | select((.user.login | strings | ascii_downcase) != $opener and ($maintainer or $watch_replies))
            | {token:("comment:" + (.id|tostring) + ":" + (.updated_at // "")),type:"comment",source:.html_url,
               head:null,author:.user.login,body:(.body // "" | .[:500])}
              + (if $maintainer then {} else {outside_reply:true} end))
          + [$timeline[0][] | .[] | select(.event == "labeled" and (.label.name | ascii_downcase) == ($label | ascii_downcase))
             | {token:("ready-for-pr:" + (.id | tostring)),type:"ready-for-pr",source:$c.html_url,head:null,body:"filed issue reached ready-for-pr"}])}
      + (if $watch_replies then {watch_issue_replies:true} else {} end)' > "$TMP/observation.json" \
      || unobserved 'observation could not be assembled' || return 1
  fi
  jq_lib -ne --arg url "$url" --arg kind "$kind" --slurpfile observed "$TMP/observation.json" '
    {schema:"fm-contributions.v1",task:"observation",records:[{url:$url,
      kind:(if $kind == "pull" then "pr" else "issue" end),pending:[],seen:[],observation:$observed[0]}]}
    | valid_record' >/dev/null || unobserved 'observation failed validation'
}

publish_pending() { # task canonical-url record-file
  local task=$1 url=$2 record=$3 token key count emitted status type source age author reason
  count=$(jq '.pending | length' "$record")
  [ "$count" -gt 0 ] || return 0
  while IFS=$'\t' read -r token type source age author; do
    [ -n "$token" ] || continue
    key=$(printf '%s\n%s\n' "$url" "$token" | fm_pr_sha256 -) && [ -n "$key" ] || return 1
    emitted=0
    status=0
    reason="check: contributions $task $key"
    case "$type:$source" in
      unanswered:"$url") reason="$reason unanswered $url $author $age" ;;
      unanswered:https://github.com/*) reason="$reason unanswered $source $age" ;;
    esac
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
    if ! fm_wake_queued_keys_locked check | grep -Fx "contribution-$key" >/dev/null; then
      fm_wake_append_locked check "contribution-$key" "$reason" || status=1
      [ "$status" -ne 0 ] || emitted=1
    fi
    fm_lock_release "$FM_WAKE_QUEUE_LOCK" || status=1
    [ "$status" -eq 0 ] || return 1
    jq --arg token "$token" '.notified = ((.notified // []) + [$token] | unique)' "$record" > "$TMP/notified.json"
    mv "$TMP/notified.json" "$record"
    write_record "$task" "$record"
    [ "$emitted" -eq 0 ] || printf 'contribution-wake: %s\n' "$reason"
  done < <(jq -r '. as $r | .pending[] | select(.token as $t | ($r.notified // [] | index($t)) == null)
    | [.token, .type, (.source // "-"), (.age // "-"), (.author // "-")] | @tsv' "$record")
}

terminal_hold_event() { # task canonical-url
  local task=$1 url=$2 policy="$DATA/$1/hold-pr-policy.json" err
  [ -f "$CONFIG/hold-pr-settle" ] || return 0
  jq -e --arg url "$url" '.records[] | select(.url == $url and .kind == "pr"
    and .error == null and .retired == null and (.observation.state | IN("merged","closed")))' \
    "$DATA/$task/contributions.json" > "$TMP/terminal.json" || return 0
  if [ -f "$policy" ]; then
    # The watcher discards a check's stderr, so the cause rides the poll line.
    if err=$("$SCRIPT_DIR/fm-captain-hold.sh" settle-pr "$task" "$url" 2>&1 >/dev/null); then
      # A removed policy means no open hold remains to report the closure to.
      [ -f "$policy" ] || return 0
    else
      printf 'contributions: PR hold settlement failed for %s %s: %s\n' "$task" "$url" "${err##*$'\n'}"
    fi
  fi
  # Closure is actionable even when no policy says it answers the question.
  jq --arg task "$task" --slurpfile input "$TMP/input.json" '
    select(.observation.state == "closed" and (.seen | index("closed")) == null
      and any($input[0].backlog.records[]?; .structured == true and .id == $task and .hold_bucket != null))
    | .seen += ["closed"]
    | .pending += [{token:"closed",type:"closed",source:.url,head:.observation.head,body:"PR closed without merging"}]' \
    "$TMP/terminal.json" > "$TMP/terminal-event.json"
  [ -s "$TMP/terminal-event.json" ] || return 0
  # The held list is the poll-start snapshot; a settlement earlier in this poll
  # may have closed or released this task since.
  "$SCRIPT_DIR/fm-captain-hold.sh" open "$task" 2>/dev/null || return 0
  write_record "$task" "$TMP/terminal-event.json"
  publish_pending "$task" "$url" "$TMP/terminal-event.json"
}

# The first pull request URL a decision note names, the PR the decision is about.
first_pull_url() { # note
  local -a words
  local word
  read -r -a words <<< "$1" || true
  for word in ${words[@]+"${words[@]}"}; do
    word=${word#[(<]}
    while [[ "$word" == *[.,\;:\)\>] ]]; do word=${word%?}; done
    case "$word" in *://*/pull/*) printf '%s' "$word"; return 0 ;; esac
  done
}

# The parent channel's open "key<TAB>verb<TAB>note" rows, folded from the lines holding a string.
open_parent_keys() { # channel fixed-string
  local line folded open=''
  while IFS= read -r line || [ -n "$line" ]; do
    _fm_decision_fold_line "$open" "$line" "${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}" \
      "${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}" secondmate '' folded
    open=$folded
  done < <(grep -F -- "$2" "$1" || true)
  printf '%s\n' "$open"
}

# Prints the owned merged or closed PRs as "url<TAB>state" rows: the final PRs whose
# settlement config/hold-pr-settle still owes to holds, policies, and parent keys.
terminal_pr_rows() {
  jq -r '.[].records[] | select(.kind == "pr" and .error == null and .retired == null
    and (.observation.state | IN("merged","closed"))) | "\(.url)\t\(.observation.state)"' "$TMP/saved.json"
}

# Loads the parent-channel library and sets PARENT_CHANNEL to the path a secondmate
# home relays to; returns 1 when this is not a secondmate home or the channel is
# not a regular file. Loaded here because the library runs uname, which a
# snapshot caller's PATH may lack.
parent_channel_path() {
  # shellcheck source=bin/fm-parent-channel-lib.sh
  . "$SCRIPT_DIR/fm-parent-channel-lib.sh"
  PARENT_CHANNEL=$(fm_parent_channel_destination "$FM_HOME" "$STATE") || return 1
  [ -f "$PARENT_CHANNEL" ] && [ ! -L "$PARENT_CHANNEL" ] || return 1
}

# Prints one "key<TAB>url<TAB>state" row per open parent-channel key that is not a
# captain hold and whose first pull request URL is in the terminal rows: the keys
# poll owes a resolved line, which arm --if-owned keeps the check registered for.
# With <first>, returns after the first owed row instead of scanning every key.
owed_parent_pr_rows() { # file of terminal "url<TAB>merged|closed" rows [first]
  local rows=$1 first=${2:-} key note url state found
  [ -s "$rows" ] || return 0
  parent_channel_path || return 0
  open_parent_keys "$PARENT_CHANNEL" '[key=' > "$TMP/open-keys"
  while IFS=$'\t' read -r key _ note; do
    case "$key" in captain-hold-*) continue ;; esac
    found=$(first_pull_url "$note")
    [ -n "$found" ] || continue
    while IFS=$'\t' read -r url state; do
      [ "$url" = "$found" ] || continue
      printf '%s\t%s\t%s\n' "$key" "$url" "$state"
      [ -z "$first" ] || return 0
      break
    done < "$rows"
  done < "$TMP/open-keys"
}

# The parent folds a mate's channel as one log, so a merge seen here is the only
# durable event that can retire a decision the mate relayed about that PR.
close_parent_pr_keys() { # file of terminal "url<TAB>merged|closed" rows
  local rows=$1 key url state resolve live_key live_note attempted=0
  owed_parent_pr_rows "$rows" > "$TMP/owed-rows"
  [ -s "$TMP/owed-rows" ] || return 0
  # The limit starts after the enumeration, which a busy home can stretch, and
  # the first owed row always closes. The first poll after enabling may owe many
  # closures; later polls finish them so this check stays inside the watcher's bound.
  local stop=$((SECONDS + 5))
  # A printed row means the library is loaded and PARENT_CHANNEL is set.
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  while IFS=$'\t' read -r key url state; do
    attempted=$((attempted + 1))
    [ "$attempted" -le 1 ] || [ "$SECONDS" -lt "$stop" ] || break
    [ "$state" = merged ] || state='closed without merging'
    # The poll's snapshot can predate a newer line the mate wrote for this key.
    open_parent_keys "$PARENT_CHANNEL" "[key=$key]" > "$TMP/live-keys"
    while IFS=$'\t' read -r live_key _ live_note; do
      [ "$live_key" = "$key" ] && [ "$(first_pull_url "$live_note")" = "$url" ] || continue
      fm_parent_channel_report "$FM_HOME" "$STATE" "$resolve [key=$key]: PR $url $state" "$key" \
        || printf 'contributions: PR decision closure failed for %s %s\n' "$key" "$url"
    done < "$TMP/live-keys"
  done < "$TMP/owed-rows"
}

# True while an open parent-channel key still names an owned merged or closed PR,
# so poll owes it a resolved line and arm --if-owned keeps the check registered.
# Without config/hold-pr-settle, or with no owned final PR, nothing is owed.
owed_parent_pr_keys() {
  [ -f "$CONFIG/hold-pr-settle" ] || return 1
  terminal_pr_rows > "$TMP/owed-prs.tsv" || return 1
  [ -s "$TMP/owed-prs.tsv" ] || return 1
  [ -n "$(owed_parent_pr_rows "$TMP/owed-prs.tsv" first)" ]
}

settle_final() { # canonical-url eligible-task...
  local url=$1 task
  shift
  jq -n --slurpfile saved "$TMP/saved.json" --arg url "$url" '
    [$saved[0][] | .records[] | select(.url == $url
      and (.observation.state | IN("merged","closed")))] as $final
    | $final | sort_by([.retired != null, .error != null]) | first' > "$TMP/final.json"
  for task in "$@"; do
    fm_pr_task_id_valid "$task" || { printf 'contributions: invalid durable task id\n'; continue; }
    jq -n --slurpfile saved "$TMP/saved.json" --arg task "$task" --arg url "$url" '
      [$saved[0][] | select(.task == $task) | .records[] | select(.url == $url)] | first' > "$TMP/old.json"
    if jq -e '. == null' "$TMP/old.json" >/dev/null; then
      jq -n --slurpfile final "$TMP/final.json" '
        $final[0] + {error:null,pending:[],notified:[]} | del(.retired, .unanswered) | .seen -= ["closed"]' > "$TMP/row.json"
      write_record "$task" "$TMP/row.json"
    elif jq -e '(.observation.state | IN("merged","closed") | not) or .error != null' "$TMP/old.json" >/dev/null; then
      jq -n --slurpfile final "$TMP/final.json" --slurpfile old "$TMP/old.json" '
        $old[0] + {observation:$final[0].observation,checked_at:$final[0].checked_at,error:null}
        | .pending |= map(select(.type != "unanswered"))
        | if has("notified") then .notified |= map(select(startswith("unanswered:") | not)) else . end
        | if has("threads") then .threads = [] else . end
        | del(.unanswered)' > "$TMP/row.json"
      write_record "$task" "$TMP/row.json"
    fi
  done
}

clear_unsupported_errors() {
  local task url
  while IFS=$'\t' read -r task url; do
    fm_pr_task_id_valid "$task" || { printf 'contributions: invalid durable task id\n'; continue; }
    jq -n --slurpfile saved "$TMP/saved.json" --arg task "$task" --arg url "$url" '
      $saved[0][] | select(.task == $task) | .records[] | select(.url == $url)
      | .error=null' > "$TMP/row.json"
    write_record "$task" "$TMP/row.json"
  done < <(jq_lib -nr --slurpfile saved "$TMP/saved.json" '$saved[0][] | .task as $task | .records[]
    | select((.url | supported_url | not) and .error != null)
    | [$task,.url] | @tsv')
}

read_schedule() {
  local file="$STATE/contributions-poll.json" device
  device=$(fm_pr_file_device "$STATE")
  fm_pr_regular_destination_on_device_or_absent "$file" "$device" || fail 'unsafe contribution scheduler state'
  if [ -f "$file" ]; then
    jq_lib -ne --slurpfile schedule "$file" 'select(($schedule | length) == 1) | $schedule[0]
      | select(try (.schema == "fm-contributions-poll.v1"
      and (.attempts | type == "object")
      and all(.attempts | to_entries[]; (.key | supported_url)
        and (.value | type == "string") and (.value | fromdateiso8601 | type == "number"))) catch false)' \
      > "$TMP/schedule.json" || fail 'invalid contribution scheduler state'
  else
    printf '{"schema":"fm-contributions-poll.v1","attempts":{}}\n' > "$TMP/schedule.json"
  fi
}

record_attempt() { # supported URL; scheduling evidence only
  local file="$STATE/contributions-poll.json" device staged
  device=$(fm_pr_file_device "$STATE")
  fm_pr_regular_destination_on_device_or_absent "$file" "$device" || fail 'unsafe contribution scheduler destination'
  jq --arg url "$1" --arg now "$NOW" '.attempts[$url]=$now' "$TMP/schedule.json" > "$TMP/next-schedule.json"
  staged=$(umask 077; mktemp "$STATE/.contributions-poll.XXXXXX")
  cp "$TMP/next-schedule.json" "$staged"
  chmod 600 "$staged"
  fm_pr_regular_destination_on_device_or_absent "$file" "$device" || fail 'contribution scheduler destination changed'
  mv -f -- "$staged" "$file"
  mv "$TMP/next-schedule.json" "$TMP/schedule.json"
}

poll() {
  local task url old error observed why unreported=$'\n'
  local -a row
  acquire
  get_input
  read_saved
  [ "$ERRORS" -eq 0 ] || printf 'contributions: %s unreadable durable record(s)\n' "$ERRORS"
  clear_unsupported_errors
  read_schedule
  # Each line gives one supported URL's settlement status, the URL itself,
  # and its eligible owners.
  jq_lib -nr --slurpfile input "$TMP/input.json" --slurpfile saved "$TMP/saved.json" \
    --slurpfile rejected "$TMP/rejected.json" --slurpfile schedule "$TMP/schedule.json" '
    known($input[0];$saved[0]) | map(select(.url | supported_url))
    | map(select(.task as $task | ($rejected[0] | index($task)) == null))
    | group_by(.url) | map({url:.[0].url,tasks:(map(.task) | unique)})
    | map(. as $known
      | . + {scheduled: (([$saved[0][] | select(.task | IN($known.tasks[])) | .records[]
          | select(.url == $known.url and .error == null and .observation != null) | .checked_at]
          + [$schedule[0].attempts[$known.url]])
          | map(select(. != null) | fromdateiso8601) | max // 0)})
    | sort_by(.scheduled, .url)
    | .[] | . as $known
    | [$known.tasks[] as $task | [$saved[0][] | select(.task == $task) | .records[] | select(.url == $known.url)] | first
      | if . != null and (.observation.state | IN("merged","closed")) then .error == null else null end] as $final
    | [(if all($final[]; .) then "settled" elif any($final[]; . != null) then "final" else "live" end), $known.url]
      + $known.tasks | @tsv' > "$TMP/known.tsv"
  : > "$TMP/live.tsv"
  : > "$TMP/terminal-prs.tsv"
  if [ -f "$CONFIG/hold-pr-settle" ]; then
    terminal_pr_rows > "$TMP/terminal-prs.tsv"
  fi
  # One pass picks the retained closures still owed to an open captain hold, so
  # a home's settled history costs no process per row.
  if [ -f "$CONFIG/hold-pr-settle" ]; then
    unreported+=$(jq -nr --slurpfile input "$TMP/input.json" --slurpfile saved "$TMP/saved.json" '
      [$input[0].backlog.records[]? | select(.structured == true and .hold_bucket != null) | .id] as $held
      | $saved[0][] | .task as $task | select($held | index($task) != null) | .records[]
      | select(.kind == "pr" and .error == null and .retired == null
          and .observation.state == "closed" and (.seen | index("closed")) == null)
      | "\($task)\t\(.url)"')$'\n'
  fi
  while IFS=$'\t' read -r -a row; do
    [ "${#row[@]}" -ge 3 ] || continue
    case "${row[0]}" in
      settled|final)
        [ "${row[0]}" != final ] || settle_final "${row[@]:1}"
        [ -f "$CONFIG/hold-pr-settle" ] || continue
        for task in "${row[@]:2}"; do
          case "${row[0]}:$unreported" in
            final:*|*$'\n'"$task"$'\t'"${row[1]}"$'\n'*) ;;
            *) [ -f "$DATA/$task/hold-pr-policy.json" ] || continue ;;
          esac
          terminal_hold_event "$task" "${row[1]}"
        done
        ;;
      *) (IFS=$'\t'; printf '%s\n' "${row[*]:1}") >> "$TMP/live.tsv" ;;
    esac
  done < "$TMP/known.tsv"
  mv "$TMP/live.tsv" "$TMP/known.tsv"
  close_parent_pr_keys "$TMP/terminal-prs.tsv"
  DEADLINE=$(( $(date +%s) + BUDGET ))
  OBSERVATION_RESERVE=$((BUDGET < 15 ? BUDGET : 15))
  while IFS=$'\t' read -r -a row; do
    [ $((DEADLINE - $(date +%s))) -ge "$OBSERVATION_RESERVE" ] || break
    url=${row[0]}
    observed=0
    observe "$url" || observed=$?
    record_attempt "$url"
    [ "$BUDGET_EXHAUSTED" -eq 0 ] || continue
    why='no failing step recorded'
    [ ! -s "$TMP/why" ] || IFS= read -r why < "$TMP/why"
    # Wake once per failure episode: only when no owner has a prior error.
    if [ "$observed" -ne 0 ] && jq -ne --slurpfile saved "$TMP/saved.json" --arg url "$url" --args \
      'all($ARGS.positional[] as $task | [$saved[0][] | select(.task == $task) | .records[] | select(.url == $url)] | first;
        .error == null)' "${row[@]:1}" >/dev/null; then
      printf 'contributions: observation unavailable for %s - %s\n' "$url" "$why"
    fi
    for task in "${row[@]:1}"; do
      fm_pr_task_id_valid "$task" || { printf 'contributions: invalid durable task id\n'; continue; }
      old="$TMP/old.json"
      jq_lib -n --slurpfile saved "$TMP/saved.json" --arg task "$task" --arg url "$url" '
        ([$saved[0][] | select(.task == $task) | .records[] | select(.url == $url)] | first)
        // ($url | unobserved_record)' > "$old"
      if [ "$observed" -eq 0 ]; then
        jq_lib -n --arg now "$NOW" --argjson epoch "$EPOCH" --argjson reply_age "$REPLY_AGE" --argjson track "$TRACK_THREADS" \
          --argjson any_bot "$ANY_BOT" --argjson reraise_interval "$RERAISE_INTERVAL" \
          --slurpfile old "$old" --slurpfile observation "$TMP/observation.json" '
          $old[0] as $old | $observation[0] as $o
          | ($o.events + (if $o.ready == true and $old.observation.ready != true and (any($o.events[]; .type == "ready-for-pr") | not) then
              [{token:("ready-for-pr:" + $now),type:"ready-for-pr",source:$old.url,head:null,body:"filed issue reached ready-for-pr"}]
              else [] end)) as $events
          # The first enabled read seeds seen for outside replies. Existing maintainer and label signals still arrive.
          | [$events[] | select(.outside_reply != true or $old.observation.watch_issue_replies == true)
             | select(.token as $t | ($old.seen // [] | index($t)) == null
                 # Turning the any-bot flag on shortens a bot inline token to its id;
                 # a comment already seen under its edit-bearing token is not new.
                 and (($any_bot and .type == "review-comment" and ($t | endswith("::"))
                   and any($old.seen // [] | .[]; startswith($t[:-1]))) | not))] as $arrived
          # An acknowledgement removes the signal, not the thread: a thread
          # with no author reply or resolution is raised again after reply_age.
          | (if $track and $o.state == "open" then tracked_threads($old.threads; $o.events; $arrived | map(.token); $now) else [] end) as $tracked
          | due_threads($tracked; $epoch; $reply_age) as $due
          | ($tracked | map(.key)) as $live
          | ($due | map(.key)) as $due_keys
          | $o.latest_external as $ext
          | ($old.verdict // null) as $verdict
          | ($o.pushed_at // (if $old.observation != null and $old.observation.head == $o.head then $old.observation.pushed_at else null end)) as $pushed_at
          | (if $o.state == "open" and $ext != null
                 and ($o.latest_reply == null or $ext.at > $o.latest_reply)
                 and ($pushed_at == null or $pushed_at <= $ext.at)
                 and ($verdict == null or $verdict.source != $ext.source or $verdict.actor != "nobody")
             then true else false end) as $unanswered_cond
          | ($old.unanswered // null) as $old_un
          | (([$old_un.acked, $old_un.raised] | map(select(. != null)) | max // null)) as $last_contact
          # A disabled interval withdraws an already pending PR reminder on the next
          # poll, exactly as unset thread tracking withdraws its thread reminders.
          # The PR-level interval is independent of the thread reply age, so a
          # thread-tracked source still gets its own PR-level reminder.
          | (if $reraise_interval > 0 and $unanswered_cond then
              ($epoch - ($ext.at | fromdateiso8601)) as $ext_age
              | ($ext_age >= $reraise_interval) as $waited
              | ($last_contact == null or ($epoch - ($last_contact | fromdateiso8601)) >= $reraise_interval) as $interval_passed
              | ($waited and ($old_un == null or $old_un.source != $ext.source or $interval_passed))
            else false end) as $pr_unanswered_due
          | (if $pr_unanswered_due then
              duration_text($epoch - ($ext.at | fromdateiso8601)) as $age
              | [{token:("unanswered:pr:" + ($ext.id | tostring) + ":" + $now),type:"unanswered",thread:null,
                  source:$old.url,head:null,author:$ext.author,age:$age,
                  body:("no reply on " + $old.url + " for " + $age)}
                 + (if $ext.review_bot == true then {review_bot:true} else {} end)]
             else [] end) as $pr_due_events
          | $old + {checked_at:$now,error:null,
            observation:($o + {pushed_at:$pushed_at, absent_checks:((($old.observation.absent_checks // []) + [($old.observation.checks // [])[] | .name]) - [$o.checks[].name] | unique)}),
            seen:((($old.seen // []) + ($events | map(.token, (.edit_token // empty)))) | unique),
            pending:((($old.pending // []) + ($arrived | map(del(.edit_token)))
                | map(select(
                    if .type != "unanswered" then true
                    elif .source == $old.url then
                      $reraise_interval > 0 and $unanswered_cond and ($pr_unanswered_due | not)
                    else
                      (.thread as $k | ($live | index($k)) != null and ($due_keys | index($k)) == null)
                    end)))
              + [$due[] | reraise_event(.; $epoch; $now)]
              + $pr_due_events | unique_by(.token))}
          | (.pending | map(.token)) as $held
          | if has("notified") then .notified |= map(select((startswith("unanswered:") | not) or IN($held[]))) else . end
          | if $track then .threads = [$tracked[] | if .key | IN($due_keys[]) then .raised = $now | .acked = null else . end]
            else del(.threads) end
          | if $unanswered_cond then
              .unanswered = {source:$ext.source, id:$ext.id, author:$ext.author, at:$ext.at,
                             raised:(if ($pr_due_events | length) > 0 then $now
                                     else ($old_un.raised // null) end),
                             acked:(if ($old_un != null and $old_un.source == $ext.source
                                        and ($pr_due_events | length) == 0)
                                    then ($old_un.acked // null) else null end)}
            else del(.unanswered) end' > "$TMP/row.json"
      else
        error="forge observation unavailable: $why"
        jq --arg now "$NOW" --arg error "$error" '.checked_at=$now | .error=$error' "$old" > "$TMP/row.json"
      fi
      write_record "$task" "$TMP/row.json"
      publish_pending "$task" "$url" "$TMP/row.json"
      terminal_hold_event "$task" "$url"
    done
  done < "$TMP/known.tsv"
}

arm() {
  local device staged policy policy_dir policy_task policies_json='[]' need_rc=0
  local -a shim
  acquire
  if [ "${1:-}" = --if-owned ] && [ ! -e "$CONFIG/pr-health-monitor" ]; then
    get_input; read_saved
    if [ "$ERRORS" -eq 0 ]; then
      if [ -f "$CONFIG/hold-pr-settle" ]; then
        policies_json=$(
          for policy in "$DATA"/*/hold-pr-policy.json; do
            [ -e "$policy" ] || [ -L "$policy" ] || continue
            fm_dirname_to policy_dir "$policy"
            fm_basename_to policy_task "$policy_dir"
            printf '%s\n' "$policy_task"
          done | jq -Rsc 'split("\n")[:-1]'
        )
      fi
      jq_lib -ne \
        --argjson hold_settle "$([ -f "$CONFIG/hold-pr-settle" ] && printf true || printf false)" \
        --argjson policies "$policies_json" \
        --slurpfile input "$TMP/input.json" \
        --slurpfile saved "$TMP/saved.json" '
          known($input[0];$saved[0])
          | any(
              . as $k
              | ([$saved[0][] | select(.task == $k.task) | .records[] | select(.url == $k.url)] | first) as $rec
              | ($rec != null and ($rec.error != null or (($rec.pending // []) | length) > 0))
                or (
                  ($k.url | supported_url)
                  and (
                    $rec == null
                    or $rec.observation == null
                    or ($rec.observation.state | IN("merged","closed") | not)
                    or ($hold_settle and (
                      ($k.task | IN($policies[]))
                      or ($rec.kind == "pr" and $rec.observation.state == "closed"
                          and (($rec.seen // []) | index("closed")) == null
                          and any(($input[0].backlog.records // [])[];
                            .structured and .hold_bucket != null and .id == $k.task))
                    ))
                  )
                )
            )' >/dev/null || need_rc=$?
      # A final PR can still owe the parent channel a resolved key.
      if [ "$need_rc" -eq 1 ] && owed_parent_pr_keys; then
        need_rc=0
      fi
      if [ "$need_rc" -eq 1 ]; then
        "$SCRIPT_DIR/fm-check-unregister.sh" contributions >/dev/null || fail 'failed to unregister contributions check'
        return 0
      elif [ "$need_rc" -ne 0 ]; then
        fail 'contribution ownership check failed'
      fi
    fi
  fi
  device=$(fm_pr_file_device "$STATE")
  fm_pr_regular_destination_on_device_or_absent "$STATE/contributions.check.sh" "$device" || fail 'unsafe check destination'
  staged=$(umask 077; mktemp "$STATE/.contributions-check.XXXXXX")
  shim=('#!/usr/bin/env bash'
    "export FM_HOME=$(printf '%q' "$FM_HOME")"
    "export FM_STATE_OVERRIDE=$(printf '%q' "$STATE")"
    "export FM_DATA_OVERRIDE=$(printf '%q' "$DATA")"
    "export FM_CONFIG_OVERRIDE=$(printf '%q' "$CONFIG")")
  if [ -n "${FM_CONTRIBUTIONS_BUDGET:-}" ]; then
    shim+=("export FM_CONTRIBUTIONS_BUDGET=$(printf '%q' "$FM_CONTRIBUTIONS_BUDGET")")
  fi
  if [ -n "${FM_CONTRIBUTIONS_REPLY_AGE:-}" ]; then
    shim+=("export FM_CONTRIBUTIONS_REPLY_AGE=$(printf '%q' "$FM_CONTRIBUTIONS_REPLY_AGE")")
  fi
  if [ -n "${FM_CONTRIBUTIONS_RERAISE_INTERVAL:-}" ]; then
    shim+=("export FM_CONTRIBUTIONS_RERAISE_INTERVAL=$(printf '%q' "$FM_CONTRIBUTIONS_RERAISE_INTERVAL")")
  fi
  shim+=("exec $(printf '%q' "$SCRIPT_DIR/fm-contributions.sh") poll")
  printf '%s\n' "${shim[@]}" > "$staged"
  chmod 700 "$staged"
  mv -f -- "$staged" "$STATE/contributions.check.sh"
  "$SCRIPT_DIR/fm-check-register.sh" contributions
}

case "${1:-}" in
  snapshot)
    [ "$#" -ge 2 ] && [ "$#" -le 3 ] || fail 'snapshot needs canonical input'
    read_saved
    project "$2" "${3:-}"
    ;;
  poll) poll ;;
  arm) arm "${2:-}" ;;
  owned)
    get_input; read_saved
    [ "$ERRORS" -eq 0 ] || fail "$ERRORS unreadable contribution record(s); ownership is unverified"
    jq_lib -n --slurpfile input "$TMP/input.json" --slurpfile saved "$TMP/saved.json" '
      [$saved[0][] | .records[] | select(.error == null and (.observation.state | IN("merged","closed"))) | .url] as $final
      | known($input[0];$saved[0]) | map(select(.url | supported_url and contribution_kind == "pr"))
      | group_by(.url) | map(.[0].url as $url | {url:$url,tasks:(map(.task) | unique),
        recorded:([$saved[0][] | select(any(.records[]; .url == $url)) | .task] | unique),final:($url | IN($final[]))})'
    ;;
  enroll)
    [ "$#" -eq 3 ] || fail 'enroll needs a task and a PR or issue URL'
    task=$2; url=$3
    fm_pr_task_id_valid "$task" || fail 'invalid contribution task'
    jq_lib -ne --arg url "$url" '$url | supported_url' >/dev/null \
      || fail 'enroll needs a canonical github.com PR or issue URL'
    acquire; read_saved
    [ "$ERRORS" -eq 0 ] || fail "$ERRORS unreadable contribution record(s); enrollment is unverified"
    if jq -e --arg task "$task" --arg url "$url" 'any(.[] | select(.task == $task) | .records[]; .url == $url and .retired != null)' "$TMP/saved.json" >/dev/null; then
      fail 'contribution is retired for this task; enrollment refused'
    fi
    if ! jq -e --arg task "$task" --arg url "$url" 'any(.[] | select(.task == $task) | .records[]; .url == $url)' "$TMP/saved.json" >/dev/null; then
      jq_lib -n --arg url "$url" '$url | unobserved_record' > "$TMP/row.json"
      write_record "$task" "$TMP/row.json"
    fi
    ;;
  pending)
    read_saved
    [ "$ERRORS" -eq 0 ] || fail "$ERRORS unreadable contribution record(s); pending signals are unverified"
    jq '[.[] | .task as $task | .records[] | .url as $url | .pending[] | . + {task:$task,url:$url}]' "$TMP/saved.json"
    ;;
  verdict|ack)
    action=$1; shift
    [ "$#" -ge 3 ] || fail 'task, URL and evidence required'
    task=$1; url=$2; shift 2
    acquire; get_input; read_saved
    jq_lib -ne --slurpfile input "$TMP/input.json" --arg task "$task" --arg url "$url" --slurpfile saved "$TMP/saved.json" \
      'any(known($input[0];$saved[0])[]; .task == $task and .url == $url)' >/dev/null \
      || fail 'contribution is not owned by this durable task'
    jq -e --arg task "$task" --arg url "$url" '.[] | select(.task == $task) | .records[] | select(.url == $url)' "$TMP/saved.json" > "$TMP/row.json" \
      || fail 'observe the contribution before recording evidence'
    if [ "$action" = ack ]; then
      [ "$#" -eq 1 ] || fail 'ack needs one exact event token'
      jq --arg token "$1" --arg now "$NOW" '
        ([$now, (try ($token | capture("(?<ts>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)").ts) catch null)] | map(select(. != null)) | max) as $ack_time
        | ($token | split(":") | if .[0] == "unanswered" then .[1:3] else .[:2] end | join(":")) as $token_key
        | ((.unanswered.source // null) as $un_source | (($token | startswith("unanswered:") | not) and any(.pending[]?; .token == $token and .source == $un_source))) as $acks_source
        | .pending |= map(select(.token != $token))
        | if .unanswered != null and ((($token | startswith("unanswered:pr:")) and (.unanswered.id == null or (($token | split(":")[2]) == (.unanswered.id | tostring)))) or $acks_source) then
            .unanswered.acked = $ack_time
          else . end
        | if .threads != null then
            .threads |= map(if .key == $token_key
                            then .acked = $ack_time else . end)
          else . end' "$TMP/row.json" > "$TMP/update.json"
    else
      [ "$#" -eq 4 ] || fail 'verdict needs judged-head, source-url, actor and summary'
      fm_pr_head_valid "$1" || fail 'an exact judged commit is required'
      case "$3" in captain|fleet|maintainer|nobody) ;; *) fail "invalid required actor '$3'; expected one of: captain, fleet, maintainer, nobody" ;; esac
      case "$2" in "$url"\#*) ;; *) fail 'verdict source must be a comment or review on this contribution' ;; esac
      jq --arg head "$1" --arg source "$2" --arg actor "$3" --arg summary "$4" \
        '.verdict={head:$head,source:$source,actor:$actor,summary:$summary}' "$TMP/row.json" > "$TMP/update.json"
    fi
    write_record "$task" "$TMP/update.json"
    ;;
  retire)
    [ "$#" -eq 5 ] || fail 'retire needs task, URL, actor and reason'
    task=$2; url=$3
    fm_pr_task_id_valid "$task" || fail 'invalid contribution task'
    [ "$4" = captain ] || fail "invalid retire actor '$4'; expected: captain"
    [ -n "${5//[[:space:]]/}" ] || fail 'retire needs a non-empty reason'
    acquire; read_saved
    jq -e --arg task "$task" --arg url "$url" '.[] | select(.task == $task) | .records[] | select(.url == $url)' "$TMP/saved.json" > "$TMP/row.json" \
      || fail 'contribution is not recorded for this durable task'
    if jq -e '.retired != null' "$TMP/row.json" >/dev/null; then
      printf 'contributions: already retired %s for %s\n' "$url" "$task"
      exit 0
    fi
    jq -e '(.pending | length) == 0' "$TMP/row.json" >/dev/null \
      || fail 'acknowledge pending signals before retiring this contribution'
    jq --arg actor "$4" --arg reason "$5" --arg at "$NOW" \
      '.retired={actor:$actor,reason:$reason,at:$at}' "$TMP/row.json" > "$TMP/update.json"
    write_record "$task" "$TMP/update.json"
    ;;
  *) usage >&2; exit 2 ;;
esac
