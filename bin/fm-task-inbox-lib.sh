#!/usr/bin/env bash
# fm-task-inbox-lib.sh - the per-task steering inbox: durable records plus a
# constant doorbell.
#
# ONE owner of the steering-inbox contract: the record format, sequence
# allocation, the idempotent re-enqueue dedup, the handled/ acknowledgement,
# the self-describing doorbell line, and the watcher's re-ring ladder policy.
# bin/fm-send.sh writes and rings locally, the host-local remote steer leg
# (bin/fm-remote-secondmate-control.sh cmd_send) writes idempotently and rings
# on the remote host, bin/fm-watch.sh polls and re-rings, and the brief
# scaffold (bin/fm-brief.sh) tells the worker how to read and acknowledge;
# none of them restates the format.
#
# Design (captain-adopted, data/fm-send-reliability-reframe-s1/report.md): the
# payload moves to the filesystem, which is reliable; the backend endpoint carries
# only a short constant doorbell line. While the endpoint remains available, that
# line does not need to be reliable because ringing it again is free. A
# duplicated doorbell is a no-op by construction (the worker finds the inbox
# empty or already handled), and a swallowed doorbell is detected by the
# absence of the worker's acknowledgement and re-rung on a bounded schedule.
# A positively dead or missing endpoint bypasses that schedule without being
# submitted to, and its unhandled record surfaces through the ordinary stale wake
# into stuck-crewmate-recovery.
#
# Layout under <state-dir>:
#   <task>.inbox/NNN.msg       one durable steer, numeric sequence, atomic rename
#   <task>.inbox/handled/      the worker's `mv` here IS the acknowledgement
#   <task>.inbox/.seq.lock     serializes sequence allocation across writers
#                              (the session and the away daemon)
#   <task>.inbox/.ring-state   watcher re-ring ladder: "<msg>\t<count>\t<epoch>"
#   <task>.inbox/.busy-state   consecutive busy deferrals: "<msg>\t<count>"
#   <task>.inbox/.escalated    names of records already surfaced as stale,
#                              one per line, so later polls suppress another
#                              escalation for them and move to the next record
#   <task>.inbox/.age-escalated  names of secondmate records already reported
#                              at the age ceiling; they stay on the ladder
#   <task>.inbox/.retry-ring   name of a fire-and-forget record still owed its
#                              one retry ring (fm_task_inbox_mark_retry)
#   <task>.inbox/.recover-state  automatic secondmate recovery budget:
#                              "<msg>\t<count>\t<epoch>\t<spawn-gen>"
#   <task>.inbox/receipts.jsonl  append-only result receipts (below)
#   <task>.inbox/.receipt-open   receipts still owed, one per record:
#                              "<msg>\t<accepted|picked_up|started>\t<status-byte-offset>"
#   <task>.inbox/.last-ring    the last delivery attempt by any ring path:
#                              "<msg>\t<rang|composer-pending|composer-unproven|send-failed|endpoint-gone>\t<epoch>"
#   <task>.inbox/.composer     the composer verdict that attempt read:
#                              "<empty|pending|pending-unproven|unknown>\t<epoch>"
#
# Typed receipts (receipts.jsonl): docs/supervision-events.md "Typed receipts"
# owns the contract. JSON field bytes: one JSON object per line, only appended,
# in this order for one message:
#   {"v":1,"ts":<epoch>,"msg":"<NNN.msg>","receipt":"accepted"}
#   {"v":1,"ts":<epoch>,"msg":"<NNN.msg>","receipt":"picked_up"}
#   {"v":1,"ts":<epoch>,"msg":"<NNN.msg>","receipt":"started",<line>}
#   {"v":1,"ts":<epoch>,"msg":"<NNN.msg>","receipt":"progress",<line>}  (zero or more)
#   {"v":1,"ts":<epoch>,"msg":"<NNN.msg>","receipt":"result",<line>,
#    "outcome":"<done|failed|blocked|needs-decision|paused>"}
# where <line> is "state":"<the status line's verb>","text":"<the line after its
# first colon, at most 2000 characters>","status_at":<its [at=] epoch, or null>.
#
# Record format (fm_task_inbox_write / fm_task_inbox_body):
#   schema=fm-task-inbox.v1
#   at=<utc timestamp>
#   body-terminator=1          present on records written with a synthetic final newline
#   delivery=fire-and-forget   present only when the re-ring ladder must ignore it
#                              (it still gets one retry ring; see below)
#   --
#   <exact message text; newlines are legal; a marked secondmate request keeps
#    its from-firstmate marker and corr token verbatim in this body>
# A body may end with the standing captain holds block bin/fm-send.sh appends:
# a blank line, then a line starting with FM_TASK_INBOX_HOLDS_HEAD, to the end
# (bin/fm-order.sh owns holds). The idempotent dedup ignores that block.
#
# Sequence numbers are never reused within a task: allocation scans both the
# inbox root and handled/, so a message is processed at most once per worker
# lifetime even if every doorbell is duplicated. Concurrent writers serialize
# on .seq.lock; the worst racing outcome is ordering, never loss.
#
# Re-ring ladder (fm_task_inbox_due_action): an unhandled message older than
# FM_TASK_INBOX_GRACE_SECS is due one delivery attempt per grace period; an
# attempt may ring or be skipped to protect another draft in a proven pending
# composer; an unsubmitted copy of this doorbell is retried. After
# FM_TASK_INBOX_RING_MAX attempts without an acknowledgement it escalates. The
# caller owns the busy and recovery-grade endpoint checks: due actions deferred
# by the caller's delivery guard consume a separate durable consecutive-poll budget,
# FM_TASK_INBOX_BUSY_MAX. At that bound the same escalation path surfaces a
# stuck-busy reason without submission. An allowed due check or acknowledgement
# resets this budget. fm-busy-lib.sh owns the backend-specific delivery guard.
# Fire-and-forget retries remain outside escalation. A positively
# dead or missing endpoint skips delivery and the ladder and escalates directly.
# A secondmate's oldest unescalated record at or past
# FM_TASK_INBOX_SECONDMATE_ESCALATE_SECS (default 300) is due `escalate-age`
# once, before grace and before the ring ladder, so the watcher surfaces it
# without another interrupt. That report is recorded in .age-escalated, not
# .escalated, so the record then continues on the ring ladder and automatic
# recovery. Younger records and other kinds stay on the ladder.
# Fire-and-forget retries stay outside that ceiling.
# This library owns the schedule, durable budgets, and escalation marker.
#
# Automatic recovery (fm_task_inbox_recover_next): for a local secondmate the
# watcher answers a spent ladder or busy budget with the existing lifecycle
# interrupt plus an ordinary doorbell instead of an alarm, at most
# FM_TASK_INBOX_RECOVER_MAX (2) times for the same ladder record of the same
# worker generation, and never before that record is
# FM_TASK_INBOX_RECOVER_AFTER seconds old (the charter's 5-minute
# acknowledgement allowance, bin/fm-brief.sh). Each recovery is persisted
# before it runs and restarts the ladder, so the acknowledgement stays the
# only progress proof and a crash can never repeat a slot. The first slot
# rings without interrupting when the parent channel already proves an answer
# to that exact record (fm_task_inbox_record_answered). With both slots spent,
# the ordinary single escalation follows. Records are never moved, edited or
# deleted here.
# If delivery-attempt or busy-deferral bookkeeping fails while the record remains unhandled,
# the caller surfaces that failure instead of retrying silently; a concurrently
# removed inbox is a quiet no-op. Escalation deliberately queues the wake before
# writing the deduplication marker: normal polls surface a message once, while a
# crash or marker failure may produce a rare duplicate rather than silently lose
# a wake.
#
# Retry ring (fm_task_inbox_mark_retry): only while config/wait-no-turns is
# present. A fire-and-forget record never enters the ladder, but when
# fm-send's ring at enqueue did not land
# (fm_task_inbox_ring returned 1 or 2) it marks the record, and one grace later
# the due action is `retry`: once the worker has no open decision of its own,
# the watcher rings once more and spends the mark
# whatever the result, so the record never rings a third time and never
# escalates. A waiting worker does not poll its inbox (bin/fm-brief.sh), so
# without this retry the record could sit unread until a checkpoint. A pending ordinary record's
# ladder rings the same inbox, so the retry waits behind it, and an
# acknowledged record drops its mark. The remote steer leg has no watcher
# ladder and owes no retry.
#
# Inbox names containing bytes outside printable ASCII are unsupported. The
# doorbell refuses them rather than sending terminal control bytes to a pane.
#
# fm_task_inbox_ring requires bin/fm-backend.sh's dispatch (sourced below); the
# other helpers are dependency-light. Sourced by bin/fm-send.sh, bin/fm-watch.sh,
# and tests. No side effects on source beyond its sourced libraries.
#
# Tunables (env):
#   FM_TASK_INBOX_GRACE_SECS   default 90; delivery-attempt grace and spacing
#   FM_TASK_INBOX_RING_MAX     default 3; delivery attempts before escalation
#   FM_TASK_INBOX_BUSY_MAX     default 2; consecutive busy-deferred due polls before escalation
#   FM_TASK_INBOX_RECOVER_AFTER  default 300; record age before automatic recovery
#   FM_TASK_INBOX_SECONDMATE_ESCALATE_SECS  default 300; unread secondmate instruction age before a stale wake with no further interrupt

_FM_TASK_INBOX_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Both dependencies are canonical lint roots in their own right. Keep them as
# analysis boundaries here so ShellCheck's external-source traversal does not
# recursively duplicate the full backend graph for every inbox consumer.
# shellcheck source=/dev/null
. "$_FM_TASK_INBOX_LIB_DIR/fm-wake-lib.sh"
# shellcheck source=/dev/null
. "$_FM_TASK_INBOX_LIB_DIR/fm-backend.sh"

FM_TASK_INBOX_SCHEMA='fm-task-inbox.v1'
FM_TASK_INBOX_GRACE_DEFAULT=90
FM_TASK_INBOX_RING_MAX_DEFAULT=3
FM_TASK_INBOX_BUSY_MAX_DEFAULT=2
FM_TASK_INBOX_LOCK_WAIT_DEFAULT=5
FM_TASK_INBOX_RECOVER_AFTER_DEFAULT=300
FM_TASK_INBOX_SECONDMATE_ESCALATE_DEFAULT=300

fm_task_inbox_grace_secs() {
  local g=${FM_TASK_INBOX_GRACE_SECS:-$FM_TASK_INBOX_GRACE_DEFAULT}
  case "$g" in ''|*[!0-9]*) g=$FM_TASK_INBOX_GRACE_DEFAULT ;; esac
  printf '%s' "$g"
}

fm_task_inbox_recover_after() {
  local a=${FM_TASK_INBOX_RECOVER_AFTER:-$FM_TASK_INBOX_RECOVER_AFTER_DEFAULT}
  case "$a" in ''|*[!0-9]*) a=$FM_TASK_INBOX_RECOVER_AFTER_DEFAULT ;; esac
  printf '%s' "$a"
}

fm_task_inbox_secondmate_escalate_secs() {
  local a=${FM_TASK_INBOX_SECONDMATE_ESCALATE_SECS:-$FM_TASK_INBOX_SECONDMATE_ESCALATE_DEFAULT}
  case "$a" in ''|*[!0-9]*) a=$FM_TASK_INBOX_SECONDMATE_ESCALATE_DEFAULT ;; esac
  printf '%s' "$a"
}

fm_task_inbox_ring_max() {
  local m=${FM_TASK_INBOX_RING_MAX:-$FM_TASK_INBOX_RING_MAX_DEFAULT}
  case "$m" in ''|*[!0-9]*) m=$FM_TASK_INBOX_RING_MAX_DEFAULT ;; esac
  printf '%s' "$m"
}

fm_task_inbox_busy_max() {
  local m=${FM_TASK_INBOX_BUSY_MAX:-$FM_TASK_INBOX_BUSY_MAX_DEFAULT}
  case "$m" in ''|*[!0-9]*) m=$FM_TASK_INBOX_BUSY_MAX_DEFAULT ;; esac
  # Check the length before numeric comparison so oversized input cannot overflow.
  if [ "${#m}" -gt 9 ] || [ "$m" -eq 0 ]; then
    m=$FM_TASK_INBOX_BUSY_MAX_DEFAULT
  fi
  printf '%s' "$m"
}

# Persist before returning the new count, so a fresh watcher continues the same
# bounded wait. A removed or acknowledged record is a quiet no-op.
fm_task_inbox_record_busy() {  # <state-dir> <task-id> <record-path>
  local dir base previous count
  dir=$(fm_task_inbox_dir "$1" "$2")
  base=${3##*/}
  { IFS=$(printf '\t') read -r previous count < "$dir/.busy-state"; } 2>/dev/null || true
  [ "${previous:-}" = "$base" ] || count=0
  case "${count:-}" in ''|*[!0-9]*) count=0 ;; esac
  [ -f "$3" ] || { printf '0'; return 0; }
  count=$((count + 1))
  if ! { printf '%s\t%s\n' "$base" "$count" > "$dir/.busy-state"; } 2>/dev/null; then
    [ -f "$3" ] || { printf '0'; return 0; }
    return 1
  fi
  printf '%s' "$count"
}

fm_task_inbox_clear_busy() {  # <state-dir> <task-id>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  rm -f "$dir/.busy-state" 2>/dev/null
}

fm_task_inbox_dir() {  # <state-dir> <task-id>
  local dir
  fm_task_inbox_dir_into dir "$1" "$2"
  printf '%s' "$dir"
}

fm_task_inbox_dir_into() {  # <out-var> <state-dir> <task-id>
  printf -v "$1" '%s/%s.inbox' "$2" "$3"
}

fm_task_inbox_handled_dir() {  # <state-dir> <task-id>
  printf '%s/%s.inbox/handled' "$1" "$2"
}

# Numeric sequence of one record basename, or fail for a non-record name.
fm_task_inbox_seq_of() {  # <basename>
  local n=${1%.msg}
  [ "$n" != "$1" ] || return 1
  case "$n" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$((10#$n))"
}

# Next unused sequence, scanning the inbox root AND handled/ so an
# acknowledged sequence is never reissued. Caller must hold .seq.lock.
fm_task_inbox_next_seq() {  # <inbox-dir>
  local dir=$1 max=0 d f n
  for d in "$dir" "$dir/handled"; do
    for f in "$d"/*.msg; do
      [ -e "$f" ] || continue
      n=$(fm_task_inbox_seq_of "${f##*/}") || continue
      [ "$n" -le "$max" ] || max=$n
    done
  done
  printf '%03d' "$((max + 1))"
}

fm_task_inbox_lock_acquire() {  # <lock-path>
  local lock=$1 wait=${FM_TASK_INBOX_LOCK_WAIT_SECS:-$FM_TASK_INBOX_LOCK_WAIT_DEFAULT}
  local deadline probe
  case "$wait" in ''|*[!0-9]*) wait=$FM_TASK_INBOX_LOCK_WAIT_DEFAULT ;; esac
  probe=$(mktemp "${lock%/*}/.lock-probe.XXXXXX") || return 1
  rm -f "$probe" || return 1
  if [ ! -e "$lock" ] && [ ! -L "$lock" ]; then
    fm_lock_try_create "$lock" && return 0
  fi
  deadline=$(( $(date +%s) + wait ))
  while ! fm_lock_try_acquire "$lock"; do
    [ "$(date +%s)" -lt "$deadline" ] || return 1
    sleep 0.1
  done
}

# Result receipts. Append one receipt line; <extra> is a JSON fragment that
# starts with a comma, or empty. Receipts are best effort: a failed write never
# changes the steer's own result. Caller holds .seq.lock.
_fm_task_inbox_receipt_append() {  # <inbox-dir> <msg> <receipt> [<extra>]
  local now
  case "$3" in
    accepted|picked_up|started|result)
      if [ -f "$1/receipts.jsonl" ] \
        && jq -e --arg m "$2" --arg r "$3" \
          'select(.msg == $m and .receipt == $r)' "$1/receipts.jsonl" >/dev/null 2>&1; then
        return 0
      fi
      ;;
  esac
  fm_epoch_seconds_to now
  { printf '{"v":1,"ts":%s,"msg":"%s","receipt":"%s"%s}\n' \
      "$now" "$2" "$3" "${4:-}" >> "$1/receipts.jsonl"; } 2>/dev/null
}

# Record the accepted receipt for a new record and open it for the watcher's
# receipt sync, remembering the status log's byte size at enqueue so the
# later receipts only read lines written after this message.
# Caller holds .seq.lock.
_fm_task_inbox_receipt_queue() {  # <inbox-dir> <msg>
  local dir=$1 state task size=0
  state=${dir%/*}
  task=${dir##*/}
  task=${task%.inbox}
  if [ -f "$state/$task.status" ]; then
    size=$(LC_ALL=C wc -c < "$state/$task.status" 2>/dev/null) || size=0
    size=${size//[[:space:]]/}
    case "$size" in ''|*[!0-9]*) size=0 ;; esac
  fi
  _fm_task_inbox_receipt_append "$dir" "$2" accepted || return 0
  { printf '%s\taccepted\t%s\n' "$2" "$size" >> "$dir/.receipt-open"; } 2>/dev/null || true
}

# The <line> members of a started, progress, or result receipt, as a JSON
# fragment with a leading comma, in _FM_TI_LINE. Needs status_line_verb and
# status_line_at_epoch from bin/fm-classify-lib.sh, the status-line grammar's
# owner.
_fm_task_inbox_receipt_line() {  # <status-line> <verb> [outcome]
  local at fragment
  at=$(status_line_at_epoch "$1" 2>/dev/null) || at=''
  fragment=$(jq -cn --arg state "$2" --arg text "${1#*:}" --arg at "$at" --arg outcome "${3:-}" \
    '{state: $state, text: $text[0:2000], status_at: ($at | tonumber? // null)}
     + (if $outcome == "" then {} else {outcome: $outcome} end)' 2>/dev/null) || return 1
  fragment=${fragment#\{}
  _FM_TI_LINE=",${fragment%\}}"
}

# Advance one picked-up record through the complete status lines at or after
# byte <offset> of <log>, appending its started, progress, and result receipts.
# Sets _FM_TI_STAGE (picked_up, started, or result) and _FM_TI_OFFSET to the
# byte after the last line whose receipt is written. Returns 1 when the log
# cannot be read or a receipt cannot be written; the stage and offset then
# still name what was written.
_fm_task_inbox_receipt_advance() {  # <inbox-dir> <msg> <log> <stage> <offset>
  local LC_ALL=C dir=$1 msg=$2 log=$3 data tail complete line verb kind
  _FM_TI_STAGE=$4
  _FM_TI_OFFSET=$5
  [ -f "$log" ] || return 0
  data=$(tail -c "+$((_FM_TI_OFFSET + 1))" "$log" 2>/dev/null; printf x) || return 1
  data=${data%x}
  tail=${data##*$'\n'}
  complete=${data%"$tail"}
  [ -n "$complete" ] || return 0
  while IFS= read -r line; do
    status_line_verb "$line" verb
    case "$verb" in
      working) kind=progress ;;
      done|failed|blocked|needs-decision|paused) kind=result ;;
      *) kind='' ;;
    esac
    if [ -n "$kind" ] && [ "$_FM_TI_STAGE" = picked_up ]; then
      _fm_task_inbox_receipt_line "$line" "$verb" || return 1
      _fm_task_inbox_receipt_append "$dir" "$msg" started "$_FM_TI_LINE" || return 1
      _FM_TI_STAGE=started
      [ "$kind" = result ] || kind=''
    fi
    if [ -n "$kind" ]; then
      if [ "$kind" = result ]; then
        _fm_task_inbox_receipt_line "$line" "$verb" "$verb" || return 1
      else
        _fm_task_inbox_receipt_line "$line" "$verb" || return 1
      fi
      _fm_task_inbox_receipt_append "$dir" "$msg" "$kind" "$_FM_TI_LINE" || return 1
    fi
    _FM_TI_OFFSET=$((_FM_TI_OFFSET + ${#line} + 1))
    if [ "$kind" = result ]; then
      _FM_TI_STAGE=result
      return 0
    fi
  done <<< "${complete%$'\n'}"
}

# fm_task_inbox_receipts_sync: advance every open receipt of <task>'s inbox
# (see "Typed receipts" in the header). An accepted record found in handled/
# gets its picked_up receipt and is then advanced through the task's status
# lines; a record gone from both places is dropped without a receipt. One file
# test when nothing is open. The watcher calls it once per poll for each
# recorded task.
fm_task_inbox_receipts_sync() {  # <state-dir> <task-id>
  local state=$1 task=$2 dir open lock msg stage offset out='' status=0
  dir="$state/$task.inbox"
  open="$dir/.receipt-open"
  [ -s "$open" ] || return 0
  declare -F status_line_verb >/dev/null || return 0
  lock="$dir/.seq.lock"
  fm_task_inbox_lock_acquire "$lock" || return 1
  while IFS=$'\t' read -r msg stage offset; do
    case "$msg" in *.msg) ;; *) continue ;; esac
    case "$offset" in ''|*[!0-9]*) offset=0 ;; esac
    if [ "$stage" = accepted ]; then
      if [ -f "$dir/handled/$msg" ]; then
        _fm_task_inbox_receipt_append "$dir" "$msg" picked_up || {
          out+="$msg"$'\t'"$stage"$'\t'"$offset"$'\n'
          continue
        }
        stage=picked_up
      elif [ -f "$dir/$msg" ]; then
        out+="$msg"$'\t'"$stage"$'\t'"$offset"$'\n'
        continue
      else
        continue
      fi
    fi
    case "$stage" in picked_up|started) ;; *) continue ;; esac
    _fm_task_inbox_receipt_advance "$dir" "$msg" "$state/$task.status" "$stage" "$offset" || true
    [ "$_FM_TI_STAGE" = result ] || out+="$msg"$'\t'"$_FM_TI_STAGE"$'\t'"$_FM_TI_OFFSET"$'\n'
  done < "$open"
  if [ -n "$out" ]; then
    { printf '%s' "$out" > "$open.tmp" && mv -f "$open.tmp" "$open"; } 2>/dev/null || status=1
  else
    rm -f "$open" 2>/dev/null || status=1
  fi
  fm_lock_release "$lock"
  return "$status"
}

# Write one record into the next sequence slot: temp-write, then atomic
# rename. Prints the record path. Caller must hold .seq.lock.
_fm_task_inbox_write_record_locked() {  # <inbox-dir> <text> [delivery-mode]
  local dir=$1 text=$2 delivery_mode=${3:-} seq tmp rec status=0
  seq=$(fm_task_inbox_next_seq "$dir")
  rec="$dir/$seq.msg"
  tmp=$(mktemp "$dir/.staging.XXXXXX") || return 1
  {
    printf 'schema=%s\n' "$FM_TASK_INBOX_SCHEMA"
    printf 'at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    case "$text" in
      *$'\n') : ;;
      *) printf 'body-terminator=1\n' ;;
    esac
    [ "$delivery_mode" != fire-and-forget ] || printf 'delivery=fire-and-forget\n'
    printf -- '--\n'
    case "$text" in
      *$'\n') printf '%s' "$text" ;;
      *) printf '%s\n' "$text" ;;
    esac
  } > "$tmp" && mv "$tmp" "$rec" || status=1
  [ "$status" -eq 0 ] || { rm -f "$tmp"; return 1; }
  _fm_task_inbox_receipt_queue "$dir" "${rec##*/}"
  printf '%s' "$rec"
}

# Durably enqueue one steer: temp-write, then atomic rename into the next
# sequence slot. Prints the record path. Fails without a partial record.
fm_task_inbox_write() {  # <state-dir> <task-id> <text> [delivery-mode]
  local state=$1 task=$2 text=$3 delivery_mode=${4:-} dir lock rec status=0
  dir=$(fm_task_inbox_dir "$state" "$task")
  mkdir -p "$dir/handled" || return 1
  lock="$dir/.seq.lock"
  fm_task_inbox_lock_acquire "$lock" || return 1
  rec=$(_fm_task_inbox_write_record_locked "$dir" "$text" "$delivery_mode") || status=1
  fm_lock_release "$lock"
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$rec"
}

# The first words of the holds block; bin/fm-order.sh's HOLDS_HEAD must match.
FM_TASK_INBOX_HOLDS_HEAD='Standing captain holds'

# Rewrite <file> without a trailing standing-holds block, so a retried steer
# still matches its first record after a hold was sent or lifted.
_fm_task_inbox_strip_holds() {  # <file>
  local text
  text=$(cat "$1"; printf .) || return 1
  text=${text%.}
  case "$text" in
    *$'\n\n'"$FM_TASK_INBOX_HOLDS_HEAD"*) ;;
    *) return 0 ;;
  esac
  printf '%s' "${text%$'\n\n'"$FM_TASK_INBOX_HOLDS_HEAD"*}" > "$1"
}

# Durably enqueue one steer at most once: when a record with the exact same
# body already exists - unhandled or already acknowledged in handled/ - no new
# record is written and the existing record's path is printed instead. Bodies
# compare without their standing-holds block, which can change between retries.
# This is the enqueue primitive for a transport that can fail with completion
# unknown (the remote steer leg over ssh): the caller's safe recovery is to run
# the same enqueue again, and this dedup is what makes the re-run land on the
# same record instead of a duplicate the worker would act on twice. Two
# distinct logical requests never collapse in practice because a marked
# secondmate request embeds a per-request correlation token in its body. The
# local plane keeps plain fm_task_inbox_write: its outcome is synchronous, so
# a repeated identical local steer is a deliberate new instruction, unless the
# caller opts into this dedup with bin/fm-send.sh's FM_SEND_IDEMPOTENT=1 for a
# delivery it may repeat (scout promotion's ship instructions).
fm_task_inbox_write_idempotent() {  # <state-dir> <task-id> <text> [delivery-mode]
  local state=$1 task=$2 text=$3 delivery_mode=${4:-} dir lock want have f rec='' status=0
  local first_line=${3%%$'\n'*} scan_dir
  dir=$(fm_task_inbox_dir "$state" "$task")
  mkdir -p "$dir/handled" || return 1
  lock="$dir/.seq.lock"
  fm_task_inbox_lock_acquire "$lock" || return 1
  if want=$(mktemp "$dir/.dedup.XXXXXX") && have=$(mktemp "$dir/.dedup.XXXXXX"); then
    if printf '%s' "$text" > "$want" && _fm_task_inbox_strip_holds "$want"; then
      # One grep per directory replaces per-record parsing of unrelated history.
      # Header/other-line hits are harmless: mode and exact body still decide.
      # Empty bodies also match the separator, including empty legacy records.
      [ -n "$text" ] || first_line=--
      while IFS= read -r -d '' f; do
        if [ ! -e "$f" ]; then
          case "$f" in
            "$dir"/*.msg)
              f="$dir/handled/${f##*/}"
              [ -e "$f" ] || continue
              ;;
            *) continue ;;
          esac
        fi
        if [ "$delivery_mode" = fire-and-forget ]; then
          fm_task_inbox_is_fire_and_forget "$f" || continue
        elif fm_task_inbox_is_fire_and_forget "$f"; then
          continue
        fi
        if ! fm_task_inbox_body "$f" > "$have" 2>/dev/null; then
          case "$f" in
            "$dir"/*.msg)
              f="$dir/handled/${f##*/}"
              fm_task_inbox_body "$f" > "$have" 2>/dev/null || continue
              ;;
            *) continue ;;
          esac
        fi
        _fm_task_inbox_strip_holds "$have" || continue
        cmp -s "$want" "$have" || continue
        [ ! -e "$dir/handled/${f##*/}" ] || f="$dir/handled/${f##*/}"
        rec=$f
        break
      done < <(
        # Expand handled/ only AFTER scanning pending records: an acknowledgement
        # racing grep must remain visible even if its original path disappeared.
        for scan_dir in "$dir" "$dir/handled"; do
          # A read/argument-limit error must not turn an exact retry into a new
          # request. Fall back to the original scan only on error, not no-match.
          LC_ALL=C grep -lFx --null -- "$first_line" "$scan_dir"/*.msg 2>/dev/null || {
            [ "$?" -eq 1 ] || printf '%s\0' "$scan_dir"/*.msg
          }
        done
      )
    else
      status=1
    fi
    rm -f "$want" "$have"
  else
    rm -f "${want:-}" 2>/dev/null || true
    status=1
  fi
  if [ "$status" -eq 0 ] && [ -z "$rec" ]; then
    rec=$(_fm_task_inbox_write_record_locked "$dir" "$text" "$delivery_mode") || status=1
  fi
  fm_lock_release "$lock"
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$rec"
}

# The exact enqueued text back out of a record.
fm_task_inbox_body() {  # <record-path>
  local meta body_offset synthetic total count
  [ -f "$1" ] || return 1
  meta=$(LC_ALL=C awk '
    $0 == "body-terminator=1" { synthetic=1 }
    { bytes += length($0) + 1 }
    $0 == "--" { printf "%d\t%d\n", bytes, synthetic; exit }
  ' "$1") || return 1
  IFS=$(printf '\t') read -r body_offset synthetic <<EOF
$meta
EOF
  case "$body_offset" in ''|*[!0-9]*) return 1 ;; esac
  total=$(wc -c < "$1") || return 1
  count=$((total - body_offset))
  if [ "$synthetic" = 1 ]; then
    [ "$count" -gt 0 ] || return 1
    count=$((count - 1))
  fi
  dd if="$1" bs=1 skip="$body_offset" count="$count" 2>/dev/null
}

# The constant self-describing doorbell line for the inbox containing a record.
# It names the inbox by the literal "$FM_TASK_INBOX", which bin/fm-spawn.sh
# exports into every launch as the inbox's absolute path, so the worker can
# resolve it from its own environment even after losing its brief context.
# The short `<task>.inbox` name follows as the fallback for a worker launched
# before that export, whose brief carries the full path (bin/fm-dod-lib.sh
# role contract, bin/fm-brief.sh inbox section). No absolute path is printed,
# so the line's length never grows with the home's depth: a long line wraps
# past what a harness composer read can prove, and a Herdr submit then reports
# it did not reach the pane on every re-ring. The leading `: ` is the POSIX
# shell no-op, so the same line typed into a pane whose agent has exited (a
# bare shell) runs nothing; see the dead-pane note in the header. A
# non-printable inbox name fails without output so terminal controls never
# reach the pane's line discipline.
fm_task_inbox_doorbell_line() {  # <record-path>
  local dir=${1%/*} abs name quoted LC_ALL=C
  abs=$(cd "$dir" 2>/dev/null && pwd) || abs=$dir
  abs=${abs%/handled}
  name=${abs##*/}
  case "$name" in
    ''|*[![:print:]]*) return 1 ;;
  esac
  quoted=$(printf '%s' "$name" | sed "s/'/'\\\\''/g")
  printf ": Firstmate instruction waiting: list \"\$FM_TASK_INBOX\"/*.msg in your '%s' steering inbox, read and act on each in numeric order, then mv each into its handled/." \
    "$quoted"
}

# Ring the doorbell, best-effort: one endpoint-liveness pre-check, one advisory
# composer pre-check, then the backend's submit machinery with a minimal retry
# budget, verdict discarded.
# Returns 0 rang, 1 skipped (the watcher re-rings later), 2 the backend send
# failed, 3 skipped because the endpoint is positively dead or missing (nothing
# typed; recovery owns the record). Return 1 covers three skips: a `pending`
# composer on a busy non-Codex pane, a `pending` composer that does not hold
# only our doorbell, and, on every backend except T3 Code, a composer that
# holds only our doorbell while the pane is busy and not Codex; under the
# strict draft guard it also covers the unproven skip below. No return value
# is delivery proof; the acknowledgement move is the only delivery signal.
# Under the default advisory draft guard the skip is deliberately narrow: a
# composer not proved to hold only our doorbell defers only on an exact
# `pending` verdict, because there our Enter could submit someone's real
# half-typed content.
# `pending-unproven` and `unknown` still ring in that case - the worst outcome
# is a garbled CONSTANT line the worker recovers semantically, while skipping
# on ambiguous verdicts would starve a harness whose idle screen the classifier
# cannot positively identify (that classifier is advisory here by design).
# Under the strict draft guard (fm_task_inbox_draft_guard) the ring never
# types or presses Enter unless the composer reads exactly `empty`, or holds
# only whole copies of our own doorbell (the owned-copies paths below);
# `pending-unproven` and `unknown` are otherwise skipped like `pending` and
# recorded as composer-unproven, so the record waits durably and the ladder
# escalates it.
# Both guards keep one residual race: input typed between the composer read
# and the adapter's own Enter is submitted with the doorbell.
# A pending composer holding only whole copies of our own doorbell line is
# earlier rings whose Enter never landed (later rings concatenate onto it), so
# on an agent not reported busy it is submitted rather than skipped; skipping
# it would block every later ring. A busy Codex takes that Enter as a mid-turn
# steer (docs/verification/runtime-backends.md, "Steering-inbox doorbell on a
# busy Codex"), so a task whose record harness is codex submits it while busy
# too. The same ownership proof runs before a fresh copy is typed, so a
# composer whose shape the classifier cannot prove pending (a typed Claude
# composer on a plain-capture backend reads `unknown`) is submitted rather
# than concatenated onto, and a busy non-Codex pane keeps the skip. A paste placeholder
# such as Codex's `[Pasted Content N chars]` is opaque and never proves
# ownership, whatever its size. On both paths a lost first Enter gets one
# retry, and only while the composer still holds exactly the owned copies.
# The whole ring is bounded: it runs under fm_run_timed_fn for
# FM_SEND_RING_BUDGET seconds (default 20), and a ring still running then is
# stopped and returns 2, so a hung backend read can never hold its caller - or
# the lease-command lock that caller may hold - and the steer stays durably
# recorded for the watcher's re-ring ladder.
# On return 2 the caller's FM_TASK_INBOX_RING_REASON names why, in one line:
# `ring budget of <n>s exceeded`, `submit failed: <backend stderr>`, `send
# failed[: <backend stderr>]` (the backend's own send-failed verdict), `Enter
# failed[: <stderr>]`, or `doorbell line refused for an unprintable inbox
# name`; it is empty on every other return. The ring itself runs in a child
# process, so the reason travels back through a temporary file.
fm_task_inbox_ring() {  # <backend> <target> <record-path> [expected-label]
  local budget=${FM_SEND_RING_BUDGET:-20} rc=0 _FM_TASK_INBOX_RING_REASON_FILE=''
  FM_TASK_INBOX_RING_REASON=''
  case "$budget" in '' | *[!0-9]* | 0) budget=20 ;; esac
  # shellcheck source=bin/fm-timeout-lib.sh
  command -v fm_run_timed_fn >/dev/null 2>&1 \
    || . "$_FM_TASK_INBOX_LIB_DIR/fm-timeout-lib.sh"
  _FM_TASK_INBOX_RING_REASON_FILE=$(command -p mktemp "${TMPDIR:-/tmp}/fm-ring-reason.XXXXXX" 2>/dev/null) \
    || _FM_TASK_INBOX_RING_REASON_FILE=''
  fm_run_timed_fn "$budget" _fm_task_inbox_ring_once "$@" || rc=$?
  if [ "$rc" -eq 124 ]; then
    rc=2
    FM_TASK_INBOX_RING_REASON="ring budget of ${budget}s exceeded"
  elif [ "$rc" -eq 2 ] && [ -n "$_FM_TASK_INBOX_RING_REASON_FILE" ]; then
    { IFS= read -r FM_TASK_INBOX_RING_REASON < "$_FM_TASK_INBOX_RING_REASON_FILE"; } 2>/dev/null \
      || FM_TASK_INBOX_RING_REASON=''
  fi
  [ "$rc" -ne 2 ] || [ -n "$FM_TASK_INBOX_RING_REASON" ] \
    || FM_TASK_INBOX_RING_REASON='reason not recorded'
  [ -z "$_FM_TASK_INBOX_RING_REASON_FILE" ] \
    || rm -f "$_FM_TASK_INBOX_RING_REASON_FILE" "$_FM_TASK_INBOX_RING_REASON_FILE.submit"
  _fm_task_inbox_note_ring "$3" "$rc"
  return "$rc"
}

# Record why a ring is about to return 2, as one line, for fm_task_inbox_ring
# to hand its caller. <detail> is backend stderr; only its non-blank lines are
# kept, joined by `; `. Best effort.
_fm_task_inbox_ring_fail() {  # <reason> [detail]
  local reason=$1 detail=${2:-} line joined=''
  [ -n "${_FM_TASK_INBOX_RING_REASON_FILE:-}" ] || return 0
  while IFS= read -r line; do
    line=${line//$'\r'/}
    [ -n "${line//[[:space:]]/}" ] || continue
    joined=${joined:+$joined; }$line
  done <<< "$detail"
  [ -z "$joined" ] || reason="$reason: $joined"
  { printf '%s\n' "$reason" > "$_FM_TASK_INBOX_RING_REASON_FILE"; } 2>/dev/null || true
}

# The draft guard for the home that owns <record-path>: strict or advisory.
# FM_TASK_INBOX_DRAFT_GUARD wins when it is strict or advisory; otherwise the
# home's config/inbox-draft-guard decides when its first line is strict, and
# everything else is advisory (docs/supervision-events.md owns the contract).
fm_task_inbox_draft_guard() {  # <record-path>
  local dir config value=''
  case "${FM_TASK_INBOX_DRAFT_GUARD:-}" in
    strict|advisory) printf '%s' "$FM_TASK_INBOX_DRAFT_GUARD"; return 0 ;;
  esac
  _fm_task_inbox_dir_of "$1" dir
  config=${FM_CONFIG_OVERRIDE:-${dir%/*/*}/config}
  { IFS= read -r value < "$config/inbox-draft-guard"; } 2>/dev/null || value=''
  [ "$value" = strict ] || value=advisory
  printf '%s' "$value"
}

# The inbox directory that holds <record-path>, whether pending or handled.
_fm_task_inbox_dir_of() {  # <record-path> <out-var>
  local d=${1%/*}
  printf -v "$2" '%s' "${d%/handled}"
}

# Record the last delivery attempt in .last-ring as "<msg>\t<result>\t<epoch>",
# where result is rang, composer-pending, send-failed, or endpoint-gone (the
# ring's return codes 0 through 3), or composer-unproven for a skip whose
# composer verdict was pending-unproven or unknown. Best effort.
_fm_task_inbox_note_ring() {  # <record-path> <ring-rc>
  local dir result now verdict=''
  _fm_task_inbox_dir_of "$1" dir
  case "$2" in
    0) result=rang ;;
    1)
      result=composer-pending
      { IFS=$'\t' read -r verdict _ < "$dir/.composer"; } 2>/dev/null || verdict=''
      case "$verdict" in pending-unproven|unknown) result=composer-unproven ;; esac
      ;;
    3) result=endpoint-gone ;;
    *) result=send-failed ;;
  esac
  fm_epoch_seconds_to now
  { printf '%s\t%s\t%s\n' "${1##*/}" "$result" "$now" > "$dir/.last-ring.tmp" \
      && mv -f "$dir/.last-ring.tmp" "$dir/.last-ring"; } 2>/dev/null || true
}

# Record the composer verdict a delivery attempt just read in .composer as
# "<verdict>\t<epoch>". Best effort.
_fm_task_inbox_note_composer() {  # <record-path> <verdict>
  local dir now verdict=$2
  case "$verdict" in empty|pending|pending-unproven) ;; *) verdict=unknown ;; esac
  _fm_task_inbox_dir_of "$1" dir
  fm_epoch_seconds_to now
  { printf '%s\t%s\n' "$verdict" "$now" > "$dir/.composer.tmp" \
      && mv -f "$dir/.composer.tmp" "$dir/.composer"; } 2>/dev/null || true
}

# Submit a composer already proven to hold only our own doorbell: one Enter,
# plus one retry when the first Enter is lost and the composer still holds
# exactly the owned copies (a human typing meanwhile breaks the proof and
# gets no second Enter).
_fm_task_inbox_submit_held_doorbell() {  # <backend> <target> <line> <label> <record-path>
  local err attempt rc muse=0
  if [ "$1" = herdr ] && [ "${FM_COMPOSER_HARNESS:-}" = muse ]; then muse=1; fi
  _fm_task_inbox_note_codex_turn_start "$5"
  for attempt in 0 1 2; do
    if [ "$muse" = 1 ]; then
      rc=0
      fm_backend_muse_admission_recover "$1" "$2" "$3" doorbell || rc=$?
      if [ "$rc" = 3 ] && [ "$attempt" -gt 0 ]; then return 0; fi
      if [ "$rc" -ne 1 ]; then
        _fm_task_inbox_ring_fail "send failed" "Muse turn admission could not be confirmed"
        return 2
      fi
    fi
    [ "$attempt" -lt 2 ] || return 0
    if [ "$attempt" = 1 ]; then
      fm_task_inbox_composer_holds "$1" "$2" "$3" "$4" || return 0
    fi
    if ! err=$(fm_backend_send_key "$1" "$2" Enter "$4" 2>&1 >/dev/null); then
      _fm_task_inbox_ring_fail "Enter failed" "$err"
      return 2
    fi
    if [ "$attempt" = 0 ] || [ "$muse" = 1 ]; then
      sleep 0.3
    fi
  done
}

_fm_task_inbox_ring_once() {  # <backend> <target> <record-path> [expected-label]
  local backend=$1 target=$2 rec=$3 label=${4:-} line cstate verdict err_file err=''
  local FM_COMPOSER_HARNESS=${FM_COMPOSER_HARNESS:-}
  if [ "$backend" = herdr ]; then
    FM_COMPOSER_HARNESS=$(fm_task_inbox_record_harness "$rec") || FM_COMPOSER_HARNESS=''
  fi
  case "$(fm_backend_agent_state "$backend" "$target" 2>/dev/null || true)" in
    dead|missing) return 3 ;;
  esac
  if ! line=$(fm_task_inbox_doorbell_line "$rec"); then
    _fm_task_inbox_ring_fail "doorbell line refused for an unprintable inbox name"
    return 2
  fi
  cstate=$(fm_backend_composer_state "$backend" "$target" "$label" 2>/dev/null) || cstate=unknown
  _fm_task_inbox_note_composer "$rec" "$cstate"
  case "$cstate" in
    pending)
      if [ "$(fm_backend_busy_state "$backend" "$target" 2>/dev/null)" = busy ]; then
        [ "$(fm_task_inbox_record_harness "$rec")" = codex ] || return 1
      fi
      fm_task_inbox_composer_holds "$backend" "$target" "$line" "$label" || return 1
      _fm_task_inbox_submit_held_doorbell "$backend" "$target" "$line" "$label" "$rec"
      return $?
      ;;
  esac
  # A composer the classifier cannot prove pending can still provably hold
  # only our own doorbell (a plain-capture backend reads a typed Claude
  # composer `unknown`): submit that held copy instead of typing another
  # one onto it. The proof is the same exact-match as the pending path, so
  # foreign text is never submitted; a busy non-Codex pane keeps its skip.
  # T3 Code has no composer to hold text (its send is native), so it keeps
  # the direct send below.
  if [ "$backend" != t3code ] \
    && fm_task_inbox_composer_holds "$backend" "$target" "$line" "$label"; then
    if [ "$(fm_backend_busy_state "$backend" "$target" 2>/dev/null)" = busy ]; then
      [ "$(fm_task_inbox_record_harness "$rec")" = codex ] || return 1
    fi
    _fm_task_inbox_submit_held_doorbell "$backend" "$target" "$line" "$label" "$rec"
    return $?
  fi
  # The strict draft guard types a fresh copy only into a composer proved
  # empty; an unproven one is skipped and recorded as composer-unproven.
  if [ "$cstate" != empty ] && [ "$(fm_task_inbox_draft_guard "$rec")" = strict ]; then
    return 1
  fi
  # Accepted residual race: terminal input and Enter are separate delivery
  # steps, so an agent exiting after the liveness check could leave a bare
  # shell only a suffix; the `: ` prefix protects complete lines only. Do not
  # add process-bound atomic delivery here unless an incident reopens this.
  _fm_task_inbox_note_codex_turn_start "$rec"
  # The submit's stderr is kept only to name a failure. It goes to a sibling
  # of the reason file, which fm_task_inbox_ring removes even when its budget
  # stops this child mid-submit.
  err_file=/dev/null
  [ -z "${_FM_TASK_INBOX_RING_REASON_FILE:-}" ] || err_file="$_FM_TASK_INBOX_RING_REASON_FILE.submit"
  if ! verdict=$(fm_backend_send_text_submit "$backend" "$target" "$line" 2 0.4 0.3 "$label" doorbell 2>"$err_file"); then
    [ "$err_file" = /dev/null ] || err=$(cat "$err_file" 2>/dev/null)
    _fm_task_inbox_ring_fail "submit failed" "$err"
    return 2
  fi
  # The verdict is read only to report a failed keystroke; every other value
  # (empty, pending, unknown, ...) is deliberately ignored, never proof.
  if [ "$verdict" = send-failed ]; then
    [ "$err_file" = /dev/null ] || err=$(cat "$err_file" 2>/dev/null)
    _fm_task_inbox_ring_fail "send failed" "$err"
    return 2
  fi
  return 0
}

# A ring starts a Codex turn, and the ladder deletes .ring-state once the worker
# files the message (whose mv keeps its enqueue time), so record the start the
# Codex busy classifier reads (fm_busy_codex_native_turn_state in
# bin/fm-busy-lib.sh). Touched before submitting: a start recorded for a ring
# that then fails only holds the verdict at unknown.
_fm_task_inbox_note_codex_turn_start() {  # <record-path>
  local dir=${1%/*} task
  case "$(fm_task_inbox_record_harness "$1")" in codex*) ;; *) return 0 ;; esac
  dir=${dir%/handled}
  task=${dir##*/}
  task=${task%.inbox}
  { : > "${dir%/*}/$task.turn-start"; } 2>/dev/null \
    || echo "fm-task-inbox: warning: could not record the codex turn start at ${dir%/*}/$task.turn-start; its busy state may read idle during this turn" >&2
}

# Decode one base64 line. GNU base64 takes --decode; macOS takes -D.
_fm_task_inbox_b64d() {  # <base64>
  if printf '%s' "$1" | base64 --decode 2>/dev/null; then
    return 0
  fi
  printf '%s' "$1" | base64 -D 2>/dev/null
}

# Whether the composer's content, ignoring line wrapping, is one or more whole
# copies of <line> and nothing else.
# Orca lifts the text on the cursor's prompt row out of its capture tail into
# a separate draft field, so a wrapped doorbell reads back split across the
# two: the tail extraction alone is then a doorbell prefix, never whole copies,
# and every re-ring skipped it as foreign pending text. The cursor sits at the
# end of typed input, so the draft chunk follows the tail rows. A nonempty
# draft is judged only together with the tail, so a complete doorbell in the
# tail does not match while the draft holds other text. An empty draft is
# the tail alone. Anything else in either part still fails the proof.
# Both parts come from one uncached read
# (fm_backend_orca_composer_snapshot): a cached tail joined to a later draft
# can match while the current composer holds foreign text.
fm_task_inbox_composer_holds() {  # <backend> <target> <line> [expected-label]
  local cap held draft snap body tail_b64 draft_b64
  fm_backend_source "$1" || return 1
  if [ "$1" = orca ]; then
    snap=$(fm_backend_orca_composer_snapshot "$2") || return 1
    case "$snap" in
      *$'\n'.) ;;
      *) return 1 ;;
    esac
    body=${snap%$'\n'.}
    case "$body" in
      *$'\n'*) ;;
      *) return 1 ;;
    esac
    tail_b64=${body%%$'\n'*}
    draft_b64=${body#*$'\n'}
    held=$(_fm_task_inbox_b64d "$tail_b64") || return 1
    held=$(fm_composer_extract_selected_content styled=0 "$held") || return 1
    draft=$(_fm_task_inbox_b64d "$draft_b64") || return 1
    held="${held}${draft}"
  else
    cap=$(fm_backend_capture "$1" "$2" "$FM_COMPOSER_CAPTURE_LINES" "${4:-}" 2>/dev/null) || return 1
    held=$(fm_composer_extract_selected_content styled=0 "$cap") || return 1
  fi
  fm_composer_is_doorbell_copies "$held" "$3"
}

# The harness recorded for the task that owns <record-path>, from the task's
# own meta beside its inbox; empty when the meta or field is absent.
fm_task_inbox_record_harness() {  # <record-path>
  local dir=${1%/*} task
  dir=${dir%/handled}
  task=${dir##*/}
  task=${task%.inbox}
  fm_meta_get "${dir%/*}/$task.meta" harness
}

fm_task_inbox_is_fire_and_forget() {  # <record-path>
  local rec=$1
  if [ ! -f "$rec" ]; then
    rec="${rec%/*}/handled/${rec##*/}"
    [ -f "$rec" ] || return 1
  fi
  awk '
    $0 == "--" { exit }
    $0 == "delivery=fire-and-forget" { found=1 }
    END { exit(found ? 0 : 1) }
  ' "$rec"
}

# Oldest escalation-tracked unhandled record, or fail when none is due.
fm_task_inbox_oldest_unhandled() {  # <state-dir> <task-id>
  local oldest
  fm_task_inbox_oldest_unhandled_into oldest "$1" "$2" || return 1
  printf '%s' "$oldest"
}

# fm_task_inbox_oldest_unhandled_into <out-var> <state-dir> <task-id>: the
# record fm_task_inbox_oldest_unhandled prints, assigned instead; an empty
# inbox assigns nothing and returns 1 without forking.
fm_task_inbox_oldest_unhandled_into() {
  local __ftou_dir __ftou_best='' __ftou_best_n=0 __ftou_f __ftou_n
  fm_task_inbox_dir_into __ftou_dir "$2" "$3"
  for __ftou_f in "$__ftou_dir"/*.msg; do
    [ -e "$__ftou_f" ] || continue
    fm_task_inbox_is_fire_and_forget "$__ftou_f" && continue
    __ftou_n=$(fm_task_inbox_seq_of "${__ftou_f##*/}") || continue
    if [ -z "$__ftou_best" ] || [ "$__ftou_n" -lt "$__ftou_best_n" ]; then
      __ftou_best=$__ftou_f
      __ftou_best_n=$__ftou_n
    fi
  done
  [ -n "$__ftou_best" ] || return 1
  printf -v "$1" '%s' "$__ftou_best"
}

# Every unhandled record name in <inbox-dir>, fire-and-forget included, one
# per line in sequence order.
fm_task_inbox_records_in() {  # <inbox-dir>
  local f n
  for f in "$1"/*.msg; do
    [ -e "$f" ] || continue
    n=${f##*/}
    n=${n%.msg}
    case "$n" in ''|*[!0-9]*) continue ;; esac
    n=$((10#$n))
    printf '%s\t%s\n' "$n" "${f##*/}"
  done | sort -n | cut -f2
}

# Whether <record-path> is one its inbox already escalated.
fm_task_inbox_record_is_escalated() {  # <record-path>
  grep -Fqx -- "${1##*/}" "${1%/*}/.escalated" 2>/dev/null
}

# Every unhandled record name in <inbox-dir> its inbox has not escalated,
# fire-and-forget included, one per line in sequence order, read in one pass
# so a caller's work does not grow with the escalated records ahead.
fm_task_inbox_unescalated_in() {  # <inbox-dir>
  fm_task_inbox_records_in "$1" | awk -v f="$1/.escalated" '
    BEGIN { while ((getline n < f) > 0) esc[n] = 1 }
    !($0 in esc)'
}

# The lowest escalation-tracked record path in <inbox-dir> not yet escalated,
# or nothing when every waiting record already escalated.
fm_task_inbox_next_unescalated() {  # <inbox-dir>
  local name
  fm_task_inbox_records_in "$1" | while IFS= read -r name; do
    fm_task_inbox_is_fire_and_forget "$1/$name" && continue
    fm_task_inbox_record_is_escalated "$1/$name" && continue
    printf '%s/%s' "$1" "$name"
    break
  done
}

# Owe a fire-and-forget record its one retry ring (see the header). A newer
# mark replaces an older one: a ring names the whole inbox, not one record.
fm_task_inbox_mark_retry() {  # <state-dir> <task-id> <record-path>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  { printf '%s\n' "${3##*/}" > "$dir/.retry-ring"; } 2>/dev/null
}

# Spend the retry mark after its ring, only while it still names that record:
# a newer mark written meanwhile is owed its own retry and survives. Fails only
# when the processed record's mark stays behind.
fm_task_inbox_clear_retry() {  # <state-dir> <task-id> <record-path>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  [ "$(cat "$dir/.retry-ring" 2>/dev/null)" = "${3##*/}" ] || return 0
  rm -f "$dir/.retry-ring" 2>/dev/null
}

# The re-ring ladder decision for one task. Prints exactly one of:
#   quiet                     nothing due (healthy, within grace or spacing,
#                             or every waiting record already escalated)
#   ring <record-path>        one doorbell re-ring is due
#   escalate <record-path> <count>   attempt budget spent; surface as stale
#   escalate-age <record-path> <seconds>  secondmate age ceiling; report once, ladder continues
#   retry <record-path>       a fire-and-forget record's one retry ring is due
# An empty inbox also resets the ladder bookkeeping so the next message starts
# a fresh ladder.
fm_task_inbox_due_action() {  # <state-dir> <task-id>
  local action
  fm_task_inbox_due_action_into action "$1" "$2"
  printf '%s' "$action"
}

# fm_task_inbox_due_action_into <out-var> <state-dir> <task-id>: the action
# fm_task_inbox_due_action prints, assigned instead, so the per-poll check of a
# quiet inbox forks nothing.
fm_task_inbox_due_action_into() {
  local __ftda_out=$1 __ftda_dir __ftda_oldest __ftda_base __ftda_now __ftda_grace __ftda_max __ftda_ladder
  local __ftda_rec_base __ftda_count __ftda_last __ftda_age __ftda_bound __ftda_mark
  shift
  fm_task_inbox_dir_into __ftda_dir "$1" "$2"
  if ! fm_task_inbox_oldest_unhandled_into __ftda_oldest "$1" "$2"; then
    # Only an existing mark needs the remove, so a quiet inbox forks nothing here.
    for __ftda_mark in .ring-state .escalated .age-escalated .busy-state .recover-state; do
      if [ -e "$__ftda_dir/$__ftda_mark" ] || [ -L "$__ftda_dir/$__ftda_mark" ]; then
        rm -f "$__ftda_dir/.ring-state" "$__ftda_dir/.escalated" "$__ftda_dir/.age-escalated" \
          "$__ftda_dir/.busy-state" "$__ftda_dir/.recover-state" 2>/dev/null || true
        break
      fi
    done
    # The one retry ring exists only while config/wait-no-turns is present.
    # Absent, a mark is left untouched and the inbox stays quiet, as before.
    if [ -e "${FM_CONFIG_OVERRIDE:-${FM_HOME:-}/config}/wait-no-turns" ]; then
      __ftda_base=$(cat "$__ftda_dir/.retry-ring" 2>/dev/null || true)
      if ! fm_task_inbox_seq_of "$__ftda_base" >/dev/null || [ ! -f "$__ftda_dir/$__ftda_base" ]; then
        rm -f "$__ftda_dir/.retry-ring" 2>/dev/null || true
      elif [ "$(fm_path_age "$__ftda_dir/.retry-ring")" -ge "$(fm_task_inbox_grace_secs)" ]; then
        printf -v "$__ftda_out" 'retry %s' "$__ftda_dir/$__ftda_base"
        return 0
      fi
    fi
    printf -v "$__ftda_out" '%s' quiet
    return 0
  fi
  # An escalated record stays with recovery; the ladder moves to the next one,
  # so a stuck record never silences the records behind it.
  __ftda_oldest=$(fm_task_inbox_next_unescalated "$__ftda_dir")
  if [ -z "$__ftda_oldest" ]; then
    printf -v "$__ftda_out" '%s' quiet
    return 0
  fi
  __ftda_base=${__ftda_oldest##*/}
  if [ "$(fm_meta_get "$1/$2.meta" kind)" = secondmate ] \
    && ! grep -Fqx -- "$__ftda_base" "$__ftda_dir/.age-escalated" 2>/dev/null; then
    __ftda_age=$(fm_path_age "$__ftda_oldest")
    __ftda_bound=$(fm_task_inbox_secondmate_escalate_secs)
    if [ "$__ftda_age" -ge "$__ftda_bound" ]; then
      printf -v "$__ftda_out" 'escalate-age %s %s' "$__ftda_oldest" "$__ftda_age"
      return 0
    fi
  fi
  __ftda_grace=$(fm_task_inbox_grace_secs)
  if [ "$(fm_path_age "$__ftda_oldest")" -lt "$__ftda_grace" ]; then
    printf -v "$__ftda_out" '%s' quiet
    return 0
  fi
  __ftda_count=0
  __ftda_last=0
  __ftda_ladder=$(cat "$__ftda_dir/.ring-state" 2>/dev/null || true)
  IFS=$(printf '\t') read -r __ftda_rec_base __ftda_count __ftda_last <<EOF
$__ftda_ladder
EOF
  if [ -n "$__ftda_rec_base" ] && [ "$__ftda_rec_base" != "$__ftda_base" ]; then
    __ftda_count=0
    __ftda_last=0
  fi
  case "$__ftda_count" in ''|*[!0-9]*) __ftda_count=0 ;; esac
  case "$__ftda_last" in ''|*[!0-9]*) __ftda_last=0 ;; esac
  __ftda_max=$(fm_task_inbox_ring_max)
  if [ "$__ftda_count" -ge "$__ftda_max" ]; then
    printf -v "$__ftda_out" 'escalate %s %s' "$__ftda_oldest" "$__ftda_count"
    return 0
  fi
  __ftda_now=$(date +%s)
  if [ "$((__ftda_now - __ftda_last))" -lt "$__ftda_grace" ]; then
    printf -v "$__ftda_out" '%s' quiet
    return 0
  fi
  printf -v "$__ftda_out" 'ring %s' "$__ftda_oldest"
}

# Advance the ladder after a delivery attempt. A failed ring or a composer-
# protected skip still consumes budget so neither an unreadable pane nor a
# permanently blocked composer can retry silently forever. A positively dead or
# missing endpoint never enters the ladder: the watcher escalates it directly.
# A concurrently removed inbox is a successful no-op; otherwise failure means
# the caller must surface the unwritable ladder while the record remains
# unhandled.
fm_task_inbox_record_ring() {  # <state-dir> <task-id> <record-path>
  local dir base ladder rec_base count
  dir=$(fm_task_inbox_dir "$1" "$2")
  base=${3##*/}
  count=0
  ladder=$(cat "$dir/.ring-state" 2>/dev/null || true)
  IFS=$(printf '\t') read -r rec_base count _ <<EOF
$ladder
EOF
  [ "$rec_base" = "$base" ] || count=0
  case "$count" in ''|*[!0-9]*) count=0 ;; esac
  [ -d "$dir" ] || return 0
  if ! { printf '%s\t%s\t%s\n' "$base" "$((count + 1))" "$(date +%s)" > "$dir/.ring-state"; } 2>/dev/null; then
    [ -d "$dir" ] || return 0
    return 1
  fi
}

FM_TASK_INBOX_RECOVER_MAX=2

# Recovery slots already claimed for <record-path> in worker generation
# <spawn-gen>; a different record or generation has claimed none.
_fm_task_inbox_recover_count() {  # <state-dir> <task-id> <record-path> <spawn-gen>
  local gen=$4 state rec_base count rec_gen
  case "$gen" in *[!A-Za-z0-9._:-]*) gen=invalid ;; esac
  state=$(cat "$(fm_task_inbox_dir "$1" "$2")/.recover-state" 2>/dev/null || true)
  IFS=$(printf '\t') read -r rec_base count _ rec_gen <<EOF
$state
EOF
  { [ "$rec_base" = "${3##*/}" ] && [ "$rec_gen" = "$gen" ]; } || count=0
  case "$count" in ''|*[!0-9]*) count=0 ;; esac
  printf '%s' "$count"
}

# Whether both automatic recovery slots for <record-path> are spent.
fm_task_inbox_recover_spent() {  # <state-dir> <task-id> <record-path> <spawn-gen>
  [ "$(_fm_task_inbox_recover_count "$@")" -ge "$FM_TASK_INBOX_RECOVER_MAX" ]
}

# Claim the next automatic recovery slot for <record-path>, the ladder's record:
# persist it, restart that record's ladder and busy budget, and print the slot
# number (1 or 2). A different record or a different worker generation starts
# a fresh budget. Returns 1 when both slots are spent and 2 when the budget or
# ladder cannot be written; neither claims a slot.
fm_task_inbox_recover_next() {  # <state-dir> <task-id> <record-path> <spawn-gen>
  local dir base gen=$4 count now
  dir=$(fm_task_inbox_dir "$1" "$2")
  base=${3##*/}
  case "$gen" in *[!A-Za-z0-9._:-]*) gen=invalid ;; esac
  count=$(_fm_task_inbox_recover_count "$1" "$2" "$3" "$gen")
  [ "$count" -lt "$FM_TASK_INBOX_RECOVER_MAX" ] || return 1
  now=$(date +%s)
  # The slot is written last, so a failed restart never leaves it claimed.
  { printf '%s\t0\t%s\n' "$base" "$now" > "$dir/.ring-state"; } 2>/dev/null || return 2
  rm -f "$dir/.busy-state" 2>/dev/null || return 2
  { printf '%s\t%s\t%s\t%s\n' "$base" "$((count + 1))" "$now" "$gen" > "$dir/.recover-state"; } 2>/dev/null || return 2
  printf '%s' "$((count + 1))"
}

# Whether the parent status log already holds an answer to this exact record:
# a line carrying the record's own corr token, stamped no earlier than the
# record was enqueued. A record without a token never qualifies.
fm_task_inbox_record_answered() {  # <state-dir> <task-id> <record-path>
  local corr enq
  corr=$(fm_task_inbox_body "$3" 2>/dev/null | grep -o 'corr=[A-Za-z0-9]*' | head -n 1)
  corr=${corr#corr=}
  [ -n "$corr" ] || return 1
  enq=$(( $(date +%s) - $(fm_path_age "$3") ))
  awk -v c="corr=$corr" -v e="$enq" '
    $0 ~ (c "([^A-Za-z0-9]|$)") && match($0, /\[at=[0-9]+\]/) {
      if (substr($0, RSTART + 4, RLENGTH - 5) + 0 >= e) found = 1
    }
    END { exit(found ? 0 : 1) }
  ' "$1/$2.status" 2>/dev/null
}

# Mark the record as escalated after its stale wake is durably queued,
# suppressing another wake for it on later polls. Wake-before-marker ordering favors
# at-least-once recovery: a crash or marker failure can cause a rare duplicate;
# stuck-crewmate-recovery owns the message from here.
fm_task_inbox_record_escalated() {  # <state-dir> <task-id> <record-path>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  [ -d "$dir" ] || return 0
  if ! { printf '%s\n' "${3##*/}" >> "$dir/.escalated"; } 2>/dev/null; then
    [ -d "$dir" ] || return 0
    return 1
  fi
}

# Mark the record's age-ceiling report after its stale wake is queued. Unlike
# fm_task_inbox_record_escalated it leaves the record on the ladder.
fm_task_inbox_record_age_escalated() {  # <state-dir> <task-id> <record-path>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  [ -d "$dir" ] || return 0
  if ! { printf '%s\n' "${3##*/}" >> "$dir/.age-escalated"; } 2>/dev/null; then
    [ -d "$dir" ] || return 0
    return 1
  fi
}
