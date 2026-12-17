#!/usr/bin/env bash
# Review owned native commitments and accept an owned direct Pi, OMP, or
# Claude commitment.
# Usage: fm-commitment-review.sh scan|ready|needed
#        fm-commitment-review.sh intake <task-id> <request-ref> [content-sha256]
#        fm-commitment-review.sh accept-intake <task-id> [request-ref]
#        fm-commitment-review.sh validate-intake <task-id> <request-ref> <content-sha256>
#        fm-commitment-review.sh validate-owner <generation>
#        fm-commitment-review.sh show-target <task-id>
#        fm-commitment-review.sh cancel <task-id> <session> <generation> <binding-request-ref>
#        fm-commitment-review.sh intake-revoke < <exact-v1-tuple>
#        fm-commitment-review.sh report-failure <scan-status>
#        fm-commitment-review.sh record-ack <task-id> <fingerprint>
#        fm-commitment-review.sh audit [--scheduled]
# A successful main or branch wake-queue ACK records an owner-only receipt in
# state/.commitment-review-acks; the 300-second follow-up interval starts from
# that receipt. A pending, unconsumed queue row remains one pending notice.
# The watcher publishes a deduplicated check wake for a scan failure episode;
# the next healthy scan clears its failure marker. The scan subprocess has one
# cumulative deadline, capped at 180 seconds.
# Optional Linux scan evidence: an owner-only regular
# state/.commitment-review-diagnostic-enable of at most 4096 bytes with exactly
# three lines (v1, task=<enrolled-id>, task=<other-enrolled-id>) selects two
# distinct native commitments; the producer validates enrollment during its
# existing scan. Malformed, unenrolled, or disabled selections publish nothing.
# Scan writes at most 16 bounded decision lines to the owner-only regular
# state/.commitment-review-diagnostic; no task bodies or extra row reads are
# retained, and disabled or unsafe output cannot change queue decisions.
# The scan budget is 180 seconds and an unchanged notification is due for
# re-review after 300 seconds, not guaranteed delivery at 300 seconds.
# On a non-markdown backend the change snapshot cannot track the backing
# store, so scans are bounded by that same 180-second review interval:
# reopen detection can lag up to one interval past the previous scan. `needed`
# stays conservative there: with no trackable snapshot, an enrollment keeps
# counting as supervision need until it is cancelled or the backend becomes
# trackable, even after a scan observed its task done.
# `needed` is the supervision-need predicate: it exits 0 while an enrollment
# may still need review and 1 only when there is no enrollment, the backlog is
# manual, or a full scan on a trackable backend proved every bound native task
# done with the native snapshot unchanged, no scan resumable, and the marker
# recording active=0. An unreadable ledger, snapshot, or marker stays
# conservative at 0.
# tests/fm-commitment-followup.test.sh exercises those scan decisions.
# `accept-intake` is the supported enrollment command for this home's owner:
# it proves the caller owns the session lock exactly as intake/cancel do,
# refuses a manual backlog backend and unsafe state or ledger paths, generates
# a v4 request reference unless one is supplied, hashes the exact target row
# show-target prints (the row text including its final newline), writes the
# one-line v1 acceptance tuple owner-only and atomically, and immediately runs
# `intake`. Run it only on the captain's explicit instruction: a task worker
# (FM_TASK_ID set), a secondmate home (a .fm-secondmate-home marker), and any
# process that does not own this home's lock are refused. `intake` and `cancel`
# enforce the same role and owner checks, and `cancel` retires an enrollment
# under the same owner proof.
# Reminder back-off is per commitment and evidence-driven. Strong evidence (repo
# HEAD changed, or the content of an already-declared artifact changed; adding
# or renaming a declaration is a new baseline, not progress) and action
# evidence (an outbound delivery naming the task after the last reminder, a
# spawn record, or a native state, held, blocked, blockers or priority change)
# reset the cycle to 300 seconds. Native changes are action rather than a
# smaller step because a task update or a decision raised after a reminder is
# what the cadence must answer quickly. A reminder that fires with neither
# triples the cycle, up to 86400 seconds; back-off happens only at firing, so
# scan cadence cannot drive it.
# Status lines, progress and heartbeat and turn markers, mtimes, and free-text
# bodies are never evidence. A commitment that is done, held, blocked, or
# otherwise ineligible loses its cycle state and restarts at 300 seconds when it
# returns. A reminder that fires at the cap sends one Discord blocker per
# commitment and UTC day through the reviewed sender. That sender is the
# optional external command named by FM_COMMITMENT_DISCORD_SENDER, invoked as
# `send --kind blocker --key <key>` with the message on stdin (a .mjs file runs
# under node); without it no notice is sent and the cap event is still recorded
# in the decision log. Decisions are appended to
# state/.commitment-reminder/decisions.log when a reminder fires or evidence
# changes the cycle; quiet scans are not logged. `audit` prunes those logs past
# 30 days, summarizes the last 7 into data/commitment-audit/, and files findings
# only for anomalies; a never-left-none commitment that is no longer enrolled,
# or whose native row is unreadable, done, held, or blocked, is recorded as an
# audit skip instead. A failed audit records no success, so the watcher retries
# it within an hour. A manual backlog backend (whose definition
# docs/configuration.md owns) makes scan, ready, and audit inert, makes needed
# exit nonzero, and refuses show-target, accept-intake, intake, and
# validate-intake.
set -eu
export LC_ALL=C
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
ACCEPTANCE="$STATE/.commitment-intake-acceptance"
LEDGER="$DATA/commitments.md"
LOCK="$DATA/.commitments.lock"
MARKER="$STATE/.commitment-review"
PROGRESS="$STATE/.commitment-review-progress"
FAILURE_MARKER="$STATE/.commitment-review-failure"
ACK_DIR="$STATE/.commitment-review-acks"
REVIEW_SECS=180
FOLLOWUP_SECS=300
REMINDER_MIN_SECS=300
REMINDER_MAX_SECS=86400
REMINDER_STATE_DIR="$STATE/.commitment-reminder"
REMINDER_DECISION_LOG="$REMINDER_STATE_DIR/decisions.log"
REMINDER_FAILURE_LOG="$REMINDER_STATE_DIR/scan-failures.log"
REMINDER_AUDIT_WINDOW_SECS=604800
REMINDER_LOG_RETENTION_SECS=2592000
DIAGNOSTIC_ENABLE="$STATE/.commitment-review-diagnostic-enable"
DIAGNOSTIC_OUTPUT="$STATE/.commitment-review-diagnostic"
DIAGNOSTIC_MAX_LINES=16
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

# Portable file metadata and clock formatting. GNU stat(1) spells fields with
# -c and GNU date(1) with -d; the BSD tools macOS ships spell them -f and -r.
# firstmate supports both, so pick the form once by platform rather than
# letting a missing field read as an unset permission or an empty timestamp.
if [ "$(uname 2>/dev/null)" = Darwin ]; then
  stat_mode() { /usr/bin/stat -f %Lp "$1" 2>/dev/null; }
  stat_uid() { /usr/bin/stat -f %u "$1" 2>/dev/null; }
  stat_links() { /usr/bin/stat -f %l "$1" 2>/dev/null; }
  stat_size() { /usr/bin/stat -f %z "$1" 2>/dev/null; }
  stat_mtime() { /usr/bin/stat -f %m "$1" 2>/dev/null; }
else
  stat_mode() { stat -c %a "$1" 2>/dev/null; }
  stat_uid() { stat -c %u "$1" 2>/dev/null; }
  stat_links() { stat -c %h "$1" 2>/dev/null; }
  stat_size() { stat -c %s "$1" 2>/dev/null; }
  stat_mtime() { stat -c %Y "$1" 2>/dev/null; }
fi

hash_sha256() {
  local result digest
  if command -v sha256sum >/dev/null 2>&1; then
    result=$(printf '%s' "$1" | sha256sum) || return 1
  elif command -v shasum >/dev/null 2>&1; then
    result=$(printf '%s' "$1" | shasum -a 256) || return 1
  else
    return 1
  fi
  digest=${result%% *}
  [[ "$digest" =~ ^[a-f0-9]{64}$ ]] || return 1
  printf '%s\n' "$digest"
}
home_hash() {
  local digest
  digest=$(hash_sha256 "$FM_HOME|$STATE") || return 1
  printf '%s\n' "${digest:0:32}"
}
reminder_state_file() {  # <task-id>
  printf '%s/%s.state' "$REMINDER_STATE_DIR" "$1"
}
reminder_log_file() {  # <task-id>
  printf '%s/%s.log' "$REMINDER_STATE_DIR" "$1"
}
reminder_dir_valid() {
  [ ! -L "$REMINDER_STATE_DIR" ] && { [ ! -e "$REMINDER_STATE_DIR" ] || [ -d "$REMINDER_STATE_DIR" ]; }
}
ensure_reminder_dir() {
  reminder_dir_valid || return 1
  if [ ! -d "$REMINDER_STATE_DIR" ]; then
    (umask 077; mkdir -p "$REMINDER_STATE_DIR") || return 1
  fi
  [ "$(stat_mode "$REMINDER_STATE_DIR" 2>/dev/null || true)" = 700 ] || chmod 700 "$REMINDER_STATE_DIR" || return 1
  [ "$(stat_uid "$REMINDER_STATE_DIR" 2>/dev/null || true)" = "$(id -u)" ] || return 1
}
reminder_private_file_path() {  # <path>
  [ ! -L "$1" ] && { [ ! -e "$1" ] || [ -f "$1" ]; } || return 1
  [ ! -e "$1" ] || { [ "$(stat_mode "$1" 2>/dev/null || true)" = 600 ] && [ "$(stat_uid "$1" 2>/dev/null || true)" = "$(id -u)" ]; }
}
reminder_append_line() {  # <file> <line>
  local file=$1 line=$2
  ensure_reminder_dir || return 1
  [ ! -L "$file" ] && { [ ! -e "$file" ] || [ -f "$file" ]; } || return 1
  if [ ! -e "$file" ]; then
    (umask 077; : > "$file") || return 1
    chmod 600 "$file" || return 1
  fi
  [ "$(stat_mode "$file" 2>/dev/null || true)" = 600 ] || return 1
  [ "$(stat_uid "$file" 2>/dev/null || true)" = "$(id -u)" ] || return 1
  printf '%s\n' "$line" >> "$file"
}
commitment_state_get() {  # <file> <key> <default>
  local file=$1 key=$2 default=$3 value
  [ -f "$file" ] && [ ! -L "$file" ] || { printf '%s\n' "$default"; return 0; }
  value=$(sed -n "s/^$key=//p" "$file" | tail -1 || true)
  [ -n "$value" ] || value=$default
  printf '%s\n' "$value"
}
load_commitment_state() {  # <task-id>
  local file
  CS_EXISTS=0
  CS_INTERVAL=300
  CS_CYCLE_INTERVAL=300
  CS_ANCHOR_AT=0
  CS_LAST_REMINDER_AT=0
  CS_STILL_SINCE=0
  CS_LAST_DECISION_AT=0
  CS_REPO_HEAD=-
  CS_ARTIFACTS=-
  CS_ARTIFACTS_PATHS=-
  CS_ACTION_SEEN=-
  CS_SPAWN_SEEN=-
  CS_CAP_NOTICE_DAY=-
  CS_STRUCT_STATE=
  CS_STRUCT_HELD=
  CS_STRUCT_BLOCKED=
  CS_STRUCT_BLOCKERS=
  CS_STRUCT_PRIORITY=
  file=$(reminder_state_file "$1")
  if [ -f "$file" ] && [ ! -L "$file" ]; then
    CS_EXISTS=1
    CS_INTERVAL=$(commitment_state_get "$file" interval 300)
    CS_CYCLE_INTERVAL=$(commitment_state_get "$file" cycle_interval "$CS_INTERVAL")
    CS_ANCHOR_AT=$(commitment_state_get "$file" anchor_at 0)
    CS_LAST_REMINDER_AT=$(commitment_state_get "$file" last_reminder_at 0)
    CS_STILL_SINCE=$(commitment_state_get "$file" still_since 0)
    CS_LAST_DECISION_AT=$(commitment_state_get "$file" last_decision_at 0)
    CS_REPO_HEAD=$(commitment_state_get "$file" repo_head -)
    CS_ARTIFACTS=$(commitment_state_get "$file" artifacts -)
    CS_ARTIFACTS_PATHS=$(commitment_state_get "$file" artifacts_paths -)
    CS_ACTION_SEEN=$(commitment_state_get "$file" action_seen -)
    CS_SPAWN_SEEN=$(commitment_state_get "$file" spawn_seen -)
    CS_CAP_NOTICE_DAY=$(commitment_state_get "$file" cap_notice_day -)
    CS_STRUCT_STATE=$(commitment_state_get "$file" struct_state '')
    CS_STRUCT_HELD=$(commitment_state_get "$file" struct_held '')
    CS_STRUCT_BLOCKED=$(commitment_state_get "$file" struct_blocked '')
    CS_STRUCT_BLOCKERS=$(commitment_state_get "$file" struct_blockers '')
    CS_STRUCT_PRIORITY=$(commitment_state_get "$file" struct_priority '')
  fi
}
write_commitment_state() {  # <task-id>
  local id=$1 file tmp
  file=$(reminder_state_file "$id")
  ensure_reminder_dir || return 1
  [ ! -L "$file" ] && { [ ! -e "$file" ] || [ -f "$file" ]; } || return 1
  tmp=$(umask 077; mktemp "$REMINDER_STATE_DIR/.state.XXXXXX") || return 1
  if ! {
    printf 'version=1\n'
    printf 'interval=%s\n' "$CS_INTERVAL"
    printf 'cycle_interval=%s\n' "$CS_CYCLE_INTERVAL"
    printf 'anchor_at=%s\n' "$CS_ANCHOR_AT"
    printf 'last_reminder_at=%s\n' "$CS_LAST_REMINDER_AT"
    printf 'still_since=%s\n' "$CS_STILL_SINCE"
    printf 'last_decision_at=%s\n' "$CS_LAST_DECISION_AT"
    printf 'repo_head=%s\n' "$CS_REPO_HEAD"
    printf 'artifacts=%s\n' "$CS_ARTIFACTS"
    printf 'artifacts_paths=%s\n' "$CS_ARTIFACTS_PATHS"
    printf 'action_seen=%s\n' "$CS_ACTION_SEEN"
    printf 'spawn_seen=%s\n' "$CS_SPAWN_SEEN"
    printf 'cap_notice_day=%s\n' "$CS_CAP_NOTICE_DAY"
    printf 'struct_state=%s\n' "$CS_STRUCT_STATE"
    printf 'struct_held=%s\n' "$CS_STRUCT_HELD"
    printf 'struct_blocked=%s\n' "$CS_STRUCT_BLOCKED"
    printf 'struct_blockers=%s\n' "$CS_STRUCT_BLOCKERS"
    printf 'struct_priority=%s\n' "$CS_STRUCT_PRIORITY"
  } > "$tmp" || ! chmod 600 "$tmp" || ! mv -f "$tmp" "$file"; then
    rm -f "$tmp"
    return 1
  fi
}
forget_cadence() {  # <task-id>: an ineligible commitment restarts at the fast cadence when it returns
  local file
  reminder_dir_valid || return 1
  file=$(reminder_state_file "$1")
  [ -e "$file" ] || [ -L "$file" ] || return 0
  rm -f -- "$file"
}
log_decision() {  # <id> <ts> <iso> <tier> <evidence> <previous> <next> <fired> <cap>
  local line
  line=$(printf 'ts=%s iso=%s id=%s tier=%s evidence=%s previous=%s next=%s fired=%s cap=%s' \
    "$2" "$3" "$1" "$4" "$5" "$6" "$7" "$8" "$9")
  reminder_append_line "$REMINDER_DECISION_LOG" "$line" || return 1
  reminder_append_line "$(reminder_log_file "$1")" "$line" || return 1
}
epoch_iso() {  # <epoch>
  date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || printf '%s' "$1"
}
epoch_day() {  # <epoch> -> YYYYMMDD (or UTC day number on hosts without a usable date)
  local day
  day=$(date -u -d "@$1" +%Y%m%d 2>/dev/null || date -u -r "$1" +%Y%m%d 2>/dev/null || true)
  case "$day" in [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) printf '%s\n' "$day" ;; *) printf '%s\n' "$(( $1 / 86400 ))" ;; esac
}
epoch_date() {  # <epoch> -> YYYY-MM-DD
  date -u -d "@$1" +%Y-%m-%d 2>/dev/null \
    || date -u -r "$1" +%Y-%m-%d 2>/dev/null \
    || printf '%s' "$1"
}
utc_date_epoch() {  # <YYYY-MM-DD>
  date -u -d "$1" +%s 2>/dev/null || date -u -j -f %Y-%m-%d "$1" +%s 2>/dev/null
}
utc_date_canonical() {  # <YYYY-MM-DD>
  date -u -d "$1" +%Y-%m-%d 2>/dev/null || date -u -j -f %Y-%m-%d "$1" +%Y-%m-%d 2>/dev/null
}
file_sha256() {  # <path>
  local path=$1 result digest
  [ -f "$path" ] && [ -r "$path" ] || { printf 'absent\n'; return 0; }
  if command -v sha256sum >/dev/null 2>&1; then
    result=$(sha256sum "$path" 2>/dev/null) || { printf 'unreadable\n'; return 0; }
  elif command -v shasum >/dev/null 2>&1; then
    result=$(shasum -a 256 "$path" 2>/dev/null) || { printf 'unreadable\n'; return 0; }
  else
    printf 'unavailable\n'
    return 0
  fi
  digest=${result%% *}
  [[ "$digest" =~ ^[a-f0-9]{64}$ ]] || { printf 'unreadable\n'; return 0; }
  printf '%s\n' "$digest"
}
repo_dir_is_git() {
  [ -n "$1" ] && [ -d "$1" ] && git -C "$1" rev-parse --is-inside-work-tree >/dev/null 2>&1
}
resolve_task_repo_dir() {  # <id> <repo-field> <body>
  local id=$1 repo=$2 body=$3 meta="$STATE/$1.meta" value line candidate
  if [ -f "$meta" ] && [ ! -L "$meta" ]; then
    for key in worktree project; do
      value=$(sed -n "s/^$key=//p" "$meta" | tail -1 || true)
      if repo_dir_is_git "$value"; then printf '%s\n' "$value"; return 0; fi
    done
  fi
  while IFS= read -r line; do
    case "$line" in
      Repo:*|Repository:*|Worktree:*|Project:*) ;;
      *) continue ;;
    esac
    value=${line#*:}
    value=${value#"${value%%[![:space:]]*}"}
    value=${value%"${value##*[![:space:]]}"}
    if repo_dir_is_git "$value"; then printf '%s\n' "$value"; return 0; fi
  done <<< "$body"
  if [ -n "$repo" ] && [ "$repo" != - ]; then
    for candidate in "$repo" "$FM_HOME/$repo" "$FM_HOME/projects/$repo" "$(dirname "$FM_HOME")/projects/$repo"; do
      if repo_dir_is_git "$candidate"; then printf '%s\n' "$candidate"; return 0; fi
    done
    case "$repo" in
      firstmate|"$(basename "$FM_HOME")")
        for candidate in "$FM_HOME" "${FM_ROOT_OVERRIDE:-}" "$SCRIPT_DIR/.."; do
          if repo_dir_is_git "$candidate"; then printf '%s\n' "$candidate"; return 0; fi
        done
        ;;
    esac
  fi
  printf '\n'
}
task_repo_head() {  # <id> <repo-field> <body>
  local dir head
  dir=$(resolve_task_repo_dir "$1" "$2" "$3")
  if [ -z "$dir" ]; then printf -- '-\n'; return 0; fi
  head=$(git -C "$dir" rev-parse HEAD 2>/dev/null | tr -d '\r\n' || true)
  [ -n "$head" ] || head=-
  printf '%s\n' "$head"
}
artifact_paths_for_task() {  # <id> <body>
  local id=$1 body=$2 meta="$STATE/$1.meta" line value path
  local -a parts
  while IFS= read -r line; do
    case "$line" in
      Artifact:*|Artifacts:*|"Artifact path":*|"Artifact paths":*|"Declared artifact":*|"Declared artifacts":*)
        value=${line#*:}
        IFS=',;' read -r -a parts <<< "$value"
        for path in "${parts[@]}"; do
          path=${path#"${path%%[![:space:]]*}"}
          path=${path%"${path##*[![:space:]]}"}
          path=${path#\"}; path=${path%\"}
          path=${path#\`}; path=${path%\`}
          [ -n "$path" ] && printf '%s\n' "$path"
        done
        ;;
      artifact=*|artifacts=*)
        value=${line#*=}
        IFS=',;' read -r -a parts <<< "$value"
        for path in "${parts[@]}"; do
          path=${path#"${path%%[![:space:]]*}"}
          path=${path%"${path##*[![:space:]]}"}
          [ -n "$path" ] && printf '%s\n' "$path"
        done
        ;;
    esac
  done <<< "$body"
  if [ -f "$meta" ] && [ ! -L "$meta" ]; then
    while IFS= read -r line; do
      case "$line" in
        artifact=*|artifacts=*)
          value=${line#*=}
          IFS=',;' read -r -a parts <<< "$value"
          for path in "${parts[@]}"; do
            path=${path#"${path%%[![:space:]]*}"}
            path=${path%"${path##*[![:space:]]}"}
            [ -n "$path" ] && printf '%s\n' "$path"
          done
          ;;
      esac
    done < "$meta"
  fi
}
artifact_snapshot() {  # <id> <body> <base-dir>
  local id=$1 body=$2 base=$3 path resolved hash lines='' paths='' paths_digest contents_digest
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    case "$path" in
      /*) resolved=$path ;;
      *) if [ -n "$base" ]; then resolved="$base/$path"; else resolved="$FM_HOME/$path"; fi ;;
    esac
    hash=$(file_sha256 "$resolved")
    lines="${lines}${path}=${hash}"$'\n'
    paths="${paths}${path}"$'\n'
  done <<< "$(artifact_paths_for_task "$id" "$body")"
  if [ -z "$lines" ]; then
    printf -- '-\n'
    return 0
  fi
  # Two digests, so a declaration change stays distinguishable from a content
  # change: the path set is the baseline, and only a changed hash of a path that
  # was already declared is progress.
  paths_digest=$(hash_sha256 "$(printf '%s' "$paths" | sort -u)") || paths_digest=unavailable
  contents_digest=$(hash_sha256 "$(printf '%s' "$lines" | sort -u)") || contents_digest=unavailable
  printf '%s %s\n' "$paths_digest" "$contents_digest"
}
message_names_task() {  # <file> <task-id>
  local file=$1 id=$2
  awk -v id="$id" '
    function has_token(s, token,   pos, p, before, after, n) {
      n = length(token); pos = 1
      while ((p = index(substr(s, pos), token)) > 0) {
        p = pos + p - 1
        before = (p > 1) ? substr(s, p - 1, 1) : ""
        after = substr(s, p + n, 1)
        if (before !~ /[A-Za-z0-9._-]/ && after !~ /[A-Za-z0-9._-]/) return 1
        pos = p + 1
      }
      return 0
    }
    /^schema=/ || /^at=/ || /^delivery=/ { next }
    { if (has_token($0, id)) { found = 1; exit } }
    END { exit !found }
  ' "$file"
}
action_snapshot_for_task() {  # <id> <last-reminder-epoch>
  local id=$1 last=$2 f at at_epoch sig lines='' digest rel inbox base
  for f in "$STATE"/*.inbox/*.msg "$STATE"/*.inbox/handled/*.msg; do
    [ -e "$f" ] || continue
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    at=$(sed -n 's/^at=//p' "$f" | head -1 || true)
    [ -n "$at" ] || continue
    at_epoch=$(fm_utc_iso_to_epoch "$at" 2>/dev/null || true)
    [ -n "$at_epoch" ] || continue
    [ "$at_epoch" -gt "$last" ] || continue
    message_names_task "$f" "$id" || continue
    # A worker acknowledges a message by moving it into handled/, so the inbox
    # directory and basename identify one delivery across that move; the full
    # path would count the acknowledgement itself as a new delivery.
    rel=${f#"$STATE"/}
    inbox=${rel%%/*}
    base=${rel##*/}
    sig="$inbox/$base|$at_epoch|$(file_sha256 "$f")"
    lines="${lines}${sig}"$'\n'
  done
  if [ -z "$lines" ]; then
    printf -- '-\n'
    return 0
  fi
  digest=$(hash_sha256 "$(printf '%s' "$lines" | sort -u)") || { printf 'unavailable\n'; return 0; }
  printf '%s\n' "$digest"
}
spawn_snapshot_for_task() {  # <id>
  local meta="$STATE/$1.meta" value
  if [ ! -f "$meta" ] || [ -L "$meta" ]; then printf -- '-\n'; return 0; fi
  value=$(sed -n 's/^spawn_gen=//p' "$meta" | tail -1 || true)
  [ -n "$value" ] || value=$(sed -n 's/^window=//p' "$meta" | tail -1 || true)
  [ -n "$value" ] || value=present
  printf '%s\n' "$value"
}
discord_send_blocker() {  # <key> <message>
  local key=$1 message=$2 sender node
  sender=${FM_COMMITMENT_DISCORD_SENDER:-}
  [ -n "$sender" ] || return 1
  node=${FM_COMMITMENT_NODE_BIN:-${FM_TEST_NODE_BIN:-$(command -v node 2>/dev/null || true)}}
  if [ -x "$sender" ] && [ "${sender%.mjs}" = "$sender" ]; then
    printf '%s\n' "$message" | "$sender" send --kind blocker --key "$key"
  else
    [ -n "$node" ] || return 1
    printf '%s\n' "$message" | "$node" "$sender" send --kind blocker --key "$key"
  fi
}
send_cap_blocker() {  # <id> <still-seconds> <now>
  local id=$1 still=$2 now=$3 day digest key hours message
  # No configured sender is not a delivery failure: the cap event is already in
  # the decision log, and inventing a discord_failed audit anomaly every day
  # for a home that never configured Discord would bury the real ones.
  [ -n "${FM_COMMITMENT_DISCORD_SENDER:-}" ] || return 0
  day=$(epoch_day "$now")
  digest=$(hash_sha256 "$id") || return 1
  key="commitment-cap-${digest:0:16}-${day}"
  hours=$((still / 3600))
  [ "$hours" -ge 1 ] || hours=0
  message="Commitment ${id} has been still for ${hours} hours with no observable progress and may need unblocking."
  if discord_send_blocker "$key" "$message" >/dev/null 2>&1; then
    return 0
  fi
  reminder_append_line "$REMINDER_FAILURE_LOG" "ts=$now kind=discord_failed id=$id key=$key" || true
  return 1
}
send_cap_notices() {  # <id<TAB>still-seconds<TAB>now lines collected under the wake-queue lock>
  local id still now
  while IFS=$'\t' read -r id still now; do
    [ -n "$id" ] || continue
    send_cap_blocker "$id" "$still" "$now" || true
  done <<< "$1"
  return 0
}
marker_age() {
  local now mtime
  [ -f "$MARKER" ] && [ ! -L "$MARKER" ] || { printf '999999\n'; return; }
  mtime=$(stat_mtime "$MARKER" || true)
  now=$(date +%s)
  [[ "$mtime" =~ ^[0-9]+$ && "$now" =~ ^[0-9]+$ && "$now" -ge "$mtime" ]] || { printf '999999\n'; return; }
  printf '%s\n' "$((now - mtime))"
}
write_marker() {
  local snapshot=$1 observations=$2 active_native=$3 native_failure=$4 tmp
  [ ! -L "$MARKER" ] && { [ ! -e "$MARKER" ] || [ -f "$MARKER" ]; } || return 1
  tmp=$(mktemp "$STATE/.commitment-review.XXXXXX") || return 1
  if ! { printf 'snapshot_hash=%s\nactive=%s\nnative_failure=%s\n' "$snapshot" "$active_native" "$native_failure"; [ -z "$observations" ] || printf '%s\n' "$observations"; } > "$tmp" \
      || ! chmod 600 "$tmp" || ! mv -f "$tmp" "$MARKER"; then
    rm -f "$tmp"
    return 1
  fi
}
marker_matches() {
  [ -f "$MARKER" ] && [ ! -L "$MARKER" ] && grep -Fxq "snapshot_hash=$1" "$MARKER"
}
DIAGNOSTIC_IDS=
DIAGNOSTIC_ROWS=
DIAGNOSTIC_MARKER_AGE=not_evaluated
DIAGNOSTIC_MARKER_MATCH=not_evaluated
DIAGNOSTIC_DUE_SCAN=not_evaluated
diagnostic_select() {  # <enrolled-ids>
  local enrolled=$1 line id count=0 first='' second='' content size
  DIAGNOSTIC_IDS=
  [ -f "$DIAGNOSTIC_ENABLE" ] && [ ! -L "$DIAGNOSTIC_ENABLE" ] || return 0
  [ "$(stat_mode "$DIAGNOSTIC_ENABLE" 2>/dev/null || true)" = 600 ] || return 0
  [ "$(stat_uid "$DIAGNOSTIC_ENABLE" 2>/dev/null || true)" = "$(id -u)" ] || return 0
  [ "$(stat_links "$DIAGNOSTIC_ENABLE" 2>/dev/null || true)" = 1 ] || return 0
  size=$(stat_size "$DIAGNOSTIC_ENABLE" 2>/dev/null) || return 0
  case "$size" in ''|*[!0-9]*) return 0 ;; esac
  [ "${#size}" -le 4 ] && [ "$size" -le 4096 ] || return 0
  content=$(head -c 4097 "$DIAGNOSTIC_ENABLE" 2>/dev/null || true; printf '\001') 2>/dev/null
  content=${content%$'\001'}
  [ "${#content}" -eq "$size" ] || return 0
  content=${content%$'\n'}
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      v1) [ "$count" -eq 0 ] || return 0; count=1 ;;
      task=[A-Za-z0-9._-]*)
        [ "$count" -eq 1 ] || return 0
        id=${line#task=}
        case " $first $second " in *" $id "*) return 0 ;; esac
        if [ -z "$first" ]; then first=$id; elif [ -z "$second" ]; then second=$id; else return 0; fi
        ;;
      *) return 0 ;;
    esac
  done <<< "$content"
  [ "$count" -eq 1 ] && [ -n "$first" ] && [ -n "$second" ] || return 0
  printf '%s\n' "$enrolled" | grep -Fxq -- "$first" || return 0
  printf '%s\n' "$enrolled" | grep -Fxq -- "$second" || return 0
  DIAGNOSTIC_IDS="$first $second"
}
diagnostic_selected() {  # <task-id>
  case " $DIAGNOSTIC_IDS " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}
diagnostic_set() {  # <task-id> <complete sanitized record>
  local id=$1 record=$2 line retained=''
  diagnostic_selected "$id" || return 0
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in "task=$id "*) ;; *) retained="${retained:+$retained$'\n'}$line" ;; esac
  done <<< "$DIAGNOSTIC_ROWS"
  DIAGNOSTIC_ROWS="${retained:+$retained$'\n'}$record"
}
diagnostic_outcome() {  # <task-id> <pending-state> <outcome>
  local id=$1 pending_state=$2 outcome=$3 line record='' before after
  diagnostic_selected "$id" || return 0
  while IFS= read -r line; do
    case "$line" in "task=$id "*) record=$line; break ;; esac
  done <<< "$DIAGNOSTIC_ROWS"
  [ -n "$record" ] || return 0
  record=${record% outcome=*}
  before=${record%% pending=*}
  after=${record#* pending=}
  after=${after#* }
  diagnostic_set "$id" "$before pending=$pending_state $after outcome=$outcome"
}
diagnostic_context() {
  printf 'scan_epoch=%s marker_age=%s marker_match=%s due_scan=%s' \
    "$1" "$DIAGNOSTIC_MARKER_AGE" "$DIAGNOSTIC_MARKER_MATCH" "$DIAGNOSTIC_DUE_SCAN"
}
diagnostic_publish() {
  local output=$DIAGNOSTIC_OUTPUT tmp retained keep
  [ -n "$DIAGNOSTIC_IDS" ] && [ -n "$DIAGNOSTIC_ROWS" ] || return 0
  if { [ -e "$output" ] || [ -L "$output" ]; } && { [ ! -f "$output" ] || [ -L "$output" ] \
      || [ "$(stat_mode "$output" 2>/dev/null || true)" != 600 ] \
      || [ "$(stat_uid "$output" 2>/dev/null || true)" != "$(id -u)" ] \
      || [ "$(stat_links "$output" 2>/dev/null || true)" != 1 ]; }; then
    return 0
  fi
  keep=$((DIAGNOSTIC_MAX_LINES - 2))
  tmp=$(umask 077; mktemp "$STATE/.commitment-review-diagnostic.XXXXXX") || return 0
  if ! {
    [ ! -f "$output" ] || tail -n "$keep" "$output" 2>/dev/null || true
    printf '%s\n' "$DIAGNOSTIC_ROWS"
  } > "$tmp" || ! chmod 600 "$tmp"; then
    rm -f "$tmp"
    return 0
  fi
  if { [ -e "$output" ] || [ -L "$output" ]; } && { [ ! -f "$output" ] || [ -L "$output" ] \
      || [ "$(stat_mode "$output" 2>/dev/null || true)" != 600 ] \
      || [ "$(stat_uid "$output" 2>/dev/null || true)" != "$(id -u)" ] \
      || [ "$(stat_links "$output" 2>/dev/null || true)" != 1 ]; }; then
    rm -f "$tmp"
    return 0
  fi
  mv -f "$tmp" "$output" 2>/dev/null || rm -f "$tmp"
  return 0
}
set_observation() {
  local id=$1 receipt=$2 line retained=''
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      "notified=$id:"*) ;;
      *) retained="${retained:+$retained$'\n'}$line" ;;
    esac
  done <<< "$observations"
  observations="${retained}${retained:+${receipt:+$'\n'}}$receipt"
}
prune_observations() {  # <enrolled-ids>
  local ids=$1 line id retained=''
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    id=${line#notified=}
    id=${id%%:*}
    case $'\n'"$ids"$'\n' in *$'\n'"$id"$'\n'*) ;; *) continue ;; esac
    retained="${retained:+$retained$'\n'}$line"
  done <<< "$observations"
  observations=$retained
}
prune_marker_receipt() {  # <id>
  local id=$1 tmp line
  [ -f "$MARKER" ] && [ ! -L "$MARKER" ] || return 0
  grep -q "^notified=$id:" "$MARKER" || return 0
  tmp=$(mktemp "$STATE/.commitment-review.prune.XXXXXX") || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "notified=$id:"*) ;;
      *) printf '%s\n' "$line" ;;
    esac
  done < "$MARKER" > "$tmp" || { rm -f "$tmp"; return 1; }
  if ! chmod 600 "$tmp" || ! mv -f "$tmp" "$MARKER"; then rm -f "$tmp"; return 1; fi
}
quick_evidence() {
  local ids=$1 id evidence digest backlog_struct meta_struct
  evidence=$ids
  # An empty enrollment needs no backlog resolution: a home with no native
  # backlog configured must still scan cleanly rather than report failure.
  FM_BACKLOG_AXI_FILE=
  [ -z "$ids" ] || fm_backlog_tasks_axi_addressing "$DATA" || return 1
  if [ -n "$FM_BACKLOG_AXI_FILE" ] && [ -f "$FM_BACKLOG_AXI_FILE" ] && [ ! -L "$FM_BACKLOG_AXI_FILE" ]; then
    # Markdown backlog rows keep free-text bodies on indented continuation
    # lines. Hash only the structural header lines so body edits never change
    # the change-detection fingerprint.
    backlog_struct=$(grep -v '^  ' "$FM_BACKLOG_AXI_FILE" 2>/dev/null || true)
    evidence="$evidence|backlog:$(hash_sha256 "$backlog_struct")"
  fi
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    if [ -f "$STATE/$id.meta" ] && [ ! -L "$STATE/$id.meta" ]; then
      meta_struct=$(grep -E '^(spawn_gen|window|session|generation)=' "$STATE/$id.meta" 2>/dev/null || true)
      evidence="$evidence|meta:$id:$meta_struct"
    fi
  done <<< "$ids"
  digest=$(hash_sha256 "$evidence") || return 1
  [ -n "$FM_BACKLOG_AXI_FILE" ] || digest="$digest:untracked"
  printf '%s\n' "$digest"
}
enrolled_ids() {
  local own include_inactive=${1:-}
  [ ! -L "$LEDGER" ] && { [ ! -e "$LEDGER" ] || [ -f "$LEDGER" ]; } || return 2
  [ -e "$LEDGER" ] || return 0
  own=$(home_hash) || return 1
  awk -v own="$own" -v include_inactive="$include_inactive" '
    index($0, "fm-commitment-intake:") || index($0, "fm-commitment-cancel:") {
      if ($0 ~ /^<!-- fm-commitment-intake:v2 id=[A-Za-z0-9._-]+ home=[a-f0-9]+ request=[a-f0-9-]+ digest=[a-f0-9]+ -->$/) {
        split($0, fields, " ")
        if (length(fields[4]) != 37 || length(fields[5]) != 44 || length(fields[6]) != 71) { invalid=1; exit 2 }
        id=substr(fields[3], 4)
        home=substr(fields[4], 6)
        if (home == own) {
          if (!(id in seen)) { seen[id]=1; order[++count]=id }
          active[id]=1
        }
      } else if ($0 ~ /^<!-- fm-commitment-cancel:v1 id=[A-Za-z0-9._-]+ home=[a-f0-9]+ -->$/) {
        split($0, fields, " ")
        if (length(fields[4]) != 37) { invalid=1; exit 2 }
        id=substr(fields[3], 4)
        home=substr(fields[4], 6)
        if (home == own) active[id]=0
      } else {
        invalid=1
        exit 2
      }
    }
    END {
      if (invalid) exit 2
      for (i=1; i<=count; i++) {
        id=order[i]
        if (include_inactive == "all" || active[id]) print id
      }
    }
  ' "$LEDGER"
}
needed() {
  local ids snapshot
  fm_backlog_backend_manual "$CONFIG" && return 1
  ids=$(enrolled_ids) || return 0
  [ -n "$ids" ] || return 1
  # A full scan can prove all bound native tasks done. Any changed native or
  # status evidence invalidates that proof, keeping supervision conservative.
  snapshot=$(quick_evidence "$ids") || return 0
  if [[ "$snapshot" != *:untracked ]] && [ ! -e "$PROGRESS" ] && [ ! -L "$PROGRESS" ] && marker_matches "$snapshot" && grep -Fxq 'active=0' "$MARKER"; then return 1; fi
  return 0
}
report_failure() {  # <scan-exit-status>
  local status=$1 key tmp now
  [[ "$status" =~ ^[0-9]+$ ]] && [ "$status" -ne 0 ] || return 2
  [ ! -L "$FAILURE_MARKER" ] && { [ ! -e "$FAILURE_MARKER" ] || [ -f "$FAILURE_MARKER" ]; } || return 2
  [ ! -f "$FAILURE_MARKER" ] || return 0
  key="commitment-review:scan-failure:$status"
  if ! fm_wake_queued_keys check | grep -Fxq -- "$key"; then
    fm_wake_append check "$key" "commitment review unavailable (status $status); inspect the native task source and commitment ledger" || return 1
  fi
  tmp=$(mktemp "$STATE/.commitment-review-failure.XXXXXX") || return 1
  if ! printf '%s\n' "$status" > "$tmp" || ! chmod 600 "$tmp" || ! mv -f "$tmp" "$FAILURE_MARKER"; then
    rm -f "$tmp"
    return 1
  fi
  now=$(date +%s 2>/dev/null || printf 0)
  reminder_append_line "$REMINDER_FAILURE_LOG" "ts=$now kind=scan_failed status=$status" || true
  printf 'check: commitment-review unavailable (status %s)\n' "$status"
}
clear_failure() {
  [ ! -L "$FAILURE_MARKER" ] && { [ ! -e "$FAILURE_MARKER" ] || [ -f "$FAILURE_MARKER" ]; } || return 2
  rm -f "$FAILURE_MARKER"
}
ack_epoch() {  # <task-id> <fingerprint>
  local id=$1 fingerprint=$2 file stored epoch extra
  [ ! -L "$ACK_DIR" ] && { [ ! -e "$ACK_DIR" ] || [ -d "$ACK_DIR" ]; } || return 2
  file="$ACK_DIR/$id"
  [ ! -L "$file" ] && { [ ! -e "$file" ] || [ -f "$file" ]; } || return 2
  [ -e "$file" ] || { printf '0\n'; return 0; }
  IFS=$'\t' read -r stored epoch extra < "$file" || return 2
  [[ "$stored" =~ ^[a-f0-9]{32}$ && "$epoch" =~ ^[0-9]+$ && -z "$extra" ]] || return 2
  if [ "$stored" = "$fingerprint" ]; then printf '%s\n' "$epoch"; else printf '0\n'; fi
}
record_ack() {  # <task-id> <fingerprint>; called before main ACK queue-row removal
  local id=$1 fingerprint=$2 epoch file tmp
  [[ "$id" =~ ^[A-Za-z0-9._-]+$ && "$fingerprint" =~ ^[a-f0-9]{32}$ ]] || return 2
  [ ! -L "$ACK_DIR" ] && { [ ! -e "$ACK_DIR" ] || [ -d "$ACK_DIR" ]; } || return 2
  mkdir -p "$ACK_DIR" || return 2
  file="$ACK_DIR/$id"
  [ ! -L "$file" ] && { [ ! -e "$file" ] || [ -f "$file" ]; } || return 2
  epoch=$(date +%s) || return 2
  [[ "$epoch" =~ ^[0-9]+$ ]] || return 2
  tmp=$(mktemp "$ACK_DIR/.ack.XXXXXX") || return 2
  if ! printf '%s\t%s\n' "$fingerprint" "$epoch" > "$tmp" || ! chmod 600 "$tmp" || ! mv -f "$tmp" "$file"; then
    rm -f "$tmp"
    return 2
  fi
}
clear_ack() {  # <task-id>
  local file="$ACK_DIR/$1"
  [ ! -L "$ACK_DIR" ] && { [ ! -e "$ACK_DIR" ] || [ -d "$ACK_DIR" ]; } || return 2
  [ ! -L "$file" ] && { [ ! -e "$file" ] || [ -f "$file" ]; } || return 2
  rm -f "$file"
}
REVIEW_REPO=
REVIEW_BODY=
review_row() {
  local id=$1 out=${2-} state held blocked priority created blocked_by body deadline='' due=9999999999 now eligible=0 fingerprint=-
  if [ "$#" -eq 1 ]; then out=$(FM_TASKS_AXI_TIMEOUT=3 FM_BACKLOG_ROW_TIMEOUT_SECS=3 fm_backlog_row_show "$DATA" "$id" --full 2>&1) || return 2; fi
  state=$(printf '%s\n' "$out" | sed -n 's/^  state: *//p' | head -1)
  held=$(printf '%s\n' "$out" | sed -n 's/^  held: *//p' | head -1)
  blocked=$(printf '%s\n' "$out" | sed -n 's/^  blocked: *//p' | head -1)
  priority=$(printf '%s\n' "$out" | sed -n 's/^  priority: *//p' | head -1)
  created=$(printf '%s\n' "$out" | sed -n 's/^  created: *//p' | head -1)
  blocked_by=$(printf '%s\n' "$out" | sed -n 's/^  blocked_by: *//p' | head -1)
  REVIEW_REPO=$(printf '%s\n' "$out" | sed -n 's/^  repo: *//p' | head -1)
  REVIEW_BODY=
  state=${state//\"/}; held=${held//\"/}; blocked=${blocked//\"/}; blocked_by=${blocked_by//\"/}; priority=${priority//\"/}; created=${created//\"/}; REVIEW_REPO=${REVIEW_REPO//\"/}
  [ "$REVIEW_REPO" != - ] || REVIEW_REPO=
  [[ "$state" =~ ^(queued|in_flight|done|held)$ && "$held" =~ ^(yes|no)$ && "$blocked" =~ ^(yes|no)$ && "$priority" =~ ^([0-4]|-)$ && "$created" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2}|-)$ ]] || return 2
  [ -n "$blocked_by" ] || return 2
  [ "$created" != - ] || created=9999-12-31
  if [[ "$state" =~ ^(queued|in_flight)$ && "$held" = no && "$blocked" = no ]]; then
    eligible=1
    body=$(printf '%s\n' "$out" | sed -n 's/^  body: "\(.*\)"$/\1/p' | head -1)
    body=${body//\\n/$'\n'}
    REVIEW_BODY=$body
    deadline=$(printf '%s\n' "$body" | sed -nE 's/^Deadline: ([0-9]{4}-[0-9]{2}-[0-9]{2}(T[0-9]{2}:[0-9]{2}(:[0-9]{2})?Z)?)$/\1/p' | head -1)
    if [ -n "$deadline" ]; then
      case "$deadline" in
        ????-??-??) due=$(utc_date_epoch "$deadline" || printf 9999999999)
          [ "$(utc_date_canonical "$deadline" 2>/dev/null || true)" = "$deadline" ] || due=9999999999 ;;
        *) due=$(fm_utc_iso_to_epoch "$deadline" 2>/dev/null || printf 9999999999) ;;
      esac
    fi
    now=$(date +%s)
    # Fingerprint only durable native task structure. Free-text body, status
    # logs, progress notes, turn markers, heartbeats and file mtimes are not
    # evidence of progress and must never change the review key.
    fingerprint=$(hash_sha256 "$id|$state|$held|$blocked|$blocked_by|$priority|$created|$due|$([ "$due" -le "$((now + 86400))" ] && printf urgent || true)" | cut -c1-32) || return 2
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$eligible" "$priority" "$fingerprint" "$created" "$due" "$blocked_by" "$state" "$held" "$blocked"
}
task_fields() {
  local id=$1 out=${2-} body field state held blocked
  if [ "$#" -eq 1 ]; then out=$(FM_TASKS_AXI_TIMEOUT=3 FM_BACKLOG_ROW_TIMEOUT_SECS=3 fm_backlog_row_show "$DATA" "$id" --full 2>&1) || return 2; fi
  state=$(printf '%s\n' "$out" | sed -n 's/^  state: *//p' | head -1)
  held=$(printf '%s\n' "$out" | sed -n 's/^  held: *//p' | head -1)
  blocked=$(printf '%s\n' "$out" | sed -n 's/^  blocked: *//p' | head -1)
  state=${state//\"/}; held=${held//\"/}; blocked=${blocked//\"/}
  case "$state" in queued|in_flight) ;; done|held) return 4 ;; *) return 2 ;; esac
  case "$held" in yes|no) ;; *) return 2 ;; esac
  case "$blocked" in yes|no) ;; *) return 2 ;; esac
  [ "$held" = no ] && [ "$blocked" = no ] || return 4
  body=$(printf '%s\n' "$out" | sed -n 's/^  body: "\(.*\)"$/\1/p' | head -1)
  body=${body//\\n/$'\n'}
  for field in Owner 'Finish line' 'Next action'; do
    printf '%s\n' "$body" | grep -Eq "^$field: [^[:space:]].*" || return 3
    printf '%s\n' "$body" | grep -m1 -E "^$field: "
  done
}
scan() {
  local ids id row priority fingerprint snapshot key payload observations='' previous='' receipt pending='' rank now scan_ids historical_ids
  local previous_receipt acknowledged_at needs_followup due_scan=0 marker_mtime receipt_id receipt_fingerprint
  local eligible created due blocked_by blocker blockers='' count candidate remaining='' state held blocked working marker_age_value due_at active_native=0 native_read_failure=0
  local cursor='' progress_snapshot progress_cursor progress_active progress_failure progress_ids progress_extra progress_tmp ids_digest processed=0 partial=0 skipping=0
  local repo_head artifacts_snapshot artifacts_paths artifacts_contents action_snapshot spawn_snapshot prev_interval next_interval tier evidence
  local struct_changed anchor_base interval_for_due decision_iso day still_seconds cap_flag fired_flag base_dir row_tmp decision_next cap_notices=''
  mkdir -p "$STATE" && [ ! -L "$STATE" ] || return 1
  [ ! -L "$PROGRESS" ] && { [ ! -e "$PROGRESS" ] || [ -f "$PROGRESS" ]; } || return 2
  fm_backlog_backend_manual "$CONFIG" && return 0
  ids=$(enrolled_ids) || return $?
  snapshot=$(quick_evidence "$ids") || return 1
  ids_digest=$(hash_sha256 "$ids") || return 1
  progress_snapshot=$snapshot
  progress_ids=$ids_digest
  scan_ids=$ids
  if [ -f "$PROGRESS" ]; then
    IFS=$'\t' read -r progress_snapshot progress_cursor progress_active progress_failure progress_ids progress_extra < "$PROGRESS" || return 2
    if [[ "$progress_snapshot" =~ ^[a-f0-9]{64}(:untracked)?$ && "$progress_ids" =~ ^[a-f0-9]{64}$ &&
          "$progress_cursor" =~ ^[A-Za-z0-9._-]+$ && "$progress_active" =~ ^[01]$ && "$progress_failure" =~ ^[01]$ ]] &&
        [ -z "$progress_extra" ]; then
      if ! printf '%s\n' "$ids" | grep -Fxq -- "$progress_cursor"; then
        historical_ids=$(enrolled_ids all) || return $?
        if printf '%s\n' "$historical_ids" | grep -Fxq -- "$progress_cursor"; then
          scan_ids=$historical_ids
        fi
      fi
      if printf '%s\n' "$scan_ids" | grep -Fxq -- "$progress_cursor"; then
        cursor=$progress_cursor
        active_native=$progress_active
        native_read_failure=$progress_failure
        skipping=1
      fi
    fi
    if [ "$skipping" -eq 0 ]; then
      progress_snapshot=$snapshot
      progress_ids=$ids_digest
      scan_ids=$ids
    fi
  fi
  if [ -f "$MARKER" ] && [ ! -L "$MARKER" ]; then
    previous=$(grep '^notified=' "$MARKER" || true)
  fi
  observations=$previous
  prune_observations "$ids"
  now=$(date +%s)
  [[ "$now" =~ ^[0-9]+$ ]] || return 1
  diagnostic_select "$ids"
  marker_age_value=$(marker_age)
  DIAGNOSTIC_MARKER_AGE=$marker_age_value
  if [ "$marker_age_value" -lt "$REVIEW_SECS" ]; then
    if marker_matches "$snapshot"; then DIAGNOSTIC_MARKER_MATCH=yes; else DIAGNOSTIC_MARKER_MATCH=no; fi
  fi
  if [ ! -f "$PROGRESS" ] && [ "$marker_age_value" -lt "$REVIEW_SECS" ] && [ "$DIAGNOSTIC_MARKER_MATCH" = yes ]; then
    marker_mtime=$(stat_mtime "$MARKER") || return 1
    while IFS= read -r receipt; do
      if [[ "$receipt" =~ ^notified=([A-Za-z0-9._-]+):([a-f0-9]{32}):[0-9]+$ ]]; then
        receipt_id=${BASH_REMATCH[1]}
        receipt_fingerprint=${BASH_REMATCH[2]}
        acknowledged_at=$(ack_epoch "$receipt_id" "$receipt_fingerprint") || return 2
        if [ "$acknowledged_at" -gt 0 ] && [ "$now" -ge "$acknowledged_at" ] &&
            [ "$((now - acknowledged_at))" -ge "$FOLLOWUP_SECS" ] &&
            [ "$((acknowledged_at + FOLLOWUP_SECS))" -gt "$marker_mtime" ]; then
          due_scan=1
          break
        fi
      fi
    done <<< "$previous"
    DIAGNOSTIC_DUE_SCAN=$due_scan
    if [ "$due_scan" -eq 0 ]; then
      for id in $DIAGNOSTIC_IDS; do
        diagnostic_set "$id" "task=$id $(diagnostic_context "$now") native=not_evaluated eligible=not_evaluated work=not_evaluated pending=not_evaluated receipt_epoch=not_evaluated due_at=not_evaluated outcome=deferred_scan_budget"
      done
      diagnostic_publish
      [ ! -f "$MARKER" ] || ! grep -Fxq 'native_failure=1' "$MARKER" || return 2
      return 0
    fi
  fi
  DIAGNOSTIC_DUE_SCAN=$due_scan
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    if [ "$skipping" -eq 1 ]; then
      [ "$id" != "$cursor" ] || skipping=0
      continue
    fi
    if [ "$scan_ids" != "$ids" ]; then
      case $'\n'"$ids"$'\n' in *$'\n'"$id"$'\n'*) ;; *) continue ;; esac
    fi
    if [ "$processed" -eq 16 ]; then partial=1; break; fi
    processed=$((processed + 1))
    cursor=$id
    row_tmp=$(mktemp "$STATE/.commitment-review-row.XXXXXX") || return 1
    if review_row "$id" > "$row_tmp"; then
      row=$(cat "$row_tmp")
      rm -f "$row_tmp"
    else
      rm -f "$row_tmp"
      active_native=1
      native_read_failure=1
      diagnostic_set "$id" "task=$id $(diagnostic_context "$now") native=unavailable eligible=not_evaluated work=not_evaluated pending=not_evaluated receipt_epoch=not_evaluated due_at=not_evaluated outcome=deferred_native_unavailable"
      continue
    fi
    IFS=$'\t' read -r eligible priority fingerprint created due blocked_by state held blocked <<< "$row"
    set_observation "$id" ''
    if [ "$state" = 'done' ]; then
      diagnostic_set "$id" "task=$id $(diagnostic_context "$now") native=read state=done held=$held blocked=$blocked eligible=0 work=not_evaluated pending=not_evaluated receipt_epoch=not_evaluated due_at=not_evaluated outcome=retired_done"
      fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
      remove_review_wakes_locked "$id" || { fm_lock_release "$FM_WAKE_QUEUE_LOCK"; return 1; }
      fm_lock_release "$FM_WAKE_QUEUE_LOCK"
      forget_cadence "$id" || return 1
      continue
    fi
    active_native=1
    working=no
    if [ -f "$STATE/$id.meta" ] && crew_is_provably_working "$id"; then
      diagnostic_set "$id" "task=$id $(diagnostic_context "$now") native=read state=$state held=$held blocked=$blocked eligible=$eligible work=yes pending=not_evaluated receipt_epoch=not_evaluated due_at=not_evaluated outcome=deferred_working"
      continue
    fi
    if [ "$blocked_by" != none ]; then
      for blocker in ${blocked_by//,/ }; do
        [[ "$blocker" =~ ^[A-Za-z0-9._-]+$ ]] || continue
        blockers="${blockers:+$blockers$'\n'}$blocker"
      done
    fi
    if [ "$eligible" != 1 ]; then
      forget_cadence "$id" || return 1
      # A held, blocked, or otherwise ineligible task keeps no pending review:
      # its cadence is gone, so a queued row would still be delivered as due
      # work that ready no longer lists.
      fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
      remove_review_wakes_locked "$id" || { fm_lock_release "$FM_WAKE_QUEUE_LOCK"; return 1; }
      fm_lock_release "$FM_WAKE_QUEUE_LOCK"
      diagnostic_set "$id" "task=$id $(diagnostic_context "$now") native=read state=$state held=$held blocked=$blocked eligible=0 work=$working pending=not_evaluated receipt_epoch=not_evaluated due_at=not_evaluated outcome=deferred_ineligible"
      continue
    fi
    receipt="notified=$id:$fingerprint"
    previous_receipt=$(printf '%s\n' "$previous" | grep -F -- "$receipt" | grep -E '^notified=[A-Za-z0-9._-]+:[a-f0-9]{32}(:[0-9]+)?$' | tail -1 || true)
    [ -z "$previous_receipt" ] || set_observation "$id" "$previous_receipt"
    acknowledged_at=$(ack_epoch "$id" "$fingerprint") || return 2
    load_commitment_state "$id"
    prev_interval=$CS_CYCLE_INTERVAL
    [[ "$prev_interval" =~ ^[0-9]+$ ]] || prev_interval=$REMINDER_MIN_SECS
    [ "$prev_interval" -ge "$REMINDER_MIN_SECS" ] || prev_interval=$REMINDER_MIN_SECS
    [ "$prev_interval" -le "$REMINDER_MAX_SECS" ] || prev_interval=$REMINDER_MAX_SECS
    base_dir=$(resolve_task_repo_dir "$id" "$REVIEW_REPO" "$REVIEW_BODY")
    repo_head=$(task_repo_head "$id" "$REVIEW_REPO" "$REVIEW_BODY")
    artifacts_snapshot=$(artifact_snapshot "$id" "$REVIEW_BODY" "$base_dir")
    if [ "$artifacts_snapshot" = - ]; then
      artifacts_paths=-
      artifacts_contents=-
    else
      artifacts_paths=${artifacts_snapshot%% *}
      artifacts_contents=${artifacts_snapshot#* }
    fi
    action_snapshot=$(action_snapshot_for_task "$id" "$CS_LAST_REMINDER_AT")
    spawn_snapshot=$(spawn_snapshot_for_task "$id")
    if [ "$CS_EXISTS" -eq 0 ]; then
      tier=none
      evidence=baseline
      next_interval=$REMINDER_MIN_SECS
      CS_STILL_SINCE=$now
    else
      tier=none
      evidence=no_observable_progress
      next_interval=$prev_interval
      if [ "$repo_head" != "-" ] && [ "$CS_REPO_HEAD" != "$repo_head" ]; then
        tier=strong
        evidence=repo_head
      elif [ "$artifacts_snapshot" != "-" ] && [ "$CS_ARTIFACTS_PATHS" = "$artifacts_paths" ] && [ "$CS_ARTIFACTS" != "$artifacts_contents" ]; then
        tier=strong
        evidence=artifact_sha256
      elif [ "$action_snapshot" != "-" ] && [ "$CS_ACTION_SEEN" != "$action_snapshot" ]; then
        tier=action
        evidence=inbox_delivery
      elif [ "$spawn_snapshot" != "-" ] && [ "$CS_SPAWN_SEEN" != "$spawn_snapshot" ]; then
        tier=action
        evidence=worker_spawn
      else
        struct_changed=''
        [ "$CS_STRUCT_STATE" = "$state" ] || struct_changed="${struct_changed:+$struct_changed,}state"
        [ "$CS_STRUCT_HELD" = "$held" ] || struct_changed="${struct_changed:+$struct_changed,}held"
        [ "$CS_STRUCT_BLOCKED" = "$blocked" ] || struct_changed="${struct_changed:+$struct_changed,}blocked"
        [ "$CS_STRUCT_BLOCKERS" = "$blocked_by" ] || struct_changed="${struct_changed:+$struct_changed,}blockers"
        [ "$CS_STRUCT_PRIORITY" = "$priority" ] || struct_changed="${struct_changed:+$struct_changed,}priority"
        if [ -n "$struct_changed" ]; then
          tier=action
          evidence="native:$struct_changed"
        fi
      fi
      # Only strong and action evidence move the cycle, and they reset it to the
      # fast floor. Silent back-off happens when a reminder fires (see the firing
      # loop), never per scan, so scan cadence cannot drive it.
      case "$tier" in
        strong|action)
          next_interval=$REMINDER_MIN_SECS
          CS_ANCHOR_AT=$now
          CS_CYCLE_INTERVAL=$next_interval
          CS_STILL_SINCE=$now ;;
      esac
      [ "$next_interval" -ge "$REMINDER_MIN_SECS" ] || next_interval=$REMINDER_MIN_SECS
      [ "$next_interval" -le "$REMINDER_MAX_SECS" ] || next_interval=$REMINDER_MAX_SECS
      CS_INTERVAL=$next_interval
    fi
    if [ "$CS_EXISTS" -eq 0 ]; then
      CS_INTERVAL=$REMINDER_MIN_SECS
      CS_CYCLE_INTERVAL=$REMINDER_MIN_SECS
      CS_ANCHOR_AT=0
      CS_LAST_REMINDER_AT=0
      CS_STILL_SINCE=$now
      CS_CAP_NOTICE_DAY=-
    fi
    CS_REPO_HEAD=$repo_head
    CS_ARTIFACTS=$artifacts_contents
    CS_ARTIFACTS_PATHS=$artifacts_paths
    CS_ACTION_SEEN=$action_snapshot
    CS_SPAWN_SEEN=$spawn_snapshot
    CS_STRUCT_STATE=$state
    CS_STRUCT_HELD=$held
    CS_STRUCT_BLOCKED=$blocked
    CS_STRUCT_BLOCKERS=$blocked_by
    CS_STRUCT_PRIORITY=$priority
    CS_LAST_DECISION_AT=$now
    due_at=immediate
    needs_followup=0
    interval_for_due=$REMINDER_MIN_SECS
    if [ "$CS_LAST_REMINDER_AT" -eq 0 ] && [ "$acknowledged_at" -eq 0 ]; then
      needs_followup=1
      due_at=immediate
    else
      anchor_base=$CS_ANCHOR_AT
      if [ "$CS_LAST_REMINDER_AT" -gt "$anchor_base" ]; then anchor_base=$CS_LAST_REMINDER_AT; fi
      if [ "$acknowledged_at" -gt "$anchor_base" ]; then anchor_base=$acknowledged_at; fi
      [[ "$anchor_base" =~ ^[0-9]+$ ]] || anchor_base=0
      # The post-evidence cycle governs this check, so a reset takes effect from this scan.
      interval_for_due=$CS_CYCLE_INTERVAL
      due_at=$((anchor_base + interval_for_due))
      if [ "$now" -ge "$due_at" ]; then needs_followup=1; fi
    fi
    key="commitment-review:$fingerprint"
    if [ "$needs_followup" -eq 0 ] && [ -f "$FM_WAKE_QUEUE" ] && [ ! -L "$FM_WAKE_QUEUE" ] &&
        awk -F '\t' -v id="$id" -v key="$key" '
          $3 == "check" && index($4, "commitment-review:") == 1 &&
          $4 != key && index($5, "commitment review due: task=" id " priority=") == 1 { found = 1 }
          END { exit !found }
        ' "$FM_WAKE_QUEUE"; then
      # A native fingerprint change refreshes an already-pending
      # review row so the supervisor sees the current native priority/state.
      needs_followup=1
      due_at=immediate
    fi
    write_commitment_state "$id" || return 1
    if [ "$needs_followup" -eq 1 ]; then
      diagnostic_set "$id" "task=$id $(diagnostic_context "$now") native=read state=$state held=$held blocked=$blocked eligible=1 work=$working pending=not_evaluated receipt_epoch=$acknowledged_at due_at=$due_at outcome=candidate"
      rank=$priority
      [ "$rank" != - ] || rank=5
      pending="${pending:+$pending$'\n'}$rank"$'\t'"$due"$'\t'"$created"$'\t'"$id"$'\t'"$priority"$'\t'"$key"$'\t'"$receipt:$now"$'\t'"$tier"$'\t'"$evidence"$'\t'"$prev_interval"$'\t'"$next_interval"$'\t'"$acknowledged_at"$'\t'"$interval_for_due"
    else
      # A quiet scan that leaves the cycle unchanged is not a decision; logging
      # one per scan per commitment would grow without bound.
      if [ "$tier" != none ] || [ "$evidence" = baseline ]; then
        decision_iso=$(epoch_iso "$now")
        log_decision "$id" "$now" "$decision_iso" "$tier" "$evidence" "$prev_interval" "$next_interval" 0 0 || return 1
      fi
      diagnostic_set "$id" "task=$id $(diagnostic_context "$now") native=read state=$state held=$held blocked=$blocked eligible=1 work=$working pending=not_evaluated receipt_epoch=$acknowledged_at due_at=$due_at outcome=deferred_not_due"
    fi
  done <<< "$scan_ids"
  if [ -n "$pending" ]; then
    while IFS=$'\t' read -r rank due created id priority key receipt tier evidence prev_interval next_interval ack_at due_interval; do
      count=$(printf '%s\n' "$blockers" | grep -Fxc -- "$id" || true)
      candidate="$rank"$'\t'"$due"$'\t'"$((-count))"$'\t'"$created"$'\t'"$id"$'\t'"$priority"$'\t'"$key"$'\t'"$receipt"$'\t'"$tier"$'\t'"$evidence"$'\t'"$prev_interval"$'\t'"$next_interval"$'\t'"$ack_at"$'\t'"$due_interval"
      remaining="${remaining:+$remaining$'\n'}$candidate"
    done <<< "$pending"
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
    ids=$(enrolled_ids) || { fm_lock_release "$FM_WAKE_QUEUE_LOCK"; return 1; }
    while IFS=$'\t' read -r rank due count created id priority key receipt tier evidence prev_interval next_interval ack_at due_interval; do
      [ -n "$id" ] || continue
      if ! printf '%s\n' "$ids" | grep -Fxq -- "$id"; then
        diagnostic_outcome "$id" not_evaluated deferred_not_enrolled
        continue
      fi
      # The scan read the receipt before it took this lock. A worker can
      # acknowledge the presented row meanwhile, so re-read it here: a newer
      # receipt whose follow-up interval has not elapsed defers this row
      # instead of publishing it again immediately.
      fingerprint=${key#commitment-review:}
      current_ack=$(ack_epoch "$id" "$fingerprint") || { fm_lock_release "$FM_WAKE_QUEUE_LOCK"; send_cap_notices "$cap_notices"; return 2; }
      if [ "$current_ack" -gt "$ack_at" ] && [ "$now" -lt "$((current_ack + due_interval))" ]; then
        diagnostic_outcome "$id" present deferred_acknowledged
        continue
      fi
      cap_flag=0
      fired_flag=0
      if fm_wake_queued_keys_locked check | grep -Fxq -- "$key"; then
        diagnostic_outcome "$id" present deferred_pending
        set_observation "$id" "$receipt"
      else
        remove_review_wakes_locked "$id" || { fm_lock_release "$FM_WAKE_QUEUE_LOCK"; send_cap_notices "$cap_notices"; return 1; }
        payload="commitment review due: task=$id priority=$priority - inspect current native activity and task evidence before continuing authorized work"
        fm_wake_append_locked check "$key" "$payload" || { fm_lock_release "$FM_WAKE_QUEUE_LOCK"; send_cap_notices "$cap_notices"; return 1; }
        set_observation "$id" "$receipt"
        diagnostic_outcome "$id" absent published
        printf 'actionable: %s\n' "$payload"
        fired_flag=1
      fi
      load_commitment_state "$id"
      decision_next=$next_interval
      if [ "$fired_flag" -eq 1 ]; then
        # A reminder that fires after a full cap-length cycle is the one at the cap.
        if [ "$next_interval" -ge "$REMINDER_MAX_SECS" ]; then cap_flag=1; fi
        # Silent back-off: a reminder fired with no evidence since the last one.
        if [ "$tier" = none ] && [ "$evidence" = no_observable_progress ] && [ "$CS_LAST_REMINDER_AT" -gt 0 ]; then
          decision_next=$((next_interval * 3))
          [ "$decision_next" -le "$REMINDER_MAX_SECS" ] || decision_next=$REMINDER_MAX_SECS
        fi
        CS_LAST_REMINDER_AT=$now
        CS_CYCLE_INTERVAL=$decision_next
        CS_INTERVAL=$decision_next
        [ "$CS_STILL_SINCE" -gt 0 ] || CS_STILL_SINCE=$now
        if [ "$cap_flag" -eq 1 ]; then
          day=$(epoch_day "$now")
          if [ "$CS_CAP_NOTICE_DAY" != "$day" ]; then
            CS_CAP_NOTICE_DAY=$day
            write_commitment_state "$id" || { fm_lock_release "$FM_WAKE_QUEUE_LOCK"; send_cap_notices "$cap_notices"; return 1; }
            still_seconds=$((now - CS_STILL_SINCE))
            [ "$still_seconds" -gt 0 ] || still_seconds=$next_interval
            cap_notices="${cap_notices:+$cap_notices$'\n'}$id"$'\t'"$still_seconds"$'\t'"$now"
          fi
        fi
      fi
      write_commitment_state "$id" || { fm_lock_release "$FM_WAKE_QUEUE_LOCK"; send_cap_notices "$cap_notices"; return 1; }
      if [ "$fired_flag" -eq 1 ] || [ "$tier" != none ]; then
        decision_iso=$(epoch_iso "$now")
        log_decision "$id" "$now" "$decision_iso" "$tier" "$evidence" "$prev_interval" "$decision_next" "$fired_flag" "$cap_flag" \
          || { fm_lock_release "$FM_WAKE_QUEUE_LOCK"; send_cap_notices "$cap_notices"; return 1; }
      fi
    done < <(printf '%s\n' "$remaining" | sort -s -t $'\t' -k1,1n -k2,2n -k3,3n -k4,4)
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    send_cap_notices "$cap_notices"
  fi
  diagnostic_publish
  if [ "$partial" -eq 1 ] || [ -f "$PROGRESS" ] || [ "$due_scan" -eq 1 ] || [ "$observations" != "$previous" ] || ! marker_matches "$snapshot" || [ "$(marker_age)" -ge "$REVIEW_SECS" ]; then
    if [ "$partial" -eq 1 ]; then
      write_marker "$progress_snapshot" "$observations" 1 "$native_read_failure" || return 1
      progress_tmp=$(mktemp "$STATE/.commitment-review-progress.XXXXXX") || return 1
      if ! printf '%s\t%s\t%s\t%s\t%s\n' "$progress_snapshot" "$cursor" "$active_native" "$native_read_failure" "$progress_ids" > "$progress_tmp" ||
          ! chmod 600 "$progress_tmp" || ! mv -f "$progress_tmp" "$PROGRESS"; then
        rm -f "$progress_tmp"
        return 1
      fi
    else
      if [ "$progress_snapshot" != "$snapshot" ] || [ "$progress_ids" != "$ids_digest" ]; then
        write_marker "$progress_snapshot" "$observations" 1 "$native_read_failure" || return 1
      else
        write_marker "$snapshot" "$observations" "$active_native" "$native_read_failure" || return 1
      fi
      rm -f "$PROGRESS" || return 1
    fi
  fi
  [ "$native_read_failure" -eq 0 ] || return 2
}
ready() {
  local ids id row eligible priority fingerprint created due blocked_by blocker blockers='' rank count candidate pending='' fields state uncertain=''
  fm_backlog_backend_manual "$CONFIG" && return 0
  ids=$(enrolled_ids) || return $?
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    if ! row=$(review_row "$id"); then
      uncertain="${uncertain:+$uncertain$'\n'}task=$id native evidence unavailable; investigate without acting"
      continue
    fi
    IFS=$'\t' read -r eligible priority fingerprint created due blocked_by state _ <<< "$row"
    [ "$state" != 'done' ] || continue
    [ -f "$STATE/$id.meta" ] && crew_is_provably_working "$id" && continue
    if [ "$blocked_by" != none ]; then
      for blocker in ${blocked_by//,/ }; do
        [[ "$blocker" =~ ^[A-Za-z0-9._-]+$ ]] || continue
        blockers="${blockers:+$blockers$'\n'}$blocker"
      done
    fi
    [ "$eligible" = 1 ] || continue
    rank=$priority
    [ "$rank" != - ] || rank=5
    pending="${pending:+$pending$'\n'}$rank"$'\t'"$due"$'\t'"$created"$'\t'"$id"$'\t'"$priority"
  done <<< "$ids"
  if [ -n "$pending" ]; then
    printf 'COMMITMENT NEXT WORK (current native task evidence; choose from this order, not wake FIFO; inspect current activity before action):\n'
    while IFS=$'\t' read -r rank due count created id priority; do
      if fields=$(task_fields "$id"); then
        printf 'task=%s priority=%s created=%s deadline=%s\n%s\n' "$id" "$priority" "$created" "$([ "$due" = 9999999999 ] && printf none || printf '%s' "$due")" "$fields"
      else
        case $? in
          3) printf 'task=%s needs native Owner, Finish line, Next action clarification before continuation\n' "$id" ;;
          4) ;;
          *) uncertain="${uncertain:+$uncertain$'\n'}task=$id native evidence unavailable; investigate without acting" ;;
        esac
      fi
    done < <(while IFS=$'\t' read -r rank due created id priority; do
      count=$(printf '%s\n' "$blockers" | grep -Fxc -- "$id" || true)
      candidate="$rank"$'\t'"$due"$'\t'"$((-count))"$'\t'"$created"$'\t'"$id"$'\t'"$priority"
      printf '%s\n' "$candidate"
    done <<< "$pending" | sort -s -t $'\t' -k1,1n -k2,2n -k3,3n -k4,4)
  fi
  [ -z "$uncertain" ] || printf 'COMMITMENT NATIVE READ UNKNOWN:\n%s\n' "$uncertain"
}
# The primary owner marker is bin/fm-wake-lib.sh's contract: one build line,
# the loading pid, then `generation=<id> phase=<active|handoff>` for Pi, while
# OMP's marker carries only the build and pid. state/.lock line 1 names the
# owning harness pid, and state/.lock-session holds a trusted Claude session id
# when one exists. bin/fm-session-lock-lib.sh owns how those prove ownership.

# The generation identity of the owner: Pi's recorded generation when the
# loaded extension writes one, otherwise the lock's owning harness pid.
owner_generation() {  # <marker>
  local owner
  if [ -f "$1" ] && [ ! -L "$1" ]; then
    owner=$(sed -n '3p' "$1") || return 1
    case "$owner" in
      '') ;;  # omp records only the build and pid; the lock pid is its identity
      generation=*\ phase=active) owner=${owner#generation=}; printf '%s\n' "${owner%% *}"; return 0 ;;
      *) return 1 ;;
    esac
  fi
  sed -n '1p' "$STATE/.lock" 2>/dev/null
}
# The session identity of the owner: a trusted Claude session id when the lock
# recorded one, otherwise the lock's owning harness pid. Never empty.
owner_session() {
  local lock_pid
  if fm_session_lock_recorded_session_id "$STATE"; then return 0; fi
  lock_pid=$(sed -n '1p' "$STATE/.lock" 2>/dev/null) || return 1
  fm_session_pid_valid "$lock_pid" || return 1
  printf '%s\n' "$lock_pid"
}
owner_marker_path() {
  local lock_pid marker candidate selected=''
  if [ -n "${FM_COMMITMENT_OWNER_MARKER:-}" ]; then
    case "$FM_COMMITMENT_OWNER_MARKER" in
      .pi-watch-extension-loaded|.omp-watch-extension-loaded) printf '%s\n' "$STATE/$FM_COMMITMENT_OWNER_MARKER"; return 0 ;;
    esac
    return 1
  fi
  [ -f "$STATE/.lock" ] && [ ! -L "$STATE/.lock" ] || return 1
  lock_pid=$(sed -n '1p' "$STATE/.lock" 2>/dev/null) || return 1
  fm_session_pid_valid "$lock_pid" || return 1
  for candidate in .pi-watch-extension-loaded .omp-watch-extension-loaded; do
    marker="$STATE/$candidate"
    [ -e "$marker" ] || [ -L "$marker" ] || continue
    [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
    [ "$(sed -n '2p' "$marker" 2>/dev/null || true)" = "$lock_pid" ] || continue
    [ -z "$selected" ] || return 1
    selected=$marker
  done
  [ -z "$selected" ] || printf '%s\n' "$selected"
}
owner_identity_valid() {  # <session-or-generation>
  [[ "$1" =~ ^([A-Za-z0-9._-]+|win:[0-9]+)$ ]]
}
enrollment_role_refused() {
  if [ -n "${FM_TASK_ID:-}" ]; then
    printf 'commitment enrollment refused: a task worker cannot manage commitments\n' >&2
    return 0
  fi
  if [ -e "$FM_HOME/.fm-secondmate-home" ] || [ -L "$FM_HOME/.fm-secondmate-home" ]; then
    printf 'commitment enrollment refused: a secondmate home cannot manage commitments\n' >&2
    return 0
  fi
  return 1
}
owner_matches() {
  local session=$1 generation=$2 marker lock_pid
  marker=$(owner_marker_path) || return 1
  [ -f "$STATE/.lock" ] && [ ! -L "$STATE/.lock" ] || return 1
  lock_pid=$(sed -n '1p' "$STATE/.lock") || return 1
  fm_session_pid_valid "$lock_pid" || return 1
  fm_harness_pid_alive "$lock_pid" || return 1
  fm_session_lock_owned_by_self "$STATE" || return 1
  if [ -n "$marker" ] && { [ -e "$marker" ] || [ -L "$marker" ]; }; then
    [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
    [ "$(sed -n '2p' "$marker")" = "$lock_pid" ] || return 1
  else
    # Claude has no primary watch extension marker; its trusted session id
    # beside the lock is the owner identity.
    fm_session_lock_recorded_session_id "$STATE" >/dev/null || return 1
  fi
  [ -n "$session" ] && [ "$(owner_session)" = "$session" ] || return 1
  [ -n "$generation" ] && [ "$(owner_generation "$marker")" = "$generation" ]
}

store_valid() {
  [ ! -L "$DATA" ] && { [ ! -e "$DATA" ] || [ -d "$DATA" ]; } &&
    [ ! -L "$LEDGER" ] && { [ ! -e "$LEDGER" ] || [ -f "$LEDGER" ]; }
}
remove_review_wakes_locked() {
  local id=$1 tmp
  [ -e "$FM_WAKE_QUEUE" ] || return 0
  [ -f "$FM_WAKE_QUEUE" ] && [ ! -L "$FM_WAKE_QUEUE" ] || return 2
  tmp=$(mktemp "$STATE/.wake-queue.cancel.XXXXXX") || return 2
  if ! awk -F '\t' -v id="$id" '
    !($3 == "check" && index($4, "commitment-review:") == 1 &&
      index($5, "commitment review due: task=" id " priority=") == 1) { print }
  ' "$FM_WAKE_QUEUE" > "$tmp" || ! chmod 600 "$tmp" || ! _fm_atomic_replace "$tmp" "$FM_WAKE_QUEUE"; then
    rm -f "$tmp"
    return 2
  fi
}
cancel() {
  local id=$1 session=$2 generation=$3 expected_request=$4 home record ids line binding='' status=0
  [[ "$id" =~ ^[A-Za-z0-9._-]+$ && "$expected_request" =~ ^[a-f0-9-]{36}$ ]] || return 3
  if enrollment_role_refused; then return 3; fi
  owner_identity_valid "$session" || return 3
  owner_identity_valid "$generation" || return 3
  owner_matches "$session" "$generation" || return 3
  home=$(home_hash) || return 2
  mkdir -p "$DATA" && store_valid && [ -f "$LEDGER" ] || return 2
  fm_lock_acquire_wait "$LOCK" || return 2
  if ! owner_matches "$session" "$generation"; then
    fm_lock_release "$LOCK"
    return 3
  fi
  record="<!-- fm-commitment-cancel:v1 id=$id home=$home -->"
  ids=$(enrolled_ids) || { fm_lock_release "$LOCK"; return 2; }
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "<!-- fm-commitment-intake:v2 id=$id home=$home request="*)
        binding=${line#* request=}
        binding=${binding%% digest=*}
        ;;
    esac
  done < "$LEDGER"
  if [ "$binding" != "$expected_request" ]; then
    fm_lock_release "$LOCK"
    printf 'commitment cancellation refused: binding changed; inspect the current request reference\n' >&2
    return 3
  fi
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || { fm_lock_release "$LOCK"; return 2; }
  if printf '%s\n' "$ids" | grep -Fxq -- "$id"; then
    printf '%s\n' "$record" >> "$LEDGER" || status=2
  fi
  if [ "$status" -eq 0 ]; then remove_review_wakes_locked "$id" || status=2; fi
  if [ "$status" -eq 0 ]; then clear_ack "$id" || status=2; fi
  # A cancelled enrollment is gone, so its cycle state must not delay a later
  # fresh opt-in for the same task id.
  if [ "$status" -eq 0 ]; then forget_cadence "$id" || status=2; fi
  if [ "$status" -eq 0 ]; then prune_marker_receipt "$id" || status=2; fi
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  fm_lock_release "$LOCK"
  return "$status"
}
revoke() {
  local expected=$1
  if enrollment_role_refused; then return 3; fi
  mkdir -p "$DATA" && store_valid || return 2
  fm_lock_acquire_wait "$LOCK" || return 2
  if [ -f "$ACCEPTANCE" ] && [ ! -L "$ACCEPTANCE" ] &&
      [ "$(< "$ACCEPTANCE")" = "$expected" ]; then
    rm -f "$ACCEPTANCE" || { fm_lock_release "$LOCK"; return 2; }
  fi
  fm_lock_release "$LOCK"
}
refuse() { printf 'clarification required: current head acceptance unavailable\n' >&2; return 3; }
show_target() {
  local id=$1 row eligibility
  [[ "$id" =~ ^[A-Za-z0-9._-]+$ ]] || return 3
  fm_backlog_backend_manual "$CONFIG" && return 3
  row=$(FM_TASKS_AXI_TIMEOUT=3 FM_BACKLOG_ROW_TIMEOUT_SECS=3 fm_backlog_row_show "$DATA" "$id" --full 2>&1) || return 3
  eligibility=$(review_row "$id" "$row") || return 3
  [ "${eligibility%%$'\t'*}" = 1 ] && task_fields "$id" "$row" >/dev/null || return 3
  printf '%s\n' "$row"
}
intake_task_eligible() {
  local row eligibility status
  row=$(FM_TASKS_AXI_TIMEOUT=3 FM_BACKLOG_ROW_TIMEOUT_SECS=3 fm_backlog_row_show "$DATA" "$1" --full 2>&1) || return 2
  eligibility=$(review_row "$1" "$row") || return 2
  [ "${eligibility%%$'\t'*}" = 1 ] || return 3
  task_fields "$1" "$row" >/dev/null && return 0
  status=$?
  case "$status" in 3|4) return 3 ;; *) return 2 ;; esac
}
intake() {
  local id=$1 request=$2 supplied_digest=${3:-} version accepted_id accepted_request digest session generation extra
  local expected record home_digest tmp='' status=0 result line last_record='' historical_match=0
  [[ "$id" =~ ^[A-Za-z0-9._-]+$ && "$request" =~ ^[a-f0-9-]{36}$ ]] || { refuse; return 3; }
  if enrollment_role_refused; then return 3; fi
  [ -f "$ACCEPTANCE" ] && [ ! -L "$ACCEPTANCE" ] && [ -r "$ACCEPTANCE" ] &&
    [ "$(wc -l < "$ACCEPTANCE")" -eq 1 ] || { refuse; return 3; }
  IFS=$'\t' read -r version accepted_id accepted_request digest session generation extra < "$ACCEPTANCE" || { refuse; return 3; }
  if ! { [ "$version" = v1 ] && [ "$accepted_id" = "$id" ] && [ "$accepted_request" = "$request" ] &&
      [[ "$digest" =~ ^[a-f0-9]{64}$ ]] && owner_identity_valid "$session" && owner_identity_valid "$generation" &&
      [ -z "$extra" ] && owner_matches "$session" "$generation"; }; then
    refuse; return 3
  fi
  if [ -n "$supplied_digest" ] && [ "$digest" != "$supplied_digest" ]; then refuse; return 3; fi
  expected=$(< "$ACCEPTANCE")
  if fm_backlog_backend_manual "$CONFIG"; then revoke "$expected" || return 2; return 3; fi
  FM_BACKLOG_ROW_TIMEOUT_SECS=3 fm_backlog_row_probe "$DATA" "$id" >/dev/null 2>&1 || status=$?
  if [ "$status" -ne 0 ]; then
    if [ "$FM_BACKLOG_ROW_RESULT" = not_found ]; then revoke "$expected" || return 2; return 3; fi
    return 2
  fi
  [ "$FM_BACKLOG_ROW_RESULT" = found ] || return 2
  if intake_task_eligible "$id"; then
    :
  else
    status=$?
    if [ "$status" -eq 3 ]; then refuse; fi
    return "$status"
  fi
  home_digest=$(home_hash) || return 2
  mkdir -p "$DATA" && store_valid || return 2
  fm_lock_acquire_wait "$LOCK" || return 2
  if [ ! -f "$ACCEPTANCE" ] || [ -L "$ACCEPTANCE" ] ||
      [ "$(wc -l < "$ACCEPTANCE")" -ne 1 ] ||
      [ "$(< "$ACCEPTANCE")" != "$expected" ] || ! owner_matches "$session" "$generation" ||
      { [ -n "$supplied_digest" ] && [ "$digest" != "$supplied_digest" ]; }; then
    refuse || true
    status=3
  else
    record="<!-- fm-commitment-intake:v2 id=$id home=$home_digest request=$request digest=$digest -->"
    if [ -f "$LEDGER" ]; then
      while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
          *fm-commitment-intake:*)
            if ! [[ "$line" =~ ^\<\!--\ fm-commitment-intake:v2\ id=([A-Za-z0-9._-]+)\ home=([a-f0-9]{32})\ request=([a-f0-9-]{36})\ digest=([a-f0-9]{64})\ --\>$ ]]; then status=2; break; fi
            if [ "${BASH_REMATCH[1]}" = "$id" ] && [ "${BASH_REMATCH[2]}" = "$home_digest" ]; then
              last_record=$line
              [ "$line" != "$record" ] || historical_match=1
            fi
            ;;
          *fm-commitment-cancel:*)
            if ! [[ "$line" =~ ^\<\!--\ fm-commitment-cancel:v1\ id=([A-Za-z0-9._-]+)\ home=([a-f0-9]{32})\ --\>$ ]]; then status=2; break; fi
            if [ "${BASH_REMATCH[1]}" = "$id" ] && [ "${BASH_REMATCH[2]}" = "$home_digest" ]; then last_record=cancel; fi
            ;;
        esac
      done < "$LEDGER"
    fi
    if [ "$status" -eq 0 ]; then
      case "$last_record" in
        "$record") status=4 ;;
        cancel) [ "$historical_match" -eq 0 ] || status=3 ;;
        '') ;;
        *) status=3 ;;
      esac
    fi
    if [ "$status" -eq 0 ] || [ "$status" -eq 4 ]; then
      if intake_task_eligible "$id"; then
        :
      else
        status=$?
      fi
    fi
    if [ "$status" -eq 0 ]; then
      tmp=$(mktemp "$DATA/.commitments.XXXXXX") || status=2
      if [ "$status" -eq 0 ]; then
        if [ -f "$LEDGER" ]; then cp "$LEDGER" "$tmp" || status=2; else printf '# Commitment bindings\n\n' > "$tmp" || status=2; fi
      fi
      if [ "$status" -eq 0 ]; then
        [ ! -s "$tmp" ] || [ "$(tail -c 1 "$tmp" | od -An -tu1 | tr -d '[:space:]')" = 10 ] || printf '\n' >> "$tmp"
        printf '%s\n' "$record" >> "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$LEDGER" || status=2
      fi
    fi
    if [ "$status" -eq 0 ] || [ "$status" -eq 4 ]; then
      grep -Fxq -- "$record" "$LEDGER" || status=2
      if [ "$status" -eq 0 ] || [ "$status" -eq 4 ]; then
        if intake_task_eligible "$id"; then
          rm -f "$ACCEPTANCE" || status=2
        else
          result=$?
          if [ "$status" -eq 0 ]; then
            printf '<!-- fm-commitment-cancel:v1 id=%s home=%s -->\n' "$id" "$home_digest" >> "$LEDGER" || result=2
          fi
          status=$result
        fi
      fi
    fi
  fi
  [ -z "$tmp" ] || rm -f "$tmp"
  fm_lock_release "$LOCK"
  [ "$status" -eq 4 ] && return 0
  return "$status"
}
# The supported enrollment entry point: prove this session owns the home lock,
# bind the acceptance tuple to the exact row show-target prints, then reuse the
# existing intake refusal and revocation semantics. Nothing is written before
# the owner, path, and backend proofs pass.
accept_intake() {  # <task-id> [request-ref]
  local id=$1 request=${2:-} row digest marker session generation expected tmp
  [[ "$id" =~ ^[A-Za-z0-9._-]+$ ]] || { refuse; return 3; }
  if enrollment_role_refused; then return 3; fi
  marker=$(owner_marker_path) || { refuse; return 3; }
  session=$(owner_session) || { refuse; return 3; }
  generation=$(owner_generation "$marker") || { refuse; return 3; }
  validate_owner "$generation" || { refuse; return 3; }
  fm_backlog_backend_manual "$CONFIG" && { refuse; return 3; }
  [ ! -L "$STATE" ] && { [ ! -e "$STATE" ] || [ -d "$STATE" ]; } || return 2
  store_valid || return 2
  mkdir -p "$STATE" "$DATA" || return 2
  if [ -z "$request" ]; then
    request=$(uuidgen 2>/dev/null | tr '[:upper:]' '[:lower:]')
    case "$request" in
      ????????-????-????-????-????????????) ;;
      *) request=$(node -e 'process.stdout.write(require("node:crypto").randomUUID())' 2>/dev/null) || return 2 ;;
    esac
  fi
  [[ "$request" =~ ^[a-f0-9-]{36}$ ]] || { refuse; return 3; }
  row=$(show_target "$id") || return $?
  digest=$(hash_sha256 "$row"$'\n') || return 2
  expected=$(printf 'v1\t%s\t%s\t%s\t%s\t%s' "$id" "$request" "$digest" "$session" "$generation")
  [ ! -L "$ACCEPTANCE" ] && { [ ! -e "$ACCEPTANCE" ] || [ -f "$ACCEPTANCE" ]; } || return 2
  tmp=$(umask 077; mktemp "$STATE/.commitment-intake-acceptance.XXXXXX") || return 2
  if ! printf '%s\n' "$expected" > "$tmp" || ! chmod 600 "$tmp" || ! mv -f "$tmp" "$ACCEPTANCE"; then
    rm -f "$tmp"
    return 2
  fi
  intake "$id" "$request" "$digest"
}
validate_owner() {
  local marker generation session
  marker=$(owner_marker_path) || return 3
  generation=$(owner_generation "$marker") || return 3
  session=$(owner_session) || return 3
  [ -n "$generation" ] && [ -n "$session" ] || return 3
  [ "$generation" = "$1" ] && owner_matches "$session" "$generation" || return 3
}
validate_intake() {
  local id=$1 request=$2 digest=$3 home record line last_record='' status=0 marker session generation
  [[ "$id" =~ ^[A-Za-z0-9._-]+$ && "$request" =~ ^[a-f0-9-]{36}$ && "$digest" =~ ^[a-f0-9]{64}$ ]] || return 3
  marker=$(owner_marker_path) || return 3
  session=$(owner_session) || return 3
  generation=$(owner_generation "$marker") || return 3
  validate_owner "$generation" || return 3
  home=$(home_hash) || return 2
  store_valid && [ -f "$LEDGER" ] || return 3
  fm_lock_acquire_wait "$LOCK" || return 2
  if ! owner_matches "$session" "$generation"; then
    fm_lock_release "$LOCK"
    return 3
  fi
  record="<!-- fm-commitment-intake:v2 id=$id home=$home request=$request digest=$digest -->"
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      *fm-commitment-intake:*)
        if ! [[ "$line" =~ ^\<\!--\ fm-commitment-intake:v2\ id=([A-Za-z0-9._-]+)\ home=([a-f0-9]{32})\ request=([a-f0-9-]{36})\ digest=([a-f0-9]{64})\ --\>$ ]]; then status=2; break; fi
        if [ "${BASH_REMATCH[1]}" = "$id" ] && [ "${BASH_REMATCH[2]}" = "$home" ]; then last_record=$line; fi
        ;;
      *fm-commitment-cancel:*)
        if ! [[ "$line" =~ ^\<\!--\ fm-commitment-cancel:v1\ id=([A-Za-z0-9._-]+)\ home=([a-f0-9]{32})\ --\>$ ]]; then status=2; break; fi
        if [ "${BASH_REMATCH[1]}" = "$id" ] && [ "${BASH_REMATCH[2]}" = "$home" ]; then last_record=cancel; fi
        ;;
    esac
  done < "$LEDGER"
  if [ "$status" -eq 0 ] && [ "$last_record" = "$record" ]; then
    if fm_backlog_backend_manual "$CONFIG"; then
      status=3
    else
      if intake_task_eligible "$id"; then
        :
      else
        status=$?
      fi
    fi
  fi
  fm_lock_release "$LOCK"
  [ "$status" -eq 0 ] || return "$status"
  [ "$last_record" = "$record" ] || return 3
}
file_audit_finding() {  # <suffix> <title> <body> <now>
  local suffix=$1 title=$2 body=$3 now=$4 day id
  day=$(epoch_day "$now")
  id="commitment-audit-$day-$suffix"
  id=$(printf '%s' "$id" | tr -c 'A-Za-z0-9._-' '-')
  if FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
      bash "$SCRIPT_DIR/fm-tasks-axi.sh" show "$id" >/dev/null 2>&1; then
    printf 'filed: %s (existing)\n' "$id"
    return 0
  fi
  if FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
      bash "$SCRIPT_DIR/fm-tasks-axi.sh" add "$id" "$title" --kind followup --body "$body" >/dev/null 2>&1; then
    printf 'filed: %s\n' "$id"
    return 0
  fi
  printf 'audit: could not file finding %s\n' "$id" >&2
  return 1
}
prune_reminder_logs() {  # <now>: drop reminder log lines older than the retention window
  local cutoff file tmp
  cutoff=$(( $1 - REMINDER_LOG_RETENTION_SECS ))
  reminder_dir_valid || return 1
  [ -d "$REMINDER_STATE_DIR" ] || return 0
  for file in "$REMINDER_STATE_DIR"/*.log; do
    [ -f "$file" ] && [ ! -L "$file" ] || continue
    reminder_private_file_path "$file" || return 1
    tmp=$(umask 077; mktemp "$REMINDER_STATE_DIR/.prune.XXXXXX") || return 1
    if awk -v cutoff="$cutoff" '
        {
          ts = ""
          n = split($0, parts, " ")
          for (i = 1; i <= n; i++) if (index(parts[i], "ts=") == 1) { ts = substr(parts[i], 4); break }
        }
        ts == "" || ts + 0 >= cutoff { print }
      ' "$file" > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$file"; then
      :
    else
      rm -f "$tmp"
      return 1
    fi
  done
}
run_audit() {
  local now start kind a b c finding audit_dir tmp line status=0 scan_failures=0 discord_failures=0
  local decisions=0 commitments=0 reminders=0 tiers_strong=0 tiers_action=0 tiers_none=0
  local cap_hits=0 summary='' report='' anomalies='' week_from week_to failure_since failure_status
  local enrolled='' audit_row audit_state audit_held audit_blocked
  fm_backlog_backend_manual "$CONFIG" && return 0
  now=$(date +%s 2>/dev/null || true)
  [[ "$now" =~ ^[0-9]+$ ]] || { printf 'audit: clock unavailable\n' >&2; return 2; }
  start=$((now - REMINDER_AUDIT_WINDOW_SECS))
  week_from=$(epoch_iso "$start")
  week_to=$(epoch_iso "$now")
  ensure_reminder_dir || return 1
  prune_reminder_logs "$now" || status=1
  if [ -f "$REMINDER_DECISION_LOG" ] && [ ! -L "$REMINDER_DECISION_LOG" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      case "$line" in
        SUMMARY\ *) read -r kind decisions commitments reminders tiers_strong tiers_action tiers_none cap_hits <<< "$line" ;;
        REMINDER\ *)
          read -r kind a b <<< "$line"
          report="${report}reminders task=${a#id=} fired=${b#fired=}"$'\n' ;;
        NONEONLY\ *)
          read -r kind a b c <<< "$line"
          a=${a#id=}; b=${b#decisions=}; c=${c#none=}
          # A commitment that finished, was cancelled, or is no longer enrolled
          # after those decisions is not stalled now, so its old decisions must
          # not raise new follow-up work.
          [ -n "$enrolled" ] || enrolled=$(enrolled_ids) || enrolled=unavailable
          if [ "$enrolled" = unavailable ] || ! printf '%s\n' "$enrolled" | grep -Fxq -- "$a"; then
            report="${report}audit-skip task=$a type=never_left_none reason=not_enrolled"$'\n'
            continue
          fi
          if ! audit_row=$(review_row "$a"); then
            report="${report}audit-skip task=$a type=never_left_none reason=unreadable"$'\n'
            continue
          fi
          IFS=$'\t' read -r _ _ _ _ _ _ audit_state audit_held audit_blocked <<< "$audit_row"
          if [ "$audit_state" = 'done' ] || [ "$audit_held" != no ] || [ "$audit_blocked" != no ]; then
            report="${report}audit-skip task=$a type=never_left_none reason=inactive state=$audit_state held=$audit_held blocked=$audit_blocked"$'\n'
            continue
          fi
          finding=$(file_audit_finding "none-$a" "Commitment audit: $a never left the none tier" \
            "$(printf 'Owner: firstmate\nFinish line: Explain why commitment %s showed no observable progress all week, then resolve or close it.\nNext action: Inspect task=%s in %s and its native task; decide whether the work is stalled, miswired, or waiting on a decision.\nEvidence: decisions=%s none=%s window=%s..%s log=%s' \
              "$a" "$a" "$REMINDER_DECISION_LOG" "$b" "$c" "$week_from" "$week_to" "$REMINDER_DECISION_LOG")" "$now") || status=1
          anomalies="${anomalies}anomaly task=$a type=never_left_none decisions=$b none=$c; ${finding}"$'\n' ;;
      esac
    done < <(awk -v start="$start" -v now="$now" '
      function field(line, name,   i, n, a) {
        n = split(line, a, " ")
        for (i = 1; i <= n; i++) {
          if (index(a[i], name "=") == 1) return substr(a[i], length(name) + 2)
        }
        return ""
      }
      {
        ts = field($0, "ts") + 0
        if (ts < start || ts > now) next
        id = field($0, "id")
        if (id == "") next
        tier = field($0, "tier")
        evidence = field($0, "evidence")
        fired = field($0, "fired") + 0
        cap = field($0, "cap") + 0
        total++
        ids[id] = 1
        if (tier == "strong") strong++
        else if (tier == "action") action++
        else none++
        if (fired == 1) { reminders++; fired_by[id]++ }
        if (cap == 1) cap_hits++
        if (evidence != "baseline") {
          seen[id]++
          if (tier == "none") none_seen[id]++
          if (!(id in fst) || ts < fst[id]) fst[id] = ts
          if (ts > lst[id]) lst[id] = ts
        }
      }
      END {
        nids = 0
        for (id in ids) arr[++nids] = id
        for (i = 2; i <= nids; i++) {
          v = arr[i]; j = i - 1
          while (j >= 1 && arr[j] > v) { arr[j + 1] = arr[j]; j-- }
          arr[j + 1] = v
        }
        printf "SUMMARY %d %d %d %d %d %d %d\n", total, nids, reminders, strong, action, none, cap_hits
        for (i = 1; i <= nids; i++) {
          id = arr[i]
          if (fired_by[id] > 0) printf "REMINDER id=%s fired=%d\n", id, fired_by[id]
          if (seen[id] >= 2 && none_seen[id] == seen[id] && lst[id] - fst[id] >= 86400)
            printf "NONEONLY id=%s decisions=%d none=%d\n", id, seen[id], none_seen[id]
        }
      }
    ' "$REMINDER_DECISION_LOG")
  fi
  if [ -f "$REMINDER_FAILURE_LOG" ] && [ ! -L "$REMINDER_FAILURE_LOG" ]; then
    read -r scan_failures discord_failures <<< "$(awk -v start="$start" -v now="$now" '
      function field(line, name,   i, n, a) {
        n = split(line, a, " ")
        for (i = 1; i <= n; i++) if (index(a[i], name "=") == 1) return substr(a[i], length(name) + 2)
        return ""
      }
      {
        ts = field($0, "ts") + 0
        if (ts < start || ts > now) next
        if (field($0, "kind") == "scan_failed") scans++
        if (field($0, "kind") == "discord_failed") sends++
      }
      END { print scans + 0, sends + 0 }
    ' "$REMINDER_FAILURE_LOG")"
  fi
  if [ -f "$FAILURE_MARKER" ] && [ ! -L "$FAILURE_MARKER" ]; then
    # The marker exists only while scans fail; the next successful scan clears it.
    # A weekly audit that finds it set reports the live episode itself, because a
    # scan that fails for weeks logs only its first line.
    failure_since=$(stat_mtime "$FAILURE_MARKER" 2>/dev/null || printf 0)
    failure_status=$(head -1 "$FAILURE_MARKER" 2>/dev/null || true)
    finding=$(file_audit_finding "scan-failing" "Commitment audit: commitment scan is failing now" \
      "$(printf 'Owner: firstmate\nFinish line: Restore a successful commitment scan, which clears the failure marker.\nNext action: Inspect the native task source and the commitment ledger; no commitment reminder is delivered while the scan fails.\nEvidence: %s (status %s, failing since %s)' "$FAILURE_MARKER" "$failure_status" "$(epoch_iso "$failure_since")")" \
      "$now") || status=1
    anomalies="${anomalies}anomaly type=scan_failing status=$failure_status since=$(epoch_iso "$failure_since"); ${finding}"$'\n'
  fi
  if [ "$decisions" -eq 0 ] && [ "$scan_failures" -eq 0 ] && [ "$discord_failures" -eq 0 ] && [ -z "$anomalies" ]; then
    return "$status"
  fi
  if [ "$scan_failures" -ge 2 ]; then
    finding=$(file_audit_finding "scan-failures" "Commitment audit: repeated commitment scan failures" \
      "$(printf 'Owner: firstmate\nFinish line: Restore healthy commitment scanning and confirm no scan episode is still failing.\nNext action: Inspect the native task source and the commitment ledger; repeated scan failures silence every commitment reminder.\nEvidence: scan_failures=%s window=%s..%s log=%s' "$scan_failures" "$week_from" "$week_to" "$REMINDER_FAILURE_LOG")" "$now") || status=1
    anomalies="${anomalies}anomaly type=repeated_scan_failures count=$scan_failures; ${finding}"$'\n'
  fi
  if [ "$discord_failures" -ge 1 ]; then
    finding=$(file_audit_finding "discord-notices" "Commitment audit: cap notice was not delivered" \
      "$(printf 'Owner: firstmate\nFinish line: Restore cap notice delivery and confirm the affected commitment owner was told another way.\nNext action: Inspect the reviewed sender refusal in the failure log; a failed cap notice is not retried for that commitment and day.\nEvidence: discord_failures=%s window=%s..%s log=%s' "$discord_failures" "$week_from" "$week_to" "$REMINDER_FAILURE_LOG")" "$now") || status=1
    anomalies="${anomalies}anomaly type=discord_failed count=$discord_failures; ${finding}"$'\n'
  fi
  summary="commitment audit week=$week_from..$week_to decisions=$decisions commitments=$commitments reminders=$reminders tiers=strong:$tiers_strong,action:$tiers_action,none:$tiers_none cap_hits=$cap_hits scan_failures=$scan_failures discord_failures=$discord_failures log=$REMINDER_DECISION_LOG"
  audit_dir="$DATA/commitment-audit"
  if [ -L "$audit_dir" ] || { [ -e "$audit_dir" ] && [ ! -d "$audit_dir" ]; }; then
    printf 'audit: commitment audit directory is unsafe\n' >&2
    status=1
  else
    (umask 077; mkdir -p "$audit_dir") 2>/dev/null || true
    tmp=$(umask 077; mktemp "$audit_dir/.audit.XXXXXX" 2>/dev/null) || tmp=
    if [ -z "$tmp" ]; then
      printf 'audit: could not create the weekly summary\n' >&2
      status=1
    elif printf '%s\n%s%s' "$summary" "$report" "$anomalies" > "$tmp" && chmod 600 "$tmp" &&
        mv -f "$tmp" "$audit_dir/$(epoch_date "$now").md"; then
      :
    else
      rm -f "$tmp"
      printf 'audit: could not write the weekly summary\n' >&2
      status=1
    fi
  fi
  printf '%s' "$anomalies"
  return "$status"
}
case "${1:-}" in
  intake) { [ "$#" -eq 3 ] || [ "$#" -eq 4 ]; } || exit 2; intake "$2" "$3" "${4:-}" ;;
  validate-intake) [ "$#" -eq 4 ] || exit 2; validate_intake "$2" "$3" "$4" ;;
  validate-owner) [ "$#" -eq 2 ] || exit 2; validate_owner "$2" ;;
  accept-intake) { [ "$#" -eq 2 ] || [ "$#" -eq 3 ]; } || exit 2; accept_intake "$2" "${3:-}" ;;
  show-target) [ "$#" -eq 2 ] || exit 2; show_target "$2" ;;
  intake-revoke) [ "$#" -eq 1 ] || exit 2; IFS= read -r expected || exit 2; revoke "$expected" ;;
  cancel) [ "$#" -eq 5 ] || exit 2; cancel "$2" "$3" "$4" "$5" ;;
  scan)
    [ "$#" -eq 1 ] || exit 2
    fm_run_timed 180 bash "$0" scan-work && clear_failure
    ;;
  scan-work) [ "$#" -eq 1 ] || exit 2; scan ;;
  audit)
    { [ "$#" -eq 1 ] || { [ "$#" -eq 2 ] && [ "$2" = --scheduled ]; }; } || exit 2
    run_audit ;;
  report-failure) [ "$#" -eq 2 ] || exit 2; report_failure "$2" ;;
  record-ack) [ "$#" -eq 3 ] || exit 2; record_ack "$2" "$3" ;;
  needed) [ "$#" -eq 1 ] || exit 2; needed ;;
  ready) [ "$#" -eq 1 ] || exit 2; ready ;;
  *) exit 2 ;;
esac
