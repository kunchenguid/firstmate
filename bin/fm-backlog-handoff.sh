#!/usr/bin/env bash
# Hand already-identified, in-scope backlog items off from the main firstmate
# backlog to a secondmate's own home backlog. Use this when a secondmate is
# created (or whenever an existing queued item should become its domain's work)
# so the secondmate owns its queue from day one instead of the item staying
# stranded in the main backlog.
#
# Scope-matching is firstmate's JUDGMENT: you pass the task-id keys you have
# already judged in-scope for the secondmate. This script performs only the
# fleet-level validation that the backlog backend cannot know, then DELEGATES
# the actual item move to `tasks-axi mv`, the single owner of the backlog
# format. Delegating the move is the durability end-state: it removes the awk
# that used to re-implement block extraction and insertion here, so the format
# has exactly one parser and cannot drift out of sync (the body-orphaning class
# of bug fixed in PR #401 was exactly that drift).
#
# What this script still owns (never delegated):
#   - resolving the secondmate home from data/secondmates.md;
#   - proving the destination is a genuine seeded secondmate home
#     (.fm-secondmate-home marker, AGENTS.md + bin/), never a project clone, the
#     active home, or the firstmate repo;
#   - moving only `## Queued` items, refusing `## In flight` and historical
#     `## Done` records, which must stay with their home for pruning or
#     archiving;
#   - the multi-key classification and idempotent per-key reporting. A local
#     handoff reports and skips a key present only in the secondmate's store, and
#     moves nothing if any key is in both stores or neither. A remote handoff
#     delivers a key already in its outbox without staging it again, and stages
#     nothing if any key is in neither the main store nor the outbox;
#   - warning, after a successful move, when a moved key still owes a public
#     relay reply bound to main/<key>, or when this home has an open public loop
#     with nothing owed, because routing work out does not close that loop. The
#     move is not blocked: rebinding or rechain is a relay-side decision the
#     caller makes.
#
# What `tasks-axi mv` owns between markdown files: moving each full item BLOCK
# byte-exact (header, body lines, blank separators, and indented pseudo-headings
# such as `  ## Intent`), preserving destination section placement, and moving a
# whole connected set (a blocker and its dependents) atomically with blocked-by
# links preserved. It refuses a move that would strand a dependency across the
# two files; that error is surfaced verbatim and nothing is moved.
#
# Markdown item bodies must use at least two leading spaces. The helper refuses
# a selected item with a single-space or tab-indented continuation rather than
# risk leaving it orphaned, because tasks-axi treats only two-or-more-space lines
# as body.
# The move needs compatible `tasks-axi` on PATH, including atomic multi-ID `mv`
# support. Bootstrap requires a compatible build fleet-wide, which is enough for
# markdown homes; the `config/backlog-backend=manual` knob only governs
# firstmate's own hand-editing of its own backlog, not this validated helper.
#
# A markdown home uses its `data/backlog.md`. Any other home uses the store its
# tasks-axi configuration selects. Two homes must not share a store: a local
# handoff between them is refused, but a remote one cannot detect it. The
# caller's TASKS_AXI_BACKEND and TASKS_AXI_FILE never choose the secondmate's
# store.
# A home on a non-markdown store also needs a tasks-axi on its machine that
# supports that backend and `mv --to-root`. Moving into such a store uses
# `--to-root`; a tasks-axi without it moves nothing.
# Before staging new items, a remote secondmate is asked whether it can receive
# them (`fm-backlog-receive.sh --check`). If SSH cannot reach it (exit 255), the
# items are staged anyway and wait in the outbox. Delivery passes
# --configured-store, which an older receiver rejects, so the outbox is kept.
# Idempotent: re-running a local handoff skips keys that already moved, and
# re-running an undelivered remote one delivers its outbox.
# Atomic between markdown files: when tasks-axi reports a failed move, nothing
# moved. With a non-markdown store on either side, a failed move can leave some
# tasks in both stores or already moved.
# Every move out of a markdown file names that file and pins
# `--backend markdown`, so a `.tasks.toml` in the caller's working directory
# cannot redirect the move to another backend.
# See AGENTS.md project management and task lifecycle.
# Remote routes use an outbox handoff: one local tasks-axi mv takes the selected
# set out of the dispatchable backlog into data/handoff/<id>.outbox.md,
# then an idempotent confined transfer and fm-backlog-receive.sh deliver it.
# A present outbox remains the remote retry trigger only until backlog receipt
# is confirmed, then it is released independently of the best-effort receiver
# wake. The wake remains separately tracked by one pending-reply correlation and
# is retried by later resumes and handoffs without blocking new backlog work.
# An undelivered wake stays retryable under that same correlation even after the
# watcher escalates its unknown delivery; only confirmed delivery prevents a
# resend. A prepared local wake is bound to the exact sorted
# requested-key batch; an unrelated handoff to that mate refuses until the
# original batch is retried, so it cannot discard wake intent for work that
# already moved. No two-phase journal exists.
# Every newly durable backlog delivery attempts one marked wake to the receiving
# endpoint. A local route moves directly into the destination backlog, and a
# missing or rejected local wake makes that command fail with the move intact so
# rerunning the same handoff retries its prepared wake intent. After a durable
# remote receipt, the outbox is released and the handoff succeeds regardless of
# the best-effort wake outcome; an undelivered remote wake remains separately
# tracked in wake-pending state and is retried under the same correlation by
# later resumes and handoffs. If wake-pending state cannot be recorded, the wake
# is reported as DROPPED and marker removal is attempted while the mate still
# owns reconciliation from its durable backlog. Any unsafe, invalid, delivered,
# or undeletable stale marker is reported and ignored by later resumes and
# handoffs, so wake-state cleanup neither suppresses a new wake nor fails a
# completed remote handoff.
# Usage: fm-backlog-handoff.sh <secondmate-id> <item-key>...
#        fm-backlog-handoff.sh --resume-pending
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
REG="$DATA/secondmates.md"
# shellcheck source=bin/fm-tasks-axi-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-public-followup-lib.sh
. "$SCRIPT_DIR/fm-public-followup-lib.sh"
# shellcheck source=bin/fm-pending-reply-lib.sh
. "$SCRIPT_DIR/fm-pending-reply-lib.sh"

RECEIVER_WAKE_MESSAGE='New routed work is in your backlog. Run bin/fm-session-start.sh now, then act on the routed task.'

ACTIVE_HANDOFF_LOCK=
ACTIVE_REGISTRY_LOCK=
RECEIVER_WAKE_IGNORE_ID=
release_remote_locks() {
  if [ -n "$ACTIVE_HANDOFF_LOCK" ]; then
    fm_lock_release "$ACTIVE_HANDOFF_LOCK"
    ACTIVE_HANDOFF_LOCK=
  fi
  if [ -n "$ACTIVE_REGISTRY_LOCK" ]; then
    fm_lock_release "$ACTIVE_REGISTRY_LOCK"
    ACTIVE_REGISTRY_LOCK=
  fi
}
trap release_remote_locks EXIT
trap 'exit 1' HUP INT TERM

sha256_file() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | awk '{print $1}'; else sha256sum "$1" | awk '{print $1}'; fi
}

RESUME_PENDING=0
if [ "${1:-}" = --resume-pending ]; then
  [ "$#" -eq 1 ] || {
    echo "usage: fm-backlog-handoff.sh --resume-pending" >&2
    exit 1
  }
  RESUME_PENDING=1
  ID=
  shift
else
  [ "$#" -ge 2 ] || {
    echo "usage: fm-backlog-handoff.sh <secondmate-id> <item-key>..." >&2
    exit 1
  }
  ID=$1
  case "$ID" in '' | *[!A-Za-z0-9._-]*)
    echo "error: unsafe secondmate id: $ID" >&2
    exit 1
    ;;
  esac
  shift
fi

secondmate_home() {
  local id=$1 home
  [ -f "$REG" ] || {
    echo "error: no secondmate registry at $REG" >&2
    return 1
  }
  home=$(secondmate_registry_field "$REG" "$id" home || true)
  [ -n "$home" ] || {
    echo "error: secondmate $id has no home in $REG" >&2
    return 1
  }
  printf '%s\n' "$home"
}

path_is_ancestor_of() {
  local ancestor=$1 path=$2
  [ -n "$ancestor" ] || return 1
  [ -n "$path" ] || return 1
  [ "$ancestor" != "$path" ] || return 1
  case "$path" in
  "$ancestor"/*) return 0 ;;
  esac
  return 1
}

resolved_existing_dir() {
  local path=$1
  [ -d "$path" ] || {
    echo "error: firstmate home does not exist or is not a directory: $path" >&2
    return 1
  }
  cd "$path" && pwd -P
}

validate_operational_dirs() {
  local abs_home=$1 abs_active_home=$2 abs_root=$3 name dir abs_dir
  for name in data state config projects; do
    dir="$abs_home/$name"
    if [ -L "$dir" ] && [ ! -e "$dir" ]; then
      echo "error: secondmate $name directory must resolve inside the secondmate home: $dir" >&2
      return 1
    fi
    if [ -d "$dir" ]; then
      abs_dir=$(cd "$dir" && pwd -P)
    elif [ -e "$dir" ]; then
      echo "error: secondmate $name path is not a directory: $dir" >&2
      return 1
    else
      abs_dir="$abs_home/$name"
    fi
    if ! path_is_ancestor_of "$abs_home" "$abs_dir"; then
      echo "error: secondmate $name directory must resolve inside the secondmate home: $dir" >&2
      return 1
    fi
    if [ "$abs_dir" = "$abs_active_home" ] || path_is_ancestor_of "$abs_active_home" "$abs_dir"; then
      echo "error: secondmate $name directory cannot be inside the active firstmate home: $dir" >&2
      return 1
    fi
    if [ "$abs_dir" = "$abs_root" ] || path_is_ancestor_of "$abs_root" "$abs_dir"; then
      echo "error: secondmate $name directory cannot be inside the firstmate repo: $dir" >&2
      return 1
    fi
  done
}

validate_secondmate_home() {
  local id=$1 home=$2 abs_home abs_active_home abs_root marker_id
  abs_home=$(resolved_existing_dir "$home") || return 1
  abs_active_home=$(resolved_existing_dir "$FM_HOME")
  abs_root=$(resolved_existing_dir "$FM_ROOT")
  if [ "$abs_home" = "/" ]; then
    echo "error: secondmate home cannot be the filesystem root: $home" >&2
    return 1
  fi
  if [ "$abs_home" = "$abs_active_home" ]; then
    echo "error: secondmate home cannot be the active firstmate home: $home" >&2
    return 1
  fi
  if [ "$abs_home" = "$abs_root" ]; then
    echo "error: secondmate home cannot be the firstmate repo: $home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_active_home" "$abs_home"; then
    echo "error: secondmate home cannot be inside the active firstmate home: $home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_root" "$abs_home"; then
    echo "error: secondmate home cannot be inside the firstmate repo: $home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_home" "$abs_active_home"; then
    echo "error: secondmate home cannot be an ancestor of the active firstmate home: $home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_home" "$abs_root"; then
    echo "error: secondmate home cannot be an ancestor of the firstmate repo: $home" >&2
    return 1
  fi
  validate_operational_dirs "$abs_home" "$abs_active_home" "$abs_root" || return 1
  if [ ! -f "$abs_home/.fm-secondmate-home" ]; then
    echo "error: firstmate home $home is not a seeded secondmate home" >&2
    return 1
  fi
  marker_id=$(cat "$abs_home/.fm-secondmate-home" 2>/dev/null || true)
  if [ "$marker_id" != "$id" ]; then
    echo "error: firstmate home $home is marked for secondmate ${marker_id:-unknown}, expected $id" >&2
    return 1
  fi
  if [ ! -f "$abs_home/AGENTS.md" ]; then
    echo "error: $home is not a firstmate home (missing AGENTS.md)" >&2
    return 1
  fi
  if [ ! -d "$abs_home/bin" ]; then
    echo "error: $home is not a firstmate home (missing bin/)" >&2
    return 1
  fi
  printf '%s\n' "$abs_home"
}

validate_backlog_file() {
  local label=$1 path=$2
  if [ -L "$path" ]; then
    echo "error: $label must not be a symlink: $path" >&2
    return 1
  fi
  if [ -e "$path" ] && [ ! -f "$path" ]; then
    echo "error: $label is not a regular file: $path" >&2
    return 1
  fi
}

backlog_key_noncanonical_body_lines() {
  [ -n "$MAIN_BACKLOG" ] || return 0
  local file=$1 key=$2
  awk -v key="$key" '
    /^- \[[ x]\] / {
      rest = $0
      sub(/^- \[[ x]\] +/, "", rest)
      id = rest
      sub(/[ \t].*/, "", id)
      if (capturing) exit
      if (id == key) { capturing = 1 }
      next
    }
    capturing && /^##[[:space:]]+/ { exit }
    capturing && /^[[:space:]]/ && !/^  / && /[^[:space:]]/ { print }
  ' "$file"
}

seed_backlog_scaffold() { # <path>
  mkdir -p "$(dirname "$1")"
  [ -f "$1" ] || printf '## In flight\n\n## Queued\n\n## Done\n' >"$1"
}

# A public commitment made through the relay binds its work by home AND id, so an
# item that leaves this home takes that binding out of sync: reconciliation would
# still look for main/<key> while the work now lives in the secondmate's home.
# The move itself stays safe and is never blocked - rebinding is a relay-side
# decision the caller owns - but this is the one moment the staleness is
# detectable, so report it loudly instead of letting the promise go quiet.
# A home that never opted into the relay pays one presence check per key here.
warn_stale_public_commitments() { # <secondmate-id> <moved-key>...
  local id=$1 key out rc
  shift
  for key in "$@"; do
    rc=0
    out=$("$SCRIPT_DIR/fm-public-followup.sh" guard-work main "$key" 2>/dev/null) || rc=$?
    [ "$rc" -ne 0 ] || continue
    [ -z "$out" ] || printf '%s\n' "$out" >&2
    printf 'warning: %s still owes a public reply bound to main/%s; rebind it to secondmate:%s (bin/fm-tasks-axi.sh public-followup bind-work, then bin/fm-public-followup.sh register <obligation-id> --relation <relation-id> --work-home secondmate:%s --work-id %s --generation <n>) or the promised reply will be reconciled against work this home no longer owns.\n' \
      "$key" "$key" "$id" "$id" "$key" >&2
  done
  if fm_pf_relay_active "$FM_HOME" && fm_pf_has_delivered_open_loops "$STATE"; then
    printf 'warning: this home has an open public loop with nothing owed; routing work to secondmate:%s does not close it. Hand it on with bin/fm-public-followup.sh rechain or close it with retire --reason.\n' \
      "$id" >&2
  fi
  # Reporting never changes the handoff's own success: the move already landed.
  return 0
}

# Wake a live receiver after its backlog has become durable. The marked message
# uses the normal endpoint route and verified submit for both placements. A
# failed local wake fails that local handoff, while a failed remote wake is
# handled as the best-effort state described in the script contract above. A
# seeded but not-yet-spawned home is a valid handoff destination, but its missing
# endpoint is reported rather than pretending the task was started.
receiver_wake_batch_id() { # <item-key>...
  local digest
  if command -v shasum >/dev/null 2>&1; then
    digest=$(printf '%s\n' "$@" | LC_ALL=C sort | shasum -a 256 2>/dev/null | awk '{print $1}')
  else
    digest=$(printf '%s\n' "$@" | LC_ALL=C sort | sha256sum 2>/dev/null | awk '{print $1}')
  fi
  printf '%s' "$digest" | grep -Eq '^[a-f0-9]{64}$' || return 1
  printf '%s' "${digest:0:16}"
}

receiver_wake_state_write() { # <secondmate-id> <state>
  local id=$1 value=$2 marker="$STATE/.backlog-handoff-$1.wake-pending" tmp
  case "$id" in '' | *[!A-Za-z0-9._-]*) return 1 ;; esac
  case "$value" in
  pending | confirmed) ;;
  prepared:*) printf '%s' "$value" | grep -Eq '^prepared:[a-f0-9]{16}:[a-f0-9]{16}$' || return 1 ;;
  pending:*) printf '%s' "$value" | grep -Eq '^pending:[a-f0-9]{16}$' || return 1 ;;
  confirmed:*) printf '%s' "$value" | grep -Eq '^confirmed:[a-f0-9]{16}$' || return 1 ;;
  *) return 1 ;;
  esac
  tmp=$(
    umask 077
    mktemp "$STATE/.backlog-handoff-wake.XXXXXX"
  ) || return 1
  if ! printf '%s\n' "$value" >"$tmp" || ! chmod 600 "$tmp" || ! mv -f -- "$tmp" "$marker"; then
    rm -f -- "$tmp"
    return 1
  fi
}

receiver_wake_mark() { # <secondmate-id> <prepared|pending> [batch-id]
  local id=$1 wake_phase=$2 batch=${3:-} marker="$STATE/.backlog-handoff-$1.wake-pending" value corr rec
  local wake_state
  case "$wake_phase" in prepared | pending) ;; *) return 1 ;; esac
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
    value=$(cat "$marker" 2>/dev/null || true)
    case "$value" in
    prepared:*)
      corr=${value#*:}
      corr=${corr%%:*}
      rec=$(fm_pending_reply_path "$STATE" "$corr")
      [ -f "$rec" ] && [ ! -L "$rec" ] &&
        [ "$(fm_pending_reply_get "$rec" task_id)" = "$id" ]
      return $?
      ;;
    pending:*)
      receiver_wake_pending_valid "$id"
      return $?
      ;;
    pending) ;;
    *) return 1 ;;
    esac
  fi
  corr=$(fm_pending_reply_create "$FM_HOME" "$STATE" "$id" "$RECEIVER_WAKE_MESSAGE") || return 1
  wake_state="$wake_phase:$corr"
  if [ "$wake_phase" = prepared ]; then
    printf '%s' "$batch" | grep -Eq '^[a-f0-9]{16}$' || return 1
    wake_state="$wake_state:$batch"
  fi
  if ! receiver_wake_state_write "$id" "$wake_state"; then
    fm_pending_reply_discard_undelivered "$STATE" "$corr" || true
    return 1
  fi
}

receiver_wake_mark_pending() { # <secondmate-id>
  receiver_wake_mark "$1" pending
}

receiver_wake_mark_prepared() { # <secondmate-id> <batch-id>
  receiver_wake_mark "$1" prepared "$2"
}

receiver_wake_discard_prepared() { # <secondmate-id>
  local id=$1 marker="$STATE/.backlog-handoff-$1.wake-pending" value corr
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  value=$(cat "$marker" 2>/dev/null || true)
  case "$value" in
  prepared:*)
    corr=${value#prepared:}
    corr=${corr%%:*}
    ;;
  *) return 1 ;;
  esac
  fm_pending_reply_discard_undelivered "$STATE" "$corr" || return 1
  rm -f -- "$marker"
}

receiver_wake_promote_prepared() { # <secondmate-id> <batch-id>
  local id=$1 batch=$2 marker="$STATE/.backlog-handoff-$1.wake-pending" value corr
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  value=$(cat "$marker" 2>/dev/null || true)
  case "$value" in
  prepared:*:"$batch")
    corr=${value#prepared:}
    corr=${corr%%:*}
    ;;
  pending:*) return 0 ;;
  *) return 1 ;;
  esac
  receiver_wake_state_write "$id" "pending:$corr"
}

receiver_wake_discard_pending() { # <secondmate-id>
  local id=$1 marker="$STATE/.backlog-handoff-$1.wake-pending" value corr
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  value=$(cat "$marker" 2>/dev/null || true)
  case "$value" in
  pending:*)
    corr=${value#pending:}
    fm_pending_reply_discard_undelivered "$STATE" "$corr" || return 1
    ;;
  pending) ;;
  *) return 1 ;;
  esac
  rm -f -- "$marker"
}

receiver_wake_pending_valid() { # <secondmate-id>
  local id=$1 marker="$STATE/.backlog-handoff-$1.wake-pending" value corr rec delivered
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  value=$(cat "$marker" 2>/dev/null || true)
  case "$value" in pending:*) corr=${value#pending:} ;; *) return 1 ;; esac
  printf '%s' "$corr" | grep -Eq '^[a-f0-9]{16}$' || return 1
  rec=$(fm_pending_reply_path "$STATE" "$corr")
  [ -f "$rec" ] && [ ! -L "$rec" ] &&
    [ "$(fm_pending_reply_get "$rec" task_id)" = "$id" ] || return 1
  delivered=$(fm_pending_reply_get "$rec" delivered_epoch)
  [ -z "$delivered" ] || return 1
  fm_pending_reply_corr_reusable "$STATE" "$corr" "$id"
}

receiver_wake_pending_delivered_valid() { # <secondmate-id>
  local id=$1 marker="$STATE/.backlog-handoff-$1.wake-pending" value corr rec
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  value=$(cat "$marker" 2>/dev/null || true)
  case "$value" in pending:*) corr=${value#pending:} ;; *) return 1 ;; esac
  printf '%s' "$corr" | grep -Eq '^[a-f0-9]{16}$' || return 1
  rec=$(fm_pending_reply_path "$STATE" "$corr")
  [ -f "$rec" ] && [ ! -L "$rec" ] &&
    [ "$(fm_pending_reply_get "$rec" task_id)" = "$id" ] &&
    [ -n "$(fm_pending_reply_get "$rec" delivered_epoch)" ]
}

receiver_wake_confirmed_valid() { # <secondmate-id>
  local id=$1 marker="$STATE/.backlog-handoff-$1.wake-pending" value corr rec
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  value=$(cat "$marker" 2>/dev/null || true)
  [ "$value" != confirmed ] || return 0
  case "$value" in confirmed:*) corr=${value#confirmed:} ;; *) return 1 ;; esac
  printf '%s' "$corr" | grep -Eq '^[a-f0-9]{16}$' || return 1
  rec=$(fm_pending_reply_path "$STATE" "$corr")
  [ -f "$rec" ] && [ ! -L "$rec" ] &&
    [ "$(fm_pending_reply_get "$rec" task_id)" = "$id" ] &&
    [ -n "$(fm_pending_reply_get "$rec" delivered_epoch)" ]
}

receiver_wake_drop_marker() { # <secondmate-id> <reason>
  local id=$1 reason=$2 marker="$STATE/.backlog-handoff-$1.wake-pending"
  printf 'receiver wake state: DROPPED marker=%s\n' "$marker"
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    if rm -f -- "$marker"; then
      printf 'warning: best-effort receiver wake for secondmate %s was dropped; removed stale wake marker %s because %s\n' "$id" "$marker" "$reason" >&2
    else
      printf 'warning: best-effort receiver wake for secondmate %s was dropped; stale wake marker remains at %s because %s\n' "$id" "$marker" "$reason" >&2
    fi
  else
    printf 'warning: best-effort receiver wake for secondmate %s was dropped; no wake marker remains at %s because %s\n' "$id" "$marker" "$reason" >&2
  fi
  return 0
}

receiver_wake_clear_confirmed() { # <secondmate-id>
  local id=$1 marker="$STATE/.backlog-handoff-$1.wake-pending"
  RECEIVER_WAKE_IGNORE_ID=
  [ -e "$marker" ] || [ -L "$marker" ] || return 0
  if receiver_wake_pending_valid "$id"; then
    return 0
  fi
  if receiver_wake_pending_delivered_valid "$id" || receiver_wake_confirmed_valid "$id"; then
    if ! rm -f -- "$marker"; then
      RECEIVER_WAKE_IGNORE_ID=$id
      printf 'warning: confirmed receiver wake left a stale marker at %s; later handoffs will ignore it\n' "$marker" >&2
    fi
    return 0
  fi
  receiver_wake_drop_marker "$id" 'wake-pending state is unsafe or invalid'
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    RECEIVER_WAKE_IGNORE_ID=$id
  fi
}

wake_secondmate_receiver() { # <secondmate-id> <correlation-id>
  local id=$1 corr=$2 meta="$STATE/$1.meta" out rc=0
  if [ ! -f "$meta" ] || [ -L "$meta" ]; then
    printf 'error: handed off work to secondmate %s, but no live receiver endpoint is recorded; the destination backlog is durable and the receiver was not woken\n' "$id" >&2
    return 1
  fi
  [ "$(grep '^kind=' "$meta" | cut -d= -f2-)" = secondmate ] || {
    printf 'error: secondmate %s has non-secondmate endpoint metadata; backlog is durable but the receiver was not woken\n' "$id" >&2
    return 1
  }
  out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_ROOT_OVERRIDE="$FM_ROOT" \
    FM_PENDING_REPLY_EXISTING_CORR="$corr" \
    "$SCRIPT_DIR/fm-send.sh" "$id" "$RECEIVER_WAKE_MESSAGE" 2>&1) || rc=$?
  if [ "$rc" -ne 0 ]; then
    [ -z "$out" ] || printf '%s\n' "$out" >&2
    printf 'error: backlog delivery to secondmate %s succeeded, but its receiver wake failed; retry a tracked remote wake with --resume-pending or a later new handoff, and retry a local wake by rerunning its handoff\n' "$id" >&2
    return 1
  fi
  [ -z "$out" ] || printf '%s\n' "$out"
}

wake_pending_secondmate_receiver() { # <secondmate-id> [retain-confirmed]
  local id=$1 retain=${2:-0} marker="$STATE/.backlog-handoff-$1.wake-pending" value corr rec delivered
  [ -e "$marker" ] || [ -L "$marker" ] || return 0
  if [ ! -f "$marker" ] || [ -L "$marker" ]; then
    printf 'error: receiver wake state for secondmate %s is unsafe or invalid\n' "$id" >&2
    return 1
  fi
  value=$(cat "$marker" 2>/dev/null || true)
  case "$value" in
  confirmed | confirmed:*) return 0 ;;
  prepared | prepared:*)
    printf 'error: receiver wake for secondmate %s was prepared before its backlog became durable\n' "$id" >&2
    return 1
    ;;
  pending)
    receiver_wake_mark_pending "$id" || return 1
    value=$(cat "$marker" 2>/dev/null || true)
    ;;
  esac
  case "$value" in pending:*) corr=${value#pending:} ;; *)
    printf 'error: receiver wake state for secondmate %s is unsafe or invalid\n' "$id" >&2
    return 1
    ;;
  esac
  rec=$(fm_pending_reply_path "$STATE" "$corr")
  [ -f "$rec" ] && [ ! -L "$rec" ] &&
    [ "$(fm_pending_reply_get "$rec" task_id)" = "$id" ] || return 1
  fm_pending_reply_reconcile_delivery "$STATE" "$corr" >/dev/null 2>&1 || true
  delivered=$(fm_pending_reply_get "$rec" delivered_epoch)
  if [ -z "$delivered" ]; then
    fm_pending_reply_corr_reusable "$STATE" "$corr" "$id" || {
      printf 'error: receiver wake delivery for secondmate %s is unresolved; refusing to resend correlation %s\n' "$id" "$corr" >&2
      return 1
    }
    wake_secondmate_receiver "$id" "$corr" || return 1
  fi
  if [ "$retain" = 1 ]; then
    receiver_wake_state_write "$id" "confirmed:$corr" || {
      printf 'error: receiver wake for secondmate %s was confirmed, but confirmed state could not be recorded\n' "$id" >&2
      return 1
    }
  else
    rm -f -- "$marker" || {
      printf 'error: receiver wake for secondmate %s was confirmed, but pending state could not be cleared\n' "$id" >&2
      return 1
    }
  fi
}

outbox_item_count() { # <path>
  awk '/^- \[[ x]\] / { count++ } END { print count + 0 }' "$1"
}

remote_deliver_outbox() { # <secondmate-id> <outbox-path>
  local id=$1 outbox=$2 remote_rel receive_out snapshot bytes hash generation counter counter_tmp current marker wake_rc=0 wake_state=pending
  [ -f "$outbox" ] && [ ! -L "$outbox" ] || {
    echo "error: pending outbox is unavailable or unsafe: $outbox" >&2
    return 1
  }
  snapshot=$(
    umask 077
    mktemp "${TMPDIR:-/tmp}/fm-handoff-payload.XXXXXX"
  ) || return 1
  if ! cp -p -- "$outbox" "$snapshot"; then
    rm -f -- "$snapshot"
    return 1
  fi
  bytes=$(LC_ALL=C wc -c <"$snapshot" | tr -d ' ')
  hash=$(sha256_file "$snapshot") || {
    rm -f -- "$snapshot"
    return 1
  }
  counter="$STATE/.remote-handoff-$id.generation"
  current=0
  if [ -e "$counter" ] || [ -L "$counter" ]; then
    [ -f "$counter" ] && [ ! -L "$counter" ] || {
      rm -f -- "$snapshot"
      return 1
    }
    IFS= read -r current <"$counter" || {
      rm -f -- "$snapshot"
      return 1
    }
    case "$current" in '' | *[!0-9]*)
      rm -f -- "$snapshot"
      return 1
      ;;
    esac
    [ "${#current}" -le 17 ] || {
      rm -f -- "$snapshot"
      return 1
    }
  fi
  generation=$((current + 1))
  counter_tmp=$(
    umask 077
    mktemp "$STATE/.remote-handoff-generation.XXXXXX"
  ) ||
    {
      rm -f -- "$snapshot"
      return 1
    }
  printf '%s\n' "$generation" >"$counter_tmp" ||
    {
      rm -f -- "$snapshot" "$counter_tmp"
      return 1
    }
  chmod 600 "$counter_tmp" ||
    {
      rm -f -- "$snapshot" "$counter_tmp"
      return 1
    }
  mv -f -- "$counter_tmp" "$counter" ||
    {
      rm -f -- "$snapshot" "$counter_tmp"
      return 1
    }
  remote_rel="state/handoff/$id.outbox.md"
  if ! "$SCRIPT_DIR/fm-on.sh" --stdin "$id" fm-remote-file.sh put "$remote_rel" 1048576 \
    "$bytes" "$hash" "$generation" <"$snapshot"; then
    rm -f -- "$snapshot"
    echo "error: handoff transfer to $id was unavailable or completion is unknown; outbox preserved at $outbox" >&2
    return 1
  fi
  rm -f -- "$snapshot"
  if ! receive_out=$("$SCRIPT_DIR/fm-on.sh" "$id" fm-backlog-receive.sh \
    "$remote_rel" "$bytes" "$hash" "$generation" --configured-store </dev/null 2>&1); then
    [ -z "$receive_out" ] || printf '%s\n' "$receive_out" >&2
    echo "error: handoff receipt by $id was unavailable or completion is unknown; outbox preserved at $outbox" >&2
    echo "Fix any cause shown above, then retry with bin/fm-backlog-handoff.sh --resume-pending. If the store at $id rejected the tasks, you can take them back instead: tasks-axi mv <ids> --file $outbox --backend markdown --to $DATA/backlog.md (if this home's store is not markdown, use --to-root $(fm_backlog_root "$DATA") in place of --to). Delete the outbox once it is empty." >&2
    return 1
  fi
  marker="$STATE/.backlog-handoff-$id.wake-pending"
  if [ "$RECEIVER_WAKE_IGNORE_ID" = "$id" ]; then
    wake_state=dropped
    wake_rc=1
  elif ! receiver_wake_pending_valid "$id" && ! receiver_wake_confirmed_valid "$id"; then
    receiver_wake_mark_pending "$id" || {
      wake_state=dropped
      wake_rc=1
    }
  fi
  if [ "$wake_rc" -eq 0 ]; then
    wake_pending_secondmate_receiver "$id" 1 || wake_rc=$?
  fi
  rm -f -- "$outbox" || {
    echo "error: remote backlog is durable at $id, but local outbox cleanup failed: $outbox" >&2
    return 1
  }
  if [ "$wake_rc" -eq 0 ]; then
    if ! rm -f -- "$marker"; then
      RECEIVER_WAKE_IGNORE_ID=$id
      echo "warning: remote outbox and receiver wake completed, but a stale confirmed wake marker remains at $marker; later handoffs will ignore it" >&2
    fi
  elif [ "$wake_state" = dropped ]; then
    receiver_wake_drop_marker "$id" 'wake-pending state could not be recorded'
    echo "warning: remote backlog is durable at $id and its outbox was released after the best-effort receiver wake was dropped" >&2
  else
    echo "warning: remote backlog is durable at $id and its outbox was released; the best-effort receiver wake remains pending for a later resume or handoff" >&2
  fi
  printf '%s\n' "$receive_out"
}

# Pin the backend for a markdown source so a .tasks.toml in the caller's
# directory cannot redirect the move. For any other source, run from its home so
# tasks-axi reads that home's configuration, and drop any file override.
move_from_main() { # <tasks-axi mv arguments...>
  if [ -n "$MAIN_BACKLOG" ]; then
    tasks-axi mv --file "$MAIN_BACKLOG" "$@" --backend markdown
  else
    (unset TASKS_AXI_FILE; cd "$MAIN_ROOT" && tasks-axi mv "$@")
  fi
}

remove_interrupted_source_duplicates() { # <outbox> <keys...>
  local outbox=$1 key progress remaining pass=0 section
  shift
  while :; do
    remaining=0
    progress=0
    for key in "$@"; do
      fm_backlog_key_section "$outbox" "$key" >/dev/null 2>&1 || continue
      section=$(fm_backlog_home_section "$DATA" "$key") || return 1
      if [ -n "$section" ]; then
        if [ -z "$MAIN_BACKLOG" ] || [ "$section" != '## Queued' ]; then
          echo "error: $key is in both $MAIN_LABEL ($section) and $outbox, and this run did not send it. The next session start still sends the outbox copy. Compare the two copies now and keep the one with the current work; remove the other before any further handoff." >&2
          return 1
        fi
        remaining=$((remaining + 1))
        if tasks-axi rm "$key" --file "$MAIN_BACKLOG" --backend markdown >/dev/null 2>&1; then
          progress=$((progress + 1))
        fi
      fi
    done
    [ "$remaining" -gt 0 ] || return 0
    [ "$progress" -gt 0 ] || {
      echo "error: could not complete interrupted source removal; outbox remains authoritative at $outbox" >&2
      return 1
    }
    pass=$((pass + 1))
    [ "$pass" -le "$#" ] || return 1
  done
}

remote_handoff() { # <secondmate-id> <keys...>
  local id=$1 outbox section main_section out_section key mv_out check_out created=0
  local -a requested to_move already missing in_flight done_items not_queued
  shift
  requested=("$@")
  outbox=$(fm_backlog_data_absolute "$DATA") || return 1
  outbox="$outbox/handoff/$id.outbox.md"
  validate_backlog_file "remote handoff outbox" "$outbox" || return 1
  if [ ! -e "$outbox" ] && [ ! -L "$outbox" ]; then
    receiver_wake_clear_confirmed "$id" || {
      echo "error: stale receiver wake state for secondmate $id could not be cleared" >&2
      return 1
    }
  fi
  fm_tasks_axi_compatible || {
    echo "error: a compatible tasks-axi with atomic multi-ID mv support is required to stage remote handoffs; run bin/fm-bootstrap.sh for the required version" >&2
    return 1
  }
  to_move=()
  already=()
  missing=()
  in_flight=()
  done_items=()
  not_queued=()
  fm_backlog_markdown_store_check "$DATA" || return 1
  for key in "${requested[@]}"; do
    out_section=$(fm_backlog_key_section "$outbox" "$key" 2>/dev/null || true)
    main_section=$(fm_backlog_home_section "$DATA" "$key") || return 1
    if [ -n "$out_section" ]; then
      [ "$out_section" = '## Queued' ] || not_queued+=("$key")
      already+=("$key")
      continue
    fi
    case "$main_section" in
    '## Queued') to_move+=("$key") ;;
    '## In flight') in_flight+=("$key") ;;
    '## Done') done_items+=("$key") ;;
    '') missing+=("$key") ;;
    *) not_queued+=("$key") ;;
    esac
  done
  if [ "${#in_flight[@]}" -gt 0 ] || [ "${#done_items[@]}" -gt 0 ] ||
    [ "${#not_queued[@]}" -gt 0 ] || [ "${#missing[@]}" -gt 0 ]; then
    [ "${#in_flight[@]}" -eq 0 ] || echo "error: refusing to hand off in-flight backlog items: ${in_flight[*]}" >&2
    [ "${#done_items[@]}" -eq 0 ] || echo "error: refusing to hand off Done backlog items: ${done_items[*]}" >&2
    [ "${#not_queued[@]}" -eq 0 ] || echo "error: refusing to hand off non-Queued outbox or backlog items: ${not_queued[*]}" >&2
    [ "${#missing[@]}" -eq 0 ] || echo "error: no backlog or pending outbox item matched: ${missing[*]}" >&2
    echo "       nothing new was staged." >&2
    return 1
  fi
  for key in "${to_move[@]+"${to_move[@]}"}"; do
    while IFS= read -r line; do
      printf 'error: refusing to hand off %s: non-2-space continuation line: %s\n' "$key" "$line" >&2
      return 1
    done < <(backlog_key_noncanonical_body_lines "$MAIN_BACKLOG" "$key")
  done
  # Do not append a fresh handoff to an older recovery batch. In particular, a
  # confirmed wake can survive when outbox cleanup fails; if new work were
  # staged into that outbox, the old confirmation would suppress the wake for
  # the new work. Finish receipt, wake reconciliation, and cleanup for the old
  # batch first. A failure leaves the fresh items dispatchable in main.
  if [ "${#to_move[@]}" -gt 0 ] && [ -f "$outbox" ] &&
    [ "$(outbox_item_count "$outbox")" -gt 0 ]; then
    remote_deliver_outbox "$id" "$outbox" || {
      echo "error: previous remote handoff for secondmate $id could not be completed; nothing new was staged" >&2
      return 1
    }
  fi
  if [ "${#to_move[@]}" -gt 0 ]; then
    check_out=$("$SCRIPT_DIR/fm-on.sh" "$id" fm-backlog-receive.sh --check 2>&1) || [ "$?" -eq 255 ] || {
      echo "error: secondmate $id did not confirm that it can receive this handoff. Nothing new was staged; these items are still in $MAIN_LABEL: ${to_move[*]}. Fix the cause below, or update the Firstmate checkout on its machine if it printed usage, then rerun this handoff. The check reported: $check_out" >&2
      return 1
    }
    [ -f "$outbox" ] || created=1
    seed_backlog_scaffold "$outbox" || return 1
    if ! mv_out=$(move_from_main "${to_move[@]}" --to "$outbox" 2>&1); then
      [ -z "$mv_out" ] || printf '%s\n' "$mv_out" >&2
      if [ "$created" = 1 ] && [ "$(outbox_item_count "$outbox")" = 0 ]; then
        rm -f -- "$outbox"
      fi
      echo "error: staging failed for the reason above; these items were not sent to $id: ${to_move[*]}. For a markdown source, all items remain in $MAIN_LABEL. Otherwise some may be in $outbox, or in both: compare any duplicates and remove the $MAIN_LABEL copy only if the outbox copy is complete. Moving out of a non-markdown store needs a tasks-axi that supports it. Fix the cause, then rerun this handoff." >&2
      return 1
    fi
  fi
  remove_interrupted_source_duplicates "$outbox" "${requested[@]}" || return 1
  remote_deliver_outbox "$id" "$outbox" || return 1
  echo "handed off ${#requested[@]} item(s) to remote secondmate $id: ${requested[*]}"
  [ "${#already[@]}" -eq 0 ] || echo "  already staged (recovered): ${already[*]}"
  warn_stale_public_commitments "$id" "${requested[@]}"
}

with_remote_route_locks() { # <secondmate-id> <function> <args...>
  local id=$1 operation=$2 rc
  shift 2
  case "$id" in '' | *[!A-Za-z0-9._-]*)
    echo "error: unsafe remote handoff id: $id" >&2
    return 1
    ;;
  esac
  ACTIVE_REGISTRY_LOCK=$(secondmate_registry_lock_path "$STATE")
  fm_lock_acquire_wait "$ACTIVE_REGISTRY_LOCK"
  if [ "$(secondmate_registry_field "$REG" "$id" remote 2>/dev/null || true)" != 1 ]; then
    echo "error: pending outbox has no matching remote secondmate route: $id" >&2
    release_remote_locks
    return 1
  fi
  ACTIVE_HANDOFF_LOCK="$STATE/.backlog-handoff-$id.lock"
  fm_lock_acquire_wait "$ACTIVE_HANDOFF_LOCK"
  if "$operation" "$@"; then rc=0; else rc=$?; fi
  release_remote_locks
  return "$rc"
}

resume_remote_outbox() { # <secondmate-id> <outbox-path>
  local id=$1 outbox=$2
  [ -e "$outbox" ] || [ -L "$outbox" ] || return 0
  if [ ! -f "$outbox" ] || [ -L "$outbox" ]; then
    echo "error: unsafe pending handoff outbox: $outbox" >&2
    return 1
  fi
  remote_deliver_outbox "$id" "$outbox"
}

resume_pending_outboxes() {
  local outbox id failed=0
  [ -d "$DATA/handoff" ] || return 0
  for outbox in "$DATA/handoff"/*.outbox.md; do
    [ -e "$outbox" ] || [ -L "$outbox" ] || continue
    id=$(basename "$outbox" .outbox.md)
    case "$id" in '' | *[!A-Za-z0-9._-]*)
      echo "error: unsafe pending handoff id: $id" >&2
      failed=1
      continue
      ;;
    esac
    with_remote_route_locks "$id" resume_remote_outbox "$id" "$outbox" || failed=1
  done
  return "$failed"
}

resume_remote_wake() { # <secondmate-id>
  local id=$1
  [ -e "$DATA/handoff/$id.outbox.md" ] || [ -L "$DATA/handoff/$id.outbox.md" ] || {
    receiver_wake_clear_confirmed "$id"
    receiver_wake_pending_valid "$id" || return 0
    wake_pending_secondmate_receiver "$id"
  }
}

resume_pending_wakes() {
  local marker name id failed=0
  [ -d "$STATE" ] || return 0
  for marker in "$STATE"/.backlog-handoff-*.wake-pending; do
    [ -e "$marker" ] || [ -L "$marker" ] || continue
    name=$(basename "$marker")
    id=${name#.backlog-handoff-}
    id=${id%.wake-pending}
    case "$id" in '' | *[!A-Za-z0-9._-]*)
      echo "error: unsafe pending wake id: $id" >&2
      failed=1
      continue
      ;;
    esac
    [ "$(secondmate_registry_field "$REG" "$id" remote 2>/dev/null || true)" = 1 ] || continue
    with_remote_route_locks "$id" resume_remote_wake "$id" || failed=1
  done
  return "$failed"
}

if [ "$RESUME_PENDING" -eq 1 ]; then
  FAILED=0
  resume_pending_wakes || FAILED=1
  resume_pending_outboxes || FAILED=1
  exit "$FAILED"
fi

fm_backlog_tasks_axi_addressing "$DATA" || { echo "$FM_BACKLOG_TRANSITION_ERROR" >&2; exit 1; }
MAIN_ROOT=$FM_BACKLOG_AXI_ROOT
MAIN_BACKLOG=$FM_BACKLOG_AXI_FILE
MAIN_LABEL=${MAIN_BACKLOG:-$MAIN_ROOT}
if [ -n "$MAIN_BACKLOG" ]; then
  validate_backlog_file "main backlog" "$MAIN_BACKLOG" || exit 1
fi

ACTIVE_REGISTRY_LOCK=$(secondmate_registry_lock_path "$STATE")
fm_lock_acquire_wait "$ACTIVE_REGISTRY_LOCK"
REMOTE=$(secondmate_registry_field "$REG" "$ID" remote 2>/dev/null || true)
if [ "$REMOTE" = 1 ]; then
  ACTIVE_HANDOFF_LOCK="$STATE/.backlog-handoff-$ID.lock"
  fm_lock_acquire_wait "$ACTIVE_HANDOFF_LOCK"
  if remote_handoff "$ID" "$@"; then rc=0; else rc=$?; fi
  release_remote_locks
  exit "$rc"
fi
ACTIVE_HANDOFF_LOCK="$STATE/.backlog-handoff-$ID.lock"
fm_lock_acquire_wait "$ACTIVE_HANDOFF_LOCK"
fm_lock_release "$ACTIVE_REGISTRY_LOCK"
ACTIVE_REGISTRY_LOCK=

RAW_HOME=$(secondmate_home "$ID") || exit 1
[ -n "$RAW_HOME" ] || {
  echo "error: secondmate $ID has no home in $REG" >&2
  exit 1
}
SUB_HOME=$(validate_secondmate_home "$ID" "$RAW_HOME") || exit 1
mkdir -p "$SUB_HOME/data"
SUB_BACKLOG=$(unset TASKS_AXI_BACKEND TASKS_AXI_FILE
  fm_backlog_tasks_axi_addressing "$SUB_HOME/data" || { echo "$FM_BACKLOG_TRANSITION_ERROR" >&2; exit 1; }
  printf '%s' "$FM_BACKLOG_AXI_FILE") || exit 1
if [ -n "$SUB_BACKLOG" ]; then
  SUB_LABEL=$SUB_BACKLOG
  TARGET=(--to "$SUB_BACKLOG")
  validate_backlog_file "secondmate backlog" "$SUB_BACKLOG" || exit 1
else
  SUB_LABEL=$SUB_HOME
  TARGET=(--to-root "$SUB_HOME")
fi

# Classify every key before moving anything: move-from-main, already-in-sub, or
# missing. Abort without moving anything if any key is in neither store or both.
TO_MOVE=()
ALREADY=()
MISSING=()
IN_FLIGHT=()
DONE=()
NOT_QUEUED=()
(unset TASKS_AXI_BACKEND TASKS_AXI_FILE; fm_backlog_markdown_store_check "$SUB_HOME/data") || exit 1
fm_backlog_markdown_store_check "$DATA" || exit 1
for key in "$@"; do
  dest_section=$(unset TASKS_AXI_BACKEND TASKS_AXI_FILE; fm_backlog_home_section "$SUB_HOME/data" "$key") || exit 1
  section=$(fm_backlog_home_section "$DATA" "$key") || exit 1
  if [ -n "$section" ] && [ -n "$dest_section" ]; then
    echo "error: $key is in both $MAIN_LABEL and $SUB_LABEL, so nothing was moved. If the homes share a store, remove nothing and give each home its own. Otherwise check they are the same task; if not, remove neither. Then choose the store that holds every requested task, remove the copies in the other (dependents first), then rerun. Never remove a task's only copy. If the rerun finds nothing to move, wake $ID with bin/fm-send.sh." >&2
    exit 1
  elif [ -n "$dest_section" ]; then
    ALREADY+=("$key")
  elif [ -n "$section" ]; then
    case "$section" in
    "## Queued") TO_MOVE+=("$key") ;;
    "## In flight") IN_FLIGHT+=("$key") ;;
    "## Done") DONE+=("$key") ;;
    *) NOT_QUEUED+=("$key") ;;
    esac
  else
    MISSING+=("$key")
  fi
done

FAILED=0
if [ "${#IN_FLIGHT[@]}" -gt 0 ]; then
  echo "error: refusing to hand off in-flight backlog items: ${IN_FLIGHT[*]}" >&2
  FAILED=1
fi
if [ "${#DONE[@]}" -gt 0 ]; then
  echo "error: refusing to hand off Done (historical) backlog items: ${DONE[*]}; handoffs move in-scope queued work only - Done records stay with their home and are pruned/archived." >&2
  FAILED=1
fi
if [ "${#NOT_QUEUED[@]}" -gt 0 ]; then
  echo "error: refusing to hand off non-queued backlog items: ${NOT_QUEUED[*]}; handoffs move in-scope queued work only." >&2
  FAILED=1
fi
if [ "${#MISSING[@]}" -gt 0 ]; then
  echo "error: no backlog item matched these keys in $MAIN_LABEL: ${MISSING[*]}" >&2
  FAILED=1
fi
if [ "$FAILED" -ne 0 ]; then
  echo "       nothing was moved." >&2
  exit 1
fi

REQUESTED_BATCH=$(receiver_wake_batch_id "$@") || {
  echo "error: receiver wake batch identity could not be recorded; nothing was moved" >&2
  exit 1
}

if [ "${#TO_MOVE[@]}" -eq 0 ]; then
  WAKE_PENDING_MARKER="$STATE/.backlog-handoff-$ID.wake-pending"
  case "$(cat "$WAKE_PENDING_MARKER" 2>/dev/null || true)" in
  prepared:*:"$REQUESTED_BATCH") receiver_wake_promote_prepared "$ID" "$REQUESTED_BATCH" || exit 1 ;;
  prepared:*)
    echo "error: a prepared receiver wake for secondmate $ID belongs to a different routed batch; retry that original handoff before handling ${ALREADY[*]}" >&2
    exit 1
    ;;
  esac
  echo "nothing to move: ${ALREADY[*]:-no keys} already present in $SUB_LABEL"
  wake_pending_secondmate_receiver "$ID" || exit 1
  exit 0
fi

FAILED=0
for key in "${TO_MOVE[@]}"; do
  while IFS= read -r line; do
    printf 'error: refusing to hand off %s: non-2-space continuation line: %s\n' \
      "$key" "$line" >&2
    FAILED=1
  done < <(backlog_key_noncanonical_body_lines "$MAIN_BACKLOG" "$key")
done
if [ "$FAILED" -ne 0 ]; then
  echo "       nothing was moved." >&2
  exit 1
fi

if ! fm_tasks_axi_compatible; then
  echo "error: a compatible tasks-axi with atomic multi-ID mv support is required to move backlog items; run bin/fm-bootstrap.sh for the required version" >&2
  exit 1
fi

WAKE_PENDING_MARKER="$STATE/.backlog-handoff-$ID.wake-pending"
if [ -e "$WAKE_PENDING_MARKER" ] || [ -L "$WAKE_PENDING_MARKER" ]; then
  case "$(cat "$WAKE_PENDING_MARKER" 2>/dev/null || true)" in
  prepared:*:"$REQUESTED_BATCH") receiver_wake_discard_prepared "$ID" || exit 1 ;;
  prepared:*)
    echo "error: a prepared receiver wake for secondmate $ID belongs to a different routed batch; retry that original handoff before moving ${TO_MOVE[*]}" >&2
    exit 1
    ;;
  *)
    wake_pending_secondmate_receiver "$ID" || {
      echo "error: previous receiver wake for secondmate $ID is unresolved; nothing new was moved" >&2
      exit 1
    }
    ;;
  esac
fi
receiver_wake_mark_prepared "$ID" "$REQUESTED_BATCH" || {
  echo "error: receiver wake state for secondmate $ID could not be recorded; nothing was moved" >&2
  exit 1
}

# Seed the destination with firstmate's standard three-section scaffold when it
# does not exist yet, so the moved item lands under the right section. (Left to
# create the file itself, tasks-axi mv writes its own `# Backlog` title format,
# which is not firstmate's home-backlog convention.)
SUB_CREATED=0
if [ -n "$SUB_BACKLOG" ] && [ ! -f "$SUB_BACKLOG" ]; then
  printf '## In flight\n\n## Queued\n\n## Done\n' >"$SUB_BACKLOG"
  SUB_CREATED=1
fi

# Delegate the move to tasks-axi. Pass the whole in-scope set to one call, because
# tasks-axi refuses a move that would separate a blocker from its dependents.
# Between markdown files that call is a single atomic transaction: on any failure
# it reports, neither backlog's content changes, and the only cleanup is a
# scaffold we just created. From a non-markdown store, a failed move can leave
# tasks at the destination, so remove the scaffold only while it is empty.
# tasks-axi writes both its success and error output to stdout, so capture it and
# surface it only on failure.
if ! MV_OUT=$(move_from_main "${TO_MOVE[@]}" "${TARGET[@]}" 2>&1); then
  if [ "$SUB_CREATED" -eq 1 ] && [ "$(outbox_item_count "$SUB_BACKLOG")" -eq 0 ]; then
    rm -f "$SUB_BACKLOG"
  fi
  receiver_wake_discard_prepared "$ID" || {
    echo "error: tasks-axi mv failed and receiver wake state could not be cleared" >&2
    exit 1
  }
  if [ -n "$MV_OUT" ]; then
    printf '%s\n' "$MV_OUT" >&2
  fi
  echo "error: tasks-axi mv failed for the reason above, and $ID was not woken for these items: ${TO_MOVE[*]}. If both stores are markdown files, they are all still in $MAIN_LABEL. Otherwise some may be in $SUB_LABEL, or in both; check before rerunning. Moving into a non-markdown store needs a tasks-axi with mv --to-root. Fix the cause, then rerun this handoff." >&2
  exit 1
fi

echo "handed off ${#TO_MOVE[@]} item(s) to $ID: ${TO_MOVE[*]}"
echo "  into $SUB_LABEL"
receiver_wake_promote_prepared "$ID" "$REQUESTED_BATCH" || {
  echo "error: handed off work to secondmate $ID, but durable receiver wake state could not be recorded" >&2
  exit 1
}
wake_pending_secondmate_receiver "$ID" || exit 1
if [ "${#ALREADY[@]}" -gt 0 ]; then
  echo "  already present (skipped): ${ALREADY[*]}"
fi
warn_stale_public_commitments "$ID" "${TO_MOVE[@]}"
