#!/usr/bin/env bash
# fm-memory-gate.sh - the memory start check run before a heavy start, such as
# a gate shard or a new lane.
#
# Usage:
#   fm-memory-gate.sh [--min-free-pct <N>] [--max-swap-mb <N>]
#   fm-memory-gate.sh --help
#
# It admits a start only while both hold:
#   - system-wide free memory is at or over --min-free-pct (default 25);
#   - swap used is under --max-swap-mb (default 4096).
# A load average says nothing about memory: the run queue stays low while the
# compressor fills, so starts that checked load alone kept landing on a host
# heading for a watchdog panic. This check is the memory term beside load and
# disk checks, never a replacement for them.
#
# Reads, all read-only:
#   macOS  free percentage from `memory_pressure -Q` ("System-wide memory free
#          percentage: N%"), swap from `sysctl -n vm.swapusage` (used = <n>M|G)
#   Linux  MemAvailable over MemTotal and SwapTotal - SwapFree from /proc/meminfo;
#          malformed counts or units and part-greater-than-total pairs are unknown
#
# Output: one line on stdout,
#   memory-gate: verdict=<admit|defer> mem_free_pct=<N|unknown> swap_used_mb=<N|unknown> min_free_pct=<N> max_swap_mb=<N>
# and, on a deferral, one `deferred: memory ...` line on stderr naming every
# failed term.
#
# Exit status: 0 admits; 75 defers, including when either reading is
# unreadable, because an unmeasured host must not be treated as a healthy one;
# 2 on a usage error.
#
# Test seams, honoured only with FM_TEST_SEAM=1: FM_MEMORY_GATE_OS
# (Darwin|Linux) picks the reader and FM_MEMORY_GATE_MEMINFO replaces
# /proc/meminfo. memory_pressure and sysctl come from PATH.
set -u
export LC_ALL=C

min_free_pct=25
max_swap_mb=4096

usage() { echo "usage: fm-memory-gate.sh [--min-free-pct <N>] [--max-swap-mb <N>]" >&2; exit 2; }
is_uint() { case "$1" in '' | *[!0-9]*) return 1 ;; esac; }

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h | --help) sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    --min-free-pct) { [ "$#" -ge 2 ] && is_uint "$2"; } || usage; min_free_pct=$((10#$2)); shift 2 ;;
    --max-swap-mb) { [ "$#" -ge 2 ] && is_uint "$2"; } || usage; max_swap_mb=$((10#$2)); shift 2 ;;
    *) usage ;;
  esac
done

os=$(uname -s 2>/dev/null)
meminfo=/proc/meminfo
if [ "${FM_TEST_SEAM:-}" = 1 ]; then
  os=${FM_MEMORY_GATE_OS:-$os}
  meminfo=${FM_MEMORY_GATE_MEMINFO:-$meminfo}
fi

free_pct=unknown
swap_mb=unknown
case "$os" in
  Darwin)
    v=$(memory_pressure -Q 2>/dev/null | sed -n 's/^System-wide memory free percentage: *\([0-9][0-9]*\)%.*/\1/p' | head -n 1)
    is_uint "$v" && free_pct=$v
    v=$(sysctl -n vm.swapusage 2>/dev/null | awk '
      { for (i = 1; i < NF; i++) if ($i == "used" && $(i + 1) == "=") { v = $(i + 2); break } }
      END {
        if (v == "") exit 1
        u = substr(v, length(v)); n = substr(v, 1, length(v) - 1)
        if (n !~ /^[0-9]+(\.[0-9]+)?$/) exit 1
        if (u == "G") n = n * 1024; else if (u == "K") n = n / 1024; else if (u != "M") exit 1
        printf "%d\n", n }')
    is_uint "$v" && swap_mb=$v
    ;;
  Linux)
    # Each pair must be two whole kB counts with the part no larger than the
    # whole; anything else leaves the reading unknown so the gate defers.
    v=$(awk '$1 == "MemTotal:" { t = $2; tu = $3; tn = NF } $1 == "MemAvailable:" { a = $2; au = $3; an = NF }
      END { if (t ~ /^[0-9]+$/ && a ~ /^[0-9]+$/ && tu == "kB" && au == "kB" && tn == 3 && an == 3 && t + 0 > 0 && a + 0 <= t + 0) printf "%d\n", a * 100 / t }' "$meminfo" 2>/dev/null)
    is_uint "$v" && free_pct=$v
    v=$(awk '$1 == "SwapTotal:" { t = $2; tu = $3; tn = NF } $1 == "SwapFree:" { f = $2; fu = $3; fn = NF }
      END { if (t ~ /^[0-9]+$/ && f ~ /^[0-9]+$/ && tu == "kB" && fu == "kB" && tn == 3 && fn == 3 && f + 0 <= t + 0) printf "%d\n", (t - f) / 1024 }' "$meminfo" 2>/dev/null)
    is_uint "$v" && swap_mb=$v
    ;;
esac

reasons=
if [ "$free_pct" = unknown ]; then
  reasons="free memory is unreadable"
elif [ "$free_pct" -lt "$min_free_pct" ]; then
  reasons="free memory ${free_pct}% is under ${min_free_pct}%"
fi
if [ "$swap_mb" = unknown ]; then
  reasons="${reasons:+$reasons; }swap use is unreadable"
elif [ "$swap_mb" -ge "$max_swap_mb" ]; then
  reasons="${reasons:+$reasons; }swap used ${swap_mb} MB is at or over ${max_swap_mb} MB"
fi

verdict=admit
[ -z "$reasons" ] || verdict=defer
printf 'memory-gate: verdict=%s mem_free_pct=%s swap_used_mb=%s min_free_pct=%s max_swap_mb=%s\n' \
  "$verdict" "$free_pct" "$swap_mb" "$min_free_pct" "$max_swap_mb"
[ "$verdict" = admit ] && exit 0
echo "deferred: memory: $reasons" >&2
exit 75
