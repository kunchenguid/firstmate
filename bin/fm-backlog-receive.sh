#!/usr/bin/env bash
# Receive one delivered remote-secondmate outbox into this home's backlog.
#
# Usage:
#   fm-backlog-receive.sh state/handoff/<secondmate-id>.outbox.md <bytes> <sha256> <generation> [--configured-store]
#   fm-backlog-receive.sh --check
#
# --check reports whether this home can receive a handoff, and writes nothing.
# It needs a compatible tasks-axi; a non-markdown store must also list, and mv
# must support --to-root. A receipt makes the same checks first.
#
# The delivered file must be a non-symlink backlog-format scratch file confined
# to FM_HOME/state/handoff. Every item must be Queued. A key already in this
# home's store is skipped if its title and body match; a difference fails the receipt
# before anything moves. The remaining keys move in one `tasks-axi mv` call, which
# refuses to separate a blocker from its dependents. Into a markdown backlog that
# call is one transaction under tasks-axi's own locks; into any other store a
# failed call can leave some keys already there. On an ambiguous caller retry,
# destination-present classification makes this operation idempotent.
#
# If tasks-axi reports a lock failure, this host may remove and retry once only
# for its own backlog or delivered lock whose pid is dead and whose mtime is at
# least 30 seconds old. No live or uncertain lock is touched. On confirmed
# receipt the delivered scratch file is removed; no other path is deletable.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DEST="$FM_HOME/data/backlog.md"
LOCK_STALE_SECS=30

# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

die() { printf 'error: %s\n' "$1" >&2; exit 1; }
usage() { sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
sha256_file() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | awk '{print $1}'; else sha256sum "$1" | awk '{print $1}'; fi
}

list_keys() { # <file>
  awk '
    /^- \[[ x]\] / {
      rest=$0; sub(/^- \[[ x]\] +/, "", rest); id=rest; sub(/[ \t].*/, "", id)
      if (id != "" && !seen[id]++) print id
    }
  ' "$1"
}

lock_age() {
  local modified now
  if [ "$(uname 2>/dev/null)" = Darwin ]; then
    modified=$(/usr/bin/stat -f '%m' "$1" 2>/dev/null) || return 1
  else
    modified=$(stat -c '%Y' "$1" 2>/dev/null) || return 1
  fi
  now=$(date +%s) || return 1
  case "$modified$now" in *[!0-9]*) return 1 ;; esac
  printf '%s\n' "$((now - modified))"
}

remove_dead_stale_lock() { # <lock-path>
  local lock=$1 token pid age
  [ -f "$lock" ] && [ ! -L "$lock" ] || return 1
  IFS= read -r token < "$lock" || return 1
  pid=${token%%:*}
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null && return 1
  age=$(lock_age "$lock") || return 1
  [ "$age" -ge "$LOCK_STALE_SECS" ] || return 1
  rm -f -- "$lock"
}

run_move() { # <keys...>
  # The delivered outbox is always markdown. Pin that backend so a .tasks.toml in
  # the caller's directory cannot redirect the move.
  tasks-axi mv "$@" --file "$DELIVERED" "${TARGET[@]}" --backend markdown
}

# A failed read of this home's store stops the receipt instead of counting as
# absent.
destination_present() { # <key>
  local section
  section=$(fm_backlog_home_section "$FM_HOME/data" "$1") ||
    die "cannot tell whether $1 is in the $BACKEND store of $FM_HOME; the sending home keeps every item in its outbox. Fix that store, then retry the handoff from the sending home"
  [ -n "$section" ]
}

unset TASKS_AXI_BACKEND TASKS_AXI_FILE
fm_tasks_axi_compatible || die "a compatible tasks-axi is required to receive a handoff. Run bin/fm-bootstrap.sh for the required version"
BACKEND=$(fm_tasks_axi_backend "$FM_HOME")
if [ "$BACKEND" != markdown ]; then
  fm_tasks_axi_mv_has_to_root || die "the $BACKEND store at $FM_HOME needs a tasks-axi with mv --to-root. Update tasks-axi on this machine, then retry the handoff from the sending home"
else
  [ ! -L "$DEST" ] || die "destination backlog must not be a symlink"
  if [ -e "$DEST" ] && [ ! -f "$DEST" ]; then die "destination backlog is not a regular file"; fi
fi
[ -f "$FM_HOME/.fm-secondmate-home" ] && [ ! -L "$FM_HOME/.fm-secondmate-home" ] \
  || die "FM_HOME is not a seeded secondmate home"
[ -f "$FM_HOME/AGENTS.md" ] && [ -d "$FM_HOME/bin" ] || die "FM_HOME is not a Firstmate home"
LIST_TIMEOUT=${FM_TASKS_AXI_TIMEOUT:-30}
LIST_OUTPUT=$(FM_TASKS_AXI_TIMEOUT="$LIST_TIMEOUT" fm_backlog_row_list "$FM_HOME/data") || {
  if fm_tasks_axi_timeout_expired "$?"; then
    LIST_OUTPUT="tasks-axi list exceeded ${LIST_TIMEOUT}s"
  fi
  die "cannot list the $BACKEND store at $FM_HOME. Fix that store, then retry the handoff from the sending home: $LIST_OUTPUT"
}
if [ "$#" -eq 1 ] && [ "$1" = --check ]; then exit 0; fi
TARGET=(--to-root "$FM_HOME")
if [ "$BACKEND" = markdown ]; then
  TARGET=(--to "$DEST")
fi

[ "$#" -eq 4 ] || { [ "$#" -eq 5 ] && [ "$5" = --configured-store ]; } || usage
REL=$1
EXPECTED_BYTES=$2
EXPECTED_HASH=$3
GENERATION=$4
case "$EXPECTED_BYTES" in ''|*[!0-9]*) die "expected bytes must be a nonnegative integer" ;; esac
[ "${#EXPECTED_BYTES}" -le 10 ] || die "expected bytes are outside the supported range"
[ "$EXPECTED_BYTES" -le 1048576 ] || die "expected bytes are outside the supported range"
case "$EXPECTED_HASH" in ''|*[!A-Fa-f0-9]*) die "expected SHA-256 is invalid" ;; esac
[ "${#EXPECTED_HASH}" -eq 64 ] || die "expected SHA-256 has the wrong length"
EXPECTED_HASH=$(printf '%s' "$EXPECTED_HASH" | tr 'A-F' 'a-f')
case "$GENERATION" in ''|*[!0-9]*) die "generation must be a positive integer" ;; esac
[ "${#GENERATION}" -le 18 ] && [ "$GENERATION" -ge 1 ] || die "generation is outside the supported range"
case "$REL" in state/handoff/*.outbox.md) ;; *) die "delivered outbox path is outside state/handoff: $REL" ;; esac
case "/$REL/" in */../*|*/./*) die "delivered outbox path contains traversal" ;; esac
case "$REL" in *'//'*) die "delivered outbox path is malformed" ;; esac
HOME_REAL=$(CDPATH='' cd -- "$FM_HOME" 2>/dev/null && pwd -P) || die "FM_HOME cannot be resolved"
PARENT=$(dirname "$FM_HOME/$REL")
PARENT_REAL=$(CDPATH='' cd -- "$PARENT" 2>/dev/null && pwd -P) || die "delivered outbox parent is unavailable"
case "$PARENT_REAL" in "$HOME_REAL/state/handoff") ;; *) die "delivered outbox escapes the remote scratch directory" ;; esac
DELIVERED="$PARENT_REAL/$(basename "$REL")"
NAME=$(basename "$REL")
ID=${NAME%.outbox.md}
case "$ID" in ''|*[!A-Za-z0-9._-]*) die "delivered outbox id is unsafe" ;; esac
TRANSFER_LOCK="$PARENT_REAL/.$ID.upload.lock"
fm_lock_acquire_wait "$TRANSFER_LOCK" || die "cannot lock delivered outbox"
trap 'fm_lock_release "$TRANSFER_LOCK" || true' EXIT
[ -f "$DELIVERED" ] && [ ! -L "$DELIVERED" ] || die "delivered outbox is not a non-symlink regular file"
GENERATION_FILE="$PARENT_REAL/.$ID.upload-generation"
[ -f "$GENERATION_FILE" ] && [ ! -L "$GENERATION_FILE" ] || die "delivered outbox generation is unavailable or unsafe"
{
  IFS= read -r STORED_GENERATION \
    && IFS= read -r STORED_BYTES \
    && IFS= read -r STORED_HASH \
    && ! IFS= read -r
} < "$GENERATION_FILE" || die "delivered outbox generation is malformed"
case "$STORED_GENERATION" in ''|*[!0-9]*) die "delivered outbox generation is malformed" ;; esac
[ "${#STORED_GENERATION}" -le 18 ] || die "delivered outbox generation is malformed"
case "$STORED_BYTES" in ''|*[!0-9]*) die "delivered outbox generation is malformed" ;; esac
case "$STORED_HASH" in ''|*[!A-Fa-f0-9]*) die "delivered outbox generation is malformed" ;; esac
[ "${#STORED_HASH}" -eq 64 ] || die "delivered outbox generation is malformed"
[ "$STORED_GENERATION" = "$GENERATION" ] \
  && [ "$STORED_BYTES" = "$EXPECTED_BYTES" ] \
  && [ "$STORED_HASH" = "$EXPECTED_HASH" ] \
  || die "delivered outbox generation is superseded or conflicting"
ACTUAL_BYTES=$(LC_ALL=C wc -c < "$DELIVERED" | tr -d ' ')
[ "$ACTUAL_BYTES" -eq "$EXPECTED_BYTES" ] || die "delivered outbox length does not match its commitment"
ACTUAL_HASH=$(sha256_file "$DELIVERED") || die "cannot hash delivered outbox"
[ "$ACTUAL_HASH" = "$EXPECTED_HASH" ] || die "delivered outbox digest does not match its commitment"
KEYS=()
while IFS= read -r key; do
  [ -n "$key" ] && KEYS+=("$key")
done < <(list_keys "$DELIVERED")
for key in "${KEYS[@]}"; do
  section=$(fm_backlog_key_section "$DELIVERED" "$key") || die "delivered key disappeared during classification: $key"
  [ "$section" = '## Queued' ] || die "delivered outbox contains non-Queued item $key under $section"
done

mkdir -p "$FM_HOME/data"
DEST_CREATED=0
if [ "$BACKEND" = markdown ] && [ ! -f "$DEST" ]; then
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$DEST"
  DEST_CREATED=1
fi
TO_MOVE=()
ALREADY=()
for key in "${KEYS[@]}"; do
  if destination_present "$key"; then
    incoming=$(tasks-axi show "$key" --full --file "$DELIVERED" --backend markdown) || die "cannot read $key in the delivered outbox; nothing was moved, and the sending home keeps every item in its outbox. Retry the handoff from the sending home"
    stored=$(fm_backlog_row_show "$FM_HOME/data" "$key" --full) || die "cannot read $key in the $BACKEND store of $FM_HOME; nothing was moved, and the sending home keeps every item in its outbox. Fix that store, then retry the handoff from the sending home"
    content=$(printf '%s\n' "$incoming" | grep -E '^  (title|body):')
    [[ "$content" == "  title:"*$'\n  body:'* ]] || die "tasks-axi did not print both title and body for $key in the delivered outbox; nothing was moved, and the sending home keeps every item in its outbox. Check that item there, then retry the handoff"
    [ "$content" = "$(printf '%s\n' "$stored" | grep -E '^  (title|body):')" ] || die "$key is already in the $BACKEND store of $FM_HOME with a different title or body; nothing was moved, and the sending home keeps every item in its outbox. If they are different tasks, move $key back to the sending home's store; if they are the same task, make the titles and bodies match and retry the handoff"
    ALREADY+=("$key")
  else
    TO_MOVE+=("$key")
  fi
done

if [ "${#TO_MOVE[@]}" -gt 0 ]; then
  if ! MOVE_OUT=$(run_move "${TO_MOVE[@]}" 2>&1); then
    recovered=0
    for lock in "$DELIVERED.lock" "$DEST.lock"; do
      if remove_dead_stale_lock "$lock"; then recovered=1; fi
    done
    if [ "$recovered" -ne 1 ] || ! MOVE_OUT=$(run_move "${TO_MOVE[@]}" 2>&1); then
      [ "$DEST_CREATED" -eq 0 ] || rm -f -- "$DEST"
      [ -z "$MOVE_OUT" ] || printf '%s\n' "$MOVE_OUT" >&2
      die "tasks-axi mv failed during receipt; the sending home keeps every item in its outbox. Fix the cause, then retry the handoff from the sending home; items that already reached $FM_HOME are skipped"
    fi
  fi
fi

for key in "${KEYS[@]}"; do
  destination_present "$key" \
    || die "receipt verification failed for $key; delivered outbox is preserved"
done
rm -f -- "$DELIVERED" || die "receipt succeeded but delivered scratch cleanup failed"
fm_lock_release "$TRANSFER_LOCK" || die "receipt succeeded but transfer lock cleanup failed"
trap - EXIT
printf 'received: %s moved=%s already=%s\n' "$(basename "$REL" .outbox.md)" "${#TO_MOVE[@]}" "${#ALREADY[@]}"
