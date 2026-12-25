# shellcheck shell=bash
# Single owner of known per-harness launch text size limits, encoded
# launch-brief UTF-8 byte counting, and shared worker launch-brief rendering.
# Usage: . bin/fm-launch-text-lib.sh
#
# agy 1.6.4 (macOS arm64, 2026-12-25) silently truncates the formatted user
# message (prompt plus 417-424 UTF-8 bytes of <USER_REQUEST>,
# <ADDITIONAL_METADATA>, and <USER_SETTINGS_CHANGE> wrapper) at 192,000 UTF-8
# bytes, counting UTF-8 bytes rather than characters (docs/verification/agy.md).
# Reserving 1,000 bytes for that wrapper yields the 191,000 UTF-8 byte limit
# enforced here before pane creation (bin/fm-spawn.sh) and before stopping the
# running agent on relaunch (bin/fm-control.sh).
#
# No limit is invented for any other harness. Add one only after measuring it
# empirically against the real binary.
#
# Bash 3.2 compatible.

FM_LAUNCH_TEXT_LIB_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"

FM_AGY_LAUNCH_TEXT_LIMIT_BYTES=191000

fm_launch_text_load_operational_input() {
  if ! declare -F fm_operational_input_encode >/dev/null 2>&1; then
    # shellcheck source=bin/fm-operational-input.sh
    . "$FM_LAUNCH_TEXT_LIB_DIR/fm-operational-input.sh"
  fi
}

fm_launch_text_load_dod() {
  if ! declare -F fm_brief_worker_role >/dev/null 2>&1 \
     || ! declare -F fm_brief_intent_overlay >/dev/null 2>&1; then
    # shellcheck source=bin/fm-dod-lib.sh
    . "$FM_LAUNCH_TEXT_LIB_DIR/fm-dod-lib.sh"
  fi
}

# Print the measured UTF-8 byte limit for <harness> on stdout and exit 0,
# or exit 1 when <harness> has no declared launch text limit.
fm_launch_text_limit() {  # <harness>
  case "${1-}" in
    agy) printf '%s\n' "$FM_AGY_LAUNCH_TEXT_LIMIT_BYTES" ;;
    *) return 1 ;;
  esac
}

# Print the exact UTF-8 byte count of `fm-operational-input.sh encode launch-brief`
# for <brief-file>.
fm_launch_text_encoded_bytes() {  # <brief-file>
  local file=$1
  [ -f "$file" ] && [ -r "$file" ] && [ -s "$file" ] || return 1
  fm_launch_text_load_operational_input
  {
    printf '%slaunch-brief: ' "$FM_OPERATIONAL_HEADER_PREFIX"
    cat "$file"
  } | LC_ALL=C wc -c | tr -d '[:space:]'
}

# Extract the authorized captain intent from <brief-file> for no-mistakes ships.
# bin/fm-spawn.sh validates with this same reader, so the relaunch preflight and
# the launch refuse the same briefs.
fm_launch_text_captain_intent() {  # <brief-file>
  local brief=$1 legacy_body intent
  fm_launch_text_load_dod
  if fm_brief_task_heading_present "$brief" "## Captain's intent"; then
    fm_brief_task_heading_body "$brief" "## Captain's intent"
    return 0
  fi
  legacy_body=$(fm_brief_heading_body "$brief" "# Task")
  intent=$(fm_brief_marked_captain_words "$legacy_body")
  if [ -z "$(printf '%s' "$intent" | tr -d '[:space:]')" ]; then
    echo "error: legacy mixed # Task brief has no provenance-marked captain words for no-mistakes --intent; add [captain] lines or migrate to ## Captain's intent and ## Firstmate spec" >&2
    return 1
  fi
  printf '%s\n' "$intent"
}

# Render the worker launch-brief overlay (role contract + source brief +
# no-mistakes intent contract when applicable) into <out-file>.
fm_launch_text_render_worker_brief() {  # <state-dir> <task-id> <code-root> <kind> <mode> <source-brief> <out-file>
  local state=$1 id=$2 root=$3 kind=$4 mode=$5 src=$6 out=$7 intent=
  fm_launch_text_load_dod
  if [ "$kind" = ship ] && [ "$mode" = no-mistakes ]; then
    intent=$(fm_launch_text_captain_intent "$src") || return 1
  fi
  {
    fm_brief_worker_role "$state" "$id" "$root" &&
      printf '\n' &&
      cat "$src" &&
      if [ "$kind" = ship ] && [ "$mode" = no-mistakes ]; then
        fm_brief_intent_overlay "$intent"
      fi
  } > "$out"
}

# Refuse when <harness> declares a launch text limit and the encoded UTF-8 byte
# size of <brief-file> exceeds it. Harnesses with no declared limit pass
# unchanged.
fm_launch_text_check() {  # <harness> <task-id> <brief-file>
  local harness=$1 id=$2 file=$3 limit size
  if ! limit=$(fm_launch_text_limit "$harness"); then
    return 0
  fi
  size=$(fm_launch_text_encoded_bytes "$file") || {
    echo "error: could not measure encoded launch text size for task $id ($file)" >&2
    return 1
  }
  if [ "$size" -gt "$limit" ]; then
    echo "error: launch text for task $id on $harness is $size UTF-8 bytes, over its $limit-byte limit; shorten the brief or progress note before launching so $harness does not silently truncate it" >&2
    return 1
  fi
  return 0
}

# Preflight the rendered worker launch-brief against <harness>'s limit before
# stopping a running agent during relaunch.
fm_launch_text_preflight_worker() {  # <harness> <task-id> <state-dir> <code-root> <kind> <mode> <source-brief>
  local harness=$1 id=$2 state=$3 root=$4 kind=$5 mode=$6 src=$7 tmp rc=0
  fm_launch_text_limit "$harness" >/dev/null || return 0
  tmp=$(mktemp "${TMPDIR:-/tmp}/fm-launch-text-preflight.XXXXXX") || return 1
  if ! fm_launch_text_render_worker_brief "$state" "$id" "$root" "$kind" "$mode" "$src" "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  fm_launch_text_check "$harness" "$id" "$tmp" || rc=$?
  rm -f "$tmp"
  return "$rc"
}
