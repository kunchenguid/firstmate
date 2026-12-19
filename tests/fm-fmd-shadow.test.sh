#!/usr/bin/env bash
# Behavior tests for the fmd shadow runner and comparison (bin/fm-fmd-shadow.sh)
# and the soak scenario and scorer (bin/fm-fmd-soak.sh).
#
# No fmd binary is needed. A stand-in binary covers the runner's gates and
# limits; the real one is checked by bin/fm-fmd-check.sh and cargo test.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

unset FM_CAPTAIN_RE FM_CONFIG_OVERRIDE FM_STATE_OVERRIDE FM_FMD_BIN \
  FM_CLASSIFY_PAUSED_VERB FM_CLASSIFY_RESOLVE_VERB FM_CLASSIFY_CAPTAIN_HELD_VERB \
  FM_CLASSIFY_RESERVED_KEY_PREFIXES

SHADOW="$ROOT/bin/fm-fmd-shadow.sh"
SOAK="$ROOT/bin/fm-fmd-soak.sh"
TMP=$(cd -P "$(fm_test_tmproot fm-fmd-shadow)" && pwd -P) || exit 1

# make_home <name> <mode>: a home with one task. Sets HOME_DIR.
make_home() {
  HOME_DIR="$TMP/$1/home"
  mkdir -p "$HOME_DIR/state" "$HOME_DIR/config"
  printf '%s\n' "$2" > "$HOME_DIR/config/supervision"
  printf 'kind=ship\nspawn_gen=4\n' > "$HOME_DIR/state/a.meta"
  printf 'blocked [key=k] [at=9]: stuck\n' > "$HOME_DIR/state/a.status"
}

# A stand-in fmd: records its limits, freezes the state once as frame 0, and
# gives the answers bash gave for the current HOME_DIR, so a compare of its run
# is clean. Bash answers beforehand because the stand-in runs under the memory
# cap, where a multithreaded sort can fail.
fake_fmd() { # <path>
  "$SHADOW" answers --state "$HOME_DIR/state" > "$1.tsv" || fail "answers failed"
  cat > "$1" <<FAKE
#!/usr/bin/env bash
out='' state=''
while [ \$# -gt 0 ]; do
  case "\$1" in --out) out=\$2; shift ;; --state) state=\$2; shift ;; esac
  shift
done
mkdir -p "\$out/frames/000000" && cp -R "\$state" "\$out/frames/000000/state"
cp "$1.tsv" "\$out/frames/000000/fmd.tsv"
printf '10\ta\tline\tyes\tyes\tblocked: x\n' > "\$out/events.tsv"
printf 'summary cycles=2 wall_ms=1000 cpu_ms=5 max_cycle_cpu_us=900 frames=1 untracked=0 frames_capped=0 read_errors=0 unfrozen=0\n' > "\$out/shadow.log"
# ps reports niceness the same way on GNU and BSD; BSD nice cannot.
printf '%s %s %s\n' "\$(ulimit -t)" "\$(ulimit -v)" "\$(ps -o nice= -p \$\$ | tr -d ' ')" > "\$out/limits"
exit "\${FAKE_EXIT:-0}"
FAKE
  chmod +x "$1"
}

test_answers_match_the_golden_fixture() {
  local out
  out=$("$SHADOW" answers --state "$ROOT/fmd/fixtures") || fail "answers failed"
  [ "$out" = "$(cat "$ROOT/fmd/fixtures/answers.tsv")" ] \
    || fail "bash answers changed: $(diff <(printf '%s\n' "$out") "$ROOT/fmd/fixtures/answers.tsv")"
  if FM_CAPTAIN_RE='x' "$SHADOW" answers --state "$ROOT/fmd/fixtures" >/dev/null 2>&1; then
    fail "a custom FM_CAPTAIN_RE must be refused"
  fi
  pass "bash answers equal the golden file cargo test holds fmd to"
}

test_every_difference_gets_its_class() {
  local out want
  {
    printf '#fmd-answers\tv1\n'
    printf 'a\trecords\tmeta=file,status=file\na\towner\tlocal\na\tgeneration\t4\na\tkind\tship\n'
    printf 'a\town_open\tk\na\topen.k\tblocked stuck\na\tlast_verb\tblocked\na\telig.captain\tyes\n'
    printf 'a\tlast_at\t9\na\tsame\tx\n'
    printf 'b\tgeneration\tunknown\nb\tlast_at\tunknown\n'
    printf 'big\towner\tlocal\nbig\tlast_at\t5\n'
    printf 'gone\towner\tlocal\n'
  } > "$TMP/bash.tsv"
  {
    printf '#fmd-answers\tv1\n'
    printf 'a\trecords\tmeta=none,status=file\na\towner\tremote:h\na\tgeneration\t5\na\tkind\tscout\n'
    printf 'a\town_open\t-\na\tlast_verb\tparked\na\telig.captain\tno\n'
    printf 'a\tlast_at\t-\na\tsame\tx\na\tnovel\t1\n'
    printf 'b\tgeneration\t7\nb\tlast_at\t3\n'
    printf 'big\tread\ttoo-large\n'
  } > "$TMP/fmd.tsv"
  out=$("$SHADOW" classify "$TMP/bash.tsv" "$TMP/fmd.tsv" | cut -f1-3 | LC_ALL=C sort) || fail "classify failed"
  want=$(LC_ALL=C sort <<WANT
a	records	ownership
a	owner	ownership
a	own_open	ownership
a	open.k	open-decisions
a	generation	generation
a	kind	unknown-state
a	last_verb	action-eligibility
a	elig.captain	action-eligibility
a	last_at	timestamp-only
a	novel	unclassified
b	generation	unknown-state
b	last_at	timestamp-only
big	owner	unknown-state
big	last_at	timestamp-only
big	read	unknown-state
gone	owner	ownership
WANT
)
  [ "$out" = "$want" ] || fail "classes differ: $(diff <(printf '%s\n' "$want") <(printf '%s\n' "$out"))"
  "$SHADOW" classify "$TMP/bash.tsv" "$TMP/fmd.tsv" | grep -Fqx "a	open.k	open-decisions	blocked stuck	absent" \
    || fail "a one-sided record must read as absent"
  printf 'garbage\n' > "$TMP/bad.tsv"
  if "$SHADOW" classify "$TMP/bad.tsv" "$TMP/fmd.tsv" >/dev/null 2>&1; then fail "garbage input must fail"; fi
  : > "$TMP/empty.tsv"
  if "$SHADOW" classify "$TMP/bash.tsv" "$TMP/empty.tsv" >/dev/null 2>&1; then fail "an empty side must fail"; fi
  pass "each class is assigned, with timestamp-only and unknown-state taking precedence"
}

refused() { # <label> <expected text> <args...>
  local label=$1 want=$2 out
  shift 2
  if out=$("$SHADOW" run "$@" 2>&1); then fail "$label: must refuse"; fi
  case "$out" in *"$want"*) ;; *) fail "$label: said '$out', want '$want'" ;; esac
}

test_run_refuses_unless_opted_in_and_out_is_separate() {
  local before
  make_home gates legacy
  fake_fmd "$TMP/fmd-gates"
  export FM_FMD_BIN="$TMP/fmd-gates"
  before=$(find "$HOME_DIR" | LC_ALL=C sort)
  refused legacy 'not opted in' --home "$HOME_DIR" --out "$TMP/gates/out"
  printf 'fmd\n' > "$HOME_DIR/config/supervision"
  refused fmd-mode 'not opted in' --home "$HOME_DIR" --out "$TMP/gates/out"
  printf 'shadow\n' > "$HOME_DIR/config/supervision"
  FM_FMD_BIN="$TMP/missing" refused no-binary 'no usable fmd binary' --home "$HOME_DIR" --out "$TMP/gates/out"
  refused inside 'overlaps' --home "$HOME_DIR" --out "$HOME_DIR/state/deep/out"
  refused contains 'overlaps' --home "$HOME_DIR" --out "$TMP/gates"
  ln -s "$HOME_DIR" "$TMP/gates/alias"
  refused symlink 'overlaps' --home "$HOME_DIR" --out "$TMP/gates/alias/out"
  refused dotdot 'must not contain ..' --home "$HOME_DIR" --out "$HOME_DIR/../out"
  refused cpu 'whole number' --home "$HOME_DIR" --out "$TMP/gates/out" --cpu-pct 0
  [ "$(find "$HOME_DIR" | LC_ALL=C sort)" = "$before" ] || fail "a refusal changed the home"
  [ ! -e "$TMP/gates/out" ] || fail "a refusal created --out"
  unset FM_FMD_BIN
  pass "run refuses homes not opted in, a missing binary, and an --out that touches the home"
}

test_run_applies_the_fixed_budget_and_compare_is_clean() {
  local out rc cpu mem nice_level parent_cpu
  parent_cpu=$(ulimit -t)
  make_home clean shadow
  fake_fmd "$TMP/fmd-clean"
  out=$(FM_FMD_BIN="$TMP/fmd-clean" "$SHADOW" run --home "$HOME_DIR" --out "$TMP/clean/out" \
    --duration 150 --cpu-pct 2 --mem-mb 512 2>&1) || fail "run failed: $out"
  read -r cpu mem nice_level < "$TMP/clean/out/limits"
  [ "$cpu" = "$parent_cpu" ] || fail "run set a CPU-time limit of $cpu s; the shadow's own check is the only CPU stop"
  if [ "$(uname -s)" = Linux ]; then
    [ "$mem" = 524288 ] || fail "memory cap is $mem KiB, want 524288"
  fi
  [ "$nice_level" = 19 ] || fail "nice is $nice_level, want 19"
  [ "$(jq -r '[.mode, .exit, .budget.cpu_pct, .budget.mem_mb] | join(" ")' "$TMP/clean/out/run.json")" = 'shadow 0 2 512' ] \
    || fail "run.json: $(cat "$TMP/clean/out/run.json")"
  out=$(FM_FMD_BIN="$TMP/fmd-clean" "$SHADOW" run --home "$HOME_DIR" --out "$TMP/clean/out" 2>&1) \
    && fail "a second run must not reuse --out"
  case "$out" in *'already holds'*) ;; *) fail "reuse said: $out" ;; esac
  out=$("$SHADOW" compare --out "$TMP/clean/out" 2>&1) || fail "clean compare failed: $out"
  [ "$out" = "fm-fmd-shadow: clean report=$TMP/clean/out/report.md" ] || fail "clean compare said: $out"
  [ -z "$(find "$TMP/clean/out" -name '.*')" ] || fail "compare left scratch files"
  grep -q '^clean: 0 differences' "$TMP/clean/out/report.md" || fail "report: $(cat "$TMP/clean/out/report.md")"
  "$SHADOW" compare --out "$TMP/clean/out" --peak-rss-bytes 536870913 >/dev/null 2>&1 && rc=0 || rc=$?
  [ "$rc" = 3 ] || fail "peak memory over budget: exit $rc, want 3"
  grep -q '^budget-exceeded: 0 differences' "$TMP/clean/out/report.md" || fail "memory verdict missing"
  pass "run sets nice and the memory limit, adds no CPU-time kill, and a matching run compares clean"
}

# edit_frame <dir> <sed program>: change fmd's answers in frame 0, then
# compare. Sets RC.
edit_and_compare() {
  local f="$1/frames/000000/fmd.tsv"
  sed "$2" "$f" > "$f.new" && mv "$f.new" "$f"
  "$SHADOW" compare --out "$1" >/dev/null 2>&1 && RC=0 || RC=$?
}

test_compare_verdicts() {
  local out
  make_home verdict shadow
  fake_fmd "$TMP/fmd-verdict"
  out="$TMP/verdict/out"
  FM_FMD_BIN="$TMP/fmd-verdict" "$SHADOW" run --home "$HOME_DIR" --out "$out" >/dev/null 2>&1 || fail "run failed"
  edit_and_compare "$out" 's/last_at	9/last_at	8/'
  [ "$RC" = 0 ] || fail "timestamp-only differences must stay clean, exit $RC"
  grep -q '^| timestamp-only | 1 | 1 |$' "$out/report.md" || fail "timestamp-only must still be counted"
  edit_and_compare "$out" 's/generation	4/generation	5/'
  [ "$RC" = 3 ] || fail "a generation difference: exit $RC, want 3"
  grep -q '^| generation | a | generation | 4 | 5 | 000000 | 000000 | 1 |$' "$out/report.md" \
    || fail "the report must show both values: $(cat "$out/report.md")"
  edit_and_compare "$out" 's/elig.captain/elig.novel/'
  [ "$RC" = 1 ] || fail "an unclassified field: exit $RC, want 1"

  make_home broke shadow
  FAKE_EXIT=3 FM_FMD_BIN="$TMP/fmd-verdict" "$SHADOW" run --home "$HOME_DIR" --out "$TMP/broke/out" >/dev/null 2>&1 && RC=0 || RC=$?
  [ "$RC" = 3 ] || fail "run must pass the shadow's exit through, got $RC"
  "$SHADOW" compare --out "$TMP/broke/out" >/dev/null 2>&1 && RC=0 || RC=$?
  [ "$RC" = 3 ] || fail "a run over budget: compare exit $RC, want 3"
  grep -q '^budget-exceeded: ' "$TMP/broke/out/report.md" || fail "budget verdict missing"
  pass "compare separates timestamp-only, real, unclassified, and over-budget runs"
}

# expect_incomplete <dir> <label> <report row>
expect_incomplete() {
  local rc
  "$SHADOW" compare --out "$1" >/dev/null 2>&1 && rc=0 || rc=$?
  [ "$rc" = 3 ] || fail "$2: compare exit $rc, want 3"
  grep -q '^incomplete: 0 differences' "$1/report.md" || fail "$2: $(cat "$1/report.md")"
  grep -Fqx "$3" "$1/report.md" || fail "$2: want row '$3' in: $(cat "$1/report.md")"
}

test_compare_is_never_clean_when_coverage_is_incomplete() {
  local out field row
  make_home gaps shadow
  fake_fmd "$TMP/fmd-gaps"
  out="$TMP/gaps/out"
  FM_FMD_BIN="$TMP/fmd-gaps" "$SHADOW" run --home "$HOME_DIR" --out "$out" >/dev/null 2>&1 || fail "run failed"
  cp "$out/shadow.log" "$TMP/gaps/good.log"
  while IFS='=' read -r field row; do
    sed "s/ $field=0/ $field=44/" "$TMP/gaps/good.log" > "$out/shadow.log"
    expect_incomplete "$out" "$field" "| $row | 44 |"
  done <<'GAPS'
untracked=Tasks over the task cap, most at once
frames_capped=Changes dropped at the frame cap
read_errors=Failed reads of the state directory
unfrozen=Changed tasks left when the run ended
GAPS
  printf 'cycle=1 ms=0 changed=1\n' > "$out/shadow.log"
  expect_incomplete "$out" 'no summary line' '| Changed tasks left when the run ended | unknown |'
  cp "$TMP/gaps/good.log" "$out/shadow.log"
  "$SHADOW" compare --out "$out" >/dev/null 2>&1 || fail "full coverage must be clean again"
  mkdir -p "$out/frames/000001/state"
  expect_incomplete "$out" 'a frame without answers' '| Frames without fmd answers | 1 |'
  pass "compare calls a run incomplete for every kind of missing coverage"
}

# perfect_events <dir>: what a flawless observer would log for a scenario.
perfect_events() {
  awk -F '\t' '!/^#/ && $3 != "settle" && $3 != "seed" { print $1 "\t" $1 * 100 "\t" $3 "\t" $4 }' \
    "$1/scenario.tsv" > "$1/inject.tsv"
  awk -F '\t' '{ print $1 * 100 + 7 "\t" $2 "\t" $3 "\tyes\t" $4 "\t" $5 }
    END { print "9\tsoak-0\tmeta\tno\t-\t"; print "9\tsoak-0\tline\tno\tno\tprose" }' "$1/expected.tsv" > "$1/events.tsv"
}

score_line() { # <dir> <line> <label>
  grep -Fqx "$2" "$1/score.txt" || fail "$3: want $2 in: $(cat "$1/score.txt")"
}

test_soak_scenario_is_deterministic_and_labelled_by_bash() {
  local a="$TMP/soak-a" b="$TMP/soak-b" row
  "$SOAK" scenario --out "$a" --steps 48 --tasks 4 >/dev/null || fail "scenario failed"
  "$SOAK" scenario --out "$b" --steps 48 --tasks 4 >/dev/null || fail "scenario failed"
  cmp -s "$a/scenario.tsv" "$b/scenario.tsv" || fail "same seed, different scenario"
  cmp -s "$a/expected.tsv" "$b/expected.tsv" || fail "same seed, different labels"
  for row in 'yes	parked: waiting ' 'yes	PR ready ' 'yes	  merged ' 'yes	corr=zz blocked: ' \
    'no	working: step ' 'no	paused [at=' 'no	resolved corr=0123456789abcdef ' 'yes	done: carriage return '; do
    grep -Fq "	line	$row" "$a/expected.tsv" || fail "missing expectation: $row"
  done
  if grep -Eq '	line	(yes|no)	(prose|Reason:|see https|10:30|rebased|$)' "$a/expected.tsv"; then
    fail "prose must not be expected to wake"
  fi
  if "$SOAK" scenario --out "$a" >/dev/null 2>&1; then fail "a scenario must not be overwritten"; fi
  pass "soak scenarios repeat by seed and take their labels from the bash event rules"
}

test_soak_scorer_counts_every_failure() {
  local d="$TMP/soak-score" first
  "$SOAK" scenario --out "$d" --steps 30 --tasks 3 >/dev/null || fail "scenario failed"
  perfect_events "$d"
  "$SOAK" score --out "$d" >/dev/null || fail "a flawless log must pass: $(cat "$d/score.txt")"
  score_line "$d" 'precision=1.0000' flawless
  score_line "$d" 'recall=1.0000' flawless
  score_line "$d" 'latency_ms_max=7' flawless
  cp "$d/events.tsv" "$d/good.tsv"
  first=$(head -n 1 "$d/good.tsv")

  sed 1d "$d/good.tsv" > "$d/events.tsv"
  if "$SOAK" score --out "$d" >/dev/null 2>&1; then fail "a miss must fail"; fi
  score_line "$d" 'misses=1' miss

  { cat "$d/good.tsv"; printf '%s\n' "$first"; } > "$d/events.tsv"
  if "$SOAK" score --out "$d" >/dev/null 2>&1; then fail "a duplicate must fail"; fi
  score_line "$d" 'duplicates=1' duplicate

  { cat "$d/good.tsv"; printf '9\tsoak-0\tline\tyes\tno\tinvented\n'; } > "$d/events.tsv"
  if "$SOAK" score --out "$d" >/dev/null 2>&1; then fail "a spurious wake must fail"; fi
  score_line "$d" 'spurious=1' spurious

  awk -F '\t' -v OFS='\t' 'NR == 1 { $5 = ($5 == "yes" ? "no" : "yes") } { print }' "$d/good.tsv" > "$d/events.tsv"
  if "$SOAK" score --out "$d" >/dev/null 2>&1; then fail "wrong relevance must fail"; fi
  score_line "$d" 'relevance_disagreements=1' relevance

  { sed 1d "$d/good.tsv"; printf '%s\n' "$first"; } > "$d/events.tsv"
  if "$SOAK" score --out "$d" >/dev/null 2>&1; then fail "a late wake must fail"; fi
  score_line "$d" 'out_of_order=1' order

  if FM_FMD_BIN="$TMP/missing" "$SOAK" run --out "$TMP/soak-run" >/dev/null 2>&1; then
    fail "soak run needs a binary"
  fi
  [ ! -e "$TMP/soak-run" ] || fail "a refused soak run must leave nothing"
  pass "the scorer fails on a miss, duplicate, spurious wake, wrong relevance, and bad order"
}

fm_test_run \
  test_answers_match_the_golden_fixture \
  test_every_difference_gets_its_class \
  test_run_refuses_unless_opted_in_and_out_is_separate \
  test_run_applies_the_fixed_budget_and_compare_is_clean \
  test_compare_verdicts \
  test_compare_is_never_clean_when_coverage_is_incomplete \
  test_soak_scenario_is_deterministic_and_labelled_by_bash \
  test_soak_scorer_counts_every_failure
