#!/usr/bin/env bash
# fm-fmd-soak.sh - soak harness for the fmd event core: wake precision and
# recall against injected events with known ground truth.
#
# It works only on a throwaway home under --out and never reads a live one.
#
# Usage:
#   fm-fmd-soak.sh scenario --out <dir> [--seed <n>] [--steps <n>] [--tasks <n>]
#       Write <dir>/scenario.tsv and <dir>/expected.tsv. The same seed, steps,
#       and tasks always give the same files. Defaults: seed 1, 240 steps,
#       8 tasks. The first 29 steps after the seeds cover every line shape once.
#   fm-fmd-soak.sh score --out <dir>
#       Score <dir>/events.tsv and <dir>/inject.tsv against expected.tsv and
#       write <dir>/score.txt. The core is deterministic, so exit 1 unless
#       precision and recall are both exactly 1.0, and when a matched wake
#       carries the wrong captain relevance or arrives out of order.
#   fm-fmd-soak.sh run --out <dir> [--interval-ms <n>] [scenario options]
#       scenario, then `fmd soak`, then score. Needs a usable fmd binary
#       (bin/fm-fmd-seam.sh). Default interval 200 ms.
#
# scenario.tsv: <step> <delay-ms> <op> <task> <payload>, TAB-separated, with
# \\ \t \r \n escapes in the payload. Operations:
#   seed     append before the observer's baseline, so never an event
#   append   append the payload to the status log in one write
#   rewrite  replace the log with its own bytes plus the payload
#   replace  replace the log with other bytes: one expected reset
#   meta     replace the task record
#   link     create a symlinked status log; target appends behind it
#   remove   delete the log and the task record
#   settle   wait until the observer has scanned again, so the next change
#            cannot merge with the last one however slow the host is
#
# expected.tsv: <step> <task> <line|reset> <relevant yes|no|-> <line>.
# Ground truth comes from bash, not from this harness: a line is expected when
# last_status_line (bin/fm-classify-lib.sh) picks it over an earlier event, and
# its relevance is status_is_captain_relevant.
#
# Each wake matches the next unmatched expectation with the same task, kind, and
# text. Precision is matched wakes over wakes; recall is matched over expected.
set -u

SCRIPT_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)" || exit 1

# shellcheck source=bin/fm-fmd-seam.sh
. "$SCRIPT_DIR/fm-fmd-seam.sh"

die() { printf 'fm-fmd-soak: %s\n' "$1" >&2; exit "${2:-1}"; }

# --- scenario ---------------------------------------------------------------

SHAPES=29

# A small linear congruential generator, so a seed means the same scenario on
# every host and every bash.
RNG=1
rand() { # <bound> -> RAND in 0..bound-1
  RNG=$(((RNG * 1103515245 + 12345) % 2147483648))
  RAND=$(((RNG / 65536) % $1))
}

# One status line of shape <n>; <u> is unique, so every wake is identifiable.
shape_line() { # <n> <u>
  local u=$2
  case "$1" in
    0) LINE="working: step $u" ;;
    1) LINE="working [at=1796150000]: step $u merged nothing" ;;
    2) LINE="needs-decision [key=q-$u] [at=1796150000]: pick $u" ;;
    3) LINE="blocked: stuck $u" ;;
    4) LINE="blocked [key=b-$u]: stuck $u" ;;
    5) LINE="done: shipped $u" ;;
    6) LINE="failed [at=1796150000]: broke $u" ;;
    7) LINE="note: nothing yet $u" ;;
    8) LINE="paused [at=1796150000]: ci $u until 2026-12-02T10:00Z" ;;
    9) LINE="resolved [key=q-$u]: answered $u" ;;
    10) LINE="captain-held [key=q-$u]: filed $u" ;;
    11) LINE="resolved corr=0123456789abcdef [key=q-$u]: ok $u" ;;
    12) LINE="blocked corr=x: bad token $u" ;;
    13) LINE="corr=zz blocked: token first $u" ;;
    14) LINE="done: carriage return $u"$'\r' ;;
    15) LINE="working [at=10:30]: readable stamp $u" ;;
    16) LINE="prose $u that mentions blocked: in passing" ;;
    17) LINE='' ;;
    18) LINE="parked: waiting $u" ;;
    19) LINE="PR ready $u" ;;
    20) LINE="  merged $u" ;;
    21) LINE="Checks GREEN $u" ;;
    22) LINE="Reason: label $u" ;;
    23) LINE="see https://example.invalid/$u" ;;
    24) LINE="10:30 clock time $u" ;;
    25) LINE="blocked [key=bad slug]: malformed key $u" ;;
    26) LINE="note: [key=n-$u] tab"$'\t'"and back\\slash, checks green $u" ;;
    27) LINE="rebased onto merged work $u" ;;
    28) LINE="blocked: caf$(printf '\303\251') $u" ;;
  esac
}

escape() { # <text> -> ESCAPED
  ESCAPED=${1//\\/\\\\}
  ESCAPED=${ESCAPED//$'\t'/\\t}
  ESCAPED=${ESCAPED//$'\r'/\\r}
  ESCAPED=${ESCAPED//$'\n'/\\n}
}

row() { # <op> <task> <payload>
  rand 60
  escape "$3"
  printf '%s\t%s\t%s\t%s\t%s\n' "$STEP" "$RAND" "$1" "$2" "$ESCAPED" >&3
}

settle() { printf '%s\t0\tsettle\t-\t\n' "$STEP" >&3; }

expect() { # <task> <line>: record the line when bash calls it an event
  local relevant=no
  printf 'working: soak sentinel\n%s\n' "$2" > "$LABEL_FILE"
  [ "$(last_status_line "$LABEL_FILE")" = "$2" ] || return 0
  status_is_captain_relevant "$2" && relevant=yes
  escape "$2"
  printf '%s\t%s\tline\t%s\t%s\n' "$STEP" "$1" "$relevant" "$ESCAPED" >&4
}

cmd_scenario() { # uses OUT SEED STEPS TASKS
  local i slot task shape cut first generation=1
  [ -z "${FM_CAPTAIN_RE+x}" ] || die 'cannot label lines with a custom FM_CAPTAIN_RE; unset it'
  # shellcheck source=bin/fm-classify-lib.sh
  # shellcheck disable=SC1091
  . "$SCRIPT_DIR/fm-classify-lib.sh"
  mkdir -p "$OUT" || die "cannot create $OUT"
  [ ! -e "$OUT/scenario.tsv" ] || die "$OUT already holds a scenario"
  LABEL_FILE=$OUT/.label
  RNG=$SEED
  exec 3> "$OUT/scenario.tsv" 4> "$OUT/expected.tsv" || die "cannot write under $OUT"
  printf '#fm-soak\tv1\tseed=%s\tsteps=%s\ttasks=%s\n' "$SEED" "$STEPS" "$TASKS" >&3
  STEP=0
  i=0
  while [ "$i" -lt "$TASKS" ]; do
    # Every third log starts with an unfinished line, completed after baseline.
    if [ $((i % 3)) = 0 ]; then
      row seed "soak-$i" $'working: seeded history\nblocked: unfinished at base'
    else
      row seed "soak-$i" $'blocked: seeded history\nworking: seeded\n'
    fi
    i=$((i + 1))
  done
  i=0
  while [ "$i" -lt "$TASKS" ]; do
    STEP=$((STEP + 1))
    row append "soak-$i" $'line\n'
    if [ $((i % 3)) = 0 ]; then
      expect "soak-$i" 'blocked: unfinished at baseline'
    fi
    i=$((i + 1))
  done
  settle

  i=0
  while [ "$i" -lt "$STEPS" ]; do
    STEP=$((STEP + 1))
    rand "$TASKS"; task="soak-$RAND"
    if [ "$i" -lt "$SHAPES" ]; then shape=$i; else rand "$SHAPES"; shape=$RAND; fi
    shape_line "$shape" "$STEP"; first=$LINE
    # Plain appends first, until every shape has been a wake candidate once.
    if [ "$i" -lt "$SHAPES" ]; then slot=0; else slot=$((i % 24)); fi
    case "$slot" in
      3|15) # an unfinished line, seen unfinished, then completed
        shape_line 4 "$STEP.p"
        cut=$((${#LINE} / 2))
        row append "$task" "$first"$'\n'"${LINE:0:cut}"
        expect "$task" "$first"
        settle
        STEP=$((STEP + 1))
        row append "$task" "${LINE:cut}"$'\n'
        expect "$task" "$LINE" ;;
      5|10|20) # a burst in one write
        rand "$SHAPES"; shape_line "$RAND" "$STEP.b"
        row append "$task" "$first"$'\n'"$LINE"$'\n\n'
        expect "$task" "$first"
        expect "$task" "$LINE" ;;
      7) # an atomic rewrite that kept the history
        settle
        row rewrite "$task" "$first"$'\n'
        expect "$task" "$first"
        settle ;;
      11) # an atomic replacement that did not
        settle
        row replace "$task" "note: rewritten $STEP"$'\n'"$first"$'\n'
        printf '%s\t%s\treset\t-\thistory replaced\n' "$STEP" "$task" >&4
        settle ;;
      13) # a new generation, then the same one again; neither wakes
        generation=$((generation + 1))
        row meta "$task" "kind=ship"$'\n'"spawn_gen=$generation"$'\n'
        settle
        row meta "$task" "kind=scout"$'\n'"spawn_gen=$generation"$'\n'
        row append "$task" "$first"$'\n'
        expect "$task" "$first" ;;
      17) # removed and created again: a new log, so every line counts
        settle
        row remove "$task" ''
        settle
        row append "$task" "$first"$'\n'
        expect "$task" "$first"
        settle ;;
      19) # a symlinked log is never tailed
        row link "soak-link-$STEP" "$first"$'\n'
        settle
        row target "soak-link-$STEP" "blocked: behind a link $STEP"$'\n' ;;
      *)
        row append "$task" "$first"$'\n'
        expect "$task" "$first" ;;
    esac
    i=$((i + 1))
  done
  exec 3>&- 4>&-
  rm -f "$LABEL_FILE"
  printf 'fm-fmd-soak: scenario steps=%s expected=%s\n' "$STEP" "$(awk 'END { print NR }' "$OUT/expected.tsv")"
}

# --- score ------------------------------------------------------------------

cmd_score() { # uses OUT
  local name
  for name in expected.tsv inject.tsv events.tsv; do
    [ -f "$OUT/$name" ] || die "$OUT has no $name"
  done
  awk -F '\t' -v lat="$OUT/.latency" '
    FILENAME == ARGV[1] { injected[$1] = $2; next }   # the last write of a step completes it
    FILENAME == ARGV[2] {
      n++; task[n] = $2; step[n] = $1; relevant[n] = $4
      k = $2 FS $3 FS $5; queue[k, ++have[k]] = n
      next
    }
    $4 != "yes" { next }
    {
      wakes++
      k = $2 FS $3 FS $6
      if (taken[k] < have[k]) {
        e = queue[k, ++taken[k]]
        matched++
        if (e < newest[$2]) disorder++; else newest[$2] = e
        if (relevant[e] != $5) irrelevant++
        if (step[e] in injected) print $1 - injected[step[e]] > lat
      } else if (have[k]) { duplicates++; detail = detail "duplicate\t" $2 "\t" $3 "\t" $6 "\n" }
      else { spurious++; detail = detail "spurious\t" $2 "\t" $3 "\t" $6 "\n" }
    }
    END {
      for (k in have) for (i = taken[k] + 1; i <= have[k]; i++) {
        misses++; detail = detail "miss\t" k "\tstep=" step[queue[k, i]] "\n"
      }
      printf "expected=%d\nwakes=%d\nmatched=%d\n", n, wakes, matched
      printf "precision=%.4f\nrecall=%.4f\n", (wakes ? matched / wakes : 0), (n ? matched / n : 0)
      printf "misses=%d\nduplicates=%d\nspurious=%d\n", misses, duplicates, spurious
      printf "out_of_order=%d\nrelevance_disagreements=%d\n", disorder, irrelevant
      printf "%s", detail > (lat ".detail")
    }
  ' "$OUT/inject.tsv" "$OUT/expected.tsv" "$OUT/events.tsv" > "$OUT/score.txt" || die 'cannot score'
  [ -f "$OUT/.latency" ] || : > "$OUT/.latency"
  sort -n "$OUT/.latency" | awk '
    { v[NR] = $1 }
    function at(p, i) { i = int(NR * p + 0.999999); return v[i < 1 ? 1 : i] }
    END {
      if (!NR) { print "latency_ms_p50=-\nlatency_ms_p95=-\nlatency_ms_max=-"; exit }
      printf "latency_ms_p50=%d\nlatency_ms_p95=%d\nlatency_ms_max=%d\n", at(0.5), at(0.95), v[NR]
    }' >> "$OUT/score.txt"
  cat "$OUT/.latency.detail" >> "$OUT/score.txt" 2>/dev/null
  rm -f "$OUT/.latency" "$OUT/.latency.detail"
  cat "$OUT/score.txt"
  awk -F = '
    $1 == "matched" && $2 + 0 == 0 { bad = 1 }
    $1 ~ /^(misses|duplicates|spurious|out_of_order|relevance_disagreements)$/ && $2 + 0 > 0 { bad = 1 }
    END { exit bad }' "$OUT/score.txt" \
    || { printf 'fm-fmd-soak: FAIL\n' >&2; return 1; }
  printf 'fm-fmd-soak: ok\n'
}

cmd_run() {
  local bin
  bin=$(fm_fmd_bin)
  [ -n "$bin" ] || die 'no usable fmd binary; build it on this host first (fmd/README.md)'
  cmd_scenario || return 1
  "$bin" soak --scenario "$OUT/scenario.tsv" --out "$OUT" --interval-ms "$INTERVAL_MS" || die 'fmd soak failed'
  cmd_score
}

# --- arguments --------------------------------------------------------------

cmd=${1:-}
case "$cmd" in
  scenario|score|run) shift ;;
  -h|--help|help) sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed -e '$d' -e 's/^# \{0,1\}//'; exit 0 ;;
  *) die "unknown command '$cmd'; see --help" 2 ;;
esac

OUT='' SEED=1 STEPS=240 TASKS=8 INTERVAL_MS=200
while [ $# -gt 0 ]; do
  [ $# -ge 2 ] || die "$1 needs a value" 2
  case "$cmd:$1" in
    *:--out) OUT=$2 ;;
    scenario:--seed|run:--seed) SEED=$2 ;;
    scenario:--steps|run:--steps) STEPS=$2 ;;
    scenario:--tasks|run:--tasks) TASKS=$2 ;;
    run:--interval-ms) INTERVAL_MS=$2 ;;
    *) die "unknown argument $1 for $cmd" 2 ;;
  esac
  shift 2
done
[ -n "$OUT" ] || die "$cmd needs --out" 2
for value in "$SEED" "$STEPS" "$TASKS" "$INTERVAL_MS"; do
  case "$value" in ''|*[!0-9]*|0*|??????????*) die "not a whole number from 1: '$value'" 2 ;; esac
done
"cmd_$cmd"
