#!/usr/bin/env bash
# Print a ship's delivery tier, and the reasons for it, from its final diff.
# Usage: fm-delivery-tier.sh [-C <repo>] [--expected <full|light|direct>]
#                            [--target-ci <yes|no>] [--sync]
#                            [--bundle <slice-head>[,<slice-head>...]] <base> <head>
#
# The diff is `git diff --numstat -M <base>...<head>`: everything <head> adds
# since its merge base with <base>, normally the PR's target on origin
# (`origin/develop`) and `HEAD`. Run it on the final diff at ship time; the tier
# Firstmate picked at intake is only a prediction, and AGENTS.md section 7 owns
# who may set or raise a tier. The tiers, lowest first:
#   DIRECT  direct-PR: the target branch's CI and PR scanners, plus the worker's
#           own code review before the PR opens (bin/fm-dod-lib.sh owns the step)
#   LIGHT   no-mistakes with `--skip test,document`
#   FULL    no-mistakes with every step
#
# Path classes (matched case-insensitively on each path, and on both sides of
# a rename):
#   docs        *.md, docs/, .scratch/, .agents/, README*, images
#               (png, jpg, jpeg, gif, svg, webp, ico)
#   tests       *.spec.*, a *-e2e/ directory, fixture/ or fixtures/ directories,
#               *.fixture.* or *.fixtures.*
#   production  every other path except the pnpm-lock.yaml lockfile; its added
#               plus deleted lines are the "production lines" (binary files count 0)
# FULL when any rule fires; every rule that fires prints its own reason:
#   migration   a path under migrations/ or ending in .sql (docs excepted)
#   auth        a production path matching auth|guard|entra|msal|csp|
#               staticwebapp|role|permission|grants|dab-config|token|secret|obo|
#               identity|interceptor
#   deps        package.json, pnpm-lock.yaml, pnpm-workspace.yaml, .npmrc
#   infra       azure-pipelines*, templates/, infra/, Dockerfile*, *.bicep,
#               nx.json, tsconfig.base.json, .no-mistakes* (docs excepted)
#   size        400 or more production lines
#   sync        a merge or sync PR (--sync, or a merge commit between <base> and
#               <head>) with any production line
# DIRECT when no FULL rule fires and the diff is docs-only, tests-only, or under
# 40 production lines with no production path under libs/shared/,
# util-api-interfaces, data-access-dab/, or a BFF controller or service - and
# only with --target-ci yes, which asserts that the PR's target branch runs CI on
# pull requests. Without it a DIRECT diff is LIGHT, because nothing would check it.
# LIGHT otherwise.
#
# --expected <tier> is the tier the task started with. A tier never falls after
# intake, so the printed tier is the higher of the computed and the expected
# one, and `rose: yes` marks a computed tier above the expected one: the worker
# then moves up (bin/fm-dod-lib.sh owns what moving up means for each tier).
#
# --bundle names the stacked slices of a combined branch, oldest first, by each
# slice's last commit. Slice 1 is <base>...<first>, and each later slice runs
# from the previous slice's head to its own. Only work that is FULL anyway may be
# bundled: a bundle is allowed only when every slice is FULL on its own, there
# are at most 3 slices, the combined diff has at most 1500 changed lines (every
# added plus deleted line, docs and tests included), and
# each slice head is an ancestor of the next and of <head>. An allowed bundle
# gets one no-mistakes run on the combined branch and one PR; anything else
# ships per PR under the three tiers.
#
# Output, one `key: value` per line, in this order:
#   tier: <FULL|LIGHT|DIRECT>      the tier to ship at
#   computed: <tier>               what the diff alone gives
#   expected: <tier>               only with --expected
#   rose: <yes|no>                 only with --expected
#   production-lines: <n>
#   changed-lines: <n>             every added plus deleted line
#   changed-files: <n>
#   reason: <text>                 one or more
#   bundle-limits: slices<=3 changed-lines<=1500
#   bundle-slice: <n> <commit> tier=<tier> changed-lines=<n>   with --bundle
#   bundle: <allowed|refused>      with --bundle
#   bundle-reason: <text>          with --bundle, one or more
# Exit 0 with a verdict; 2 on a usage error, an unreadable revision, or an empty
# diff (there is nothing to classify).
set -u

FULL_LINES=400
DIRECT_LINES=40
BUNDLE_SLICES=3
BUNDLE_LINES=1500

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
}

die() {
  printf 'error: fm-delivery-tier.sh: %s\n' "$1" >&2
  exit 2
}

REPO=.
EXPECTED=
TARGET_CI=no
SYNC=0
BUNDLE=
BUNDLE_SET=0
POS=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    -C) [ "$#" -ge 2 ] || die "-C requires a directory"; REPO=$2; shift 2 ;;
    --expected) [ "$#" -ge 2 ] || die "--expected requires a tier"; EXPECTED=$2; shift 2 ;;
    --expected=*) EXPECTED=${1#--expected=}; shift ;;
    --target-ci) [ "$#" -ge 2 ] || die "--target-ci requires yes or no"; TARGET_CI=$2; shift 2 ;;
    --target-ci=*) TARGET_CI=${1#--target-ci=}; shift ;;
    --sync) SYNC=1; shift ;;
    --bundle) [ "$#" -ge 2 ] || die "--bundle requires slice heads"; BUNDLE=$2; BUNDLE_SET=1; shift 2 ;;
    --bundle=*) BUNDLE=${1#--bundle=}; BUNDLE_SET=1; shift ;;
    --) shift; while [ "$#" -gt 0 ]; do POS+=("$1"); shift; done ;;
    -*) die "unknown option: $1" ;;
    *) POS+=("$1"); shift ;;
  esac
done
[ "${#POS[@]}" -eq 2 ] || die "expected <base> <head> (see --help)"
BASE=${POS[0]}
HEAD_REV=${POS[1]}

tier_upper() {
  case "$1" in
    full|FULL) echo FULL ;;
    light|LIGHT) echo LIGHT ;;
    direct|DIRECT) echo DIRECT ;;
    *) return 1 ;;
  esac
}

tier_rank() {
  case "$1" in DIRECT) echo 0 ;; LIGHT) echo 1 ;; FULL) echo 2 ;; esac
}

if [ -n "$EXPECTED" ]; then
  EXPECTED=$(tier_upper "$EXPECTED") || die "--expected must be full, light, or direct"
fi
case "$TARGET_CI" in
  yes|no) ;;
  *) die "--target-ci must be yes or no" ;;
esac
if [ "$BUNDLE_SET" -eq 1 ] && [ -z "$BUNDLE" ]; then
  die "--bundle requires at least one slice head"
fi

git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1 || die "not a git repository: $REPO"
resolve() {
  git -C "$REPO" rev-parse --verify --quiet "$1^{commit}" 2>/dev/null
}
BASE_SHA=$(resolve "$BASE") || die "cannot resolve base: $BASE"
HEAD_SHA=$(resolve "$HEAD_REV") || die "cannot resolve head: $HEAD_REV"

# classify <from> <to> <three|two>: set TIER_COMPUTED, PROD_LINES, CHANGED_LINES, FILES, and
# REASONS (newline-separated) for the diff between two commits. `three` diffs
# from their merge base, `two` diffs the commits directly (a stacked slice).
classify() {
  local from=$1 to=$2 shape=$3 range rows tok counts added deleted path old merges
  local summary key value full_hits='' direct_rule='' all_docs all_tests shared
  if [ "$shape" = three ]; then
    range="$from...$to"
  else
    range="$from..$to"
  fi
  rows=$(
    set -o pipefail
    git -C "$REPO" -c core.quotePath=false diff --numstat -M -z "$range" 2>/dev/null |
      while IFS= read -r -d '' tok; do
        counts=${tok%$'\t'*}
        path=${tok##*$'\t'}
        added=${counts%%$'\t'*}
        deleted=${counts##*$'\t'}
        old=
        if [ -z "$path" ]; then
          IFS= read -r -d '' old || break
          IFS= read -r -d '' path || break
        fi
        [ "$added" = - ] && added=0
        [ "$deleted" = - ] && deleted=0
        # Paths are tab- and newline-free on every supported project; flatten
        # any that are not so one row stays one row.
        path=$(printf '%s' "$path" | tr '\t\n' '  ')
        old=$(printf '%s' "$old" | tr '\t\n' '  ')
        printf '%s\t%s\t%s\t%s\n' "$added" "$deleted" "$path" "$old"
      done
  ) || return 1
  [ -n "$rows" ] || return 3
  summary=$(printf '%s\n' "$rows" | awk -F '\t' '
    function base(p,  n, parts) { n = split(p, parts, "/"); return parts[n] }
    function is_doc(p,  b) {
      b = base(p)
      return p ~ /\.md$/ || p ~ /(^|\/)docs\// || p ~ /(^|\/)\.scratch\// || p ~ /(^|\/)\.agents\// ||
        b ~ /^readme/ || p ~ /\.(png|jpe?g|gif|svg|webp|ico)$/
    }
    function is_test(p) {
      return p ~ /\.spec\./ || p ~ /(^|\/)[^\/]*-e2e\// || p ~ /(^|\/)fixtures?\// || p ~ /\.fixtures?\./
    }
    function is_lock(p) { return base(p) == "pnpm-lock.yaml" }
    function hit(rule, shown) {
      if (!(rule in first)) { first[rule] = shown; order[++nrules] = rule }
      count[rule]++
    }
    function check(p, shown,  b, doc, test, prod) {
      b = base(p); doc = is_doc(p); test = is_test(p); prod = !doc && !test && !is_lock(p)
      if (!doc && (p ~ /(^|\/)migrations\// || p ~ /\.sql$/)) hit("migration", shown)
      if (prod && p ~ /auth|guard|entra|msal|csp|staticwebapp|role|permission|grants|dab-config|token|secret|obo|identity|interceptor/) hit("auth", shown)
      if (b == "package.json" || b == "pnpm-lock.yaml" || b == "pnpm-workspace.yaml" || b == ".npmrc") hit("deps", shown)
      if (!doc && (b ~ /^azure-pipelines/ || p ~ /(^|\/)templates\// || p ~ /(^|\/)infra\// || b ~ /^dockerfile/ ||
          p ~ /\.bicep$/ || b == "nx.json" || b == "tsconfig.base.json" || b ~ /^\.no-mistakes/)) hit("infra", shown)
      if (prod && (p ~ /(^|\/)libs\/shared\// || p ~ /util-api-interfaces/ || p ~ /(^|\/)data-access-dab\// ||
          (p ~ /bff/ && b ~ /controller|service/))) { if (shared == "") shared = shown }
    }
    {
      files++
      changed += $1 + $2
      p = tolower($3); o = tolower($4)
      doc = is_doc(p); test = is_test(p)
      if (o != "") { doc = doc && is_doc(o); test = test && is_test(o) }
      if (!doc) all_docs = 0
      if (!test) all_tests = 0
      if (!is_doc(p) && !is_test(p) && !is_lock(p)) prod_lines += $1 + $2
      check(p, $3)
      if (o != "") check(o, $4)
    }
    BEGIN { all_docs = 1; all_tests = 1; shared = ""; prod_lines = 0; changed = 0; files = 0 }
    END {
      printf "files\t%d\n", files
      printf "prod\t%d\n", prod_lines
      printf "changed\t%d\n", changed
      printf "all_docs\t%d\n", all_docs
      printf "all_tests\t%d\n", all_tests
      printf "shared\t%s\n", shared
      for (i = 1; i <= nrules; i++) {
        r = order[i]
        more = count[r] > 1 ? sprintf(" (+%d more)", count[r] - 1) : ""
        printf "hit\t%s\t%s%s\n", r, first[r], more
      }
    }
  ')
  FILES=0 PROD_LINES=0 CHANGED_LINES=0 all_docs=0 all_tests=0 shared=''
  REASONS=
  while IFS=$'\t' read -r key value rest; do
    case "$key" in
      files) FILES=$value ;;
      prod) PROD_LINES=$value ;;
      changed) CHANGED_LINES=$value ;;
      all_docs) all_docs=$value ;;
      all_tests) all_tests=$value ;;
      shared) shared=$value ;;
      hit)
        case "$value" in
          migration) full_hits+="FULL: migration or SQL path: $rest"$'\n' ;;
          auth) full_hits+="FULL: auth or security path: $rest"$'\n' ;;
          deps) full_hits+="FULL: dependency file: $rest"$'\n' ;;
          infra) full_hits+="FULL: pipeline or infrastructure path: $rest"$'\n' ;;
        esac
        ;;
    esac
  done <<EOF
$summary
EOF
  if [ "$PROD_LINES" -ge "$FULL_LINES" ]; then
    full_hits+="FULL: $PROD_LINES production lines (threshold $FULL_LINES)"$'\n'
  fi
  if [ "$PROD_LINES" -gt 0 ]; then
    if [ "$SYNC" -eq 1 ]; then
      full_hits+="FULL: merge or sync PR (--sync) with $PROD_LINES production lines"$'\n'
    else
      merges=$(git -C "$REPO" rev-list --merges "$from..$to" 2>/dev/null | head -n 1)
      [ -z "$merges" ] || full_hits+="FULL: merge commit ${merges:0:12} in the range with $PROD_LINES production lines (merge or sync PR)"$'\n'
    fi
  fi
  if [ -n "$full_hits" ]; then
    TIER_COMPUTED=FULL
    REASONS=${full_hits%$'\n'}
    return 0
  fi
  if [ "$all_docs" -eq 1 ]; then
    direct_rule="docs-only"
  elif [ "$all_tests" -eq 1 ]; then
    direct_rule="tests-only"
  elif [ "$PROD_LINES" -lt "$DIRECT_LINES" ] && [ -z "$shared" ]; then
    direct_rule="$PROD_LINES production lines (under $DIRECT_LINES) outside shared libraries"
  fi
  if [ -z "$direct_rule" ]; then
    TIER_COMPUTED=LIGHT
    if [ -n "$shared" ] && [ "$PROD_LINES" -lt "$DIRECT_LINES" ]; then
      REASONS="LIGHT: $PROD_LINES production lines, but a shared library or BFF path changed: $shared"
    else
      REASONS="LIGHT: $PROD_LINES production lines, no FULL rule fired, and the diff is not docs-only, tests-only, or under $DIRECT_LINES lines"
    fi
  elif [ "$TARGET_CI" = yes ]; then
    TIER_COMPUTED=DIRECT
    REASONS="DIRECT: $direct_rule, and the target branch runs CI on pull requests"
  else
    TIER_COMPUTED=LIGHT
    REASONS="LIGHT: $direct_rule, but the target branch is not known to run CI on pull requests (--target-ci yes asserts that it does)"
  fi
  return 0
}

rc=0
classify "$BASE_SHA" "$HEAD_SHA" three || rc=$?
case $rc in
  0) ;;
  3) die "no changed paths between $BASE and $HEAD_REV" ;;
  *) die "cannot diff $BASE...$HEAD_REV" ;;
esac
TIER=$TIER_COMPUTED
if [ -n "$EXPECTED" ] && [ "$(tier_rank "$EXPECTED")" -gt "$(tier_rank "$TIER_COMPUTED")" ]; then
  TIER=$EXPECTED
  REASONS+=$'\n'"$EXPECTED: the task started at $EXPECTED, and a tier never falls after intake"
fi
printf 'tier: %s\n' "$TIER"
printf 'computed: %s\n' "$TIER_COMPUTED"
if [ -n "$EXPECTED" ]; then
  printf 'expected: %s\n' "$EXPECTED"
  if [ "$(tier_rank "$TIER_COMPUTED")" -gt "$(tier_rank "$EXPECTED")" ]; then
    printf 'rose: yes\n'
  else
    printf 'rose: no\n'
  fi
fi
printf 'production-lines: %s\n' "$PROD_LINES"
printf 'changed-lines: %s\n' "$CHANGED_LINES"
printf 'changed-files: %s\n' "$FILES"
printf '%s\n' "$REASONS" | sed 's/^/reason: /'
printf 'bundle-limits: slices<=%s changed-lines<=%s\n' "$BUNDLE_SLICES" "$BUNDLE_LINES"

[ "$BUNDLE_SET" -eq 1 ] || exit 0

COMBINED_LINES=$CHANGED_LINES
bundle_reasons=
n=0
prev=$BASE_SHA
shape=three
IFS=',' read -r -a SLICES <<EOF
$BUNDLE
EOF
for slice in "${SLICES[@]}"; do
  n=$((n + 1))
  sha=$(resolve "$slice") || die "cannot resolve bundle slice $n: $slice"
  if [ "$n" -gt 1 ] && ! git -C "$REPO" merge-base --is-ancestor "$prev" "$sha"; then
    bundle_reasons+="slice $n ($slice) does not build on slice $((n - 1)); a bundle is one linear stack"$'\n'
  fi
  rc=0
  classify "$prev" "$sha" "$shape" || rc=$?
  case $rc in
    0) printf 'bundle-slice: %s %s tier=%s changed-lines=%s\n' "$n" "${sha:0:12}" "$TIER_COMPUTED" "$CHANGED_LINES"
       [ "$TIER_COMPUTED" = FULL ] || bundle_reasons+="slice $n is $TIER_COMPUTED on its own; only work that is FULL anyway may be bundled"$'\n' ;;
    3) printf 'bundle-slice: %s %s tier=none changed-lines=0\n' "$n" "${sha:0:12}"
       bundle_reasons+="slice $n changes nothing"$'\n' ;;
    *) die "cannot diff bundle slice $n" ;;
  esac
  prev=$sha
  shape=two
done
if ! git -C "$REPO" merge-base --is-ancestor "$prev" "$HEAD_SHA"; then
  bundle_reasons+="the last slice is not contained in $HEAD_REV, so the combined branch is not this stack"$'\n'
fi
if [ "$n" -gt "$BUNDLE_SLICES" ]; then
  bundle_reasons+="$n slices exceed the limit of $BUNDLE_SLICES"$'\n'
fi
if [ "$COMBINED_LINES" -gt "$BUNDLE_LINES" ]; then
  bundle_reasons+="$COMBINED_LINES combined changed lines exceed the limit of $BUNDLE_LINES"$'\n'
fi
if [ -z "$bundle_reasons" ]; then
  printf 'bundle: allowed\n'
  printf 'bundle-reason: %s FULL slices and %s combined changed lines are within the limits\n' "$n" "$COMBINED_LINES"
else
  printf 'bundle: refused\n'
  printf '%s' "$bundle_reasons" | sed 's/^/bundle-reason: /'
  printf 'bundle-reason: ship each slice as its own PR under its own tier\n'
fi
exit 0
