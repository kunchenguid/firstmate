#!/usr/bin/env bash
# fm-precompact-capture.sh - Claude PreCompact / SessionStart(compact) hook for
# ship and scout workers: keep what only the conversation holds from being
# lost to context compaction.
#
# Usage: fm-precompact-capture.sh snapshot|remind <state-dir> <data-dir> <task-id>
#
# The hook payload is read on stdin. Both modes exit 0 and never block, so a
# hook problem can never stop a compaction or a session start.
#
# snapshot (PreCompact, auto and manual): appends the newest assistant prose in
#   the transcript tail to <data-dir>/<task-id>/precompact-capture.md with the
#   trigger, time, and transcript path, so the verbatim text survives the
#   summary. Its stdout becomes the instructions Claude Code gives the compaction
#   summary: keep the findings, numbers, and partial conclusions not yet in the
#   deliverable.
#   PreCompact runs after the model's last turn, so it cannot make the model
#   write prose; the snapshot is deterministic and the remind step is the model's.
# remind (SessionStart, matcher compact): its stdout reaches the model as
#   context right after the compaction and tells it to merge what the summary
#   still holds, plus the snapshot, into the deliverable now: report.md for a
#   scout, precompact-notes.md for a ship (a ship's deliverable is its PR, and
#   fm-teardown.sh treats a report.md as a scout report).
#
# The role is read from kind= in <state-dir>/<task-id>.meta each time the hook
# runs, so a scout promoted to a ship by fm-promote.sh is pointed at the ship's
# file. The transcript read is bounded to its last 4 MiB and the prose kept per
# snapshot to 60000 bytes.
set -u
set -o pipefail

case "${1:-}" in
  snapshot | remind) mode=$1 ;;
  -h | --help)
    echo "usage: fm-precompact-capture.sh snapshot|remind <state-dir> <data-dir> <task-id>"
    exit 0
    ;;
  *) echo "usage: fm-precompact-capture.sh snapshot|remind <state-dir> <data-dir> <task-id>" >&2; exit 2 ;;
esac
[ $# -eq 4 ] || { echo "usage: fm-precompact-capture.sh snapshot|remind <state-dir> <data-dir> <task-id>" >&2; exit 2; }
state_dir=$2
data_dir=$3
id=$4
kind=$(sed -n 's/^kind=//p' "$state_dir/$id.meta" 2>/dev/null | tail -n 1)
tail_bytes=4194304
max_bytes=60000

task_dir="$data_dir/$id"
side="$task_dir/precompact-capture.md"
if [ "$kind" = scout ]; then
  deliverable="$task_dir/report.md"
else
  deliverable="$task_dir/precompact-notes.md"
fi

payload=
if [ ! -t 0 ]; then payload=$(cat || true); fi
transcript=
trigger=unknown
if [ -n "$payload" ] && command -v jq >/dev/null 2>&1; then
  transcript=$(printf '%s' "$payload" | jq -r '.transcript_path // empty' 2>/dev/null || true)
  trigger=$(printf '%s' "$payload" | jq -r '.trigger // "unknown"' 2>/dev/null || echo unknown)
fi

if [ "$mode" = snapshot ]; then
  prose=
  if [ -n "$transcript" ] && [ -r "$transcript" ] && command -v jq >/dev/null 2>&1; then
    # The first line of a tail cut may be partial, so drop it unless the whole
    # file fits; fromjson? skips anything unparseable. Keep the newest prose.
    prose=$(
      { if [ "$(wc -c <"$transcript")" -gt "$tail_bytes" ]; then tail -c "$tail_bytes" "$transcript" | sed 1d; else cat "$transcript"; fi; } 2>/dev/null |
        jq -Rr 'fromjson? | select(.type == "assistant") | .message.content[]? | select(.type == "text") | .text' 2>/dev/null |
        tail -c "$max_bytes"
    ) || prose=
  fi
  if mkdir -p "$task_dir" 2>/dev/null; then
    {
      printf '## precompact snapshot %s (trigger=%s)\n\n' "$(date -u +%Y-%m-%dT%H:%MZ)" "$trigger"
      printf 'transcript: %s\n\nnewest assistant prose, verbatim:\n\n' "${transcript:-unavailable}"
      printf '%s\n\n' "${prose:-none readable}"
    } >>"$side" 2>/dev/null || true
  fi
  printf 'When summarizing, keep verbatim every finding, number, partial conclusion, and open question from this session that is not yet written in %s. A snapshot of the newest assistant prose is at %s.\n' "$deliverable" "$side"
  exit 0
fi

printf 'Context was just compacted. Before continuing, write into %s every finding, number, partial conclusion, and open question you still hold that it does not yet contain, using the summary above and the verbatim snapshot at %s. Do this first, then resume the task.\n' "$deliverable" "$side"
exit 0
