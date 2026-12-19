#!/usr/bin/env bash
# fm-fmd-shadow.sh - run the watch-only fmd shadow on one opted-in home, and
# compare its answers with bash afterwards.
#
# Nothing acts on the shadow's answers, and no supervision script calls this.
# The shadow process only reads the home and writes only under --out; all bash
# comparison work runs later, on the frozen bytes the shadow kept, so it adds
# no cost to the home it watched.
#
# Usage:
#   fm-fmd-shadow.sh run --home <FM_HOME> --out <dir> [--duration <s>]
#       [--interval <s>] [--cpu-pct <n>] [--mem-mb <n>] [--max-frames <n>]
#       Run the shadow once in the foreground, then exit.
#       Refuses unless <FM_HOME>/config/supervision says shadow and a usable
#       fmd binary exists (bin/fm-fmd-seam.sh), and refuses an --out that
#       overlaps the home or its state, or that already holds a run.
#       Defaults: 3600 s, every 5 s, 1 percent of one core, 64 MiB, 5000 frames.
#       The budget is fixed: nice 19, the shadow's own CPU check, which ends
#       the run with exit 3 once it uses more than its share, and on Linux a
#       kernel address-space cap. macOS has no such cap, so measure peak memory
#       there with `/usr/bin/time -l` and pass it to compare.
#       Exit: the shadow's own code (0 done, 3 over its CPU budget), 2 for bad
#       usage, else 1.
#   fm-fmd-shadow.sh compare --out <dir> [--peak-rss-bytes <n>]
#       Answer every frame with bash, classify every difference, and write
#       <dir>/compare.tsv and <dir>/report.md.
#       Exit: 0 clean, 3 real differences, a broken budget, or an incomplete
#       run, 1 an unclassified field or unusable input.
#       A run is incomplete when the shadow ended early, its log has no summary,
#       or the report's Coverage section counts anything it did not compare.
#   fm-fmd-shadow.sh answers --state <dir>
#       Print bash's answers for a state directory.
#   fm-fmd-shadow.sh classify <bash.tsv> <fmd.tsv>
#       Print <id> <field> <class> <bash value> <fmd value> per difference.
#   fm-fmd-shadow.sh parity --state <dir>
#       Compare bash with the fmd binary on one directory; exit 1 on any
#       difference.
#
# Answer format: a "#fmd-answers<TAB>v1" header, then <id> <field> <value>,
# TAB-separated, with \\ \t \r \n escapes in the value. Tasks are the union of
# *.meta and *.status names that do not start with a dot.
#
#   field             class                value
#   records           ownership            meta=K,status=K; K is file, link, other, or none
#   owner             ownership            local, remote:<host>, or unknown without a meta
#   own_open          ownership            open keys the task itself raised, or -
#   open.<key>        open-decisions       <verb> <note> of one open decision
#   generation        generation           spawn_gen, - when unset, unknown without a meta
#   kind              unknown-state        ship, scout, secondmate, or unknown
#   read              unknown-state        too-large: fmd did not read this task (fmd only)
#   last_verb         action-eligibility   verb of the latest event, or -
#   elig.terminal     action-eligibility   yes or no
#   elig.captain      action-eligibility   yes or no
#   elig.decision     action-eligibility   yes or no: a needs-decision is open
#   elig.worker_wait  action-eligibility   blocked, needs-decision, or -
#   last_at           timestamp-only       epoch of the latest event, or -
#
# Classification, first match wins:
#   1. last_at is timestamp-only.
#   2. A task one side reports as not read is unknown-state.
#   3. A difference where exactly one side says unknown is unknown-state.
#   4. Otherwise the field's class above; a field without one is unclassified.
# A side without the record reads "absent".
#
# A custom FM_CAPTAIN_RE is refused: fmd cannot evaluate it.
set -u

SCRIPT_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)" || exit 1
TAB=$'\t'

# shellcheck source=bin/fm-fmd-seam.sh
. "$SCRIPT_DIR/fm-fmd-seam.sh"

die() { printf 'fm-fmd-shadow: %s\n' "$1" >&2; exit "${2:-1}"; }

need_value() { [ "$1" -ge 2 ] || die "$2 needs a value" 2; }

load_bash_readers() {
  # The fold and event rules, and the meta reader, that supervision uses.
  # shellcheck source=bin/fm-classify-lib.sh
  # shellcheck disable=SC1091
  . "$SCRIPT_DIR/fm-classify-lib.sh"
  # shellcheck source=bin/fm-backend.sh
  # shellcheck disable=SC1091
  . "$SCRIPT_DIR/fm-backend.sh"
}

refuse_custom_captain_re() {
  [ -z "${FM_CAPTAIN_RE+x}" ] || die 'cannot compare with a custom FM_CAPTAIN_RE; unset it'
}

# --- bash answers -----------------------------------------------------------

put() { # <id> <field> <value>
  local v=$3
  v=${v//\\/\\\\}
  v=${v//$'\t'/\\t}
  v=${v//$'\r'/\\r}
  v=${v//$'\n'/\\n}
  printf '%s\t%s\t%s\n' "$1" "$2" "$v"
}

record_kind() { # <path> <out-var>
  if [ -L "$1" ]; then printf -v "$2" link
  elif [ -f "$1" ]; then printf -v "$2" file
  elif [ -e "$1" ]; then printf -v "$2" other
  else printf -v "$2" none
  fi
}

yes_no() { if "$@"; then printf yes; else printf no; fi; }

task_answers() { # <state-dir> <id>
  local id=$2 meta=$1/$2.meta status=$1/$2.status
  local meta_kind status_kind host gen line key rest keys='' last verb wait at
  record_kind "$meta" meta_kind
  record_kind "$status" status_kind
  put "$id" records "meta=$meta_kind,status=$status_kind"
  if [ -f "$meta" ]; then
    fm_meta_get_into host "$meta" remote_host
    fm_meta_get_into gen "$meta" spawn_gen
    if [ -n "$host" ]; then put "$id" owner "remote:$host"; else put "$id" owner local; fi
    put "$id" generation "${gen:--}"
  else
    put "$id" owner unknown
    put "$id" generation unknown
  fi
  put "$id" kind "$(_fm_status_kind "$status")"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    keys="$keys${keys:+,}${line%%"$TAB"*}"
  done <<EOF_OWN
$(status_own_open_decisions "$status")
EOF_OWN
  put "$id" own_open "${keys:--}"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    key=${line%%"$TAB"*}
    rest=${line#*"$TAB"}
    put "$id" "open.$key" "${rest%%"$TAB"*} ${rest#*"$TAB"}"
  done <<EOF_OPEN
$(status_open_decisions "$status")
EOF_OPEN
  last=$(last_status_line "$status")
  status_line_verb "$last" verb
  put "$id" last_verb "${verb:--}"
  put "$id" elig.terminal "$(yes_no status_is_terminal_verb "$last")"
  put "$id" elig.captain "$(yes_no status_is_captain_relevant "$last")"
  put "$id" elig.decision "$(yes_no status_has_open_needs_decision "$status")"
  wait=$(status_worker_open_wait_verb "$status")
  put "$id" elig.worker_wait "${wait:--}"
  at=$(status_line_at_epoch "$last")
  put "$id" last_at "${at:--}"
}

task_ids() { # <state-dir>
  local path id
  for path in "$1"/*.meta "$1"/*.status; do
    { [ -e "$path" ] || [ -L "$path" ]; } || continue
    id=${path##*/}
    id=${id%.meta}
    printf '%s\n' "${id%.status}"
  done | LC_ALL=C sort -u
}

bash_answers() { # <state-dir>
  local ids id
  # Captured first, so a failed listing is an error, not an empty answer.
  ids=$(task_ids "$1") || return 1
  printf '#fmd-answers\tv1\n'
  while IFS= read -r id; do
    [ -z "$id" ] || task_answers "$1" "$id"
  done <<EOF_IDS
$ids
EOF_IDS
}

# --- classification ---------------------------------------------------------

# The one owner of the rules in the header. Prints the differences and exits 1
# when either input is not an answer file.
classify() { # <bash.tsv> <fmd.tsv>
  awk -F '\t' '
    function class_of(id, field, b, f) {
      if (field == "last_at") return "timestamp-only"
      if ((id, "read") in seen) return "unknown-state"
      if ((b == "unknown") != (f == "unknown")) return "unknown-state"
      if (field == "records" || field == "owner" || field == "own_open") return "ownership"
      if (field ~ /^open\./) return "open-decisions"
      if (field == "generation") return "generation"
      if (field == "kind") return "unknown-state"
      if (field == "last_verb" || field == "elig.terminal" || field == "elig.captain" ||
          field == "elig.decision" || field == "elig.worker_wait") return "action-eligibility"
      return "unclassified"
    }
    FNR == 1 {
      side++
      if ($0 != "#fmd-answers\tv1") { bad = 1; exit 1 }
      next
    }
    NF != 3 { bad = 1; exit 1 }
    {
      if (!(($1, $2) in seen)) { seen[$1, $2] = 1; ids[++n] = $1; fields[n] = $2 }
      value[side, $1, $2] = $3
      has[side, $1, $2] = 1
    }
    END {
      if (bad || side != 2) exit 1
      for (i = 1; i <= n; i++) {
        id = ids[i]; field = fields[i]
        b = ((1, id, field) in has) ? value[1, id, field] : "absent"
        f = ((2, id, field) in has) ? value[2, id, field] : "absent"
        if (b "" == f "") continue
        printf "%s\t%s\t%s\t%s\t%s\n", id, field, class_of(id, field, b, f), b, f
      }
    }
  ' "$1" "$2" || { printf 'fm-fmd-shadow: not an answer file: %s or %s\n' "$1" "$2" >&2; return 1; }
}

# --- run --------------------------------------------------------------------

whole_number() { # <name> <value> <max>
  case "$2" in ''|*[!0-9]*|0*) die "$1 must be a whole number from 1 to $3" 2 ;; esac
  { [ "${#2}" -le 9 ] && [ "$2" -le "$3" ]; } || die "$1 must be a whole number from 1 to $3" 2
}

# The real path <dir> has, or would have once created, without creating it.
resolve_dir() { # <dir>
  local base=$1 rest='' real
  case "/$base/" in */../*) return 1 ;; esac
  case "$base" in /*) ;; *) base=$PWD/$base ;; esac
  while [ ! -e "$base" ] && [ ! -L "$base" ]; do
    rest="/${base##*/}$rest"
    base=${base%/*}
    [ -n "$base" ] || base=/
  done
  real=$(CDPATH='' cd -P -- "$base" 2>/dev/null && pwd -P) || return 1
  printf '%s%s\n' "${real%/}" "$rest"
}

write_run_json() { # <file> <finished_at or empty> <exit or empty>
  jq -n --arg home "$HOME_ARG" --arg state "$STATE" --arg fmd "$BIN" --arg revision "$REVISION" \
    --argjson duration "$DURATION" --argjson interval "$INTERVAL" --argjson cpu "$CPU_PCT" \
    --argjson mem "$MEM_MB" --argjson frames "$MAX_FRAMES" \
    --argjson started "$STARTED" --arg finished "$2" --arg exit "$3" '
    { mode: "shadow", home: $home, state: $state, fmd: $fmd, revision: $revision,
      budget: { duration_s: $duration, interval_s: $interval, cpu_pct: $cpu,
                mem_mb: $mem, max_frames: $frames },
      started_at: $started,
      finished_at: (if $finished == "" then null else ($finished | tonumber) end),
      exit: (if $exit == "" then null else ($exit | tonumber) end) }' > "$1"
}

cmd_run() {
  local out='' real_out real name rc
  HOME_ARG=${FM_HOME:-} DURATION=3600 INTERVAL=5 CPU_PCT=1 MEM_MB=64 MAX_FRAMES=5000
  while [ $# -gt 0 ]; do
    case "$1" in
      --home) need_value $# "$1"; HOME_ARG=$2 ;;
      --out) need_value $# "$1"; out=$2 ;;
      --duration) need_value $# "$1"; whole_number "$1" "$2" 86400; DURATION=$2 ;;
      --interval) need_value $# "$1"; whole_number "$1" "$2" 3600; INTERVAL=$2 ;;
      --cpu-pct) need_value $# "$1"; whole_number "$1" "$2" 100; CPU_PCT=$2 ;;
      --mem-mb) need_value $# "$1"; whole_number "$1" "$2" 65536; MEM_MB=$2 ;;
      --max-frames) need_value $# "$1"; whole_number "$1" "$2" 100000; MAX_FRAMES=$2 ;;
      *) die "unknown argument $1" 2 ;;
    esac
    shift 2
  done
  [ -n "$HOME_ARG" ] || die 'run needs --home or FM_HOME' 2
  [ -n "$out" ] || die 'run needs --out' 2
  refuse_custom_captain_re
  [ "$(fm_fmd_mode "$HOME_ARG")" = shadow ] \
    || die "$HOME_ARG is not opted in: config/supervision must say shadow"
  fm_fmd_shadow "$HOME_ARG" || die 'no usable fmd binary; build it on this host first (fmd/README.md)'
  command -v jq >/dev/null 2>&1 || die 'run needs jq'
  BIN=$(fm_fmd_bin)
  STATE=${FM_STATE_OVERRIDE:-$HOME_ARG/state}
  real_out=$(resolve_dir "$out") || die "cannot resolve --out $out (it must not contain ..)"
  for name in "$HOME_ARG" "$STATE"; do
    real=$(CDPATH='' cd -P -- "$name" 2>/dev/null && pwd -P) || die "cannot read $name"
    case "$real_out/" in "${real%/}"/*) die "--out $real_out overlaps the watched $real" ;; esac
    case "$real/" in "${real_out%/}"/*) die "--out $real_out overlaps the watched $real" ;; esac
  done
  for name in run.json shadow.log events.tsv frames; do
    { [ ! -e "$real_out/$name" ] && [ ! -L "$real_out/$name" ]; } \
      || die "--out $real_out already holds a shadow run"
  done
  REVISION=$(git -C "$SCRIPT_DIR/.." rev-parse HEAD 2>/dev/null) || REVISION=unknown
  STARTED=$(date +%s)
  mkdir -p "$real_out" || die "cannot create $real_out"
  write_run_json "$real_out/run.json" '' '' || die 'cannot write run.json'
  (
    if [ "$(uname -s)" = Linux ]; then
      ulimit -v $((MEM_MB * 1024)) || { printf 'fm-fmd-shadow: cannot set the memory cap\n' >&2; exit 1; }
    fi
    exec nice -n 19 "$BIN" shadow --home "$HOME_ARG" --state "$STATE" --out "$real_out" \
      --duration "$DURATION" --interval "$INTERVAL" --cpu-pct "$CPU_PCT" --max-frames "$MAX_FRAMES"
  )
  rc=$?
  write_run_json "$real_out/run.json" "$(date +%s)" "$rc" || die 'cannot write run.json'
  printf 'fm-fmd-shadow: run exit=%s out=%s\n' "$rc" "$real_out"
  return "$rc"
}

# --- compare ----------------------------------------------------------------

summary_value() { # <shadow.log> <name>
  awk -v name="$2" '$1 == "summary" { for (i = 2; i <= NF; i++) if (index($i, name "=") == 1) v = substr($i, length(name) + 2) }
    END { print (v == "" ? "unknown" : v) }' "$1"
}

write_report() { # <out> <peak-rss-bytes or empty> <unanswered frames>; prints the verdict
  local out=$1 peak=$2 unanswered=$3 rc mem_limit real_diffs frames verdict='' wall cpu pct cpu_share
  local untracked capped read_errors unfrozen gap incomplete=''
  rc=$(jq -r 'if .exit == null then "none" else .exit end' "$out/run.json") || return 1
  pct=$(jq -r '.budget.cpu_pct' "$out/run.json") || return 1
  mem_limit=$(jq -r '.budget.mem_mb * 1048576' "$out/run.json") || return 1
  frames=$(awk 'END { print NR }' "$out/.frames")
  real_diffs=$(awk -F '\t' '$4 != "timestamp-only"' "$out/compare.tsv" | awk 'END { print NR }')
  wall=$(summary_value "$out/shadow.log" wall_ms)
  cpu=$(summary_value "$out/shadow.log" cpu_ms)
  untracked=$(summary_value "$out/shadow.log" untracked)
  capped=$(summary_value "$out/shadow.log" frames_capped)
  read_errors=$(summary_value "$out/shadow.log" read_errors)
  unfrozen=$(summary_value "$out/shadow.log" unfrozen)
  cpu_share=$(awk -v c="$cpu" -v w="$wall" 'BEGIN { if (w + 0 > 0) printf "%.3f%%", 100 * c / w; else printf "unknown" }')

  [ "$real_diffs" = 0 ] || verdict=differences
  # 3 is the shadow's own stop at its CPU budget.
  case "$rc" in
    0) ;;
    3) verdict="$verdict${verdict:+, }budget-exceeded" ;;
    *) incomplete=1 ;;
  esac
  if [ -n "$peak" ] && [ "$peak" -gt "$mem_limit" ]; then
    case "$verdict" in *budget-exceeded*) ;; *) verdict="$verdict${verdict:+, }budget-exceeded" ;; esac
  fi
  for gap in "$untracked" "$capped" "$read_errors" "$unfrozen" "$unanswered"; do
    [ "$gap" = 0 ] || incomplete=1
  done
  [ -z "$incomplete" ] || verdict="$verdict${verdict:+, }incomplete"
  [ "$frames" != 0 ] || verdict="$verdict${verdict:+, }no-frames"
  [ -n "$verdict" ] || verdict=clean

  {
    printf '# fmd shadow report\n\n## Verdict\n\n'
    printf '%s: %s differences that are not timestamp-only, across %s frames; shadow exit %s.\n' \
      "$verdict" "$real_diffs" "$frames" "$rc"
    printf '\n## Counts per class\n\n| Class | Differences | Tasks |\n|---|---|---|\n'
    awk -F '\t' '
      { n[$4]++; if (!(($4, $2) in t)) { t[$4, $2] = 1; tasks[$4]++ } }
      END {
        m = split("ownership open-decisions generation unknown-state action-eligibility timestamp-only unclassified", c, " ")
        for (i = 1; i <= m; i++) printf "| %s | %d | %d |\n", c[i], n[c[i]], tasks[c[i]]
      }' "$out/compare.tsv"
    printf '\n## Budget\n\n| Measure | Used | Budget |\n|---|---|---|\n'
    printf '| CPU share of one core | %s (%s ms over %s ms) | %s%% plus a 2 s start allowance |\n' \
      "$cpu_share" "$cpu" "$wall" "$pct"
    printf '| Largest cycle CPU (us) | %s | - |\n' "$(summary_value "$out/shadow.log" max_cycle_cpu_us)"
    printf '| Cycles | %s | - |\n' "$(summary_value "$out/shadow.log" cycles)"
    printf '| Frames | %s | %s |\n' "$frames" "$(jq -r '.budget.max_frames' "$out/run.json")"
    printf '| Peak memory (bytes) | %s | %s |\n' "${peak:-not supplied}" "$mem_limit"
    printf '\n## Differences\n\n'
    if [ -s "$out/compare.tsv" ]; then
      printf '| Class | Task | Field | Bash | fmd | First frame | Last frame | Frames |\n|---|---|---|---|---|---|---|---|\n'
      awk -F '\t' '
        { k = $4 FS $2 FS $3 FS $5 FS $6; if (!(k in n)) first[k] = $1; last[k] = $1; n[k]++ }
        END { for (k in n) print k FS first[k] FS last[k] FS n[k] }' "$out/compare.tsv" \
        | LC_ALL=C sort \
        | awk -F '\t' '{ gsub(/\|/, "\\|"); printf "| %s | %s | %s | %s | %s | %s | %s | %s |\n", $1, $2, $3, $4, $5, $6, $7, $8 }'
    else
      printf 'None.\n'
    fi
    printf '\n## Coverage\n\nTasks answered: %s.\n' "$(awk -F '\t' '!($1 in s) { s[$1] = 1; n++ } END { print n + 0 }' "$out/.coverage")"
    printf '\n| Not compared | Count |\n|---|---|\n'
    printf '| Tasks over the task cap, most at once | %s |\n' "$untracked"
    printf '| Changes dropped at the frame cap | %s |\n' "$capped"
    printf '| Failed reads of the state directory | %s |\n' "$read_errors"
    printf '| Changed tasks left when the run ended | %s |\n' "$unfrozen"
    printf '| Frames without fmd answers | %s |\n' "$unanswered"
    printf '\n| Event | Count | Wakes |\n|---|---|---|\n'
    awk -F '\t' '{ n[$3]++; if ($4 == "yes") w[$3]++ }
      END { for (k in n) printf "| %s | %d | %d |\n", k, n[k], w[k] }' "$out/events.tsv" | LC_ALL=C sort
    printf '\n| Answer field | Tasks where it held a non-default value |\n|---|---|\n'
    awk -F '\t' '
      BEGIN { m = split("records owner own_open open.* generation kind last_verb elig.terminal elig.captain elig.decision elig.worker_wait last_at", f, " ") }
      $2 ~ /^open\./ { $2 = "open.*" }
      $3 == "-" || $3 == "no" || $3 == "local" || $3 == "ship" || $3 == "unknown" || $3 == "meta=file,status=file" { next }
      !(($2, $1) in s) { s[$2, $1] = 1; n[$2]++ }
      END { for (i = 1; i <= m; i++) printf "| %s | %d |\n", f[i], n[f[i]] }' "$out/.coverage"
  } > "$out/report.md" || return 1
  printf '%s\n' "$verdict"
}

cmd_compare() {
  local out='' peak='' frame seq verdict unanswered=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --out) need_value $# "$1"; out=$2 ;;
      --peak-rss-bytes)
        need_value $# "$1"
        case "$2" in ''|*[!0-9]*) die '--peak-rss-bytes must be a whole number' 2 ;; esac
        peak=$2 ;;
      *) die "unknown argument $1" 2 ;;
    esac
    shift 2
  done
  [ -n "$out" ] || die 'compare needs --out' 2
  for seq in run.json shadow.log events.tsv; do
    [ -f "$out/$seq" ] || die "$out holds no shadow run: $seq is missing"
  done
  command -v jq >/dev/null 2>&1 || die 'compare needs jq'
  refuse_custom_captain_re
  load_bash_readers
  COMPARE_OUT=$out
  trap 'rm -f "$COMPARE_OUT/.frames" "$COMPARE_OUT/.coverage"' EXIT
  { : > "$out/compare.tsv"; : > "$out/.frames"; : > "$out/.coverage"; } || die "cannot write under $out"
  for frame in "$out"/frames/*/; do
    frame=${frame%/}
    [ -d "$frame" ] || continue
    # A run that ended abnormally can leave its last frame without answers.
    [ -f "$frame/fmd.tsv" ] || { unanswered=$((unanswered + 1)); continue; }
    seq=${frame##*/}
    printf '%s\n' "$seq" >> "$out/.frames"
    bash_answers "$frame/state" > "$frame/bash.tsv" || die "cannot answer frame $seq"
    classify "$frame/bash.tsv" "$frame/fmd.tsv" > "$frame/.diff" || die "cannot classify frame $seq"
    sed "s/^/$seq$TAB/" "$frame/.diff" >> "$out/compare.tsv"
    rm -f "$frame/.diff"
    sed 1d "$frame/bash.tsv" >> "$out/.coverage"
  done
  verdict=$(write_report "$out" "$peak" "$unanswered") || die 'cannot write the report'
  printf 'fm-fmd-shadow: %s report=%s/report.md\n' "$verdict" "$out"
  if awk -F '\t' '$4 == "unclassified" { found = 1 } END { exit !found }' "$out/compare.tsv"; then
    printf 'fm-fmd-shadow: a field has no class; add it to the table in this script\n' >&2
    return 1
  fi
  [ "$verdict" = clean ] || return 3
}

# --- one-directory commands -------------------------------------------------

state_arg() { # <args...> -> prints the directory
  { [ "${1:-}" = --state ] && [ $# -eq 2 ]; } || die 'needs exactly --state <dir>' 2
  [ -d "$2" ] || die "no state directory $2"
  printf '%s\n' "$2"
}

cmd_parity() {
  local state bin diff
  state=$(state_arg "$@") || exit $?
  refuse_custom_captain_re
  bin=$(fm_fmd_bin)
  [ -n "$bin" ] || die 'no usable fmd binary'
  load_bash_readers
  PARITY_TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-fmd-parity.XXXXXX") || exit 1
  trap 'rm -f "$PARITY_TMP/bash.tsv" "$PARITY_TMP/fmd.tsv"; rmdir "$PARITY_TMP"' EXIT
  bash_answers "$state" > "$PARITY_TMP/bash.tsv" || die 'bash answers failed'
  "$bin" answers --state "$state" > "$PARITY_TMP/fmd.tsv" || die 'fmd answers failed'
  diff=$(classify "$PARITY_TMP/bash.tsv" "$PARITY_TMP/fmd.tsv") || exit 1
  if [ -n "$diff" ]; then
    printf 'fm-fmd-shadow: FAIL answers parity (id, field, class, bash, fmd)\n%s\n' "$diff" >&2
    return 1
  fi
  printf 'fm-fmd-shadow: parity ok records=%s\n' "$(sed 1d "$PARITY_TMP/bash.tsv" | awk 'END { print NR }')"
}

cmd=${1:-}
[ $# -eq 0 ] || shift
case "$cmd" in
  run) cmd_run "$@" ;;
  compare) cmd_compare "$@" ;;
  answers)
    dir=$(state_arg "$@") || exit $?
    refuse_custom_captain_re
    load_bash_readers
    bash_answers "$dir" ;;
  classify)
    [ $# -eq 2 ] || die 'classify needs <bash.tsv> <fmd.tsv>' 2
    classify "$1" "$2" ;;
  parity) cmd_parity "$@" ;;
  -h|--help|help) sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed -e '$d' -e 's/^# \{0,1\}//' ;;
  *) die "unknown command '$cmd'; see --help" 2 ;;
esac
