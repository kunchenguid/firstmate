#!/usr/bin/env bash
# fm-mcp-reap.sh - stop node and uv MCP servers whose parent session is gone.
#
# Usage:
#   fm-mcp-reap.sh [--dry-run]
#   fm-mcp-reap.sh --help
#
# An agent session starts its stdio MCP servers (gitnexus, the
# oh-my-claudecode bridge, mcp-proxy-for-aws, and the like) as its own
# children. When the session exits without stopping them, they are
# reparented to init (pid 1) and run, idle, until the next reboot. Such a
# server has nothing left to serve: its only client was the parent that
# exited.
#
# A process is an orphaned MCP server only when every condition holds:
#   - its parent pid is 1;
#   - it belongs to this user;
#   - its executable name (ucomm on macOS, comm elsewhere) is node, uv, or
#     uvx;
#   - its entry point, after runtime options and known launcher words, names
#     MCP: a bare mcp subcommand, or a program basename beginning mcp- or
#     mcp_ or ending -mcp, matched without case;
#   - it has run for at least 10 minutes, so a server in the middle of a
#     normal hand-off is never judged.
# Each such server gets TERM; any that is still
# the same process (same pid and start time) 5 seconds later gets KILL.
# Nothing else is ever signalled: not a server whose parent is alive, not an
# agent CLI, and not a daemon with no MCP argument.
# --dry-run lists the same verdicts and signals nothing.
#
# Output: one line per orphaned server,
#   <reaped|would-reap|survived> pid=<n> age=<secs> <command, truncated to 160>
# then `mcp-reap: found=<n> reaped=<n> survived=<n>`.
# Exit status: 0 when no orphaned server remains (or --dry-run), 3 when one
# survived, 1 when the process table could not be read, 2 on a usage error.
#
# Test seams, honoured only with FM_TEST_SEAM=1: FM_MCP_REAP_PS names a file
# that replaces the `ps -ww -axo pid=,ppid=,uid=,etime=,ucomm=,args=` table
# (one process per line), FM_MCP_REAP_PS_LIVE replaces the later single-pid
# snapshots, FM_MCP_REAP_INIT_PID replaces pid 1 as the orphan parent, and
# FM_MCP_REAP_MIN_AGE replaces the 600-second age floor.
set -u
export LC_ALL=C

dry=0
case "${1:-}" in
  '') ;;
  --dry-run) dry=1 ;;
  -h | --help) sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
  *) echo "usage: fm-mcp-reap.sh [--dry-run]" >&2; exit 2 ;;
esac
[ "$#" -le 1 ] || { echo "usage: fm-mcp-reap.sh [--dry-run]" >&2; exit 2; }

init_pid=1 min_age=600 ps_file='' live_ps_file=''
if [ "${FM_TEST_SEAM:-}" = 1 ]; then
  init_pid=${FM_MCP_REAP_INIT_PID:-1}
  min_age=${FM_MCP_REAP_MIN_AGE:-600}
  ps_file=${FM_MCP_REAP_PS:-}
  live_ps_file=${FM_MCP_REAP_PS_LIVE:-}
fi
comm_field="comm"
[ "$(uname -s)" = Darwin ] && comm_field="ucomm"
me=$(id -u)

table() {
  if [ -n "$ps_file" ]; then cat "$ps_file"; else ps -ww -axo "pid=,ppid=,uid=,etime=,$comm_field=,args="; fi
}

# start_of <pid>: the process start time, empty when it is gone.
start_of() { ps -o lstart= -p "$1" 2>/dev/null; }

procs=$(table) || { echo "mcp-reap: cannot read the process table" >&2; exit 1; }
[ -n "$procs" ] || { echo "mcp-reap: the process table is empty" >&2; exit 1; }

orphans_from_table() {
  awk -v init="$init_pid" -v me="$me" -v min="$min_age" '
  function next_word(start,   i) {
    for (i = start; i <= n; i++) {
      if (w[i] ~ /^-/) {
        if (w[i] ~ /^(--from|--with|-r|--require|-e|--mcp-config|--config)$/) i++
        continue
      }
      return i
    }
    return n + 1
  }
  function basename(word,   base) {
    base = word
    sub(/^.*\//, "", base)
    return base
  }
  function mcp_word(word,   base) {
    if (word == "mcp") return 1
    base = basename(word)
    return base ~ /^mcp[-_]/ || base ~ /-mcp$/
  }
  function secs(t,   d, a, n) {
    d = 0
    if (t ~ /-/) { d = t; sub(/-.*/, "", d); sub(/^[0-9]+-/, "", t) }
    n = split(t, a, ":")
    return d * 86400 + (n == 3 ? a[1] * 3600 + a[2] * 60 + a[3] : n == 2 ? a[1] * 60 + a[2] : a[1])
  }
  $2 == init && $3 == me && ($5 == "node" || $5 == "uv" || $5 == "uvx") {
    args = $0
    sub(/^[ \t]*[^ \t]+[ \t]+[^ \t]+[ \t]+[^ \t]+[ \t]+[^ \t]+[ \t]+[^ \t]+[ \t]*/, "", args)
    n = split(tolower(args), w, /[ \t]+/)
    i = next_word(2)
    while (i <= n && basename(w[i]) ~ /^(tool|uvx|npx|gitnexus)$/) {
      i = next_word(i + 1)
    }
    if (i > n || !mcp_word(w[i])) next
    age = secs($4)
    if (age >= min + 0) printf "%s %s %s\n", $1, age, args
  }'
}

orphans=$(printf '%s\n' "$procs" | orphans_from_table)

current_row() {
  if [ -n "$live_ps_file" ]; then
    awk -v p="$1" '$1 == p { print; exit }' "$live_ps_file"
  elif [ -n "$ps_file" ]; then
    awk -v p="$1" '$1 == p { print; exit }' "$ps_file"
  else
    ps -ww -o "pid=,ppid=,uid=,etime=,$comm_field=,args=" -p "$1" 2>/dev/null
  fi
}

same_target() {
  local before now
  before=$(printf '%s\n' "$procs" | awk -v p="$1" '$1 == p { $4 = ""; print; exit }')
  now=$(current_row "$1" | awk '{ $4 = ""; print; exit }')
  [ -n "$before" ] && [ "$now" = "$before" ] || return 1
  current_row "$1" | orphans_from_table | awk -v p="$1" '$1 == p { found = 1 } END { exit !found }'
}

found=0 reaped=0 survived=0
while read -r pid age args; do
  [ -n "$pid" ] || continue
  found=$((found + 1))
  short=$(printf '%.160s' "$args")
  if [ "$dry" = 1 ]; then
    echo "would-reap pid=$pid age=$age $short"
    continue
  fi
  same_target "$pid" || continue
  started=$(start_of "$pid")
  if [ -z "$started" ] || ! same_target "$pid"; then
    continue
  fi
  kill -TERM "$pid" 2>/dev/null || true
  sleep 5
  left=0
  if [ "$(start_of "$pid")" = "$started" ] && same_target "$pid"; then
    kill -KILL "$pid" 2>/dev/null || true
    sleep 0.2
    [ "$(start_of "$pid")" = "$started" ] && left=1
  fi
  if [ "$left" = 0 ]; then
    reaped=$((reaped + 1)); echo "reaped pid=$pid age=$age $short"
  else
    survived=$((survived + 1)); echo "survived pid=$pid age=$age $short"
  fi
done < <(printf '%s\n' "$orphans")

echo "mcp-reap: found=$found reaped=$reaped survived=$survived"
[ "$survived" -eq 0 ] || exit 3
exit 0
