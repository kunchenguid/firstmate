#!/usr/bin/env bash
# tests/wake-drain-bench.sh - time bin/fm-wake-drain.sh on a synthetic large home.
#
# Usage: tests/wake-drain-bench.sh [--runs N] [--tasks N] [--lines N] [<firstmate-checkout>...]
#
# For each checkout (default: this one) it builds the same generated home, runs
# one unmeasured drain and acknowledgement so every cursor exists, then N times
# (default 7) appends one status line, queues its wake, and times the presenting
# drain and the --ack-through acknowledgement that follows. Prints the medians.
# Pass an extracted older revision beside this checkout to compare the two: the
# run then also fails unless every checkout printed the same output and left the
# same queue and presentation offsets.
# Runs with whatever bash and tasks-axi are first on PATH.
set -eu

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=tests/wake-drain-fixture.sh
. "$HERE/wake-drain-fixture.sh"

RUNS=7 TASKS=64 LINES_PER_LOG=200
while [ "$#" -gt 0 ]; do
  case "$1" in
    --runs) RUNS=$2; shift 2 ;;
    --tasks) TASKS=$2; shift 2 ;;
    --lines) LINES_PER_LOG=$2; shift 2 ;;
    -*) sed -n '2,/^set -eu/s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 2 ;;
    *) break ;;
  esac
done
[ "$#" -gt 0 ] || set -- "$HERE/.."

WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-wake-drain-bench.XXXXXX")
trap 'rm -rf -- "$WORK"' EXIT

unset FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_SUPERVISION_ACTOR
export FM_SUPERVISION_MODEL=autoarm

now_ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'; }
median() { sort -n "$1" | awk '{ v[NR] = $1 } END { print v[int((NR + 1) / 2)] }'; }

# Drain output without what differs between two runs of the same revision.
normalized_output() {  # <home> <checkout>
  cat "$1/out" "$1/err" | HOME_PATH=$1 CHECKOUT=$2 perl -pe '
    s/\Q$ENV{HOME_PATH}\E/HOME/g; s/\Q$ENV{CHECKOUT}\E/CHECKOUT/g;
    s/^\d{10}\t/EPOCH\t/; s/(--recovery-generation )\S+/$1GENERATION/;
  '
}

bench() {  # <checkout> <home>
  local bin=$1/bin home=$2 run started ack=()
  for run in $(seq 0 "$RUNS"); do
    printf 'working: benchmark progress line %s\n' "$run" >> "$home/state/sample-task-003.status"
    FM_HOME="$home" bash -c '. "$1"; fm_wake_append signal sample-task-003.status "signal: sample-task-003.status"' _ "$bin/fm-wake-lib.sh"
    touch "$home/state/.last-watcher-beat"
    started=$(now_ms)
    FM_ROOT_OVERRIDE="$home" FM_HOME="$home" "$bin/fm-wake-drain.sh" > "$home/out" 2> "$home/err"
    [ "$run" -eq 0 ] || echo "$(( $(now_ms) - started ))" >> "$home/drain.ms"
    normalized_output "$home" "$1" >> "$home/output"
    read -r -a ack <<< "$(sed -n 's/^WAKE_ACK_REQUIRED:.*fm-wake-drain.sh //p' "$home/err")"
    started=$(now_ms)
    FM_ROOT_OVERRIDE="$home" FM_HOME="$home" "$bin/fm-wake-drain.sh" "${ack[@]}" > "$home/out" 2> "$home/err"
    [ "$run" -eq 0 ] || echo "$(( $(now_ms) - started ))" >> "$home/ack.ms"
    normalized_output "$home" "$1" >> "$home/output"
    { cat "$home/state/.wake-queue"; cut -f 1,3,4 "$home/state/.status-presentation-cursor"; } >> "$home/output"
  done
  printf '%s: drain median %s ms, acknowledgement median %s ms (%s runs, %s status logs, %s open decisions)\n' \
    "$1" "$(median "$home/drain.ms")" "$(median "$home/ack.ms")" "$RUNS" "$TASKS" \
    "$(awk 'FNR > 3 && NF' "$home"/state/.*.open-decisions-cursor | wc -l | tr -d ' ')"
}

n=0
for checkout in "$@"; do
  n=$((n + 1))
  make_large_wake_home "$WORK/$n" "$TASKS" "$LINES_PER_LOG"
  bench "$(cd "$checkout" && pwd)" "$WORK/$n"
  if ! diff "$WORK/1/output" "$WORK/$n/output" >&2; then
    echo "error: $checkout behaved differently from $1" >&2
    exit 1
  fi
done
