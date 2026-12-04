#!/usr/bin/env bash
# fm-merge-word.sh - land a pull request on the captain's recorded merge word
# as soon as it re-tests green, without waiting for a new supervision turn.
#
# A captain's explicit merge word for one pull request is recorded first through
# bin/fm-captain-hold.sh `answer --release`, as bin/fm-pr-merge.sh already
# requires. When that merge cannot land yet because the pull request is still
# re-testing (a rebase, or a re-run after a sibling merge), `record` binds the
# word to that one pull request and its approved head and arms a deterministic
# condition->action watch (bin/fm-procevent-when.sh) whose condition is `ready`
# and whose action is `land`. The watch fires the guarded merge on the first
# stable green read, and its outcome wakes firstmate like any other `when`
# watch, so the merge notification reaches the captain with the full URL. The
# word is never standing authority: it covers exactly one pull request into
# its approved base branch and lapses for good on the first settled red
# result, a closed or merged pull request, a pull request retargeted to
# another base branch, a renewed captain hold, or a head whose content is more
# than a rebase of the approved head onto its base. Placing a captain hold on
# the task (bin/fm-captain-hold.sh hold) removes its record, so a hold that is
# set and released between two watch polls still ends the word. A check that failed but has a
# queued or in-progress re-run of the same name is being re-tested, not red:
# the word may be recorded while it re-tests, lapses if the re-test settles
# red, and lands only once every check is green. A pull request that is behind
# its base or conflicts cannot turn mergeable on its own, so the watch wakes
# firstmate to update the branch instead of waiting silently; the word stays
# recorded, survives a rebase-only update, and lapses on any other content
# change.
#
# Usage:
#   fm-merge-word.sh record <task-id> <pr-url>
#   fm-merge-word.sh ready <task-id>
#   fm-merge-word.sh rearm <task-id>
#   fm-merge-word.sh verify <task-id> <pr-url> <head-sha> <base-branch>
#   fm-merge-word.sh land <task-id>
#   fm-merge-word.sh clear <task-id> [--retire] [--lock-held]
#   fm-merge-word.sh -h | --help
#
# record  GitHub pull requests only. Requires the task's metadata to name this
#         pull request (pr=), the task not to be held for the captain
#         (bin/fm-captain-hold.sh open), and the pull request to be open with
#         no settled failing check at its live head. A failed check name
#         with a queued or in-progress re-run is being re-tested and does not
#         refuse; a settled red with no pending re-run does. Writes the private
#         record state/<task-id>.merge-word (mode 0600, atomically):
#           fm-merge-word-v1
#           <canonical pr url>
#           <approved base branch>
#           <approved head sha>
#           <content fingerprint of the approved head, or ->
#           <recorded-at epoch seconds>
#         then (re-)arms the watch named merge-word-<task-id> (an id too long
#         for a watch name keeps its first 30 characters plus a 12-digit
#         SHA-256 suffix). Recording again replaces the record and re-arms.
#         Prints the approved head.
# ready   The watch condition. Exit 0 when the pull request is open, not a
#         draft, mergeable with a clean, unstable, or has-hooks merge state,
#         every check green at the live head, and that head is the approved one
#         or carries the same content fingerprint, into the approved base
#         branch. Exit 1 while it is still
#         waiting (checks pending, blocked, a draft, or mergeability still
#         computing, or a red check name has a queued or in-progress re-run).
#         Exit 4, printing why, when the merge state is BEHIND or DIRTY or the
#         pull request is CONFLICTING: neither clears without a branch update,
#         so the watch ends with a condition-error outcome that wakes
#         firstmate while the record stays in place. Exit 2 after it lapses
#         the word: the record is replaced by its lapsed form and the reason
#         printed when a check settled red, the pull request closed or merged,
#         the task was held for the captain again, the base branch changed,
#         or the live head's content differs. The lapsed form
#           fm-merge-word-lapsed-v1
#           <reason>
#         keeps that reason, so every later ready call re-prints it and exits
#         2 until clear or a new record replaces it; a missing record also
#         exits 2. Exit 3 when the forge or backlog cannot be read, which
#         leaves the record in place, so a transient failure never lapses or
#         fires the word. The watch tolerates five consecutive non-waiting
#         results (about five minutes) before it ends with a condition-error;
#         a failure that outlasts that is persistent, and firstmate clears the
#         word and asks the captain again.
# rearm   Re-arm the watch for the task's existing valid record without
#         changing its approved head or fingerprint; firstmate runs it after
#         updating a branch that ready reported as needing an update.
# verify  The check bin/fm-pr-merge.sh --merge-word runs under its merge locks:
#         exit 0 only when a valid record names this pull request, <base> is
#         the approved base branch, and <head> is the approved head or carries
#         its content fingerprint.
# land    The watch action: bin/fm-pr-merge.sh <task-id> <url> --merge-word,
#         whose own live gates decide the merge.
# clear   Remove the record or its lapsed form (idempotent). With --retire,
#         also retire the watch;
#         firstmate uses it to withdraw a word, and retires the watch itself
#         after handling the watch's outcome wake.
#
# record and clear wait for the task's control lock (state/.control-<id>.lock),
# which bin/fm-pr-merge.sh holds from its live preflight and this verify
# through the forge merge, so a word is never replaced or withdrawn while a
# merge on it is in flight: a withdrawal returns only after that merge has
# either landed or refused. --lock-held skips the wait for a caller that
# already holds that lock (bin/fm-teardown.sh). ready takes the same lock to
# lapse a word, and lapses only the record it read: one replaced or cleared
# while it polled is left alone and the poll exits 3.
#
# Content fingerprint: SHA-256 over the pull request's changed files as the
# forge reports them against the merge base (name, status, previous name, and
# full patch text, hunk headers and their line positions included), read only
# while the head stays the named head before and after the read. A rebase onto
# a base that advanced elsewhere leaves it unchanged, so the word survives; a
# rebase that shifts or alters any hunk of the pull request's own files
# changes it, and the word lapses, since an edit moved to another place with
# the same lines would otherwise read the same. Any file without patch text,
# or a file list shorter than the reported changed-file count, gives no
# fingerprint ("-"), and the word then survives only an unchanged head. A
# fingerprint is never recorded or compared without a working SHA-256 tool
# (shasum or sha256sum).
set -eu

usage() {
  sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
export FM_HOME

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

RECORD_VERSION=fm-merge-word-v1
LAPSED_VERSION=fm-merge-word-lapsed-v1

die() { printf 'fm-merge-word: %s\n' "$1" >&2; exit "${2:-1}"; }

command -v jq >/dev/null 2>&1 || die "jq is required" 3

task_arg() {
  fm_pr_task_id_valid "${1:-}" || die "invalid task id" 2
  ID=$1
  RECORD="$STATE/$ID.merge-word"
  WATCH=$(fm_merge_word_watch_name "$ID") || die "could not derive the merge watch name for task $ID" 3
}

CONTROL_LOCK=
# Takes the task's control lock, which bin/fm-pr-merge.sh holds from its live
# preflight through the forge merge, so the record never changes mid-merge.
control_lock() {
  trap 'fm_lock_release "$CONTROL_LOCK" || true' EXIT
  CONTROL_LOCK="$STATE/.control-$ID.lock"
  fm_lock_acquire_wait "$CONTROL_LOCK" || die "could not take the control lock for task $ID" 3
}

github_url_arg() {
  fm_pr_url_parse "${1:-}" || die "invalid pull request URL" 2
  [ "$FM_PR_PROVIDER" = github ] || die "a merge word is recorded for GitHub pull requests only" 2
  URL=$FM_PR_URL
  fm_pr_github_host_export "$FM_PR_HOST"
}

# Reads the record into REC_URL, REC_BASE, REC_HEAD, REC_FINGERPRINT, and its
# exact text into REC_RAW. Returns 1 when it is absent or malformed.
read_record() {
  local version extra
  REC_URL='' REC_BASE='' REC_HEAD='' REC_FINGERPRINT='' REC_RAW=''
  [ -f "$RECORD" ] && [ ! -L "$RECORD" ] || return 1
  REC_RAW=$(cat -- "$RECORD") || return 1
  {
    IFS= read -r version && IFS= read -r REC_URL && IFS= read -r REC_BASE \
      && IFS= read -r REC_HEAD && IFS= read -r REC_FINGERPRINT && IFS= read -r _recorded_at
  } <<< "$REC_RAW" || return 1
  extra=$(printf '%s\n' "$REC_RAW" | sed -n '7p')
  [ -z "$extra" ] || return 1
  [ "$version" = "$RECORD_VERSION" ] || return 1
  base_valid "$REC_BASE" || return 1
  fm_pr_head_valid "$REC_HEAD" || return 1
  case "$REC_FINGERPRINT" in
    -) ;;
    *[!0-9a-f]*|'') return 1 ;;
  esac
  fm_pr_url_parse "$REC_URL" && [ "$FM_PR_PROVIDER" = github ] || return 1
  [ "$FM_PR_URL" = "$REC_URL" ] || return 1
  fm_pr_github_host_export "$FM_PR_HOST"
}

base_valid() {
  case "${1:-}" in
    ''|*[[:cntrl:]]*) return 1 ;;
  esac
}

# The task's captain-hold predicate: 0 held, 1 not held, 3 absent, else unknown.
hold_status() {
  local rc=0
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$SCRIPT_DIR/fm-captain-hold.sh" open "$ID" --distinguish-absent >/dev/null 2>&1 || rc=$?
  printf '%s' "$rc"
}

# fingerprint <head>: prints the content fingerprint, or "-" when the forge
# gives no complete patch text. Returns 1 when the read fails or the head moved.
fingerprint() {
  local doc fp
  doc=$(fm_pr_github_files_at_head "$FM_PR_OWNER" "$FM_PR_REPO" "$FM_PR_NUMBER" "$1") || return 1
  fp=$(printf '%s' "$doc" | jq -r '
    .files as $f
    | if ($f | length) != .changed_files then "-"
      elif any($f[]; (.patch | type) != "string") then "-"
      else
        [ $f[] | {
            f: .filename,
            s: .status,
            p: (.previous_filename // ""),
            d: .patch
          } ]
        | sort_by(.f) | tojson
      end' 2>/dev/null) || return 1
  if [ "$fp" = - ]; then
    printf -- '-'
    return 0
  fi
  fp=$(printf '%s' "$fp" | fm_pr_sha256 /dev/stdin) || return 1
  case "$fp" in
    *[!0-9a-f]*|'') return 1 ;;
  esac
  [ "${#fp}" -eq 64 ] || return 1
  printf '%s' "$fp"
}

# lapse <reason>: replaces the record read_record judged with its lapsed form,
# under the control lock record and clear also take. A record replaced or
# removed since that read is a newer word (or its withdrawal) this poll never
# judged, so it is left alone and the poll exits 3.
lapse() {
  local msg tmp
  msg=$(printf 'the merge word for %s no longer applies: %s' "${REC_URL:-$ID}" "$1" | tr -d '\000-\037')
  control_lock
  if [ ! -f "$RECORD" ] || [ -L "$RECORD" ] || [ "$(cat -- "$RECORD" 2>/dev/null)" != "$REC_RAW" ]; then
    printf 'fm-merge-word: the merge word for task %s changed during this poll; not lapsing it\n' "$ID" >&2
    exit 3
  fi
  umask 077
  if tmp=$(mktemp "$STATE/.fm-merge-word.XXXXXX") \
    && printf '%s\n%s\n' "$LAPSED_VERSION" "$msg" > "$tmp" && mv -f -- "$tmp" "$RECORD"; then
    :
  else
    rm -f -- "${tmp:-}" "$RECORD"
  fi
  printf 'lapsed: %s\n' "$msg" >&2
  exit 2
}

# settled_red <pull-request-json>: the settled failing check names, less any
# name that still has a queued or in-progress run, which is re-testing.
settled_red() {
  local failed retesting
  failed=$(github_checks_not_green "$1" true) || return 1
  [ -n "$failed" ] || return 0
  retesting=$(printf '%s' "$1" | jq -r '
    .statusCheckRollup[]
    | select(if .__typename == "CheckRun" then .status != "COMPLETED"
             else .state == "PENDING" or .state == "EXPECTED" end)
    | (.name // .context // "") | select(. != "")') || return 1
  printf '%s\n' "$failed" | awk -v r="$retesting" '
    BEGIN { n = split(r, a, "\n"); for (i = 1; i <= n; i++) skip[a[i]] = 1 }
    !($0 in skip)'
}

pr_view() {
  gh pr view "$1" --json state,isDraft,mergeable,mergeStateStatus,headRefOid,baseRefName,statusCheckRollup 2>/dev/null
}

cmd_record() {
  local json state base head failed fp tmp hold
  task_arg "${1:-}"
  github_url_arg "${2:-}"
  [ "$#" -eq 2 ] || die "usage: fm-merge-word.sh record <task-id> <pr-url>" 2
  [ -d "$STATE" ] || die "no state directory at $STATE"
  control_lock
  fm_pr_metadata_identity_parse "$STATE/$ID.meta" && [ "$FM_PR_META_URL" = "$URL" ] \
    || die "task $ID's metadata does not name $URL as its pull request"
  fm_pr_url_parse "$URL"
  hold=$(hold_status)
  case "$hold" in
    0) die "task $ID is still held for the captain; record the captain's merge word with fm-captain-hold.sh answer --release first" ;;
    1|3) ;;
    *) die "could not determine whether task $ID is held for the captain" 3 ;;
  esac
  json=$(pr_view "$URL") || die "could not read $URL" 3
  state=$(printf '%s' "$json" | jq -r '.state // ""')
  head=$(printf '%s' "$json" | jq -r '.headRefOid // ""')
  base=$(printf '%s' "$json" | jq -r '.baseRefName // ""')
  [ "$state" = OPEN ] || die "$URL is $state, not open"
  base_valid "$base" || die "could not read the base branch of $URL" 3
  fm_pr_head_valid "$head" || die "could not read the head of $URL" 3
  failed=$(settled_red "$json") || die "could not read the checks of $URL" 3
  [ -z "$failed" ] || die "$URL has failing checks at head $head ($(printf '%s' "$failed" | paste -sd, -)); a settled red with no pending re-run needs a new merge word after its re-test; record again once a re-run is queued"
  fp=$(fingerprint "$head") || die "could not fingerprint $URL at head $head" 3
  umask 077
  tmp=$(mktemp "$STATE/.fm-merge-word.XXXXXX")
  printf '%s\n%s\n%s\n%s\n%s\n%s\n' "$RECORD_VERSION" "$URL" "$base" "$head" "$fp" "$(date +%s)" > "$tmp"
  chmod 0600 "$tmp"
  mv -f -- "$tmp" "$RECORD"
  if ! arm_watch; then
    rm -f -- "$RECORD"
    die "could not arm the merge watch for $URL; the word was not recorded"
  fi
  printf '%s\n' "$head"
}

arm_watch() {
  "$SCRIPT_DIR/fm-procevent-when.sh" retire "$WATCH" >/dev/null 2>&1 || true
  "$SCRIPT_DIR/fm-procevent-when.sh" arm "$WATCH" --interval 60 --stable 2 --error-budget 5 \
    --condition "$SCRIPT_DIR/fm-merge-word.sh" ready "$ID" \
    --action "$SCRIPT_DIR/fm-merge-word.sh" land "$ID" >/dev/null
}

cmd_rearm() {
  task_arg "${1:-}"
  [ "$#" -eq 1 ] || die "usage: fm-merge-word.sh rearm <task-id>" 2
  read_record || die "no valid merge word is recorded for task $ID"
  arm_watch || die "could not arm the merge watch for $REC_URL"
  printf '%s\n' "$REC_HEAD"
}

cmd_ready() {
  local json state draft mergeable merge_state base head failed red fp hold
  task_arg "${1:-}"
  if [ -f "$RECORD" ] && [ ! -L "$RECORD" ] && [ "$(sed -n 1p "$RECORD")" = "$LAPSED_VERSION" ]; then
    printf 'lapsed: %s\n' "$(sed -n 2p "$RECORD")" >&2
    exit 2
  fi
  read_record || { printf 'lapsed: no valid merge word is recorded for task %s\n' "$ID" >&2; exit 2; }
  hold=$(hold_status)
  case "$hold" in
    0) lapse "task $ID was held for the captain again" ;;
    1|3) ;;
    *) exit 3 ;;
  esac
  json=$(pr_view "$REC_URL") || exit 3
  state=$(printf '%s' "$json" | jq -r '.state // ""') || exit 3
  draft=$(fm_pr_json_draft_state "$json")
  mergeable=$(printf '%s' "$json" | jq -r '.mergeable // ""') || exit 3
  merge_state=$(printf '%s' "$json" | jq -r '.mergeStateStatus // ""') || exit 3
  head=$(printf '%s' "$json" | jq -r '.headRefOid // ""') || exit 3
  base=$(printf '%s' "$json" | jq -r '.baseRefName // ""') || exit 3
  case "$state" in
    OPEN) ;;
    MERGED) lapse "the pull request is already merged" ;;
    CLOSED) lapse "the pull request is closed" ;;
    *) exit 3 ;;
  esac
  fm_pr_head_valid "$head" || exit 3
  base_valid "$base" || exit 3
  [ "$base" = "$REC_BASE" ] || lapse "the pull request now targets $base, not the approved base branch $REC_BASE"
  failed=$(settled_red "$json") || exit 3
  [ -z "$failed" ] || lapse "check $(printf '%s' "$failed" | paste -sd, -) failed at head $head"
  if [ "$head" != "$REC_HEAD" ]; then
    [ "$REC_FINGERPRINT" != - ] || lapse "the head moved from $REC_HEAD to $head and the approved content has no fingerprint"
    fp=$(fingerprint "$head") || exit 3
    [ "$fp" = "$REC_FINGERPRINT" ] || lapse "head $head changes content beyond a rebase of approved head $REC_HEAD"
  fi
  if [ "$mergeable" = CONFLICTING ] || [ "$merge_state" = BEHIND ] || [ "$merge_state" = DIRTY ]; then
    printf 'needs update: %s is %s (%s) at head %s; update the branch, then run fm-merge-word.sh rearm %s\n' \
      "$REC_URL" "$merge_state" "$mergeable" "$head" "$ID" >&2
    exit 4
  fi
  [ "$draft" = false ] || exit 1
  red=$(github_checks_not_green "$json") || exit 3
  [ -z "$red" ] || exit 1
  [ "$mergeable" = MERGEABLE ] || exit 1
  case "$merge_state" in
    CLEAN|UNSTABLE|HAS_HOOKS) exit 0 ;;
    *) exit 1 ;;
  esac
}

cmd_verify() {
  local head base fp
  task_arg "${1:-}"
  github_url_arg "${2:-}"
  head=${3:-}
  base=${4:-}
  [ "$#" -eq 4 ] || die "usage: fm-merge-word.sh verify <task-id> <pr-url> <head-sha> <base-branch>" 2
  fm_pr_head_valid "$head" || die "invalid head sha" 2
  base_valid "$base" || die "invalid base branch" 2
  read_record || die "no valid merge word is recorded for task $ID"
  [ "$REC_URL" = "$URL" ] || die "the merge word recorded for task $ID names $REC_URL, not $URL"
  [ "$base" = "$REC_BASE" ] || die "$URL now targets $base, not the approved base branch $REC_BASE"
  [ "$head" = "$REC_HEAD" ] && return 0
  [ "$REC_FINGERPRINT" != - ] || die "head $head is not the approved head $REC_HEAD, and the approved content has no fingerprint"
  fp=$(fingerprint "$head") || die "could not fingerprint $URL at head $head" 3
  [ "$fp" = "$REC_FINGERPRINT" ] || die "head $head changes content beyond a rebase of approved head $REC_HEAD"
}

cmd_land() {
  task_arg "${1:-}"
  read_record || die "no valid merge word is recorded for task $ID"
  exec "$SCRIPT_DIR/fm-pr-merge.sh" "$ID" "$REC_URL" --merge-word
}

cmd_clear() {
  local retire=false locked=false
  task_arg "${1:-}"
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --retire) retire=true ;;
      --lock-held) locked=true ;;
      *) die "usage: fm-merge-word.sh clear <task-id> [--retire] [--lock-held]" 2 ;;
    esac
    shift
  done
  [ "$locked" = true ] || control_lock
  rm -f -- "$RECORD"
  [ "$retire" = false ] || "$SCRIPT_DIR/fm-procevent-when.sh" retire "$WATCH"
}

sub=${1:-}
[ "$#" -gt 0 ] && shift
case "$sub" in
  record) cmd_record "$@" ;;
  ready) cmd_ready "$@" ;;
  rearm) cmd_rearm "$@" ;;
  verify) cmd_verify "$@" ;;
  land) cmd_land "$@" ;;
  clear) cmd_clear "$@" ;;
  *) usage >&2; exit 2 ;;
esac
