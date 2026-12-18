#!/usr/bin/env bash
# fm-order.sh - durable captain orders and holds: the shared send, pickup, and leash helper.
#
# An order is work a sender (the box leash, a client-bot routine, a nightly job)
# hands to this home's primary firstmate, the captain session. The order is a
# FILE; typing into the captain's terminal is only a nudge. A captain restart
# therefore cannot lose an order: whichever captain session runs next finds the
# file at session start and acknowledges it before acting.
#
# This is ONE way to send an order, not the only one. Typing straight into the
# captain terminal and `bin/fm-inbox.sh note` keep working unchanged, and the
# captain acts on them as before; nothing here rejects or rewrites them.
#
# Usage:
#   fm-order.sh send [--hold] [--from <sender>] [--] <text>... | -
#   fm-order.sh resend <id>
#   fm-order.sh status [<id>]
#   fm-order.sh verify <id>
#   fm-order.sh pickup
#   fm-order.sh ack [--owner <owner>] [--lease-secs <secs>] <id>
#   fm-order.sh show <id>
#   fm-order.sh finish <id> done|parked [--] <outcome>... | -
#   fm-order.sh holds [--relay]
#   fm-order.sh handoff --doc <file>
#   fm-order.sh gate
#   fm-order.sh covers --doc <file>
#   fm-order.sh handing-off
#   fm-order.sh claim-handle
#   fm-order.sh sweep
#
# LIFECYCLE. An order lives in exactly one directory under data/orders/ and
# moves forward only, by rename:
#   pending/<id>.order   sent, not yet read by any captain session
#   acked/<id>.order     read by a captain session (`ack`), not yet finished
#   done/<id>.order      finished; done/<id>.outcome holds the outcome text
#   parked/<id>.order    deliberately set aside; parked/<id>.outcome says why
# `acked` is receipt and `done`/`parked` is completion, so a sender can tell
# the two apart (`status`). No acknowledgement means not delivered.
#
# ORDER FILE. key=value header lines, a `--` line, then the body bytes:
#   id=<epoch>-<sha8>  sha256=<hex of body>  at=<UTC ISO time>  from=<sender>
#   kind=order|hold
# The id is the send time plus the first 8 hex digits of the body's sha256;
# when that id is already taken (an order and a hold with the same text in the
# same second) the send time moves to the next free second.
#
# HOLDS. `send --hold` records a standing limit such as "close nothing". A hold
# is in force from the moment it is sent until a captain session lifts it with
# `finish <id> done|parked <outcome>`. A hold overrides every OLDER order and
# every council ruling: `ack` and `show` of an order list each hold in force
# and mark the newer ones as overriding it, and `pickup` lists holds first.
# Holds travel with every relayed order. The `holds --relay` block, which
# starts with the line bin/fm-task-inbox-lib.sh names FM_TASK_INBOX_HOLDS_HEAD,
# is appended by bin/fm-send.sh to every text steer (on one line for a typed
# send to an explicit target) and by bin/fm-spawn.sh to every worker launch
# brief and secondmate charter launch. A parser command (a leading "/", or "$"
# to codex or to an endpoint whose harness is unknown) typed straight to an
# endpoint carries no block. The idempotent inbox write ignores the block, so a retried steer still matches its first
# record after a hold changes. `holds` and `holds --relay` exit 1 when an existing
# orders, pending, or acked directory or an open order file cannot be read, so holds never read as
# absent; bin/fm-send.sh then sends nothing and bin/fm-spawn.sh launches nothing.
#
# EVENT LOG. data/orders/log.tsv is append-only, one tab-separated row per
# event: <UTC ISO> <epoch> <id> <event> <sha8> <detail>. Events:
#   sent, replay, delivered, resent, redelivered, acked (detail started=<UTC>),
#   skip, done, parked, escalated, escalate-failed.
# Delivery counts, the last delivery time, and the escalation marker are read
# from this log, so they survive any restart.
# When config/board has the exact line dispatch-record=on, each send also
# writes one dispatch record on the shared board, keyed by the order id
# (bin/fm-dispatch-record.sh). A retry of the same open order replays that
# record. ack and finish update it. A parked finish leaves that record live
# with parked=1; it never maps to board failed. Absent that key, or any
# other value, send, ack, and finish are unchanged.
#
# IDEMPOTENCY. `send` of a body whose sha256 matches an open (pending or
# acked) order of the same kind prints `replay <id>` and creates nothing, so a
# sender retry never makes a second order. One exception: when no delivery of
# a still-pending order ever appended its wake (the first send exited 3), the
# retry re-delivers that same file instead, so a sender retry repairs a lost
# wake rather than reporting success over an undelivered order. `resend <id>` points at the same
# file and only nudges again. `ack <id>` moves the file with one rename: of two
# sessions acking at once, exactly one prints `acked`; every other attempt, and
# any ack of an id already in acked/, done/, or parked/, prints
# `skip <id> <state>` and exits 0. A captain that sees `skip` must not run the
# order again.
#
# NUDGE AND HANDLE. Every send, resend, and re-delivery appends one
# `check: captain order <id>` wake to this home's wake queue (bin/fm-wake-lib.sh)
# and types one constant doorbell line into the CURRENT
# captain handle. The handle is read from state/captain-handle at send time,
# never cached by a sender: each captain session records its own terminal there
# at session start (`claim-handle`, run by bin/fm-session-start.sh on a locked
# start and by bin/fm-sessionstart-run.sh on a lock owner's resume), so the newest captain always wins.
# A tmux handle also records tmux_socket=, and the doorbell rings only on that
# server; a socket that cannot be addressed reports nudge=failed. The doorbell rings only when the
# terminal is alive and its composer is proven empty; any other composer state
# defers it, so a draft is never overwritten. The order file and the wake carry
# the order either way. Nudge outcomes print as
#   nudge=sent|deferred|dead|failed|none (none: no handle recorded).
#
# PICKUP. `pickup` prints every hold in force, then every open order, oldest
# first, and the commands to act on them; bin/fm-session-start.sh prints it as
# the CAPTAIN ORDERS section, so a new captain's first digest names each one.
#
# RESTART GATE. The handoff document is the proof. `handoff --doc <file>`
# appends the block of open orders to the session handoff document, at any
# path, and records that path in state/.order-handoff, which marks this session
# as handing off. The record names the harness session that wrote it (the
# verified-harness pids above the writer, bin/fm-session-lock-lib.sh); every
# other session in the same home treats it as absent, and a record written
# outside any harness session applies to every session. A caller outside any
# harness session (a restarting leash or sender) reads the record as the
# captain's. `handing-off` exits 0
# only when this session recorded a handoff. `gate` reads this session's
# recorded document and exits 0 only when it names every open order id;
# otherwise it exits 3 naming the missing ids, including when this session
# recorded no handoff or the document is gone. `covers --doc <file>` applies
# the same test to the named document instead of the recorded one: it exits 0
# when the document names every open order id, 3 naming the missing ids, and 1
# when the document or an order directory cannot be read, so coverage is never
# assumed. bin/fm-handoff-launch.sh runs it before launching a successor.
# `claim-handle` clears the record whenever the lock owner opens a new context
# (startup, resume, clear, or compact), so a document written before it never
# satisfies a later context's gate. Enforcement:
#   - bin/fm-handoff-trigger.sh, as a Claude Stop hook, runs `gate` once the
#     session is handing off - the early handoff trigger fired a fresh start
#     (not a capture) in its context cycle, or `handing-off` says it ran
#     `handoff --doc` (stow, a restart, or percent-left=0) - and blocks a stop whose document omits an open order
#     (once per turn, so the session is never wedged). An ordinary stop is
#     never gated, including another session's stop in the same home.
#   - the stow skill and a restarting leash or sender run `gate` and do not
#     reset or restart the captain while it exits 3.
# Limits: the Stop hook is Claude-only, so nothing gates a non-Claude primary,
# a session that never runs `handoff --doc`, a human `/quit`, a crash, or a
# restart by a tool that does not run `gate`. None of those loses an order,
# because the files stay in pending/ or acked/ and the next session's digest
# lists them.
#
# SENDER RE-CHECK AND LEASH. `status` prints, per order, its kind, state, age
# since send, deliveries, re-deliveries against the cap, and `resend_due=yes`
# when it is still pending 15 minutes after its last delivery.
# A sender re-checks its order about 15 minutes after sending and runs
# `resend <id>` when it is still pending. `verify <id>` is the sender's
# machine-readable ack check: it prints the order's state and exits 0 once a
# captain session has acknowledged it (acked, done, or parked), 3 while it is
# still pending, 1 for an unknown id, and 2 for a malformed one, so a sender
# script can verify the ack by exit code instead of parsing `status` text.
# An acked exit proves receipt only; `status` or `show` tells receipt apart
# from completion (done or parked with its outcome). `sweep` re-delivers an order still
# pending 30 minutes after its last delivery or re-delivery
# (a sender's `resend` does not reset that clock) to the newest handle, at most
# twice; at the next due point after the last
# re-delivery it is escalated ONCE through bin/fm-self-heal-issue.sh
# (Pibomeister/firstmate, failure class captain-order-undelivered) and also
# woken as a check. An escalation that fails is logged as escalate-failed and is
# not retried, so the sweep never loops. The issue carries the id, sha, age, and
# delivery counts, never the order body. The supervision watcher (bin/fm-watch.sh) runs
# `sweep` in the background at most once a minute while any order is pending;
# an external leash may run it as well. One sweep runs at a time per home
# (data/orders/.sweep.lock): a sweep that finds another running prints
# `sweep: another sweep is running` and exits 0, so two runners never exceed
# the cap or escalate twice.
#
# Exit status: 0 success; 1 failure; 2 invalid use; 3 `gate` or `covers` blocked, a
# send/resend that saved the order but could not append its wake, or a
# `verify` whose order is still pending (not yet acknowledged); 4 a `verify`
# whose acked order has an expired lease.
#
# Environment:
#   FM_HOME                   operational home whose data/ and state/ are used
#   FM_DATA_OVERRIDE, FM_STATE_OVERRIDE  directory overrides
#   FM_ORDER_ACK_LEASE_SECS   default ack lease duration in seconds (default 1800)
#   FM_ORDER_NOW_EPOCH        optional numeric epoch override for deterministic clock tests
set -euo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-bash-compat-lib.sh
. "$SELF_DIR/fm-bash-compat-lib.sh"
FM_ROOT="$(cd "$SELF_DIR/.." && pwd)"
FM_HOME="${FM_HOME:-$FM_ROOT}"
export FM_HOME
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
ORDERS="$DATA/orders"
LOG="$ORDERS/log.tsv"
SHA_DIR="$ORDERS/.sha"
HANDLE_FILE="$STATE/captain-handle"
HANDOFF_RECORD="$STATE/.order-handoff"
STATES='pending acked done parked'
ESCALATION_REPO=Pibomeister/firstmate
# The relay block's first words; bin/fm-task-inbox-lib.sh's
# FM_TASK_INBOX_HOLDS_HEAD must stay equal, because it finds the block by them.
HOLDS_HEAD='Standing captain holds'

RECHECK_SECS=900
REDELIVER_SECS=1800
REDELIVER_MAX=2
ACK_LEASE_SECS_DEFAULT=1800
NUDGE_BUDGET_SECS=20

die() { printf 'fm-order: %s\n' "$*" >&2; exit 1; }
usage_die() { printf 'fm-order: %s\n' "$*" >&2; exit 2; }

usage() {
  sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'
}

now_epoch() {
  case "${FM_ORDER_NOW_EPOCH:-}" in
    ''|0?*|*[!0-9]*) date +%s ;;
    *) printf '%s\n' "$FM_ORDER_NOW_EPOCH" ;;
  esac
}
now_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }

sha256_of_file() {  # <file>
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    die "neither shasum nor sha256sum is available"
  fi
}

ensure_dirs() {
  local s
  for s in $STATES; do mkdir -p "$ORDERS/$s"; done
  mkdir -p "$SHA_DIR"
}

valid_id() {
  case "$1" in
    [0-9]*-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;;
    *) return 1 ;;
  esac
  case "${1%-*}" in ''|*[!0-9]*) return 1 ;; esac
  return 0
}

log_event() {  # <id> <event> <sha8> [detail]
  local detail=${4:-}
  detail=$(printf '%s' "$detail" | tr '\t\n\r' '   ')
  mkdir -p "$ORDERS"
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$(now_iso)" "$(now_epoch)" "$1" "$2" "$3" "$detail" >>"$LOG"
}

# Write a board dispatch record when config/board has dispatch-record=on.
# Report a failure; never invent a local record and never change the order
# result. rc 3 means a stale reply was written; 124 is a per-call bound;
# anything else is not written. Each board call is bounded inside
# fm-dispatch-record.sh.
board_dispatch() {
  local rc=0
  # shellcheck source=bin/fm-board-lib.sh
  command -v fm_board_dispatch_record_on >/dev/null 2>&1 \
    || . "$SELF_DIR/fm-board-lib.sh"
  fm_board_dispatch_record_on || return 0
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
    bash "$SELF_DIR/fm-dispatch-record.sh" "$@" >/dev/null || rc=$?
  case "$rc" in
    0) ;;
    3) printf 'fm-order: dispatch record stale reply was written on the board\n' >&2 ;;
    124|137) printf 'fm-order: dispatch record timed out on the board\n' >&2 ;;
    *) printf 'fm-order: dispatch record was not written on the board\n' >&2 ;;
  esac
  return 0
}

# Print the state directory name holding <id>.
# Returns 0 on a single state, 1 when absent, 2 (with stderr) when <id> exists
# in more than one state directory simultaneously.
order_state() {  # <id>
  local s found="" count=0 still="" still_count=0
  for s in $STATES; do
    if [ -f "$ORDERS/$s/$1.order" ]; then
      found="${found:+$found }$s"
      count=$((count + 1))
    fi
  done
  if [ "$count" -eq 0 ]; then
    # A concurrent acked -> pending requeue moves backward past the initial
    # pending check; re-check pending/ once to avoid a false absent verdict.
    if [ -f "$ORDERS/pending/$1.order" ]; then
      printf 'pending\n'
      return 0
    fi
    return 1
  fi
  if [ "$count" -eq 1 ]; then
    printf '%s\n' "$found"
    return 0
  fi
  # Re-verify matches so a concurrent forward mv (pending -> acked -> done|parked)
  # during the scan does not trigger a false duplicate-state error.
  for s in $found; do
    if [ -f "$ORDERS/$s/$1.order" ]; then
      still="${still:+$still }$s"
      still_count=$((still_count + 1))
    fi
  done
  if [ "$still_count" -eq 0 ]; then
    # Order moved twice during scan (e.g. pending -> acked -> done); rescan once.
    found=""
    count=0
    for s in $STATES; do
      if [ -f "$ORDERS/$s/$1.order" ]; then
        found="${found:+$found }$s"
        count=$((count + 1))
      fi
    done
    if [ "$count" -eq 0 ]; then
      return 1
    fi
    if [ "$count" -eq 1 ]; then
      printf '%s\n' "$found"
      return 0
    fi
    printf 'fm-order: illegal state: order %s exists in multiple states: %s\n' "$1" "$found" >&2
    return 2
  fi
  if [ "$still_count" -eq 1 ]; then
    printf '%s\n' "$still"
    return 0
  fi
  printf 'fm-order: illegal state: order %s exists in multiple states: %s\n' "$1" "$still" >&2
  return 2
}

# Fail closed when <id> exists simultaneously in <cur-state> and any other state
# directory. Re-verifies <cur-state> after matching <other> so a concurrent
# forward mv never triggers a false duplicate-state error.
_assert_no_duplicate_state() {  # <id> <cur-state>
  local id=$1 cur=$2 other
  for other in $STATES; do
    if [ "$other" != "$cur" ] && [ -f "$ORDERS/$other/$id.order" ] && [ -f "$ORDERS/$cur/$id.order" ]; then
      printf 'fm-order: illegal state: order %s exists in multiple states: %s %s\n' "$id" "$cur" "$other" >&2
      exit 1
    fi
  done
}

require_order_state() {  # <id> -> prints state, or dies (absent vs illegal)
  local state rc=0
  state=$(order_state "$1") || rc=$?
  if [ "$rc" -eq 0 ]; then
    printf '%s\n' "$state"
    return 0
  elif [ "$rc" -eq 2 ]; then
    exit 1
  else
    die "no such order: $1"
  fi
}

order_file() {  # <id>
  local s rc=0
  s=$(order_state "$1") || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  printf '%s\n' "$ORDERS/$s/$1.order"
}

header_get() {  # <file> <key>
  sed -n "/^--\$/q;s/^$2=//p" "$1" | head -n 1
}

order_kind() {  # <file>
  local kind
  [ ! -L "$1" ] || die "refusing symlinked order file: $1"
  kind=$(header_get "$1" kind) || die "cannot read $1"
  case "$kind" in
    order|hold) printf '%s\n' "$kind" ;;
    *) die "corrupt order $1: invalid kind '${kind}'" ;;
  esac
}

order_body() {  # <file>
  awk 'found { print; next } /^--$/ { found=1 }' "$1"
}

order_oneline() {  # <file>
  order_body "$1" | tr '\n\t' '  ' | sed 's/[[:space:]]*$//'
}

order_summary() {  # <file>
  order_oneline "$1" | cut -c1-100
}

# The idempotency reservation path for a body of <kind> with <sha256>.
reservation() {  # <kind> <sha256>
  if [ "$1" = hold ]; then printf '%s\n' "$SHA_DIR/hold-$2"; else printf '%s\n' "$SHA_DIR/$2"; fi
}

read_body_args() {  # <args...> -> body on stdout (a lone "-" reads stdin)
  if [ "$#" -eq 1 ] && [ "$1" = - ]; then
    local body
    body=$(cat; printf .)
    printf '%s' "${body%.}"
  else
    printf '%s' "$*"
  fi
}

# Write an order file for <body> into <dest-dir>/<id>.order atomically.
write_order() {  # <dest-dir> <id> <sha256> <from> <kind> <body-file>
  local dir=$1 id=$2 sha=$3 from=$4 kind=$5 bodyf=$6 tmp
  tmp=$(mktemp "$ORDERS/.staging-XXXXXX")
  {
    printf 'id=%s\n' "$id"
    printf 'sha256=%s\n' "$sha"
    printf 'at=%s\n' "$(now_iso)"
    printf 'from=%s\n' "$from"
    printf 'kind=%s\n' "$kind"
    printf -- '--\n'
    cat "$bodyf"
    [ -z "$(tail -c 1 "$bodyf")" ] || printf '\n'
  } >"$tmp"
  mv "$tmp" "$dir/$id.order"
}

# Log-derived delivery facts for <id>:
#   "<deliveries> <redeliveries> <last-any-delivery> <last-leash-delivery> <escalation>".
# The leash clock counts only the original delivery and re-deliveries, so a
# sender's resend never postpones a re-delivery or the escalation.
delivery_facts() {  # <id>
  [ -f "$LOG" ] || { printf '0 0 0 0 none\n'; return 0; }
  awk -F '\t' -v id="$1" '
    $3 == id {
      if ($4 == "delivered" || $4 == "resent" || $4 == "redelivered") { d++; last = $2 }
      if ($4 == "delivered" || $4 == "redelivered") leash = $2
      if ($4 == "redelivered") r++
      if ($4 == "escalated" || $4 == "escalate-failed") esc = $4
    }
    END { printf "%d %d %d %d %s\n", d, r, last + 0, leash + 0, (esc == "" ? "none" : esc) }
  ' "$LOG"
}

# True when some delivery of <id> appended its wake (detail wake=1 in the log).
# A send whose wake failed exits 3 but still logs its delivery attempt, so a
# later sender retry can tell "delivered, awaiting ack" from "never woken".
wake_delivered() {  # <id>
  [ -f "$LOG" ] || return 1
  awk -F '\t' -v id="$1" '
    $3 == id && ($4 == "delivered" || $4 == "resent" || $4 == "redelivered") && $6 ~ /wake=1/ { found = 1 }
    END { exit !found }
  ' "$LOG"
}

# ---------------------------------------------------------------- handle

# Record this process's captain terminal as the current handle, and clear the
# handoff record. Run from inside the captain session whenever the lock owner
# opens a new context: bin/fm-session-start.sh on every locked start, including
# a clear or compact, and bin/fm-sessionstart-run.sh on a resume.
cmd_claim_handle() {
  local backend target socket='' rc=0 tmp
  rm -f "$HANDOFF_RECORD"
  # shellcheck source=bin/fm-supervisor-target-lib.sh
  . "$SELF_DIR/fm-supervisor-target-lib.sh"
  if [ -r "$SELF_DIR/fm-backend.sh" ]; then
    # shellcheck source=bin/fm-backend.sh
    . "$SELF_DIR/fm-backend.sh" >/dev/null 2>&1 || true
  fi
  target=$(discover_supervisor_target 2>/dev/null) || rc=$?
  if [ "$rc" -ne 0 ] || [ -z "$target" ]; then
    rm -f "$HANDLE_FILE"
    printf 'handle: none (this session has no resolvable captain terminal)\n'
    return 0
  fi
  backend=$(discover_supervisor_backend 2>/dev/null) || backend=
  [ -n "$backend" ] || { rm -f "$HANDLE_FILE"; printf 'handle: none\n'; return 0; }
  # A tmux pane id is an address only on its own server (fm-supervisor-target-lib.sh):
  # inside tmux, a pane whose server socket cannot be recorded is no handle.
  if [ "$backend" = tmux ] && [ -n "${TMUX:-}" ] && ! socket=$(discover_supervisor_tmux_socket 2>/dev/null); then
    rm -f "$HANDLE_FILE"
    printf 'handle: none (the tmux server socket in TMUX cannot be recorded)\n'
    return 0
  fi
  mkdir -p "$STATE"
  tmp=$(mktemp "$STATE/.captain-handle.XXXXXX")
  printf 'backend=%s\ntarget=%s\nat=%s\n' "$backend" "$target" "$(now_epoch)" >"$tmp"
  [ "$backend" != tmux ] || [ -z "$socket" ] || printf 'tmux_socket=%s\n' "$socket" >>"$tmp"
  mv "$tmp" "$HANDLE_FILE"
  printf 'handle: %s:%s%s\n' "$backend" "$target" "${socket:+ on $socket}"
}

# Print "<backend> <target>" for the current captain handle, or return 1.
current_handle() {
  local backend target
  [ -r "$HANDLE_FILE" ] || return 1
  backend=$(sed -n 's/^backend=//p' "$HANDLE_FILE" | head -n 1)
  target=$(sed -n 's/^target=//p' "$HANDLE_FILE" | head -n 1)
  [ -n "$backend" ] && [ -n "$target" ] || return 1
  printf '%s %s\n' "$backend" "$target"
}

# Address the tmux server the current handle records, if it records one.
# Returns 1 when the handle names a socket that cannot be addressed, so a
# caller never rings a same-numbered pane on another server.
handle_address_socket() {
  local socket
  [ "$(sed -n 's/^backend=//p' "$HANDLE_FILE" 2>/dev/null | head -n 1)" = tmux ] || return 0
  socket=$(sed -n 's/^tmux_socket=//p' "$HANDLE_FILE" 2>/dev/null | head -n 1)
  [ -n "$socket" ] || return 0
  # shellcheck source=bin/fm-supervisor-target-lib.sh
  . "$SELF_DIR/fm-supervisor-target-lib.sh"
  fm_address_tmux_socket "$socket"
}

# ---------------------------------------------------------------- nudge

doorbell_line() {  # <id>
  printf ': Firstmate captain order %s waiting: run bin/fm-order.sh pickup, ack it, act on it, then finish it.' "$1"
}

_ring_once() {  # <backend> <target> <line>
  local backend=$1 target=$2 line=$3 verdict
  # shellcheck source=bin/fm-backend.sh
  . "$SELF_DIR/fm-backend.sh" >/dev/null 2>&1 || return 2
  case "$(fm_backend_agent_state "$backend" "$target" 2>/dev/null || true)" in
    dead|missing) return 3 ;;
  esac
  # Ring only into a composer proven empty: pending, pending-unproven, and
  # unknown may all hold someone's draft, so each defers the doorbell.
  [ "$(fm_backend_composer_state "$backend" "$target" 2>/dev/null || printf unknown)" = empty ] || return 1
  verdict=$(FM_COMPOSER_HARNESS=$(fm_backend_primary_harness "$STATE" "$backend" "$target") fm_backend_send_text_submit "$backend" "$target" "$line" 2 0.4 0.3 2>/dev/null) || return 2
  [ "$verdict" != send-failed ] || return 2
  return 0
}

# Ring the current handle once, bounded. Prints the nudge outcome word.
nudge() {  # <id>
  local h backend target line rc=0
  if ! h=$(current_handle); then
    printf 'none'
    return 0
  fi
  backend=${h%% *}
  target=${h#* }
  line=$(doorbell_line "$1")
  # nudge runs in a command substitution, so the address stays in this subshell.
  if ! handle_address_socket; then
    printf 'failed'
    return 0
  fi
  if [ -n "${FM_ORDER_NUDGE_CMD:-}" ]; then
    $FM_ORDER_NUDGE_CMD "$backend" "$target" "$line" >/dev/null 2>&1 || rc=$?
  else
    # shellcheck source=bin/fm-timeout-lib.sh
    . "$SELF_DIR/fm-timeout-lib.sh"
    fm_run_timed_fn "$NUDGE_BUDGET_SECS" _ring_once "$backend" "$target" "$line" || rc=$?
  fi
  case "$rc" in
    0) printf 'sent' ;;
    1) printf 'deferred' ;;
    3) printf 'dead' ;;
    *) printf 'failed' ;;
  esac
}

# Source fm-wake-lib.sh at most once so ShellCheck and runtime avoid repeated
# re-sourcing of the wake/lock helpers across send, ack, finish, and sweep.
load_wake_lib() {
  command -v fm_lock_acquire_wait >/dev/null 2>&1 && return 0
  FM_ROOT_OVERRIDE=$FM_ROOT
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SELF_DIR/fm-wake-lib.sh"
}

# Append the durable wake for <id>. Returns nonzero when it could not.
wake() {  # <id> <payload>
  local lib="$SELF_DIR/fm-wake-lib.sh"
  [ -r "$lib" ] || return 1
  (
    load_wake_lib
    mkdir -p "$STATE"
    fm_wake_append check "order:$1" "$2"
  ) >/dev/null 2>&1
}

# Deliver <id> once: wake plus nudge, logged as <event>. Prints the outcome line.
deliver() {  # <id> <event> <outcome> [extra-detail]
  local id=$1 event=$2 outcome=$3 extra=${4:-} file state sha8 from kind summary woke=1 nudged rc=0
  state=$(require_order_state "$id") || return 1
  file="$ORDERS/$state/$id.order"
  sha8=${id##*-}
  from=$(header_get "$file" from) || return 1
  kind=$(order_kind "$file") || return 1
  summary=$(order_summary "$file") || return 1
  wake "$id" "check: captain $kind $id from ${from:-unknown} - $summary" || { woke=0; rc=3; }
  nudged=$(nudge "$id")
  log_event "$id" "$event" "$sha8" "wake=$woke nudge=$nudged${extra:+ $extra}"
  printf '%s %s\n  kind=%s state=%s wake=%s nudge=%s\n' "$outcome" "$id" "$kind" "$state" \
    "$([ "$woke" -eq 1 ] && printf ok || printf FAILED)" "$nudged"
  [ "$woke" -eq 1 ] || printf 'fm-order: order %s is saved but its wake could not be appended\n' "$id" >&2
  return "$rc"
}

# ---------------------------------------------------------------- send

# Serialize unpublished-reservation recovery under the per-order lock so a
# concurrent sweep requeue or ack cannot produce duplicate state files.
# Returns 0 if it wrote pending/<id>.order, 10 if the order already exists in
# a state directory (caller should retry the lookup loop), or 1 on failure.
_recover_reserved_order_locked() {  # <id> <sha> <from> <kind> <bodyf>
  local id=$1 sha=$2 from=$3 kind=$4 bodyf=$5
  (
    local state state_rc=0
    load_wake_lib
    _FM_ORDER_LOCK="$ORDERS/.finish-$id.lock"
    trap 'fm_lock_release "$_FM_ORDER_LOCK"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    fm_lock_acquire_wait "$_FM_ORDER_LOCK" || die "could not lock recovery for order $id"
    state=$(order_state "$id") || state_rc=$?
    [ "$state_rc" -ne 2 ] || exit 1
    if [ "$state_rc" -eq 0 ]; then
      exit 10
    fi
    [ ! -L "$ORDERS/pending/$id.order" ] && [ ! -e "$ORDERS/pending/$id.order" ] \
      || die "refusing existing or symlinked order path: $ORDERS/pending/$id.order"
    write_order "$ORDERS/pending" "$id" "$sha" "$from" "$kind" "$bodyf" || exit 1
  )
}

cmd_send() {
  local from=unknown kind=order bodyf sha sha8 id reserved existing state send_rc
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --from) [ "$#" -ge 2 ] || usage_die "send: --from needs a value"; from=$2; shift 2 ;;
      --hold) kind=hold; shift ;;
      --) shift; break ;;
      *) break ;;
    esac
  done
  [ "$#" -gt 0 ] || usage_die "usage: fm-order.sh send [--hold] [--from <sender>] [--] <text>... | -"
  case "$from" in *[!A-Za-z0-9._:@/-]*|'') usage_die "send: --from takes A-Za-z0-9._:@/- only" ;; esac
  ensure_dirs
  bodyf=$(mktemp "$ORDERS/.body-XXXXXX")
  read_body_args "$@" >"$bodyf"
  if [ -z "$(tr -d '[:space:]' <"$bodyf")" ]; then
    rm -f "$bodyf"
    usage_die "refusing to send an empty order"
  fi
  sha=$(sha256_of_file "$bodyf")
  sha8=$(printf '%s' "$sha" | cut -c1-8)
  reserved=$(reservation "$kind" "$sha")
  local _attempt ts
  for _attempt in 1 2; do
    # An order and a hold with the same text share a sha8, so claim an id no
    # other order has ever used; a taken second moves to the next one.
    ts=$(now_epoch)
    while ! ( set -C; : >"$SHA_DIR/id-$ts-$sha8" ) 2>/dev/null; do ts=$((ts + 1)); done
    id="$ts-$sha8"
    if ( set -C; printf '%s\n' "$id" >"$reserved" ) 2>/dev/null; then
      write_order "$ORDERS/pending" "$id" "$sha" "$from" "$kind" "$bodyf"
      rm -f "$bodyf"
      log_event "$id" sent "$sha8" "from=$from kind=$kind"
      send_rc=0
      deliver "$id" delivered queued || send_rc=$?
      case "$send_rc" in 0|3) ;; *) return "$send_rc" ;; esac
      board_dispatch send --dispatch-id "$id" --task captain --target captain
      return "$send_rc"
    fi
    rm -f "$SHA_DIR/id-$id"
    existing=$(head -n 1 "$reserved" 2>/dev/null || true)
    local state_rc=1
    state=''
    if valid_id "$existing"; then
      state_rc=0
      state=$(order_state "$existing") || state_rc=$?
      [ "$state_rc" -ne 2 ] || { rm -f "$bodyf"; exit 1; }
    fi
    if valid_id "$existing" && [ "$state_rc" -eq 0 ]; then
      case "$state" in
        pending|acked)
          rm -f "$bodyf"
          log_event "$existing" replay "$sha8" "from=$from"
          if [ "$state" = pending ] && ! wake_delivered "$existing"; then
            # No delivery of this order ever appended its wake (the first
            # send exited 3): re-deliver the same file, so the retry repairs
            # the lost wake instead of reporting success over nothing.
            send_rc=0
            deliver "$existing" resent replay || send_rc=$?
            case "$send_rc" in 0|3) ;; *) return "$send_rc" ;; esac
            board_dispatch send --dispatch-id "$existing" --task captain --target captain
            return "$send_rc"
          fi
          board_dispatch send --dispatch-id "$existing" --task captain --target captain
          printf 'replay %s\n  kind=%s state=%s (the same %s is already open; nothing new was created)\n' \
            "$existing" "$kind" "$state" "$kind"
          return 0
          ;;
      esac
    elif valid_id "$existing" && [ "${existing##*-}" = "$sha8" ]; then
      # Reserved but never published (a crash between the two steps): publish
      # it now under the reserved id, which names these same body bytes.
      local rec_rc=0
      _recover_reserved_order_locked "$existing" "$sha" "$from" "$kind" "$bodyf" || rec_rc=$?
      if [ "$rec_rc" -eq 10 ]; then
        continue
      elif [ "$rec_rc" -ne 0 ]; then
        rm -f "$bodyf"
        exit "$rec_rc"
      fi
      rm -f "$bodyf"
      log_event "$existing" sent "$sha8" "from=$from kind=$kind recovered-reservation"
      send_rc=0
      deliver "$existing" delivered queued || send_rc=$?
      case "$send_rc" in 0|3) ;; *) return "$send_rc" ;; esac
      board_dispatch send --dispatch-id "$existing" --task captain --target captain
      return "$send_rc"
    fi
    # A finished order left its reservation behind: the same text sent again is a new order.
    rm -f "$reserved"
  done
  rm -f "$bodyf"
  die "could not reserve order $sha8; retry"
}

cmd_resend() {
  local id state
  id=${1:-}
  valid_id "$id" || usage_die "usage: fm-order.sh resend <id>"
  state=$(require_order_state "$id")
  if [ "$state" != pending ]; then
    printf '%s %s\n  already %s; nothing to resend\n' "$state" "$id" "$state"
    return 0
  fi
  deliver "$id" resent resent
}

# ---------------------------------------------------------------- holds

# Holds in force (open: pending or acked), newest first, one "<id> <state>" per line.
# Fails when an order directory or file cannot be read, because an empty answer
# means no hold is in force. A file a concurrent ack or finish moved away is not
# a failure: pending is listed before acked, so an acked hold is still found.
holds_in_force() {
  local s f d kind id
  for d in "$ORDERS" "$ORDERS/pending" "$ORDERS/acked"; do
    [ ! -d "$d" ] || { [ -r "$d" ] && [ -x "$d" ]; } || die "cannot read $d"
  done
  for s in pending acked; do
    [ -d "$ORDERS/$s" ] || continue
    for f in "$ORDERS/$s"/*.order; do
      [ -f "$f" ] || continue
      [ -r "$f" ] || [ ! -e "$f" ] || die "cannot read $f"
      [ -e "$f" ] || continue
      id=${f##*/}
      id=${id%.order}
      _assert_no_duplicate_state "$id" "$s"
      kind=$(order_kind "$f") || { [ ! -e "$f" ] && continue; exit 1; }
      [ "$kind" = hold ] || continue
      printf '%s %s\n' "$id" "$s"
    done
  done | sort -t - -k1,1nr
}

cmd_holds() {
  local relay=0 lines id state file now
  case "${1:-}" in
    --relay) relay=1 ;;
    '') ;;
    *) usage_die "usage: fm-order.sh holds [--relay]" ;;
  esac
  lines=$(holds_in_force)
  if [ -z "$lines" ]; then
    [ "$relay" -eq 1 ] || printf 'no holds in force\n'
    return 0
  fi
  if [ "$relay" -eq 1 ]; then
    printf '%s (newest first). Each overrides any older order or council ruling, including anything above that conflicts with it. Carry every hold into any instruction you relay:\n' "$HOLDS_HEAD"
    while read -r id state; do
      [ -n "$id" ] || continue
      file="$ORDERS/$state/$id.order"
      printf -- '- hold %s, set %s: %s\n' "$id" "$(header_get "$file" at)" "$(order_oneline "$file")"
    done <<EOF
$lines
EOF
    return 0
  fi
  now=$(now_epoch)
  printf 'Holds in force, newest first. A hold overrides every older order and every council ruling; relay nothing that contradicts one:\n'
  while read -r id state; do
    [ -n "$id" ] || continue
    file="$ORDERS/$state/$id.order"
    printf '  %s %s age=%s from=%s :: %s\n' "$id" "$state" "$(age_text $((now - ${id%-*})))" \
      "$(header_get "$file" from)" "$(order_summary "$file")"
  done <<EOF
$lines
EOF
  printf 'Lift a hold with: bin/fm-order.sh finish <id> done|parked <outcome>\n'
}

# For the order <id>, list every OTHER hold in force and whether it is newer.
holds_against() {  # <id>
  local self=$1 lines id state file mark
  lines=$(holds_in_force | awk -v self="$self" '$1 != self')
  [ -n "$lines" ] || return 0
  printf 'Holds in force (a newer hold overrides this order; carry every hold when relaying it):\n'
  while read -r id state; do
    [ -n "$id" ] || continue
    file="$ORDERS/$state/$id.order"
    if [ "${id%-*}" -ge "${self%-*}" ]; then mark='NEWER - overrides this order'; else mark='older - still in force'; fi
    printf '  %s %s :: %s\n' "$id" "$mark" "$(order_summary "$file")"
  done <<EOF
$lines
EOF
}

# ---------------------------------------------------------------- captain side

valid_owner_token() {
  local LC_ALL=C
  case "$1" in
    ''|*[!A-Za-z0-9._:@/-]*) return 1 ;;
    *) return 0 ;;
  esac
}

valid_positive_int() {
  case "$1" in
    ''|0*|*[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

default_ack_lease_secs() {
  if [ -n "${FM_ORDER_ACK_LEASE_SECS:-}" ]; then
    valid_positive_int "$FM_ORDER_ACK_LEASE_SECS" \
      || usage_die "FM_ORDER_ACK_LEASE_SECS must be a positive integer"
    printf '%s\n' "$FM_ORDER_ACK_LEASE_SECS"
    return 0
  fi
  printf '%s\n' "$ACK_LEASE_SECS_DEFAULT"
}

# Resolve a deterministic owner identifier from the current lock/session state
# when --owner is not passed explicitly, refusing symlinked state files.
resolve_ack_owner() {
  local val h backend target
  if [ -f "$STATE/.lock-session" ] && [ ! -L "$STATE/.lock-session" ] && [ -r "$STATE/.lock-session" ]; then
    val=''
    IFS= read -r val <"$STATE/.lock-session" || true
    if valid_owner_token "$val"; then
      printf 'session:%s\n' "$val"
      return 0
    fi
  fi
  if [ -f "$STATE/.lock" ] && [ ! -L "$STATE/.lock" ] && [ -r "$STATE/.lock" ]; then
    val=''
    IFS= read -r val <"$STATE/.lock" || true
    case "$val" in
      win:[1-9]*|[1-9]*)
        if valid_owner_token "$val"; then
          printf 'pid:%s\n' "$val"
          return 0
        fi
        ;;
    esac
  fi
  if [ -f "$HANDLE_FILE" ] && [ ! -L "$HANDLE_FILE" ] && [ -r "$HANDLE_FILE" ]; then
    if h=$(current_handle); then
      backend=${h%% *}
      target=${h#* }
      if valid_owner_token "${backend}:${target}"; then
        printf 'handle:%s:%s\n' "$backend" "$target"
        return 0
      fi
    fi
  fi
  printf 'unrecorded\n'
}

# Rewrite only the header section (lines before the first `--`) to either add
# or strip ack_owner/ack_at/ack_lease_secs while preserving body bytes verbatim.
rewrite_order_ack_headers() {  # <src> <dst> <0|1> [owner] [ack_at] [lease_secs]
  local src=$1 dst=$2 set_ack=$3 owner=${4:-} ack_at=${5:-} lease_secs=${6:-}
  [ ! -L "$src" ] && [ -f "$src" ] && [ -r "$src" ] || die "cannot read order file: $src"
  FM_ACK_SET="$set_ack" FM_ACK_OWNER="$owner" FM_ACK_AT="$ack_at" FM_ACK_LEASE="$lease_secs" \
    LC_ALL=C awk '
      BEGIN {
        in_hdr = 1
        set_ack = ENVIRON["FM_ACK_SET"] + 0
        owner = ENVIRON["FM_ACK_OWNER"]
        ack_at = ENVIRON["FM_ACK_AT"]
        lease = ENVIRON["FM_ACK_LEASE"]
      }
      in_hdr && $0 == "--" {
        if (set_ack == 1) {
          printf "ack_owner=%s\n", owner
          printf "ack_at=%s\n", ack_at
          printf "ack_lease_secs=%s\n", lease
        }
        print "--"
        in_hdr = 0
        next
      }
      in_hdr && ($0 ~ /^ack_owner=/ || $0 ~ /^ack_at=/ || $0 ~ /^ack_lease_secs=/) {
        next
      }
      { print }
      END {
        if (in_hdr) exit 1
      }
    ' <"$src" >"$dst" || die "corrupt order $src: missing header separator"
}

# Inspect ack lease headers on an acked/ order file.
# Prints "<legacy|fresh|stale> <owner> <elapsed-secs> <lease-secs>".
# Legacy acked files without ack_at/ack_lease_secs return legacy; partial or
# malformed lease headers fail closed.
ack_lease_info() {  # <file> <now-epoch>
  local file=$1 now=$2 owner ack_at lease_secs elapsed
  [ ! -L "$file" ] && [ -f "$file" ] && [ -r "$file" ] || die "cannot read order file: $file"
  owner=$(header_get "$file" ack_owner) || die "cannot read $file"
  ack_at=$(header_get "$file" ack_at) || die "cannot read $file"
  lease_secs=$(header_get "$file" ack_lease_secs) || die "cannot read $file"
  if [ -z "$ack_at" ] && [ -z "$lease_secs" ]; then
    if [ -n "$owner" ] && ! valid_owner_token "$owner"; then
      die "corrupt order $file: invalid ack_owner '${owner}'"
    fi
    printf 'legacy %s 0 0\n' "${owner:-none}"
    return 0
  fi
  case "$ack_at" in ''|0?*|*[!0-9]*) die "corrupt order $file: invalid ack_at '${ack_at}'" ;; esac
  valid_positive_int "$lease_secs" || die "corrupt order $file: invalid ack_lease_secs '${lease_secs}'"
  if [ -z "$owner" ]; then
    owner=unrecorded
  elif ! valid_owner_token "$owner"; then
    die "corrupt order $file: invalid ack_owner '${owner}'"
  fi
  elapsed=$((10#$now - 10#$ack_at))
  [ "$elapsed" -ge 0 ] || elapsed=0
  if [ "$elapsed" -ge "$lease_secs" ]; then
    printf 'stale %s %s %s\n' "$owner" "$elapsed" "$lease_secs"
  else
    printf 'fresh %s %s %s\n' "$owner" "$elapsed" "$lease_secs"
  fi
}

# Run inside a command substitution subshell so EXIT trap cleanup owns only the
# per-order lock and staged ack temp file.
_ack_order_locked() {  # <id> <owner> <ack_at> <lease_secs> -> prints "acked" or "skip <state>"
  local id=$1 owner=$2 ack_at=$3 lease_secs=$4 state src dst
  _FM_ORDER_LOCK="$ORDERS/.finish-$id.lock"
  _FM_ACK_TMP=""
  trap '[ -z "${_FM_ACK_TMP:-}" ] || rm -f "$_FM_ACK_TMP"; fm_lock_release "$_FM_ORDER_LOCK"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  fm_lock_acquire_wait "$_FM_ORDER_LOCK" || die "could not lock ack for order $id"
  state=$(require_order_state "$id") || exit 1
  if [ "$state" != pending ]; then
    printf 'skip %s\n' "$state"
    return 0
  fi
  src="$ORDERS/pending/$id.order"
  dst="$ORDERS/acked/$id.order"
  [ ! -L "$src" ] || die "refusing symlinked order file: $src"
  [ ! -L "$dst" ] && [ ! -e "$dst" ] || die "refusing existing or symlinked order path: $dst"
  order_kind "$src" >/dev/null || exit 1
  _FM_ACK_TMP=$(mktemp "$ORDERS/.ack-XXXXXX") || exit 1
  rewrite_order_ack_headers "$src" "$_FM_ACK_TMP" 1 "$owner" "$ack_at" "$lease_secs" || exit 1
  # Stamp lease headers onto pending/<id>.order first so acked/<id>.order never
  # exists without complete lease metadata even across a mid-transition crash.
  if ! mv "$_FM_ACK_TMP" "$src"; then
    die "failed to stage ack lease for order $id"
  fi
  _FM_ACK_TMP=""
  if ! mv "$src" "$dst"; then
    die "failed to move order $id to acked"
  fi
  log_event "$id" acked "${id##*-}" "started=$(now_iso) owner=$owner lease_secs=$lease_secs" || exit 1
  printf 'acked\n'
}

cmd_ack() {
  local id='' owner='' lease_secs='' owner_set=0 lease_set=0 ack_at='' result='' state='' file kind
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --owner) [ "$#" -ge 2 ] || usage_die "ack: --owner needs a value"; owner=$2; owner_set=1; shift 2 ;;
      --lease-secs) [ "$#" -ge 2 ] || usage_die "ack: --lease-secs needs a value"; lease_secs=$2; lease_set=1; shift 2 ;;
      --) shift; break ;;
      -*) usage_die "usage: fm-order.sh ack [--owner <owner>] [--lease-secs <secs>] <id>" ;;
      *) break ;;
    esac
  done
  [ "$#" -eq 1 ] || usage_die "usage: fm-order.sh ack [--owner <owner>] [--lease-secs <secs>] <id>"
  id=$1
  valid_id "$id" || usage_die "usage: fm-order.sh ack [--owner <owner>] [--lease-secs <secs>] <id>"
  if [ "$owner_set" -eq 1 ]; then
    valid_owner_token "$owner" || usage_die "ack: --owner takes A-Za-z0-9._:@/- only"
  else
    owner=$(resolve_ack_owner)
  fi
  if [ "$lease_set" -eq 1 ]; then
    valid_positive_int "$lease_secs" || usage_die "ack: --lease-secs must be a positive integer"
  else
    lease_secs=$(default_ack_lease_secs)
  fi
  ensure_dirs
  load_wake_lib
  ack_at=$(now_epoch)
  result=$(_ack_order_locked "$id" "$owner" "$ack_at" "$lease_secs")
  if [ "$result" = acked ]; then
    file="$ORDERS/acked/$id.order"
    kind=$(order_kind "$file")
    printf 'acked %s\n  kind=%s from=%s at=%s ack_owner=%s ack_lease_secs=%s\n--\n' \
      "$id" "$kind" "$(header_get "$file" from)" "$(header_get "$file" at)" "$owner" "$lease_secs"
    order_body "$file"
    printf -- '--\n'
    holds_against "$id"
    board_dispatch ack --dispatch-id "$id"
    if [ "$kind" = hold ]; then
      printf 'This hold stays in force until lifted: bin/fm-order.sh finish %s done|parked <outcome>\n' "$id"
    else
      printf 'When finished: bin/fm-order.sh finish %s done|parked <outcome>\n' "$id"
    fi
    return 0
  fi
  state=${result#skip }
  log_event "$id" skip "${id##*-}" "state=$state"
  printf 'skip %s %s\n  already acknowledged by a captain session; do not run it again.\n' "$id" "$state"
  [ "$state" != acked ] || printf '  It is not finished: check whether its work started, then finish it.\n'
  return 0
}

cmd_show() {
  local id=${1:-} file state
  valid_id "$id" || usage_die "usage: fm-order.sh show <id>"
  state=$(require_order_state "$id")
  file="$ORDERS/$state/$id.order"
  sed -n '/^--$/q;p' "$file"
  printf 'state=%s\n--\n' "$state"
  order_body "$file"
  if [ -f "${file%.order}.outcome" ]; then
    printf -- '-- outcome\n'
    cat "${file%.order}.outcome"
  fi
  case "$state" in pending|acked) holds_against "$id" ;; esac
}

# Run inside a command substitution subshell so EXIT trap cleanup owns only the
# per-order finish lock and staged outcome temp file.
_finish_order_locked() {  # <id> <result> <outcome>
  local id=$1 result=$2 outcome=$3 state file kind sha reserved
  _FM_FINISH_LOCK="$ORDERS/.finish-$id.lock"
  _FM_OUTCOME_TMP=""
  trap '[ -z "${_FM_OUTCOME_TMP:-}" ] || rm -f "$_FM_OUTCOME_TMP"; fm_lock_release "$_FM_FINISH_LOCK"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  fm_lock_acquire_wait "$_FM_FINISH_LOCK" || die "could not lock finish for order $id"
  state=$(require_order_state "$id") || exit 1
  case "$state" in
    done|parked) printf '%s\n' "$state"; return 0 ;;
    pending) die "order $id is not acknowledged yet; run: bin/fm-order.sh ack $id" ;;
  esac
  file="$ORDERS/acked/$id.order"
  kind=$(order_kind "$file") || exit 1
  sha=$(header_get "$file" sha256) || exit 1
  reserved=
  [ -z "$sha" ] || reserved=$(reservation "$kind" "$sha")
  mkdir -p "$ORDERS/$result" || exit 1
  _FM_OUTCOME_TMP=$(mktemp "$ORDERS/$result/.outcome-XXXXXX") || exit 1
  printf '%s\n' "$outcome" >"$_FM_OUTCOME_TMP" || exit 1
  if ! mv "$file" "$ORDERS/$result/$id.order"; then
    rm -f "$_FM_OUTCOME_TMP"
    _FM_OUTCOME_TMP=""
    die "failed to move order $id to $result"
  fi
  if ! mv "$_FM_OUTCOME_TMP" "$ORDERS/$result/$id.outcome"; then
    mv "$ORDERS/$result/$id.order" "$file" 2>/dev/null || true
    rm -f "$_FM_OUTCOME_TMP"
    _FM_OUTCOME_TMP=""
    die "failed to write outcome for order $id"
  fi
  _FM_OUTCOME_TMP=""
  # Free the idempotency reservation only when it names this order, so
  # finishing one order never lets a retry duplicate another open one.
  if [ -n "$reserved" ] && [ "$(head -n 1 "$reserved" 2>/dev/null || true)" = "$id" ]; then
    rm -f "$reserved"
  fi
  log_event "$id" "$result" "${id##*-}" "$(printf '%s' "$outcome" | head -c 200)" || exit 1
}

cmd_finish() {
  local id=${1:-} result=${2:-} outcome already_state=""
  valid_id "$id" || usage_die "usage: fm-order.sh finish <id> done|parked [--] <outcome>..."
  case "$result" in done|parked) ;; *) usage_die "finish: result must be done or parked" ;; esac
  shift 2
  [ "${1:-}" != -- ] || shift
  [ "$#" -gt 0 ] || usage_die "finish: an outcome is required"
  outcome=$(read_body_args "$@")
  [ -n "${outcome//[[:space:]]/}" ] || usage_die "finish: an outcome is required"
  [ -d "$ORDERS" ] || die "no such order: $id"
  load_wake_lib
  already_state=$(_finish_order_locked "$id" "$result" "$outcome")
  if [ -n "$already_state" ]; then
    printf 'already %s %s\n' "$already_state" "$id"
    return 0
  fi
  if [ "$result" = "done" ]; then
    board_dispatch complete --dispatch-id "$id" --outcome "$outcome"
  else
    board_dispatch park --dispatch-id "$id" --outcome "parked: $outcome"
  fi
  printf '%s %s\n' "$result" "$id"
}

# Open order ids, oldest first, one per line as "<id> <state>".
open_orders() {
  local s f id
  for s in pending acked; do
    [ -d "$ORDERS/$s" ] || continue
    for f in "$ORDERS/$s"/*.order; do
      [ -f "$f" ] || continue
      f=${f##*/}
      id=${f%.order}
      _assert_no_duplicate_state "$id" "$s"
      printf '%s %s\n' "$id" "$s"
    done
  done | sort -t - -k1,1n
}

age_text() {  # <seconds>
  local s=$1
  if [ "$s" -lt 120 ]; then printf '%ss' "$s"
  elif [ "$s" -lt 7200 ]; then printf '%sm' "$((s / 60))"
  else printf '%sh%sm' "$((s / 3600))" "$((s % 3600 / 60))"
  fi
}

cmd_pickup() {
  local lines holds id state file now n=0 label kind
  lines=$(open_orders)
  [ -n "$lines" ] || return 0
  now=$(now_epoch)
  holds=$(holds_in_force)
  [ -z "$holds" ] || { cmd_holds; printf '\n'; }
  while read -r id state; do
    [ -n "$id" ] || continue
    n=$((n + 1))
  done <<EOF
$lines
EOF
  printf '%s open captain order(s) - each is durable; ack it before acting:\n' "$n"
  while read -r id state; do
    [ -n "$id" ] || continue
    file="$ORDERS/$state/$id.order"
    label=$state
    [ "$state" != acked ] || label=acked-unfinished
    kind=$(order_kind "$file")
    printf '  %s %s kind=%s age=%s from=%s :: %s\n' "$id" "$label" "$kind" "$(age_text $((now - ${id%-*})))" \
      "$(header_get "$file" from)" "$(order_summary "$file")"
  done <<EOF
$lines
EOF
  printf 'Pending: bin/fm-order.sh ack <id> reads it (skip means another session already has it - never run it twice).\n'
  printf 'Acked-unfinished: an earlier session read it; bin/fm-order.sh show <id>, check whether its work started, then finish it.\n'
  printf 'Finish each with: bin/fm-order.sh finish <id> done|parked <outcome>\n'
}

cmd_status() {
  local one=${1:-} lines id state file kind now facts d r last leash esc due
  local ack_meta lease_info lease_state lease_owner lease_elapsed lease_secs
  now=$(now_epoch)
  if [ -n "$one" ]; then
    valid_id "$one" || usage_die "status: invalid order id"
    state=$(require_order_state "$one")
    lines="$one $state"
  else
    lines=$(open_orders)
  fi
  if [ -z "$lines" ]; then
    printf 'no open orders\n'
    return 0
  fi
  while read -r id state; do
    [ -n "$id" ] || continue
    file="$ORDERS/$state/$id.order"
    kind=$(order_kind "$file")
    facts=$(delivery_facts "$id")
    read -r d r last leash esc <<EOF
$facts
EOF
    : "$leash"
    due=no
    if [ "$state" = pending ] && [ "$last" -gt 0 ] && [ $((now - last)) -ge "$RECHECK_SECS" ]; then
      due=yes
    fi
    ack_meta=''
    if [ "$state" = acked ]; then
      lease_info=$(ack_lease_info "$file" "$now")
      read -r lease_state lease_owner lease_elapsed lease_secs <<EOF
$lease_info
EOF
      : "$lease_elapsed" "$lease_secs"
      case "$lease_state" in
        fresh) ack_meta=" ack_owner=$lease_owner ack_lease=$([ "$kind" = hold ] && printf hold || printf fresh)" ;;
        stale) ack_meta=" ack_owner=$lease_owner ack_lease=$([ "$kind" = hold ] && printf hold || printf expired)" ;;
      esac
    fi
    printf '%s %s kind=%s age=%s deliveries=%s redeliveries=%s/%s%s resend_due=%s%s from=%s :: %s\n' \
      "$id" "$state" "$kind" "$(age_text "$((now - ${id%-*}))")" "$d" "$r" "$REDELIVER_MAX" \
      "$([ "$esc" = none ] || printf ' %s' "$esc")" "$due" "$ack_meta" "$(header_get "$file" from)" "$(order_summary "$file")"
  done <<EOF
$lines
EOF
}

# The sender's ack check: exit 0 once a session has acknowledged the order with
# an active or legacy lease (or finished it as done/parked), 3 while still
# pending, and 4 when an acked order's lease has expired.
cmd_verify() {
  local id=${1:-} state file kind now lease_info lease_state lease_owner lease_elapsed lease_secs
  valid_id "$id" || usage_die "usage: fm-order.sh verify <id>"
  state=$(require_order_state "$id")
  if [ "$state" = pending ]; then
    printf 'unacked %s state=pending (no captain session has read it yet; re-check later or resend: bin/fm-order.sh resend %s)\n' "$id" "$id"
    return 3
  fi
  if [ "$state" = acked ]; then
    file="$ORDERS/acked/$id.order"
    kind=$(order_kind "$file")
    now=$(now_epoch)
    lease_info=$(ack_lease_info "$file" "$now")
    read -r lease_state lease_owner lease_elapsed lease_secs <<EOF
$lease_info
EOF
    if [ "$lease_state" = stale ] && [ "$kind" = order ]; then
      printf 'stalled %s state=acked ack_owner=%s ack_lease=expired elapsed=%ss lease=%ss (ack lease expired; run bin/fm-order.sh sweep to recover)\n' \
        "$id" "$lease_owner" "$lease_elapsed" "$lease_secs"
      return 4
    fi
  fi
  printf 'acked %s state=%s\n' "$id" "$state"
}

# ---------------------------------------------------------------- restart gate

# Set SESSION_PIDS to the verified-harness pids this process runs under, one
# per line, or to nothing outside a harness session.
# bin/fm-session-lock-lib.sh owns the walk.
load_session_pids() {
  # shellcheck source=bin/fm-session-lock-lib.sh
  . "$SELF_DIR/fm-session-lock-lib.sh"
  SESSION_PIDS=$(fm_harness_ancestry_pids 2>/dev/null) || SESSION_PIDS=
}

# True when the handoff record exists and belongs to this caller: its owner
# shares a harness pid with this process, it names no owner, or this process
# runs outside any harness session.
handoff_record_mine() {
  local owner pid
  [ -r "$HANDOFF_RECORD" ] || return 1
  owner=$(sed -n 's/^owner=//p' "$HANDOFF_RECORD" | head -n 1)
  [ -n "$owner" ] || return 0
  load_session_pids
  [ -n "$SESSION_PIDS" ] || return 0
  for pid in $owner; do
    fm_harness_pid_listed "$pid" "$SESSION_PIDS" && return 0
  done
  return 1
}

# The handoff document this session recorded with `handoff --doc`, or nothing.
recorded_handoff_doc() {
  handoff_record_mine || return 0
  sed -n 's/^doc=//p' "$HANDOFF_RECORD" | head -n 1
}

cmd_handing_off() {
  [ "$#" -eq 0 ] || usage_die "usage: fm-order.sh handing-off"
  handoff_record_mine
}

cmd_handoff() {
  local doc open_list block n tmp dir
  [ "$#" -eq 2 ] && [ "$1" = --doc ] && [ -n "$2" ] || usage_die "usage: fm-order.sh handoff --doc <file>"
  doc=$2
  open_list=$(open_orders)
  if [ -z "$open_list" ]; then
    block='CAPTAIN ORDERS at handoff: none open.'
  else
    block=$(printf 'CAPTAIN ORDERS at handoff (%s):\n' "$(now_iso)"; cmd_pickup)
  fi
  mkdir -p "$(dirname "$doc")"
  dir=$(cd "$(dirname "$doc")" && pwd)
  doc="$dir/${doc##*/}"
  printf '\n%s\n' "$block" >>"$doc"
  # shellcheck disable=SC2031  # only wake()'s subshell sources the lib that sets this
  mkdir -p "$STATE"
  load_session_pids
  # shellcheck disable=SC2031  # only wake()'s subshell sources the lib that sets this
  tmp=$(mktemp "$STATE/.order-handoff.XXXXXX")
  printf 'doc=%s\nat=%s\nowner=%s\n' "$doc" "$(now_epoch)" "$(printf '%s' "$SESSION_PIDS" | tr '\n' ' ')" >"$tmp"
  mv "$tmp" "$HANDOFF_RECORD"
  n=$(open_orders | awk 'NF { n++ } END { print n + 0 }')
  printf 'handoff: wrote %s open order(s) into %s\n' "$n" "$doc"
}

# Print each open order id that <doc> does not name, one per line; an empty or
# missing <doc> names none.
orders_missing_from() {  # <doc>
  local doc=$1 lines id state
  lines=$(open_orders)
  while read -r id state; do
    [ -n "$id" ] || continue
    if [ -z "$doc" ] || [ ! -f "$doc" ] || ! grep -qF -- "$id" "$doc"; then
      printf '%s\n' "$id"
    fi
  done <<EOF
$lines
EOF
}

cmd_gate() {
  local doc missing n
  [ "$#" -eq 0 ] || usage_die "usage: fm-order.sh gate"
  doc=$(recorded_handoff_doc)
  missing=$(orders_missing_from "$doc" | awk 'NF { printf " %s", $0 }')
  n=$(open_orders | awk 'NF { n++ } END { print n + 0 }')
  if [ -n "$missing" ]; then
    if [ -z "$doc" ]; then
      printf 'gate: blocked - this session wrote no handoff, so none lists the open order(s):%s\n' "$missing"
    elif [ ! -f "$doc" ]; then
      printf 'gate: blocked - the recorded handoff %s is gone; open order(s):%s\n' "$doc" "$missing"
    else
      printf 'gate: blocked - the handoff %s does not list open order(s):%s\n' "$doc" "$missing"
    fi
    printf '  Run bin/fm-order.sh handoff --doc <handoff file> so the handoff names every open order before restart.\n'
    return 3
  fi
  printf 'gate: clear (%s open order(s), all in the handoff)\n' "$n"
}

cmd_covers() {
  local doc d missing n
  [ "$#" -eq 2 ] && [ "$1" = --doc ] && [ -n "$2" ] || usage_die "usage: fm-order.sh covers --doc <file>"
  doc=$2
  [ -f "$doc" ] && [ -r "$doc" ] || die "cannot read handoff $doc"
  # An order store counts as empty only when it is provably absent: the first
  # missing level must sit in a searchable directory. Anything present must be
  # a readable, searchable directory, so an inaccessible store never reads as
  # holding no orders.
  for d in "$DATA" "$ORDERS" "$ORDERS/pending" "$ORDERS/acked"; do
    if [ -e "$d" ] || [ -L "$d" ]; then
      [ -d "$d" ] && [ -r "$d" ] && [ -x "$d" ] || die "cannot read $d"
    else
      [ -d "$(dirname "$d")" ] && [ -x "$(dirname "$d")" ] || die "cannot read $d"
      [ "$d" = "$ORDERS/pending" ] || break
    fi
  done
  missing=$(orders_missing_from "$doc" | awk 'NF { printf " %s", $0 }')
  n=$(open_orders | awk 'NF { n++ } END { print n + 0 }')
  if [ -n "$missing" ]; then
    printf 'covers: blocked - the handoff %s does not list open order(s):%s\n' "$doc" "$missing"
    printf '  Run bin/fm-order.sh handoff --doc %s so the handoff names every open order.\n' "$doc"
    return 3
  fi
  printf 'covers: clear (%s open order(s), all in %s)\n' "$n" "$doc"
}

# ---------------------------------------------------------------- leash

escalate() {  # <id> <age> <deliveries> <redeliveries>
  local id=$1 bin out rc=0
  bin=${FM_ORDER_SELF_HEAL_BIN:-$SELF_DIR/fm-self-heal-issue.sh}
  out=$("$bin" --repo "$ESCALATION_REPO" --failure-class captain-order-undelivered \
    --title "Captain order $id undelivered after $4 re-deliveries" \
    --instance-fix "Re-delivered $4 time(s) to the newest captain handle; the order stays durable in pending/." \
    --proposed-fix "Find why no captain session acknowledged the order: check the captain handle, the session start pickup, and the leash." \
    --evidence "order=$id sha8=${id##*-} age_secs=$2 deliveries=$3 redeliveries=$4" 2>&1) || rc=$?
  if [ "$rc" -eq 0 ]; then
    log_event "$id" escalated "${id##*-}" "$(printf '%s' "$out" | head -n 1)"
    printf 'escalated %s %s\n' "$id" "$(printf '%s' "$out" | head -n 1)"
  else
    log_event "$id" escalate-failed "${id##*-}" "rc=$rc $(printf '%s' "$out" | head -n 1)"
    printf 'escalate-failed %s rc=%s (not retried)\n' "$id" "$rc"
  fi
  wake "$id" "check: captain order $id still unacknowledged after $4 re-deliveries - escalation $([ "$rc" -eq 0 ] && printf filed || printf failed)" || true
}

# Atomically re-queue a lease-expired acked order back to pending/ under the
# per-order lock so concurrent finish or ack never creates duplicate states
# or regresses a terminal order.
_requeue_acked_order_locked() {  # <id> <now-epoch>
  local id=$1 now=$2 state state_rc=0 file dst kind lease_info lease_state lease_owner lease_elapsed lease_secs
  _FM_ORDER_LOCK="$ORDERS/.finish-$id.lock"
  _FM_REQUEUE_TMP=""
  trap '[ -z "${_FM_REQUEUE_TMP:-}" ] || rm -f "$_FM_REQUEUE_TMP"; fm_lock_release "$_FM_ORDER_LOCK"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  fm_lock_acquire_wait "$_FM_ORDER_LOCK" || die "could not lock requeue for order $id"
  state=$(order_state "$id") || state_rc=$?
  [ "$state_rc" -ne 2 ] || exit 1
  [ "$state_rc" -eq 0 ] || return 0
  [ "$state" = acked ] || return 0
  file="$ORDERS/acked/$id.order"
  dst="$ORDERS/pending/$id.order"
  [ ! -L "$file" ] || die "refusing symlinked order file: $file"
  [ ! -L "$dst" ] && [ ! -e "$dst" ] || die "refusing existing or symlinked order path: $dst"
  kind=$(order_kind "$file") || exit 1
  [ "$kind" = order ] || return 0
  lease_info=$(ack_lease_info "$file" "$now") || exit 1
  read -r lease_state lease_owner lease_elapsed lease_secs <<EOF
$lease_info
EOF
  [ "$lease_state" = stale ] || return 0
  mkdir -p "$ORDERS/pending" || exit 1
  _FM_REQUEUE_TMP=$(mktemp "$ORDERS/.requeue-XXXXXX") || exit 1
  rewrite_order_ack_headers "$file" "$_FM_REQUEUE_TMP" 0 || exit 1
  # Move acked/<id>.order -> pending/<id>.order first so a mid-transition crash
  # never leaves acked/<id>.order stripped into an unexpirable legacy file.
  if ! mv "$file" "$dst"; then
    die "failed to requeue order $id to pending"
  fi
  if ! mv "$_FM_REQUEUE_TMP" "$dst"; then
    mv "$dst" "$file" 2>/dev/null || true
    die "failed to clear ack lease on order $id"
  fi
  _FM_REQUEUE_TMP=""
  printf 'requeued %s %s %s\n' "$lease_owner" "$lease_elapsed" "$lease_secs"
}

cmd_sweep() {
  local lines id state now facts d r last leash esc acted=0 d_out='' d_rc=0
  local file kind lease_info lease_state lease_owner lease_elapsed lease_secs
  local req_out req_tag req_owner req_elapsed req_lease
  # One sweep at a time per home, so two runners never both read the same
  # re-delivery count and exceed the cap or escalate twice.
  load_wake_lib
  mkdir -p "$ORDERS"
  SWEEP_LOCK="$ORDERS/.sweep.lock"
  if ! fm_lock_try_acquire "$SWEEP_LOCK"; then
    printf 'sweep: another sweep is running\n'
    return 0
  fi
  trap 'fm_lock_release "$SWEEP_LOCK"' EXIT
  lines=$(open_orders)
  now=$(now_epoch)
  while read -r id state; do
    if [ -z "$id" ] || ! valid_id "$id"; then
      continue
    fi
    if [ "$state" = acked ]; then
      file="$ORDERS/acked/$id.order"
      [ -e "$file" ] || [ -L "$file" ] || continue
      kind=$(order_kind "$file") || { [ ! -e "$file" ] && [ ! -L "$file" ] && continue; exit 1; }
      lease_info=$(ack_lease_info "$file" "$now") || { [ ! -e "$file" ] && [ ! -L "$file" ] && continue; exit 1; }
      read -r lease_state lease_owner lease_elapsed lease_secs <<EOF
$lease_info
EOF
      [ "$kind" = order ] && [ "$lease_state" = stale ] || continue
      req_out=$(_requeue_acked_order_locked "$id" "$now")
      [ -n "$req_out" ] || continue
      read -r req_tag req_owner req_elapsed req_lease <<EOF
$req_out
EOF
      : "$req_tag"
      facts=$(delivery_facts "$id")
      read -r d r last leash esc <<EOF
$facts
EOF
      : "$last" "$leash"
      d_rc=0
      deliver "$id" redelivered requeued "reason=ack-lease-expired prev_owner=$req_owner" >/dev/null || d_rc=$?
      case "$d_rc" in
        0|3)
          printf 'requeued %s prev_owner=%s elapsed=%ss lease=%ss\n' "$id" "$req_owner" "$req_elapsed" "$req_lease"
          acted=1
          ;;
        *) return "$d_rc" ;;
      esac
      if [ "$r" -ge "$REDELIVER_MAX" ] && [ "$esc" = none ]; then
        escalate "$id" "$((now - ${id%-*}))" "$((d + 1))" "$((r + 1))"
      fi
      continue
    fi
    [ "$state" = pending ] || continue
    facts=$(delivery_facts "$id")
    read -r d r last leash esc <<EOF
$facts
EOF
    : "$last"
    [ "$leash" -gt 0 ] || leash=${id%-*}
    [ $((now - leash)) -ge "$REDELIVER_SECS" ] || continue
    if [ "$r" -lt "$REDELIVER_MAX" ]; then
      d_out=''
      d_rc=0
      d_out=$(deliver "$id" redelivered redelivered) || d_rc=$?
      case "$d_rc" in
        0|3)
          printf '%s\n' "$d_out" | head -n 1
          acted=1
          ;;
        *) return "$d_rc" ;;
      esac
    elif [ "$esc" = none ]; then
      escalate "$id" "$((now - ${id%-*}))" "$d" "$r"
      acted=1
    fi
  done <<EOF
$lines
EOF
  [ "$acted" -eq 1 ] || printf 'sweep: nothing due\n'
}

# ---------------------------------------------------------------- main

case "${1:-}" in
  send) shift; cmd_send "$@" ;;
  resend) shift; cmd_resend "$@" ;;
  status) shift; cmd_status "$@" ;;
  verify) shift; cmd_verify "$@" ;;
  pickup) shift; cmd_pickup ;;
  ack) shift; cmd_ack "$@" ;;
  show) shift; cmd_show "$@" ;;
  finish) shift; cmd_finish "$@" ;;
  holds) shift; cmd_holds "$@" ;;
  handoff) shift; cmd_handoff "$@" ;;
  gate) shift; cmd_gate "$@" ;;
  covers) shift; cmd_covers "$@" ;;
  handing-off) shift; cmd_handing_off "$@" ;;
  claim-handle) shift; cmd_claim_handle ;;
  sweep) shift; cmd_sweep ;;
  -h|--help|help) usage ;;
  *) usage >&2; exit 2 ;;
esac
