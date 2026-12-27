#!/usr/bin/env bash
# Apply primary-authoritative inherited material or query remote generations.
#
# Usage:
#   fm-remote-inherit.sh put <allowlisted-relative-path> <bytes> <sha256> <generation> < stdin
#   fm-remote-inherit.sh absent <allowlisted-relative-path> 0 <empty-sha256> <generation>
#   fm-remote-inherit.sh exclude <allowlisted-relative-path> 0 <empty-sha256> <generation>
#   fm-remote-inherit.sh generation
#
# Only the inherited-material allowlist is writable or removable. Writes are
# atomic ordinary-file replacements. data/captain-shared.md is read-only and is
# quarantined before removal or before replacing bytes not last published here.
# exclude applies the primary's per-secondmate exclusion with the same marker
# and move-aside rule as the local route (bin/fm-config-inherit-lib.sh owns it)
# and commits its generation as an absent record, so the parent publishes
# nothing for that path; a later put or absent ends the exclusion.
# The generation query prints the maximum committed generation across this code
# root's allowlist, or zero when no records exist. It locks and validates each
# record and refuses unsafe, unreadable, or malformed state.
set -eu

FM_HOME=${FM_HOME:?FM_HOME is required}
MAX_BYTES=1048576
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-config-inherit-lib.sh
. "$SCRIPT_DIR/fm-config-inherit-lib.sh"

die() { printf 'error: %s\n' "$1" >&2; exit 1; }
usage() { sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
file_link_count() {
  if [ "$(uname)" = Darwin ]; then /usr/bin/stat -f %l "$1" 2>/dev/null; else stat -c %h "$1" 2>/dev/null; fi
}
sha256_file() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | awk '{print $1}'; else sha256sum "$1" | awk '{print $1}'; fi
}
# Writable set, derived from the ONE declared inherited-material owner
# (FM_INHERITABLE_CONFIG in bin/fm-config-inherit-lib.sh), so this code root's
# receiver and sender cannot drift silently. This runs under the remote
# entrypoint's fixed empty environment, so the declaration is this code root's
# own, never something the caller can widen over SSH; a caller from a different
# revision must match it or the transfer fails closed.
allowed() {
  local candidate
  while IFS= read -r candidate; do
    [ "$candidate" = "$1" ] && return 0
  done <<EOF
$(fm_config_inherit_items)
EOF
  return 1
}

# Read the committed record under its item lock. Both the read-only high-water
# query and the write path use this validation, so corrupt state cannot reset
# the recovery floor. Variables belong to the calling function's local scope.
read_generation_record() {
  existing_generation=0
  if [ -e "$GENERATION_FILE" ] || [ -L "$GENERATION_FILE" ]; then
    [ -f "$GENERATION_FILE" ] && [ ! -L "$GENERATION_FILE" ] \
      && [ -r "$GENERATION_FILE" ] || die "inheritance generation record is unsafe or unreadable"
    {
      IFS= read -r existing_generation \
        && IFS= read -r existing_bytes \
        && IFS= read -r existing_hash \
        && IFS= read -r existing_command \
        && { ! IFS= read -r extra && [ -z "$extra" ]; }
    } < "$GENERATION_FILE" || die "inheritance generation record is malformed"
    case "$existing_generation" in ''|*[!0-9]*) die "inheritance generation record is malformed" ;; esac
    [ "${#existing_generation}" -le 18 ] && [ "$existing_generation" -ge 1 ] \
      || die "inheritance generation record is malformed"
    case "$existing_bytes" in ''|*[!0-9]*) die "inheritance generation record is malformed" ;; esac
    case "$existing_hash" in ''|*[!A-Fa-f0-9]*) die "inheritance generation record is malformed" ;; esac
    [ "${#existing_hash}" -eq 64 ] || die "inheritance generation record is malformed"
    case "$existing_command" in put|absent) ;; *) die "inheritance generation record is malformed" ;; esac
  fi
}

generation_max() {
  local home parent rel value maximum=0
  local existing_generation existing_bytes existing_hash existing_command extra
  home=$(CDPATH='' cd -- "$FM_HOME" 2>/dev/null && pwd -P) || die "FM_HOME is unavailable"
  while IFS= read -r rel; do
    parent="$home/${rel%/*}"
    [ ! -L "$parent" ] || die "inherited destination parent is a symlink"
    if [ ! -d "$parent" ]; then
      [ ! -e "$parent" ] || die "inherited destination parent is not a directory"
      continue
    fi
    value=$(
      LOCK="$parent/.fm-inherit-${rel##*/}.lock"
      GENERATION_FILE="$parent/.fm-inherit-${rel##*/}.generation"
      fm_lock_acquire_wait "$LOCK" || die "cannot lock inherited destination"
      trap 'fm_lock_release "$LOCK" || true' EXIT
      read_generation_record
      printf '%s\n' "$existing_generation"
    ) || return 1
    [ "$value" -le "$maximum" ] || maximum=$value
  done <<EOF
$(fm_config_inherit_items)
EOF
  printf '%s\n' "$maximum"
}

if [ "$#" -eq 1 ] && [ "$1" = generation ]; then
  generation_max
  exit $?
fi

[ "$#" -eq 5 ] || usage
COMMAND=$1
# exclude publishes nothing, so its generation record is an absent one.
RECORD_COMMAND=$COMMAND
[ "$COMMAND" != exclude ] || RECORD_COMMAND=absent
REL=$2
EXPECTED_BYTES=$3
EXPECTED_HASH=$4
GENERATION=$5
allowed "$REL" || die "path is not inherited material: $REL"
case "$EXPECTED_BYTES" in ''|*[!0-9]*) die "expected bytes must be a nonnegative integer" ;; esac
[ "${#EXPECTED_BYTES}" -le 10 ] || die "expected bytes exceed the byte bound"
[ "$EXPECTED_BYTES" -le "$MAX_BYTES" ] || die "expected bytes exceed the byte bound"
case "$EXPECTED_HASH" in ''|*[!A-Fa-f0-9]*) die "expected SHA-256 is invalid" ;; esac
[ "${#EXPECTED_HASH}" -eq 64 ] || die "expected SHA-256 has the wrong length"
EXPECTED_HASH=$(printf '%s' "$EXPECTED_HASH" | tr 'A-F' 'a-f')
case "$GENERATION" in ''|*[!0-9]*) die "generation must be a positive integer" ;; esac
[ "${#GENERATION}" -le 18 ] && [ "$GENERATION" -ge 1 ] || die "generation is outside the supported range"
HOME_REAL=$(CDPATH='' cd -- "$FM_HOME" 2>/dev/null && pwd -P) || die "FM_HOME is unavailable"
PARENT="$HOME_REAL/$(dirname "$REL")"
# The captain accepts this config/data parent TOCTOU within Firstmate's single-user trust boundary.
[ ! -L "$PARENT" ] || die "inherited destination parent is a symlink"
mkdir -p "$PARENT" || die "cannot create inherited destination parent"
PARENT_REAL=$(CDPATH='' cd -- "$PARENT" && pwd -P)
case "$PARENT_REAL" in "$HOME_REAL/config"|"$HOME_REAL/data") ;; *) die "inherited destination escapes FM_HOME" ;; esac
DEST="$PARENT_REAL/$(basename "$REL")"

BASE=$(basename "$REL")
LOCK="$PARENT_REAL/.fm-inherit-$BASE.lock"
GENERATION_FILE="$PARENT_REAL/.fm-inherit-$BASE.generation"
fm_lock_acquire_wait "$LOCK" || die "cannot lock inherited destination"
TMP=
GENERATION_TMP=
# Digest this receiver last published to DEST, captured before commit_generation
# overwrites the record. Empty when no put generation has been committed here.
LAST_PUBLISHED_HASH=
cleanup() {
  [ -z "$TMP" ] || rm -f -- "$TMP"
  [ -z "$GENERATION_TMP" ] || rm -f -- "$GENERATION_TMP"
  fm_lock_release "$LOCK" || true
}
trap cleanup EXIT

check_dest() {
  [ ! -L "$DEST" ] || die "inherited destination is a symlink"
  if [ -e "$DEST" ]; then
    [ -f "$DEST" ] || die "inherited destination is not a regular file"
    [ "$(file_link_count "$DEST")" = 1 ] || die "inherited destination is hardlinked"
  fi
}

MARKER_STATE=$(fm_inherit_exclusion_marker_state "$DEST") || die "inheritance exclusion marker is unsafe"
[ "$COMMAND" = exclude ] || [ "$MARKER_STATE" = present ] || check_dest

commit_generation() {
  local existing_generation existing_bytes existing_hash existing_command extra
  read_generation_record
  if [ -e "$GENERATION_FILE" ] || [ -L "$GENERATION_FILE" ]; then
    [ "$existing_command" != put ] || LAST_PUBLISHED_HASH=$(printf '%s' "$existing_hash" | tr 'A-F' 'a-f')
    if [ "$existing_generation" -gt "$GENERATION" ]; then
      die "inheritance write generation is superseded"
    fi
    if [ "$existing_generation" -eq "$GENERATION" ]; then
      [ "$existing_bytes" = "$EXPECTED_BYTES" ] \
        && [ "$existing_hash" = "$EXPECTED_HASH" ] \
        && [ "$existing_command" = "$RECORD_COMMAND" ] \
        || die "inheritance generation conflicts with its committed payload"
      return 0
    fi
  fi
  GENERATION_TMP=$(umask 077; mktemp "$PARENT_REAL/.inherit-generation.XXXXXX") \
    || die "cannot stage inheritance generation"
  printf '%s\n%s\n%s\n%s\n' "$GENERATION" "$EXPECTED_BYTES" "$EXPECTED_HASH" "$RECORD_COMMAND" > "$GENERATION_TMP" \
    || die "cannot write inheritance generation"
  chmod 600 "$GENERATION_TMP" || die "cannot secure inheritance generation"
  mv -f -- "$GENERATION_TMP" "$GENERATION_FILE" || die "cannot publish inheritance generation"
  GENERATION_TMP=
}

# True when the destination still holds the bytes this receiver last published,
# so replacing it is ordinary convergence rather than destination drift.
dest_matches_last_published() {
  local actual
  [ -n "$LAST_PUBLISHED_HASH" ] && [ -f "$DEST" ] || return 1
  actual=$(sha256_file "$DEST") || return 1
  [ "$actual" = "$LAST_PUBLISHED_HASH" ]
}

quarantine_shared() {
  local reason=$1 quarantine stamp base n=0
  [ "$REL" = data/captain-shared.md ] && [ -f "$DEST" ] || return 0
  stamp=$(date -u +%Y%m%dT%H%M%SZ)
  base="$HOME_REAL/data/captain-shared.md.remote-quarantine-$stamp-$$"
  quarantine=$base
  while [ -e "$quarantine" ] || [ -L "$quarantine" ]; do
    n=$((n + 1))
    quarantine="$base.$n"
  done
  cp -p -- "$DEST" "$quarantine" || die "cannot quarantine divergent shared captain preferences"
  chmod 600 "$quarantine" || die "cannot secure shared-preference quarantine"
  printf 'quarantined: %s (%s)\n' "${quarantine#"$HOME_REAL/"}" "$reason" >&2
}

# The empty-payload commitment shared by absent and exclude.
require_empty_commitment() {
  [ "$EXPECTED_BYTES" -eq 0 ] || die "$COMMAND inheritance has a nonzero payload commitment"
  EMPTY=$(umask 077; mktemp "$PARENT_REAL/.inherit-empty.XXXXXX") || die "cannot stage empty inheritance commitment"
  : > "$EMPTY"
  EMPTY_HASH=$(sha256_file "$EMPTY") || die "cannot hash empty inheritance payload"
  rm -f -- "$EMPTY"
  [ "$EMPTY_HASH" = "$EXPECTED_HASH" ] || die "$COMMAND inheritance digest is not the empty payload"
}

MOVED_ASIDE=
move_aside() { # <reason>
  local quarantine
  [ -e "$DEST" ] || [ -L "$DEST" ] || return 0
  quarantine=$(fm_inherit_quarantine_aside "$DEST") || die "cannot move aside the existing copy of $REL"
  MOVED_ASIDE=1
  [ -n "$quarantine" ] || return 0
  printf 'quarantined: %s (%s)\n' "${quarantine#"$HOME_REAL/"}" "$1" >&2
}

# Ends a previous exclusion before ordinary convergence: a config item's own
# copy is moved aside when this write would replace or remove it, while
# data/captain-shared.md keeps its own quarantine rule below.
end_exclusion() { # [<staged-payload>]
  [ "$MARKER_STATE" = present ] || return 0
  if [ -L "$DEST" ]; then
    move_aside "exclusion ended"
  elif [ "$REL" != data/captain-shared.md ] && [ -e "$DEST" ]; then
    if [ -z "${1:-}" ] || ! cmp -s "$1" "$DEST"; then
      move_aside "exclusion ended"
    fi
  fi
  check_dest
  rm -f -- "$(fm_inherit_exclusion_marker "$DEST")" || die "cannot remove the inheritance exclusion marker"
}

case "$COMMAND" in
  exclude)
    require_empty_commitment
    commit_generation
    if [ "$MARKER_STATE" = absent ]; then
      move_aside excluded
      fm_inherit_exclusion_marker_write "$DEST" || die "cannot record the inheritance exclusion marker"
    fi
    printf 'excluded: %s\n' "$REL"
    ;;
  put)
    TMP=$(umask 077; mktemp "$PARENT_REAL/.inherit.XXXXXX") || die "cannot stage inherited material"
    head -c "$((MAX_BYTES + 1))" > "$TMP" || die "cannot read inherited material"
    BYTES=$(LC_ALL=C wc -c < "$TMP" | tr -d ' ')
    [ "$BYTES" -le "$MAX_BYTES" ] || die "inherited material exceeds the byte bound"
    [ "$BYTES" -eq "$EXPECTED_BYTES" ] || die "inherited material length does not match its commitment"
    ACTUAL_HASH=$(sha256_file "$TMP") || die "cannot hash inherited material"
    [ "$ACTUAL_HASH" = "$EXPECTED_HASH" ] || die "inherited material digest does not match its commitment"
    commit_generation
    end_exclusion "$TMP"
    if [ -f "$DEST" ] && cmp -s "$TMP" "$DEST"; then
      [ "$REL" != data/captain-shared.md ] || chmod 444 "$DEST"
      printf 'unchanged: %s\n' "$REL"
      exit 0
    fi
    dest_matches_last_published || quarantine_shared replaced
    chmod 600 "$TMP" || die "cannot secure inherited material"
    mv -f -- "$TMP" "$DEST" || die "cannot publish inherited material"
    TMP=
    [ "$REL" != data/captain-shared.md ] || chmod 444 "$DEST"
    printf 'pushed: %s\n' "$REL"
    ;;
  absent)
    require_empty_commitment
    commit_generation
    end_exclusion
    if [ ! -e "$DEST" ]; then
      if [ -n "$MOVED_ASIDE" ]; then
        printf 'removed: %s\n' "$REL"
      else
        printf 'unchanged: %s\n' "$REL"
      fi
      exit 0
    fi
    quarantine_shared removed
    rm -f -- "$DEST" || die "cannot remove absent inherited material"
    printf 'removed: %s\n' "$REL"
    ;;
  *) usage ;;
esac
