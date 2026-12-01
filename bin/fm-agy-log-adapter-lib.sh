#!/usr/bin/env bash
# Antigravity (agy) CLI log adapter. Sourced by bin/fm-turnend-guard-agy.sh.
# Sourcing defines functions only and has no side effects. Bash 3.2 compatible.
#
# PINNED TO agy 1.5.20 (verified 2026-12-01).
#
# STANDING DEBT: this adapter reads agy's rendered CLI log, a vendor surface
# with no stability contract. It is expected to break on a future agy release.
# It must never harden into a shared contract: nothing outside the agy Stop
# hook may parse these lines. The structural path is the USER_INPUT records in
# transcriptPath, which the hook polls independently of this adapter.
#
# What it relies on, as observed on agy 1.5.20:
#   - the running agy process holds its log open on fd 2 (or 1) as a *.log file
#     (otherwise log/cli-*.log naming the conversation, or cli.log)
#   - a captain prompt queued behind the synchronous Stop hook writes, at once,
#     conversationId-scoped lines containing "Forwarding mid-turn user message",
#     "Sending user message to conversation ", or
#     "SEND_USER_CASCADE_MESSAGE_LATENCY"
#   - each completed model response logs a line containing "streamGenerateContent"
#
# Verification: tests/fm-agy-primary.test.sh, tests/fm-agy-primary-live-e2e.test.sh,
# docs/verification/agy.md.

# Byte size of a readable regular file, else 0.
fm_agy_file_size() {  # <path>
  local sz
  [ -n "$1" ] && [ -f "$1" ] && [ -r "$1" ] || { printf '0\n'; return 0; }
  sz=$(wc -c < "$1" 2>/dev/null || printf '0')
  sz=${sz//[[:space:]]/}
  case "$sz" in ''|*[!0-9]*) sz=0 ;; esac
  printf '%s\n' "$sz"
}

# Snapshot the innermost agy ancestor's open .log fd (Linux /proc only, pure
# bash, no forks besides the size read). Sets AGY_LOG_FILE and AGY_LOG_OFFSET,
# both empty/0 when no such log is found.
fm_agy_log_snapshot_ancestor() {
  local pid=$PPID hops=0 stat comm fd target
  AGY_LOG_FILE=
  AGY_LOG_OFFSET=0
  while [ "$hops" -lt 32 ]; do
    case "$pid" in ''|*[!0-9]*|0|1) return 1 ;; esac
    [ -r "/proc/$pid/stat" ] || return 1
    comm=
    read -r comm < "/proc/$pid/comm" 2>/dev/null || true
    if [ "$comm" = "agy" ]; then
      for fd in 2 1; do
        target=$(readlink "/proc/$pid/fd/$fd" 2>/dev/null || true)
        case "$target" in
          *.log)
            if [ -f "$target" ] && [ -r "$target" ]; then
              AGY_LOG_FILE=$target
              AGY_LOG_OFFSET=$(fm_agy_file_size "$target")
              return 0
            fi
            ;;
        esac
      done
      return 1
    fi
    stat=
    read -r stat < "/proc/$pid/stat" 2>/dev/null || return 1
    stat=${stat##*) }   # drop "pid (comm) "; left: "S ppid ..."
    stat=${stat#* }
    pid=${stat%% *}
    hops=$((hops + 1))
  done
  return 1
}

# When no ancestor log was found, pick the newest log/cli-*.log naming the
# conversation, else cli.log, and snapshot its size. Each candidate's size is
# captured before grep scans it so lines appended during the scan stay unread.
fm_agy_log_resolve_fallback() {  # <app-data-dir> <conversation-id>
  local dir=$1 cid=$2 f sz best='' best_sz=0
  [ -z "$AGY_LOG_FILE" ] || return 0
  [ -n "$dir" ] || return 1
  if [ -n "$cid" ] && [ -d "$dir/log" ]; then
    for f in "$dir"/log/cli-*.log; do
      [ -f "$f" ] && [ -r "$f" ] || continue
      sz=$(fm_agy_file_size "$f")
      grep -Fq -- "$cid" "$f" 2>/dev/null || continue
      if [ -z "$best" ] || [ "$f" -nt "$best" ]; then
        best=$f
        best_sz=$sz
      fi
    done
    if [ -n "$best" ]; then
      AGY_LOG_FILE=$best
      AGY_LOG_OFFSET=$best_sz
      return 0
    fi
  fi
  if [ -f "$dir/cli.log" ] && [ -r "$dir/cli.log" ]; then
    AGY_LOG_FILE=$dir/cli.log
    AGY_LOG_OFFSET=$(fm_agy_file_size "$AGY_LOG_FILE")
    return 0
  fi
  return 1
}

# Move AGY_LOG_OFFSET back to just after the last complete newline-terminated
# streamGenerateContent line within the first AGY_LOG_OFFSET bytes, so a prompt
# written between the model's final response and this hook starting is still
# seen. A prompt before that line started this turn and stays ignored. With no
# such line the snapshot offset is kept.
fm_agy_log_anchor_offset() {
  local anchor
  [ -n "$AGY_LOG_FILE" ] && [ "$AGY_LOG_OFFSET" -gt 0 ] || return 0
  anchor=$(head -c "$AGY_LOG_OFFSET" "$AGY_LOG_FILE" 2>/dev/null \
    | LC_ALL=C awk -v size="$AGY_LOG_OFFSET" \
      '{ off += length($0) + 1 } /streamGenerateContent/ && off <= size { a = off } END { print a + 0 }')
  case "$anchor" in ''|*[!0-9]*) return 0 ;; esac
  if [ "$anchor" -gt 0 ] && [ "$anchor" -le "$AGY_LOG_OFFSET" ]; then
    AGY_LOG_OFFSET=$anchor
  fi
  return 0
}

# Read log lines on stdin; succeed when one is a captain-prompt marker for the
# conversation.
fm_agy_log_has_user_message() {  # <conversation-id>
  grep -F -- "$1" 2>/dev/null \
    | grep -Eq 'Forwarding mid-turn user message|Sending user message to conversation |SEND_USER_CASCADE_MESSAGE_LATENCY'
}
