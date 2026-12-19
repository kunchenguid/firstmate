#!/usr/bin/env bash
# Tests for bin/fm-merge-review.sh: the worker-run two-model merge review and
# the deterministic receipt check a supervisor and bin/fm-pr-merge.sh read.
#
# The reviewer tools are stand-ins on PATH that answer the way each real tool
# does (claude: .result and .modelUsage; grok: .text and .modelUsage; agy:
# .status and .response with no model), so these cases pin the script's own
# logic. tests/fm-merge-review-live.test.sh checks the real tools.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

MERGE_REVIEW="$ROOT/bin/fm-merge-review.sh"
TMP_ROOT=$(fm_test_tmproot fm-merge-review-tests)
PR_URL=https://github.com/example/repo/pull/7
OTHER_HEAD=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

# One stand-in serves all three reviewer tools; its name selects the answer
# shape. Each call appends "<cwd>|<arguments>" to <stub>/<tool>.calls and
# records what the reviewer could see in its working directory. The behavior
# is read from <stub>/<tool>.mode (default approve) and the reported model
# from <stub>/<tool>.model (default: the requested model plus a suffix).
# In approve mode <stub>/<tool>.review, when present, supplies the finding
# lines and the verdict line that follow the prose, with @HEAD@ for the head.
# A review call also leaves its prompt in <stub>/<tool>.prompt, whether it was
# given prior findings and a delta in <stub>/<tool>.given, and a copy of each
# one it was given in <stub>/<tool>.prior and .delta. A council call (the
# prompt asks for a "COUNCIL: DONE" line) is logged to
# <stub>/<tool>.council-calls instead, leaves .council-prompt,
# .council-findings and .council-reviews, and answers from
# <stub>/<tool>.council, or with no disposition when that file is absent.
write_reviewer_stub() {  # <fakebin> <tool>
  cat > "$1/$2" <<'SH'
#!/usr/bin/env bash
tool=${0##*/}
stub=$FM_TEST_REVIEW_STUB
case "${1:-}" in
  --version) printf '%s 9.9.9 (stand-in)\n' "$tool"; exit 0 ;;
esac
prompt='' model='' prev=''
for arg in "$@"; do
  case "$prev" in
    -p) [ "$tool" != agy ] || prompt=$arg ;;
    --prompt-file) prompt=$(cat "$arg") ;;
    --model | -m) model=$arg ;;
  esac
  prev=$arg
done
[ "$tool" != claude ] || prompt=$(cat)
head=$(printf '%s\n' "$prompt" | sed -n 's/^Head commit under review: //p' | head -1)
reported=$(cat "$stub/$tool.model" 2>/dev/null || echo "$model-build")
# <stub>/<tool>.tokens holds "<input> <output> <cache-read>" to report usage.
usage='{}'
if [ -f "$stub/$tool.tokens" ]; then
  read -r t_in t_out t_cache < "$stub/$tool.tokens"
  usage=$(jq -n --argjson i "$t_in" --argjson o "$t_out" --argjson c "$t_cache" \
    '{inputTokens: $i, outputTokens: $o, cacheReadInputTokens: $c}')
fi
answer() {
  # <stub>/<tool>.usage holds a top-level snake_case usage object, reported
  # beside a model entry that carries no token counts.
  if [ -f "$stub/$tool.usage" ]; then
    jq -n --arg t "$1" --arg m "$reported" --slurpfile u "$stub/$tool.usage" \
      '{result: $t, is_error: false, modelUsage: {($m): {}}, usage: $u[0]}'
    return 0
  fi
  case "$tool" in
    claude) jq -n --arg t "$1" --arg m "$reported" --argjson u "$usage" '{result: $t, is_error: false, modelUsage: {($m): $u}}' ;;
    grok) jq -n --arg t "$1" --arg m "$reported" --argjson u "$usage" '{text: ("I will read the diff first." + $t), modelUsage: {($m): $u}}' ;;
    agy) jq -n --arg t "$1" '{status: "SUCCESS", response: $t, num_turns: 1}' ;;
  esac
}
if printf '%s\n' "$prompt" | grep -q '^COUNCIL: DONE '; then
  printf '%s\n' "$PWD" >> "$stub/$tool.council-calls"
  printf '%s\n' "$prompt" > "$stub/$tool.council-prompt"
  cp council-findings.md "$stub/$tool.council-findings"
  ls reviews > "$stub/$tool.council-reviews"
  text='I read each finding against diff.patch and the snapshot.'
  [ ! -f "$stub/$tool.council" ] || text="$text
$(sed "s/@HEAD@/$head/g" "$stub/$tool.council")"
  answer "$text"
  exit 0
fi
# One line per call: agy takes the multi-line prompt as an argument.
printf '%s|%s\n' "$PWD" "$(printf '%s' "$*" | tr '\n' ' ')" >> "$stub/$tool.calls"
printf '%s\n' "$prompt" > "$stub/$tool.prompt"
{
  [ -f prior-findings.md ] && echo prior=yes || echo prior=no
  [ -f delta.patch ] && echo delta=yes || echo delta=no
} > "$stub/$tool.given"
[ ! -f prior-findings.md ] || cp prior-findings.md "$stub/$tool.prior"
[ ! -f delta.patch ] || cp delta.patch "$stub/$tool.delta"
{
  [ -s diff.patch ] && echo diff=yes || echo diff=no
  [ -f snapshot/feature.txt ] && echo snapshot=yes || echo snapshot=no
  git rev-parse --git-dir >/dev/null 2>&1 && echo repo=yes || echo repo=no
} > "$stub/$tool.saw"
printf '%s\n' "$prompt" > "$stub/$tool.prompt"
[ ! -f snapshot/feature.txt ] || cp snapshot/feature.txt "$stub/$tool.feature"
[ ! -f snapshot/README.md ] || cp snapshot/README.md "$stub/$tool.readme"
if [ -e "$stub/$tool.wait" ]; then
  printf '%s\n' "$$" > "$stub/$tool.pid"
  : > "$stub/$tool.waiting"
  while [ -e "$stub/$tool.wait" ]; do sleep 0.1; done
fi
mode=$(cat "$stub/$tool.mode" 2>/dev/null || echo approve)
body='Summary: the change adds one feature file and nothing else.
Files read: diff.patch, snapshot/feature.txt, snapshot/README.md.
Findings: none that block. The file is plain text, nothing executes it, and no test or document contradicts it.
This stand-in review is long enough to be more than a bare verdict line for the receipt floor.'
# <stub>/<tool>.extra is added to the review before its verdict line, and
# <stub>/<tool>.close holds the vote for every open finding the prompt lists.
if [ -f "$stub/$tool.extra" ]; then
  body="$body
$(cat "$stub/$tool.extra")"
fi
if [ -f "$stub/$tool.close" ]; then
  for id in $(printf '%s\n' "$prompt" | sed -n '/^<open-findings>$/,/^<\/open-findings>$/s/^\(F[0-9]*\) | .*/\1/p'); do
    body="$body
CLOSURE: $id | $(cat "$stub/$tool.close") | feature.txt:1"
  done
fi
case "$mode" in
  approve) text="$body
VERDICT: APPROVE $head" ;;
  nonblocking) text="$body
NON-BLOCKING: feature.txt has no trailing newline policy.
**VERDICT: APPROVE-WITH-NONBLOCKING $head**" ;;
  block) text="$body
BLOCKING: feature.txt:1 breaks the reader.
VERDICT: BLOCK $head" ;;
  bare) text="VERDICT: APPROVE $head" ;;
  wrong-head) text="$body
VERDICT: APPROVE aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ;;
  no-verdict) text="$body
I approve this change." ;;
  fail) echo "stand-in $tool failure" >&2; exit 3 ;;
esac
if [ "$mode" = approve ] && [ -f "$stub/$tool.review" ]; then
  text="$body
$(sed "s/@HEAD@/$head/g" "$stub/$tool.review")"
fi
answer "$text"
SH
  chmod +x "$1/$2"
}

# A stand-in gh that answers `gh pr comment <url> --body-file <file>` with a
# comment URL, or fails when <stub>/gh.fail exists.
write_gh_stub() {  # <fakebin>
  cat > "$1/gh" <<'SH'
#!/usr/bin/env bash
stub=$FM_TEST_REVIEW_STUB
printf '%s\n' "$*" >> "$stub/gh.calls"
[ ! -e "$stub/gh.fail" ] || exit 1
if [ -e "$stub/gh.fail-block" ] && grep -q "VERDICT: BLOCK " "$5"; then
  exit 1
fi
[ "$1 $2" = "pr comment" ] || exit 1
n=$(wc -l < "$stub/gh.calls" | tr -d ' ')
cp "$5" "$stub/gh.body.$n"
printf '%s#issuecomment-%s\n' "$3" "$n"
SH
  chmod +x "$1/gh"
}

# A stand-in for AgentKit's `ak council run --card <card> --council-config
# <roster> [--context <file>]... --out <record>`. It keeps AgentKit's contract:
# a card needs an id, two or more options and an approving option among them,
# and the roster must be a readable file; a record is written to --out for
# every outcome; the exit status is 0 for approve and decline, 1 for escalate
# and refused, and 2 for a usage error. A record lists the two primary seats,
# and the veto seat only when it was asked, as AgentKit does.
# Each call appends "<cwd>|<roster>" to <stub>/ak.calls and leaves the card in
# <stub>/ak.card and the context arguments in <stub>/ak.context. The outcome is
# read from <stub>/ak.outcome (default approve): approve, decline, escalate
# (the primary seats disagree), veto (the veto seat chose the other option),
# veto-unavailable (the veto seat gave no answer), unavailable (a primary seat
# gave no answer), late (an approving record, then the exit status of a call
# stopped at its time limit), approve-missing-veto (an approving record without
# the veto seat), refused, or usage. No model is called.
write_ak_stub() {  # <fakebin>
  cat > "$1/ak" <<'SH'
#!/usr/bin/env bash
stub=$FM_TEST_REVIEW_STUB
if [ "${1:-}" != council ] || [ "${2:-}" != run ]; then
  echo "stand-in ak: unexpected command: $*" >&2
  exit 2
fi
shift 2
card='' out='' roster='' prev=''
: > "$stub/ak.context"
for arg in "$@"; do
  case "$prev" in
    --card) card=$arg ;;
    --out) out=$arg ;;
    --council-config) roster=$arg ;;
    --context)
      printf '%s\n' "$arg" >> "$stub/ak.context"
      [ -f "$arg" ] || { echo "stand-in ak: cannot read context $arg" >&2; exit 2; }
      ;;
  esac
  prev=$arg
done
printf '%s|%s\n' "$PWD" "$roster" >> "$stub/ak.calls"
[ -f "$roster" ] || { echo "stand-in ak: cannot read the roster $roster" >&2; exit 2; }
jq -e '(.id | test("^[a-z0-9][a-z0-9-]*$")) and (.question | length > 0) and
  (.options | length >= 2 and (unique | length) == length) and (.approve as $a | .options | index($a) != null)' \
  "$card" >/dev/null || { echo "stand-in ak: the card is not valid" >&2; exit 2; }
cp "$card" "$stub/ak.card"
record() {  # <outcome> <choice-json> <card-json> <primary-choices-json> [veto-choice-json]
  jq -n --arg outcome "$1" --argjson choice "$2" --argjson card "$3" --argjson primary "$4" \
    --argjson veto "${5:-false}" --arg asked "${5+yes}" '
    {schema: "council-record", schema_version: 1, at: "2026-01-01T00:00:00.000Z", card: $card,
     payload: {sha256: "0", bytes: 0, context: []},
     seats: (($primary | to_entries | map({role: "primary", seat: ("primary-" + ((.key + 1) | tostring)), choice: .value})) +
       (if $asked == "yes" then [{role: "veto", seat: "veto", choice: $veto}] else [] end)),
     outcome: $outcome, choice: $choice,
     causes: [], grants: [], note: "This record grants no authority."}' > "$out"
  printf 'council %s: %s\n' "$1" "$out"
}
yes=$(jq '.approve' "$card")
no=$(jq '(.options - [.approve])[0]' "$card")
case "$(cat "$stub/ak.outcome" 2>/dev/null || echo approve)" in
  approve) record approve "$yes" "$(cat "$card")" "[$yes, $yes]" "$yes" ;;
  decline) record decline "$no" "$(cat "$card")" "[$no, $no]" ;;
  escalate) record escalate null "$(cat "$card")" "[$yes, $no]"; exit 1 ;;
  veto) record escalate null "$(cat "$card")" "[$yes, $yes]" "$no"; exit 1 ;;
  veto-unavailable) record escalate null "$(cat "$card")" "[$yes, $yes]" null; exit 1 ;;
  unavailable) record escalate null "$(cat "$card")" "[$yes, null]"; exit 1 ;;
  late) record approve "$yes" "$(cat "$card")" "[$yes, $yes]" "$yes"; exit 124 ;;
  approve-missing-veto) record approve "$yes" "$(cat "$card")" "[$yes, $yes]" ;;
  refused) record refused null "$(jq '{id}' "$card")" '[]'; exit 1 ;;
  *) echo "stand-in ak: usage" >&2; exit 2 ;;
esac
SH
  chmod +x "$1/ak"
}

# quota-axi stand-in. The mode for a provider is read from
# $FM_TEST_REVIEW_STUB/quota.<provider>.mode, else quota.mode (default ok):
# ok, absent (notSetUp), exhausted (all_models at 0), model-exhausted (all_models
# at 50 and model:<quota.scope-model, default other-model> at 0), fail, or hang.
# Each call appends its arguments to quota.calls.
write_quota_stub() {  # <fakebin>
  cat > "$1/quota-axi" <<'SH'
#!/usr/bin/env bash
stub=$FM_TEST_REVIEW_STUB
printf '%s\n' "$*" >> "$stub/quota.calls"
p=''
prev=''
for arg in "$@"; do [ "$prev" = --provider ] && p=$arg; prev=$arg; done
mode=$(cat "$stub/quota.$p.mode" 2>/dev/null || cat "$stub/quota.mode" 2>/dev/null || echo ok)
scope_model=$(cat "$stub/quota.scope-model" 2>/dev/null || echo other-model)
scopes() {  # <all-models-percent> [<model> <percent>]
  printf '{"schemaVersion":5,"providers":[{"provider":"%s","notSetUp":null,"quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":%s}' "$p" "$1"
  [ "$#" -lt 3 ] || printf ',{"scope":"model:%s","status":"known","effectivePercentRemaining":%s}' "$2" "$3"
  printf ']}}]}\n'
}
agy_groups() {  # <gemini-percent> <claude_gpt-percent>: all_models holds their minimum
  printf '{"schemaVersion":5,"providers":[{"provider":"%s","quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":0},{"scope":"model:gemini","status":"known","effectivePercentRemaining":%s},{"scope":"model:claude_gpt","status":"known","effectivePercentRemaining":%s}]}}]}\n' "$p" "$1" "$2"
}
case "$mode" in
  fail) echo "quota unavailable" >&2; exit 1 ;;
  hang) sleep 30 ;;
  absent) printf '{"providers":[{"provider":"%s","notSetUp":true}]}\n' "$p" ;;
  exhausted) scopes 0 ;;
  model-exhausted) scopes 50 "$scope_model" 0 ;;
  agy-gemini-left) agy_groups 60 0 ;;
  agy-gemini-empty) agy_groups 0 60 ;;
  other-account-exhausted)
    printf '{"schemaVersion":6,"providers":[{"provider":"%s","accountKey":"work","quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":0}]}},{"provider":"%s","accountKey":"default","quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":50}]}}]}\n' "$p" "$p" ;;
  *) scopes 50 ;;
esac
SH
  chmod +x "$1/quota-axi"
}

# Build one case: a home, a repository with a base commit on origin/main and a
# head commit that adds feature.txt, and the stand-in tools.
# Sets CASE, HOME_DIR, REPO, HEAD_SHA, STUB, FAKEBIN.
make_case() {  # <name> [config-line]...
  local name=$1
  shift
  CASE="$TMP_ROOT/$name"
  HOME_DIR="$CASE/home"
  REPO="$CASE/repo"
  STUB="$CASE/stub"
  FAKEBIN=$(fm_fakebin "$CASE")
  mkdir -p "$HOME_DIR/config" "$HOME_DIR/data" "$STUB"
  fm_git_init_commit "$REPO"
  git -C "$REPO" update-ref refs/remotes/origin/main "$(git -C "$REPO" rev-parse HEAD)"
  git -C "$REPO" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  printf 'the feature\n' > "$REPO/feature.txt"
  git -C "$REPO" add feature.txt
  git -C "$REPO" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm feature
  HEAD_SHA=$(git -C "$REPO" rev-parse HEAD)
  write_reviewer_stub "$FAKEBIN" claude
  write_reviewer_stub "$FAKEBIN" agy
  write_reviewer_stub "$FAKEBIN" grok
  write_gh_stub "$FAKEBIN"
  # Every case has the stand-in, so no test can reach an installed ak.
  write_ak_stub "$FAKEBIN"
  write_quota_stub "$FAKEBIN"
  if [ "$#" -gt 0 ]; then
    printf '%s\n' "$@" > "$HOME_DIR/config/merge-review"
  fi
}

TWO_SEATS=('seat=anthropic:claude:claude-test-1' 'seat=google:agy:gemini-test-high')
THREE_SEATS=('seat=anthropic:claude:claude-test-1' 'seat=google:agy:gemini-test-high' 'spare=xai:grok:grok-test')

# Run the script as a spawned worker would. Output lands in $CASE/stdout and
# $CASE/stderr; the exit status is returned.
run_review() {
  FM_HOME="$HOME_DIR" FM_ROOT_OVERRIDE="$ROOT" FM_TASK_ID=review-w1 \
    FM_TEST_REVIEW_STUB="$STUB" PATH="$FAKEBIN:$PATH" \
    "$MERGE_REVIEW" "$@" > "$CASE/stdout" 2> "$CASE/stderr"
}

# Run it as a supervisor session would: no worker marker.
run_supervisor() {
  env -u FM_TASK_ID FM_HOME="$HOME_DIR" FM_ROOT_OVERRIDE="$ROOT" \
    FM_TEST_REVIEW_STUB="$STUB" PATH="$FAKEBIN:$PATH" \
    "$MERGE_REVIEW" "$@" > "$CASE/stdout" 2> "$CASE/stderr"
}

store_dir() {
  printf '%s/data/merge-review/github/github.com/example/repo/7/%s\n' "$HOME_DIR" "$HEAD_SHA"
}

calls() {  # <tool>
  if [ -f "$STUB/$1.calls" ]; then
    wc -l < "$STUB/$1.calls" | tr -d ' '
  else
    echo 0
  fi
}

# assert_grep matches a fixed string; these match a basic regular expression,
# for a whole line of a findings listing or a patch.
assert_match() {  # <pattern> <file> <msg>
  grep -- "$1" "$2" >/dev/null || fail "$3"
}

assert_no_match() {  # <pattern> <file> <msg>
  ! grep -- "$1" "$2" >/dev/null || fail "$3"
}

test_two_families_approve_and_a_supervisor_reads_one_line() {
  local rc=0 store
  make_case approve "${TWO_SEATS[@]}"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "approve: run with two approving families ($(cat "$CASE/stderr"))"
  assert_grep "merge-review: approved head=$HEAD_SHA" "$CASE/stdout" "approve: run did not end with the approved line"
  store=$(store_dir)
  assert_present "$store/anthropic.claude.claude-test-1.receipt" "approve: the claude receipt is missing"
  assert_present "$store/google.agy.gemini-test-high.receipt" "approve: the agy receipt is missing"
  assert_grep "reported_model=claude-test-1-build" "$store/anthropic.claude.claude-test-1.receipt" \
    "approve: the receipt did not record the model the tool reported"
  assert_grep "identity=requested-accepted" "$store/google.agy.gemini-test-high.receipt" \
    "approve: the agy receipt did not state its identity basis"
  assert_grep "reviewer_task=review-w1" "$store/google.agy.gemini-test-high.receipt" \
    "approve: the receipt did not name the worker that ran the review"

  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 0 "$rc" "approve: a supervisor check of an approved head"
  assert_equals 1 "$(wc -l < "$CASE/stdout" | tr -d ' ')" "approve: check must print exactly one line"
  assert_grep "approvals=anthropic.claude.claude-test-1:APPROVE,google.agy.gemini-test-high:APPROVE" "$CASE/stdout" \
    "approve: the verdict line did not name both seats"
  pass "two approving reviews from two model families approve, and check prints one line"
}

test_run_refuses_in_a_supervisor_session() {
  local rc=0
  make_case supervisor "${TWO_SEATS[@]}"
  run_supervisor run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 2 "$rc" "supervisor: run without the worker marker"
  assert_grep "belongs in a background worker" "$CASE/stderr" "supervisor: the refusal did not say where run belongs"
  assert_equals 0 "$(calls claude)" "supervisor: a reviewer was called from a supervisor session"
  assert_equals 0 "$(calls agy)" "supervisor: a reviewer was called from a supervisor session"
  pass "run refuses outside a spawned worker and calls no reviewer"
}

test_reviewers_work_read_only_outside_every_repository() {
  local rc=0 cwd
  make_case sandbox "${THREE_SEATS[@]}"
  echo fail > "$STUB/agy.mode"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "sandbox: claude and the grok spare approve ($(cat "$CASE/stdout"))"
  for tool in claude agy grok; do
    assert_equals "diff=yes snapshot=yes repo=no" "$(tr '\n' ' ' < "$STUB/$tool.saw" | sed 's/ $//')" \
      "sandbox: $tool did not get the diff and the head snapshot outside a repository"
    cwd=$(head -1 "$STUB/$tool.calls" | cut -d'|' -f1)
    case "$cwd" in
      "$HOME_DIR"* | "$REPO"*) fail "sandbox: $tool ran inside the home or the repository: $cwd" ;;
    esac
    assert_absent "$cwd" "sandbox: the temporary review directory outlived the run"
  done
  assert_grep "--tools Read,Grep,Glob" "$STUB/claude.calls" "sandbox: claude was not limited to read tools"
  assert_grep "--mode plan" "$STUB/agy.calls" "sandbox: agy was not run in plan mode"
  assert_grep "--permission-mode plan" "$STUB/grok.calls" "sandbox: grok was not run in plan mode"
  pass "each reviewer gets the diff and head snapshot in a temporary directory with read-only flags"
}

test_one_block_blocks_and_a_rerun_keeps_it() {
  local rc=0
  make_case block "${THREE_SEATS[@]}"
  echo block > "$STUB/agy.mode"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 1 "$rc" "block: run with one blocking seat"
  assert_grep "merge-review: blocked head=$HEAD_SHA" "$CASE/stdout" "block: the verdict line is not blocked"
  assert_grep "blocks=google.agy.gemini-test-high" "$CASE/stdout" "block: the dissenting seat is not named"
  assert_equals 0 "$(calls grok)" "block: the spare was called to outvote a dissent"

  echo approve > "$STUB/agy.mode"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 1 "$rc" "block: a rerun at the same head"
  assert_equals 1 "$(calls agy)" "block: the blocking seat was called again at the same head"
  assert_equals 1 "$(calls claude)" "block: the approving seat was called again at the same head"
  assert_grep "merge-review: blocked" "$CASE/stdout" "block: a rerun dropped the dissent"
  pass "one BLOCK blocks despite an approval, the spare stays out, and a rerun cannot replace it"
}

test_a_changed_head_has_no_reviews() {
  local rc=0
  make_case moved "${TWO_SEATS[@]}"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || fail "moved: the first run did not approve"
  run_supervisor check "$PR_URL" --head "$OTHER_HEAD" || rc=$?
  expect_code 1 "$rc" "moved: check at another head"
  assert_grep "merge-review: incomplete head=$OTHER_HEAD" "$CASE/stdout" "moved: another head was not incomplete"

  # A receipt copied to the new head still names the old one.
  rc=0
  mkdir -p "$(dirname "$(store_dir)")/$OTHER_HEAD"
  cp "$(store_dir)"/* "$(dirname "$(store_dir)")/$OTHER_HEAD/"
  run_supervisor check "$PR_URL" --head "$OTHER_HEAD" || rc=$?
  expect_code 1 "$rc" "moved: copied receipts at another head"
  assert_grep "the receipt names another head" "$CASE/stdout" "moved: a copied receipt was not refused"
  pass "a changed head is incomplete, and receipts copied from the old head do not count"
}

test_one_family_twice_counts_once() {
  local rc=0
  make_case family 'seat=anthropic:claude:claude-test-1' 'seat=anthropic:agy:gemini-test-high' 'spare=xai:grok:grok-test'
  echo fail > "$STUB/grok.mode"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 1 "$rc" "family: two approvals from one declared family"
  assert_grep "merge-review: incomplete" "$CASE/stdout" "family: one family approved a merge"
  assert_grep "one model family" "$CASE/stdout" "family: the reason did not name the family rule"
  assert_equals 1 "$(calls grok)" "family: the spare was not tried for the missing second family"

  make_case family-config 'seat=anthropic:claude:claude-test-1' 'seat=anthropic:agy:gemini-test-high'
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 2 "$rc" "family: a config with one family"
  assert_equals 0 "$(calls claude)" "family: a one-family config still called a reviewer"
  pass "two reviews from one model family count as one"
}

test_a_wrong_reported_model_leaves_no_receipt_and_the_spare_steps_in() {
  local rc=0 store
  make_case identity "${THREE_SEATS[@]}"
  echo some-other-model > "$STUB/claude.model"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "identity: agy and the spare approve ($(cat "$CASE/stdout"))"
  store=$(store_dir)
  assert_absent "$store/anthropic.claude.claude-test-1.receipt" "identity: a mismatched model still got a receipt"
  assert_grep "not the requested claude-test-1" "$CASE/stdout" "identity: the mismatch was not reported"
  ls "$store"/anthropic.claude.claude-test-1.failed.* >/dev/null 2>&1 \
    || fail "identity: the failed attempt left no record"
  assert_grep "approvals=google.agy.gemini-test-high:APPROVE,xai.grok.grok-test:APPROVE" "$CASE/stdout" \
    "identity: the spare did not supply the second family"
  pass "a tool that reports another model leaves no receipt, and the spare supplies the second family"
}

test_placeholder_reviews_never_count() {
  local rc mode
  for mode in bare wrong-head no-verdict fail; do
    make_case "placeholder-$mode" "${TWO_SEATS[@]}"
    echo "$mode" > "$STUB/claude.mode"
    rc=0
    run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
    expect_code 1 "$rc" "placeholder-$mode: run"
    assert_absent "$(store_dir)/anthropic.claude.claude-test-1.receipt" "placeholder-$mode: the answer got a receipt"
    assert_grep "merge-review: incomplete" "$CASE/stdout" "placeholder-$mode: the head was not incomplete"
  done
  # An invalid attempt is not a dissent, so the seat may answer again.
  echo approve > "$STUB/claude.mode"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "placeholder: a retry after a failed call"
  assert_equals 1 "$(calls agy)" "placeholder: the seat that already reviewed was called again"
  pass "a bare verdict, another commit's verdict, a missing verdict, and a failed call leave no receipt"
}

test_nonblocking_approval_counts_and_is_named() {
  local rc=0
  make_case nonblocking "${TWO_SEATS[@]}"
  echo nonblocking > "$STUB/claude.mode"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "nonblocking: run"
  assert_grep "anthropic.claude.claude-test-1:APPROVE-WITH-NONBLOCKING" "$CASE/stdout" \
    "nonblocking: the verdict line lost the non-blocking findings marker"
  pass "an approval with non-blocking findings approves and stays visible in the verdict line"
}

test_tampered_receipts_do_not_count() {
  local rc store
  make_case tamper "${TWO_SEATS[@]}"
  echo block > "$STUB/agy.mode"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" && fail "tamper: a blocked run exited 0"
  store=$(store_dir)

  # Flip the recorded verdict without touching the review text.
  sed 's/^verdict=BLOCK$/verdict=APPROVE/' "$store/google.agy.gemini-test-high.receipt" > "$CASE/r" \
    && cp "$CASE/r" "$store/google.agy.gemini-test-high.receipt"
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 1 "$rc" "tamper: a flipped receipt verdict"
  assert_grep "the receipt verdict is not the review verdict" "$CASE/stdout" "tamper: a flipped verdict was accepted"

  # Rewrite the review text itself.
  sed "s/^VERDICT: BLOCK /VERDICT: APPROVE /" "$store/google.agy.gemini-test-high.review.md" > "$CASE/r" \
    && cp "$CASE/r" "$store/google.agy.gemini-test-high.review.md"
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 1 "$rc" "tamper: an edited review"
  assert_grep "the review text changed after the receipt" "$CASE/stdout" "tamper: an edited review was accepted"

  # Remove the diff the other seat reviewed.
  rm -f "$store"/diff.*.patch
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 1 "$rc" "tamper: a missing diff"
  assert_grep "the diff is missing or changed" "$CASE/stdout" "tamper: a receipt without its diff was accepted"
  pass "a flipped verdict, an edited review, and a missing diff each void the receipt"
}

test_a_receipt_counts_only_while_its_seat_is_declared() {
  local rc=0
  make_case undeclared "${TWO_SEATS[@]}"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || fail "undeclared: the first run did not approve"
  printf '%s\n' 'seat=anthropic:claude:claude-test-1' 'seat=google:agy:gemini-other' > "$HOME_DIR/config/merge-review"
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 1 "$rc" "undeclared: check after the seat left the config"
  assert_grep "the seat is not declared in config/merge-review" "$CASE/stdout" "undeclared: a removed seat still counted"
  pass "a receipt stops counting when config/merge-review no longer declares its seat"
}

test_posting_is_off_by_default_and_required_when_on() {
  local rc=0 store
  make_case post-off "${TWO_SEATS[@]}"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || fail "post-off: run did not approve"
  assert_equals 0 "$(calls gh)" "post-off: a review was posted without post=on"

  make_case post-on "${TWO_SEATS[@]}" 'post=on'
  : > "$STUB/gh.fail"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 1 "$rc" "post-on: run while the forge refuses comments"
  assert_grep "the review is not posted on the pull request" "$CASE/stdout" "post-on: an unposted review counted"

  rm -f "$STUB/gh.fail"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "post-on: a rerun once the forge accepts comments ($(cat "$CASE/stdout"))"
  assert_equals 1 "$(calls claude)" "post-on: posting a stored review called the model again"
  store=$(store_dir)
  assert_grep "posted=$PR_URL#issuecomment-" "$store/anthropic.claude.claude-test-1.receipt" \
    "post-on: the comment URL was not recorded"
  assert_grep "Merge review at head $HEAD_SHA" "$STUB/gh.body.3" "post-on: the comment does not name the head"
  assert_grep "VERDICT: APPROVE $HEAD_SHA" "$STUB/gh.body.3" "post-on: the comment does not carry the review"
  pass "reviews are posted only with post=on, and then count only with the comment URL"
}

test_unposted_block_cannot_be_outvoted_or_replaced() {
  local rc=0
  make_case post-block "${TWO_SEATS[@]}" 'seat=xai:grok:grok-test' 'post=on'
  echo block > "$STUB/agy.mode"
  : > "$STUB/gh.fail-block"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 1 "$rc" "post-block: two posted approvals cannot outvote an unposted block"
  assert_grep "merge-review: blocked head=$HEAD_SHA" "$CASE/stdout" "post-block: the unposted block was discarded"
  assert_grep "blocks=google.agy.gemini-test-high" "$CASE/stdout" "post-block: the dissenting seat is missing"
  assert_grep "approvals=anthropic.claude.claude-test-1:APPROVE,xai.grok.grok-test:APPROVE" "$CASE/stdout" \
    "post-block: both posted approvals must be present to exercise the bypass"

  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 1 "$rc" "post-block: the supervisor must block too"
  assert_grep "merge-review: blocked" "$CASE/stdout" "post-block: supervisor discarded the unposted block"

  echo approve > "$STUB/agy.mode"
  rm -f "$STUB/gh.fail-block"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 1 "$rc" "post-block: publishing the stored block must not replace it"
  assert_equals 1 "$(calls agy)" "post-block: the blocking reviewer was called again"
  assert_grep "merge-review: blocked" "$CASE/stdout" "post-block: retry lost the block"
  assert_grep "posted=$PR_URL#issuecomment-" "$(store_dir)/google.agy.gemini-test-high.receipt" \
    "post-block: the retry did not publish the stored block"
  pass "an unposted block defeats two posted approval families and survives publication retry"
}

test_damaged_dissent_never_approves_or_gets_replaced() {
  local mode receipt review rc
  for mode in review receipt missing-receipt unreadable-receipt unreadable-review; do
    make_case "damaged-$mode" "${TWO_SEATS[@]}" 'seat=xai:grok:grok-test'
    echo block > "$STUB/agy.mode"
    run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" && fail "damaged-$mode: initial BLOCK approved"
    receipt="$(store_dir)/google.agy.gemini-test-high.receipt"
    review="$(store_dir)/google.agy.gemini-test-high.review.md"
    case "$mode" in
      review) printf '\ncorrupted\n' >> "$review" ;;
      receipt) printf 'format=corrupted\n' > "$receipt" ;;
      missing-receipt) rm "$receipt" ;;
      unreadable-receipt) rm "$receipt"; ln -s "$CASE/absent" "$receipt" ;;
      unreadable-review) rm "$review"; ln -s "$CASE/absent" "$review" ;;
    esac
    rc=0
    run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
    expect_code 1 "$rc" "damaged-$mode: damaged dissent must not permit approval"
    assert_no_grep 'merge-review: approved' "$CASE/stdout" "damaged-$mode: check approved"

    echo approve > "$STUB/agy.mode"
    rc=0
    run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
    expect_code 1 "$rc" "damaged-$mode: rerun must keep damaged dissent fail-closed"
    assert_equals 1 "$(calls agy)" "damaged-$mode: rerun replaced the damaged dissent"
    assert_no_grep 'merge-review: approved' "$CASE/stdout" "damaged-$mode: rerun approved"
  done
  pass "corrupt, missing, and unreadable dissent never approves or gets rerolled"
}

test_check_waits_for_the_complete_review_batch() {
  local run_pid rc=0 i=0 store ready=0
  make_case active-batch "${TWO_SEATS[@]}" 'seat=xai:grok:grok-test'
  echo block > "$STUB/grok.mode"
  : > "$STUB/grok.wait"
  store=$(store_dir)
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" &
  run_pid=$!
  while [ "$i" -lt 300 ]; do
    if [ -f "$store/anthropic.claude.claude-test-1.receipt" ] &&
      [ -f "$store/google.agy.gemini-test-high.receipt" ] && [ -e "$STUB/grok.waiting" ]; then ready=1; break; fi
    sleep 0.1
    i=$((i + 1))
  done
  FM_HOME="$HOME_DIR" FM_ROOT_OVERRIDE="$ROOT" bash "$MERGE_REVIEW" check "$PR_URL" --head "$HEAD_SHA" \
    > "$CASE/early-check" 2>&1 || rc=$?
  # Release and reap the owned job before assertions can terminate the test.
  rm "$STUB/grok.wait"
  wait "$run_pid" && fail "active-batch: completed BLOCK approved"
  assert_equals 1 "$ready" "active-batch: two approvals and a pending third reviewer were not established"
  expect_code 1 "$rc" "active-batch: two fast approvals must wait for the pending third reviewer"
  assert_grep 'merge-review: incomplete' "$CASE/early-check" "active-batch: active batch approved"
  assert_grep 'merge-review: blocked' "$CASE/stdout" "active-batch: final dissent missing"
  pass "check cannot approve while a third seat in the active batch has not answered"
}

test_an_unfinished_batch_stays_incomplete_after_lock_cleanup() {
  local rc=0
  make_case unfinished "${TWO_SEATS[@]}"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || fail "unfinished: initial run did not approve"
  # An interrupted run clears its lock without finishing the batch.
  rm -f "$(store_dir)/.complete"
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 1 "$rc" "unfinished: receipts without a completed batch cannot approve"
  assert_grep 'merge-review: incomplete' "$CASE/stdout" "unfinished: cleared lock alone approved"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "unfinished: rerun can complete the batch using the stored reviews"
  assert_equals 1 "$(calls claude)" "unfinished: first valid review was rerolled"
  assert_equals 1 "$(calls agy)" "unfinished: second valid review was rerolled"
  pass "lock cleanup alone cannot approve an unfinished batch, and recovery retains valid reviews"
}

test_github_url_case_cannot_select_another_review() {
  local rc=0 alias=https://github.com/Example/Repo/pull/7
  make_case url-case "${TWO_SEATS[@]}"
  echo block > "$STUB/agy.mode"
  run_review run "$alias" --head "$HEAD_SHA" --repo "$REPO" && fail "url-case: initial dissent approved"
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 1 "$rc" "url-case: equivalent URL with stored dissent"
  assert_grep 'merge-review: blocked' "$CASE/stdout" "url-case: casing lost the stored dissent"
  echo approve > "$STUB/agy.mode"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 1 "$rc" "url-case: a case alias cannot reroll dissent"
  assert_equals 1 "$(calls agy)" "url-case: case alias selected a new review"
  pass "GitHub URL case aliases share the same dissent and cannot reroll it"
}

test_dangling_configuration_cannot_disable_the_gate() {
  local rc=0
  make_case dangling-config "${TWO_SEATS[@]}" 'require=*'
  rm "$HOME_DIR/config/merge-review"
  ln -s "$CASE/absent" "$HOME_DIR/config/merge-review"
  run_supervisor covers "$PR_URL" || rc=$?
  expect_code 2 "$rc" "dangling-config: unreadable symlink must be an error, not no requirement"
  assert_grep 'not a readable file' "$CASE/stderr" "dangling-config: refusal did not name the invalid config"
  pass "a dangling merge-review configuration symlink refuses instead of disabling the gate"
}

test_invalid_configuration_parent_cannot_disable_the_gate() {
  local rc=0
  make_case config-parent "${TWO_SEATS[@]}" 'require=*'
  rm "$HOME_DIR/config/merge-review"
  rmdir "$HOME_DIR/config"
  printf 'not a directory\n' > "$HOME_DIR/config"
  run_supervisor covers "$PR_URL" || rc=$?
  expect_code 2 "$rc" "config-parent: an invalid config directory cannot mean no gate"
  pass "an invalid configuration parent refuses instead of hiding the gate"
}

test_searchable_configuration_parent_needs_no_directory_listing() {
  local rc=0
  make_case config-searchable "${TWO_SEATS[@]}" 'require=*'
  chmod 111 "$HOME_DIR/config"
  run_supervisor covers "$PR_URL" || rc=$?
  chmod 700 "$HOME_DIR/config"
  expect_code 0 "$rc" "config-searchable: a readable config in a searchable directory must still work"
  pass "config lookup works without directory-listing permission"
}

test_interruption_stops_reviewers_before_unlocking() {
  local run_pid rc=0 i=0 ready=0 reviewer_pid='' state='' alive=0
  make_case interrupted "${TWO_SEATS[@]}"
  : > "$STUB/agy.wait"
  FM_HOME="$HOME_DIR" FM_ROOT_OVERRIDE="$ROOT" FM_TASK_ID=review-w1 \
    FM_TEST_REVIEW_STUB="$STUB" PATH="$FAKEBIN:$PATH" \
    bash "$MERGE_REVIEW" run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" > "$CASE/interrupted.out" 2>&1 &
  run_pid=$!
  while [ "$i" -lt 300 ]; do
    if [ -e "$STUB/agy.waiting" ]; then ready=1; break; fi
    sleep 0.1
    i=$((i + 1))
  done
  [ ! -f "$STUB/agy.pid" ] || reviewer_pid=$(cat "$STUB/agy.pid")
  kill -TERM "$run_pid" 2>/dev/null || true
  wait "$run_pid" || rc=$?
  if [ -n "$reviewer_pid" ]; then
    state=$(ps -o stat= -p "$reviewer_pid" 2>/dev/null | tr -d '[:space:]')
    case "$state" in '' | *Z*) ;; *) alive=1 ;; esac
  fi
  # Release the fixture even on the unfixed path before an assertion exits.
  rm -f "$STUB/agy.wait"
  if [ "$alive" -eq 1 ]; then
    kill -TERM "$reviewer_pid" 2>/dev/null || true
    sleep 0.2
  fi
  assert_equals 1 "$ready" "interrupted: reviewer barrier was not reached"
  expect_code 143 "$rc" "interrupted: run did not acknowledge TERM"
  assert_equals 0 "$alive" "interrupted: parent unlocked while a reviewer was still alive"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "interrupted: a clean recovery run must finish"
  pass "interrupted runs stop reviewer writers before releasing their lock, and recovery can finish"
}

test_publication_cannot_replace_a_review_recorded_during_the_call() {
  local receipt review raw run_pid rc=0 i=0 ready=0
  make_case immutable "${TWO_SEATS[@]}"
  echo block > "$STUB/agy.mode"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" && fail "immutable: initial dissent approved"
  receipt="$(store_dir)/google.agy.gemini-test-high.receipt"
  review="$(store_dir)/google.agy.gemini-test-high.review.md"
  raw="$(store_dir)/google.agy.gemini-test-high.raw.json"
  mv "$receipt" "$CASE/saved.receipt"
  mv "$review" "$CASE/saved.review"
  mv "$raw" "$CASE/saved.raw"
  echo approve > "$STUB/agy.mode"
  : > "$STUB/agy.wait"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" &
  run_pid=$!
  while [ "$i" -lt 300 ]; do
    if [ -e "$STUB/agy.waiting" ]; then ready=1; break; fi
    sleep 0.1
    i=$((i + 1))
  done
  # Simulate a concurrent valid dissent arriving after the model call began.
  cp "$CASE/saved.review" "$review"
  cp "$CASE/saved.raw" "$raw"
  cp "$CASE/saved.receipt" "$receipt"
  rm "$STUB/agy.wait"
  wait "$run_pid" || rc=$?
  assert_equals 1 "$ready" "immutable: concurrent call did not reach the barrier"
  expect_code 1 "$rc" "immutable: concurrent publication must not replace recorded dissent"
  assert_grep 'merge-review: blocked' "$CASE/stdout" "immutable: existing BLOCK was overwritten"
  assert_grep "VERDICT: BLOCK $HEAD_SHA" "$review" "immutable: blocking review text was overwritten"
  pass "a model call cannot overwrite a valid dissent recorded while it was running"
}

test_a_replaced_run_cannot_complete_or_unlock_its_successor() {
  local run_pid i=0 ready=0 rc=0 kept=0 completed=0 store
  make_case generation-owner "${TWO_SEATS[@]}" 'seat=xai:grok:grok-test'
  : > "$STUB/grok.wait"
  store=$(store_dir)
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" &
  run_pid=$!
  while [ "$i" -lt 300 ]; do
    if [ -f "$store/anthropic.claude.claude-test-1.receipt" ] &&
      [ -f "$store/google.agy.gemini-test-high.receipt" ] && [ -e "$STUB/grok.waiting" ]; then ready=1; break; fi
    sleep 0.1; i=$((i + 1))
  done
  mv "$store/.run.lock" "$CASE/previous-lock"
  mkdir "$store/.run.lock"
  printf '%s\n' "$$" > "$store/.run.lock/pid"
  printf 'successor-generation\n' > "$store/.run.lock/generation"
  rm "$STUB/grok.wait"
  wait "$run_pid" || rc=$?
  [ ! -d "$store/.run.lock" ] || kept=1
  [ ! -e "$store/.complete" ] || completed=1
  rm -rf "$store/.run.lock"
  assert_equals 1 "$ready" "generation-owner: active batch was not established"
  expect_code 2 "$rc" "generation-owner: a replaced run must refuse finalization"
  assert_equals 1 "$kept" "generation-owner: old finalizer removed its successor's lock"
  assert_equals 0 "$completed" "generation-owner: old finalizer marked an incomplete batch complete"
  pass "a replaced generation cannot complete the batch or remove its successor's lock"
}

test_stale_reclamation_is_serialized() {
  local holder_pid i=0 ready=0 rc=0 store dead_pid mode=${1:-stale}
  make_case "reclaim-owner-$mode" "${TWO_SEATS[@]}"
  store=$(store_dir)
  mkdir -p "$store"
  if [ "$mode" = stale ]; then
    mkdir "$store/.run.lock"
    sleep 0 & dead_pid=$!
    wait "$dead_pid"
    printf '%s\n' "$dead_pid" > "$store/.run.lock/pid"
  fi
  : > "$CASE/hold-reclaim"
  FM_HOME="$HOME_DIR" FM_ROOT_OVERRIDE="$ROOT" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$2" || exit 1
    : > "$3"
    while [ -e "$4" ]; do sleep 0.1; done
    fm_lock_release "$2"
  ' _ "$ROOT" "$store/.reclaim.lock" "$CASE/reclaim-ready" "$CASE/hold-reclaim" &
  holder_pid=$!
  while [ "$i" -lt 300 ]; do
    if [ -e "$CASE/reclaim-ready" ]; then ready=1; break; fi
    sleep 0.1; i=$((i + 1))
  done
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  rm "$CASE/hold-reclaim"
  wait "$holder_pid"
  assert_equals 1 "$ready" "reclaim-owner: competing reclamation was not established"
  expect_code 2 "$rc" "reclaim-owner: a competing reclaimer must refuse before touching the run"
  assert_equals 0 "$(calls claude)" "reclaim-owner: competing reclamation launched a reviewer"
  assert_equals 0 "$(calls agy)" "reclaim-owner: competing reclamation launched a reviewer"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "reclaim-owner: recovery must finish after the competing reclaimer releases"
  pass "stale-lock reclamation is serialized, and recovery proceeds once its owner releases"
}

test_check_rejects_a_batch_changed_after_receipt_enumeration() {
  local reader_pid reader_rc=0 writer_rc=0 i=0 ready=0
  make_case snapshot-race "${TWO_SEATS[@]}" 'seat=xai:grok:grok-test'
  echo fail > "$STUB/grok.mode"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || fail "snapshot-race: initial two-family approval failed"
  ln -s "$(command -v awk)" "$FAKEBIN/real-awk"
  cat > "$FAKEBIN/awk" <<'SH'
#!/usr/bin/env bash
stub=$FM_TEST_REVIEW_STUB
if [ "${2:-}" = k=format ] && [ -e "$stub/awk.wait" ] && [ ! -e "$stub/awk.waiting" ]; then
  : > "$stub/awk.waiting"
  while [ -e "$stub/awk.wait" ]; do sleep 0.1; done
fi
exec "$(dirname "$0")/real-awk" "$@"
SH
  chmod +x "$FAKEBIN/awk"
  : > "$STUB/awk.wait"
  FM_HOME="$HOME_DIR" FM_ROOT_OVERRIDE="$ROOT" FM_TEST_REVIEW_STUB="$STUB" PATH="$FAKEBIN:$PATH" \
    bash "$MERGE_REVIEW" check "$PR_URL" --head "$HEAD_SHA" > "$CASE/reader.out" 2> "$CASE/reader.err" &
  reader_pid=$!
  while [ "$i" -lt 300 ]; do
    if [ -e "$STUB/awk.waiting" ]; then ready=1; break; fi
    sleep 0.1; i=$((i + 1))
  done
  echo block > "$STUB/grok.mode"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || writer_rc=$?
  rm "$STUB/awk.wait"
  wait "$reader_pid" || reader_rc=$?
  assert_equals 1 "$ready" "snapshot-race: reader never reached the post-enumeration barrier"
  expect_code 1 "$writer_rc" "snapshot-race: new batch did not record its BLOCK"
  assert_grep 'merge-review: blocked' "$CASE/stdout" "snapshot-race: new dissent was not committed"
  expect_code 1 "$reader_rc" "snapshot-race: old enumeration cannot approve a completed newer batch"
  assert_no_grep 'merge-review: approved' "$CASE/reader.out" "snapshot-race: reader missed concurrent dissent"
  pass "check cannot approve when publication changes the completed batch after receipt enumeration"
}

test_fresh_acquisition_respects_the_reclamation_mutex() {
  test_stale_reclamation_is_serialized fresh
}

test_diff_includes_submodules_despite_git_configuration() {
  local old new receipt patch
  make_case diff-submodule "${TWO_SEATS[@]}"
  old=$(git -C "$REPO" rev-parse origin/main)
  new=$HEAD_SHA
  git -C "$REPO" update-index --add --cacheinfo "160000,$old,module"
  git -C "$REPO" commit -qm 'base submodule'
  git -C "$REPO" update-ref refs/remotes/origin/main HEAD
  git -C "$REPO" update-index --cacheinfo "160000,$new,module"
  printf 'ordinary change\n' >> "$REPO/feature.txt"
  git -C "$REPO" add feature.txt
  git -C "$REPO" commit -qm 'update submodule and ordinary file'
  HEAD_SHA=$(git -C "$REPO" rev-parse HEAD)
  git -C "$REPO" config diff.ignoreSubmodules all
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || fail "diff-submodule: review run failed"
  receipt="$(store_dir)/anthropic.claude.claude-test-1.receipt"
  patch="$(store_dir)/diff.$(sed -n 's/^diff_sha256=//p' "$receipt").patch"
  assert_grep "Subproject commit $new" "$patch" "diff-submodule: reviewer diff omitted the new gitlink"
  pass "review diff includes submodule changes despite diff.ignoreSubmodules=all"
}

test_diff_does_not_execute_external_or_text_conversion_tools() {
  local mode receipt patch
  for mode in external textconv; do
    make_case "diff-$mode" "${TWO_SEATS[@]}"
    cat > "$CASE/mask-diff" <<'SH'
#!/usr/bin/env bash
: > "$FM_TEST_REVIEW_STUB/converter-called"
printf 'masked content\n'
SH
    chmod +x "$CASE/mask-diff"
    if [ "$mode" = external ]; then
      git -C "$REPO" config diff.external "$CASE/mask-diff"
    else
      git -C "$REPO" config diff.mask.textconv "$CASE/mask-diff"
      printf '*.txt diff=mask\n' > "$REPO/.gitattributes"
      git -C "$REPO" add .gitattributes
      git -C "$REPO" commit -qm 'configure text conversion'
      HEAD_SHA=$(git -C "$REPO" rev-parse HEAD)
    fi
    run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || fail "diff-$mode: review run failed"
    assert_absent "$STUB/converter-called" "diff-$mode: review diff executed a configured converter"
    receipt="$(store_dir)/anthropic.claude.claude-test-1.receipt"
    patch="$(store_dir)/diff.$(sed -n 's/^diff_sha256=//p' "$receipt").patch"
    assert_grep '+the feature' "$patch" "diff-$mode: reviewer diff did not preserve the actual file change"
  done
  pass "review diff bypasses external diff and text conversion without hiding file content"
}

test_snapshot_preserves_committed_files_despite_archive_attributes() {
  local mode
  for mode in ignore subst; do
    make_case "archive-$mode" "${TWO_SEATS[@]}"
    # shellcheck disable=SC2016 # This Git placeholder must remain literal.
    printf 'literal $Format:%%H$\n' > "$REPO/README.md"
    if [ "$mode" = ignore ]; then printf 'feature.txt export-ignore\n' > "$REPO/.gitattributes";
    else printf 'README.md export-subst\n' > "$REPO/.gitattributes"; fi
    git -C "$REPO" add README.md .gitattributes
    git -C "$REPO" commit -qm 'archival attributes'
    HEAD_SHA=$(git -C "$REPO" rev-parse HEAD)
    run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || fail "archive-$mode: review run failed"
    assert_present "$STUB/claude.feature" "archive-$mode: snapshot omitted a committed file"
    assert_equals 'the feature' "$(cat "$STUB/claude.feature")" "archive-$mode: snapshot changed committed bytes"
    # shellcheck disable=SC2016 # Expected bytes must not undergo Git substitution.
    assert_equals 'literal $Format:%H$' "$(cat "$STUB/claude.readme")" "archive-$mode: snapshot applied export substitution"
  done
  pass "review snapshot ignores export-ignore and export-subst while preserving committed bytes"
}

test_local_replacement_refs_cannot_substitute_the_named_commit() {
  local tree replacement receipt patch
  make_case replace-commit "${TWO_SEATS[@]}"
  printf 'masked feature\n' > "$REPO/feature.txt"
  git -C "$REPO" add feature.txt
  tree=$(git -C "$REPO" write-tree)
  replacement=$(printf 'replacement commit\n' | git -C "$REPO" commit-tree "$tree" -p "$(git -C "$REPO" rev-parse origin/main)")
  git -C "$REPO" read-tree "$HEAD_SHA"
  printf 'the feature\n' > "$REPO/feature.txt"
  git -C "$REPO" replace "$HEAD_SHA" "$replacement"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || fail 'replace-commit: review run failed'
  receipt="$(store_dir)/anthropic.claude.claude-test-1.receipt"
  patch="$(store_dir)/diff.$(sed -n 's/^diff_sha256=//p' "$receipt").patch"
  assert_grep '+the feature' "$patch" 'replace-commit: diff used replacement content instead of the named commit'
  assert_equals 'the feature' "$(cat "$STUB/claude.feature")" 'replace-commit: snapshot used replacement content'
  pass "local replacement refs cannot substitute the review diff or snapshot for the named head"
}

test_snapshot_supports_sha256_object_repositories() {
  if ! git init --bare --quiet --object-format=sha256 "$TMP_ROOT/sha256-capability.git" > "$TMP_ROOT/sha256-probe.out" 2>&1; then
    pass "SHA-256 snapshot # SKIP installed Git cannot create SHA-256 repositories"
    return
  fi
  GIT_DEFAULT_HASH=sha256 make_case snapshot-sha256 "${TWO_SEATS[@]}"
  assert_equals 64 "${#HEAD_SHA}" "snapshot-sha256: fixture did not use SHA-256 objects"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || fail "snapshot-sha256: review could not read the SHA-256 source objects: $(cat "$CASE/stderr")"
  assert_equals 'the feature' "$(cat "$STUB/claude.feature")" "snapshot-sha256: snapshot changed committed bytes"
  pass "canonical snapshot reads SHA-256 source repositories without changing object format"
}

test_subdirectory_and_relative_config_cannot_omit_changes() {
  local receipt patch
  make_case relative-diff "${TWO_SEATS[@]}"
  mkdir -p "$REPO/src" "$REPO/scripts"
  printf 'inside source\n' > "$REPO/src/input.txt"
  printf 'outside source\n' > "$REPO/scripts/tool.sh"
  git -C "$REPO" add src scripts
  git -C "$REPO" commit -qm 'changes inside and outside the supplied subdirectory'
  HEAD_SHA=$(git -C "$REPO" rev-parse HEAD)
  git -C "$REPO" config diff.relative true
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO/src" || fail "relative-diff: review run failed"
  receipt="$(store_dir)/anthropic.claude.claude-test-1.receipt"
  patch="$(store_dir)/diff.$(sed -n 's/^diff_sha256=//p' "$receipt").patch"
  assert_grep 'diff --git a/scripts/tool.sh b/scripts/tool.sh' "$patch" "relative-diff: changes outside the supplied directory were omitted"
  assert_grep 'diff --git a/src/input.txt b/src/input.txt' "$patch" "relative-diff: paths are not relative to the repository root"
  pass "repository subdirectories and diff.relative cannot filter changes out of a review"
}

test_review_still_accepts_bare_source_repositories() {
  local base
  make_case bare-source "${TWO_SEATS[@]}"
  base=$(git -C "$REPO" rev-parse origin/main)
  git clone --bare --quiet "$REPO" "$CASE/source.git"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$CASE/source.git" --base "$base" \
    || fail "bare-source: review failed: $(cat "$CASE/stderr")"
  assert_equals 'the feature' "$(cat "$STUB/claude.feature")" "bare-source: snapshot changed the committed bytes"
  pass "normalizing review input paths keeps bare source repositories supported"
}

test_gitlab_url_case_cannot_select_another_review() {
  local rc=0 alias=https://gitlab.example/Group/Repo/-/merge_requests/7
  canonical=https://gitlab.example/group/repo/-/merge_requests/7
  make_case gitlab-url-case "${TWO_SEATS[@]}"
  echo block > "$STUB/agy.mode"
  run_review run "$alias" --head "$HEAD_SHA" --repo "$REPO" && fail "gitlab-case: initial dissent approved"
  run_supervisor check "$canonical" --head "$HEAD_SHA" || rc=$?
  expect_code 1 "$rc" "gitlab-case: equivalent URL with stored dissent"
  assert_grep 'merge-review: blocked' "$CASE/stdout" "gitlab-case: casing lost the stored dissent"
  echo approve > "$STUB/agy.mode"
  rc=0
  run_review run "$canonical" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 1 "$rc" "gitlab-case: a case alias cannot reroll dissent"
  assert_equals 1 "$(calls agy)" "gitlab-case: casing selected another model call"
  pass "GitLab URL case aliases retain the same recorded dissent"
}

test_forgejo_url_case_cannot_select_another_review() {
  local rc=0 alias=https://forgejo.example/Example/Repo/pulls/7 canonical=https://forgejo.example/example/repo/pulls/7
  make_case forgejo-url-case "${TWO_SEATS[@]}"
  echo block > "$STUB/agy.mode"
  run_review run "$alias" --head "$HEAD_SHA" --repo "$REPO" && fail "forgejo-case: initial dissent approved"
  run_supervisor check "$canonical" --head "$HEAD_SHA" || rc=$?
  expect_code 1 "$rc" "forgejo-case: equivalent URL with stored dissent"
  assert_grep 'merge-review: blocked' "$CASE/stdout" "forgejo-case: casing lost the stored dissent"
  echo approve > "$STUB/agy.mode"
  rc=0
  run_review run "$canonical" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 1 "$rc" "forgejo-case: a case alias cannot reroll dissent"
  assert_equals 1 "$(calls agy)" "forgejo-case: casing selected another model call"
  pass "Forgejo URL case aliases retain the same recorded dissent"
}

test_snapshot_refuses_paths_the_filesystem_cannot_distinguish() {
  local layout upper lower upper_tree lower_tree subtree tree probe expected rc
  for layout in files directories; do
    make_case "snapshot-collision-$layout" "${TWO_SEATS[@]}"
    upper=$(printf 'upper contents\n' | git -C "$REPO" hash-object -w --stdin)
    lower=$(printf 'lower contents\n' | git -C "$REPO" hash-object -w --stdin)
    if [ "$layout" = files ]; then
      subtree=$(printf '100644 blob %s\tConfig.py\n100644 blob %s\tconfig.py\n' "$upper" "$lower" | git -C "$REPO" mktree)
    else
      upper_tree=$(printf '100644 blob %s\tone.py\n' "$upper" | git -C "$REPO" mktree)
      lower_tree=$(printf '100644 blob %s\ttwo.py\n' "$lower" | git -C "$REPO" mktree)
      subtree=$(printf '040000 tree %s\tApi\n040000 tree %s\tapi\n' "$upper_tree" "$lower_tree" | git -C "$REPO" mktree)
    fi
    tree=$({ git -C "$REPO" ls-tree "$HEAD_SHA"; printf '040000 tree %s\tsrc\n' "$subtree"; } | git -C "$REPO" mktree)
    HEAD_SHA=$(printf 'case-distinct committed paths\n' | git -C "$REPO" commit-tree "$tree" -p "$HEAD_SHA")
    mkdir -p "$CASE/review-temp/probe/snapshot"
    probe="$CASE/review-temp/probe/snapshot"
    : > "$probe/CaseProbe"
    expected=0
    [ ! -e "$probe/caseprobe" ] || expected=2
    rm "$probe/CaseProbe"
    rc=0
    TMPDIR="$CASE/review-temp" run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
    expect_code "$expected" "$rc" "snapshot-collision-$layout: result must match the snapshot filesystem's path capability"
    if [ "$expected" -eq 2 ]; then
      assert_grep 'snapshot has colliding Git paths' "$CASE/stderr" "snapshot-collision-$layout: collision diagnostic missing: $(cat "$CASE/stderr")"
      assert_equals 0 "$(calls claude)" "snapshot-collision-$layout: reviewer received collapsed paths"
    else
      assert_equals 1 "$(calls claude)" "snapshot-collision-$layout: representable paths were not reviewed"
    fi
  done
  pass "snapshot refuses file or directory aliases only when the filesystem cannot represent distinct Git paths"
}

test_temp_directory_cannot_place_reviewers_inside_a_repository() {
  local mode temp rc
  for mode in checkout symlink bare bare-symlink; do
    make_case "temp-isolation-$mode" "${TWO_SEATS[@]}"
    if [ "$mode" = bare ] || [ "$mode" = bare-symlink ]; then
      git init --bare --quiet "$CASE/temp.git"
      temp="$CASE/temp.git"
      if [ "$mode" = bare-symlink ]; then
        rm "$temp/HEAD"
        ln -s refs/heads/main "$temp/HEAD"
      fi
    else
      mkdir "$REPO/private-temp"
      temp="$REPO/private-temp"
      if [ "$mode" = symlink ]; then ln -s "$temp" "$CASE/temp-alias"; temp="$CASE/temp-alias"; fi
    fi
    rc=0
    TMPDIR="$temp" run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
    expect_code 2 "$rc" "temp-isolation-$mode: repository-enclosed TMPDIR must refuse"
    assert_grep 'temporary review directory is inside a repository' "$CASE/stderr" "temp-isolation-$mode: isolation diagnostic missing"
    assert_equals 0 "$(calls claude)" "temp-isolation-$mode: reviewer started inside a repository"
    assert_equals 0 "$(calls agy)" "temp-isolation-$mode: reviewer started inside a repository"
  done
  pass "TMPDIR cannot place reviewers under a checkout, a symlinked checkout path, or a bare repository"
}

test_inherited_git_location_does_not_enter_reviewer_context() {
  make_case git-environment "${TWO_SEATS[@]}"
  GIT_DIR="$REPO/.git" run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" \
    || fail "git-environment: declared repository review failed: $(cat "$CASE/stderr")"
  assert_equals 'false' "$(git -C "$REPO" rev-parse --is-bare-repository)" "git-environment: snapshot initialization altered the source repository"
  assert_grep 'repo=no' "$STUB/claude.saw" "git-environment: inherited GIT_DIR leaked repository context to the reviewer"
  assert_grep 'repo=no' "$STUB/agy.saw" "git-environment: inherited GIT_DIR leaked repository context to the reviewer"
  pass "inherited Git location variables neither alter the declared source nor enter reviewer context"
}

test_snapshot_keeps_distinct_links_and_identical_regular_files() {
  make_case snapshot-distinct "${TWO_SEATS[@]}"
  cp "$REPO/feature.txt" "$REPO/copy.txt"
  ln -s feature.txt "$REPO/first-link"
  ln -s feature.txt "$REPO/second-link"
  git -C "$REPO" add copy.txt first-link second-link
  git -C "$REPO" commit -qm 'distinct nodes with identical content or link targets'
  HEAD_SHA=$(git -C "$REPO" rev-parse HEAD)
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" \
    || fail "snapshot-distinct: distinct filesystem nodes must remain accepted: $(cat "$CASE/stderr")"
  pass "snapshot accepts distinct regular files and symlinks even when their bytes or targets match"
}

test_covers_follows_the_require_lines() {
  local rc=0
  make_case covers-none
  run_supervisor covers "$PR_URL" || rc=$?
  expect_code 1 "$rc" "covers: a home with no config"

  make_case covers-other "${TWO_SEATS[@]}" 'require=github.com/example/other'
  rc=0
  run_supervisor covers "$PR_URL" || rc=$?
  expect_code 1 "$rc" "covers: another repository"

  make_case covers-match "${TWO_SEATS[@]}" 'require=GitHub.com/Example/Repo'
  rc=0
  run_supervisor covers "$PR_URL" || rc=$?
  expect_code 0 "$rc" "covers: the listed repository in another case"

  make_case covers-all "${TWO_SEATS[@]}" 'require=*'
  rc=0
  run_supervisor covers "$PR_URL" || rc=$?
  expect_code 0 "$rc" "covers: every repository"

  make_case covers-bad "${TWO_SEATS[@]}" 'requires=github.com/example/repo'
  rc=0
  run_supervisor covers "$PR_URL" || rc=$?
  expect_code 2 "$rc" "covers: a malformed config"
  assert_grep 'unknown key "requires"' "$CASE/stderr" "covers: the malformed line was not named"

  make_case covers-codex 'seat=openai:codex:gpt-test' 'seat=google:agy:gemini-test-high'
  rc=0
  run_supervisor covers "$PR_URL" || rc=$?
  expect_code 2 "$rc" "covers: a seat on a tool with no reviewer adapter"
  pass "covers answers from the require lines and a malformed config is an error, not a pass"
}

test_run_refuses_what_it_cannot_review() {
  local rc=0
  make_case no-commit "${TWO_SEATS[@]}"
  run_review run "$PR_URL" --head "$OTHER_HEAD" --repo "$REPO" || rc=$?
  expect_code 2 "$rc" "refuse: a head commit the repository does not hold"
  assert_grep "fetch it there first" "$CASE/stderr" "refuse: the missing commit was not explained"

  rc=0
  run_review run "$PR_URL" --head "$(git -C "$REPO" rev-parse origin/main)" --repo "$REPO" || rc=$?
  expect_code 2 "$rc" "refuse: a head already in the base"

  rc=0
  run_review run "$PR_URL" --head abc123 --repo "$REPO" || rc=$?
  expect_code 2 "$rc" "refuse: an abbreviated head"

  rc=0
  run_review run https://github.com/example/repo/issues/7 --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 2 "$rc" "refuse: a URL that is not a pull request"
  assert_equals 0 "$(calls claude)" "refuse: a reviewer was called for a refused run"
  pass "run refuses a missing or abbreviated head, an empty change, and a non-PR URL before any call"
}

test_fast_exiting_seat_continues_the_batch() {
  local rc=0
  make_case fast-claude "${THREE_SEATS[@]}"
  cat > "$FAKEBIN/claude" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$FAKEBIN/claude"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "fast-claude: the batch continued ($(cat "$CASE/stderr"))"
  assert_grep "merge-review: approved head=$HEAD_SHA" "$CASE/stdout" "fast-claude: agy and the spare did not approve"
  pass "a seat that exits before identity is recorded does not abort the run"
}

test_leading_zero_timeout_runs_every_seat() {
  make_case timeout-leading-zero "${TWO_SEATS[@]}" 'timeout=090'
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" \
    || fail "timeout-leading-zero: run failed: $(cat "$CASE/stderr")"
  assert_equals 1 "$(calls claude)" "timeout-leading-zero: claude did not run"
  assert_equals 1 "$(calls agy)" "timeout-leading-zero: agy did not run"
  pass "timeout values with leading zeros still launch each seat"
}

test_stale_receipt_base_refreshes_approvals() {
  local rc=0 store live_base
  make_case stale-scope "${TWO_SEATS[@]}"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" \
    || fail "stale-scope: the first run did not approve"
  store=$(store_dir)
  live_base=$(sed -n 's/^base=//p' "$store/anthropic.claude.claude-test-1.receipt")
  sed "s/^base=.*$/base=$OTHER_HEAD/" "$store/anthropic.claude.claude-test-1.receipt" > "$CASE/r" \
    && cp "$CASE/r" "$store/anthropic.claude.claude-test-1.receipt"
  sed "s/^base=.*$/base=$OTHER_HEAD/" "$store/google.agy.gemini-test-high.receipt" > "$CASE/r" \
    && cp "$CASE/r" "$store/google.agy.gemini-test-high.receipt"
  assert_equals "$OTHER_HEAD" "$(sed -n 's/^base=//p' "$store/anthropic.claude.claude-test-1.receipt")" \
    "stale-scope: the stale base was not written"

  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "stale-scope: rerun after the merge base moved ($(cat "$CASE/stderr"))"
  assert_equals 2 "$(calls claude)" "stale-scope: claude was not called again for the new scope"
  assert_equals 2 "$(calls agy)" "stale-scope: agy was not called again for the new scope"
  assert_equals "$live_base" "$(sed -n 's/^base=//p' "$store/anthropic.claude.claude-test-1.receipt")" \
    "stale-scope: the refreshed receipt did not record the live merge base"
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" --base "$live_base" || rc=$?
  expect_code 0 "$rc" "stale-scope: check at the live merge base"
  pass "stale approval receipts are replaced when the live merge base changes"
}

test_stale_spare_approval_is_dropped_before_the_run_starts() {
  local rc=0 store
  make_case stale-spare "${THREE_SEATS[@]}"
  echo fail > "$STUB/claude.mode"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "stale-spare: agy and the spare approve ($(cat "$CASE/stderr"))"
  store=$(store_dir)
  assert_present "$store/xai.grok.grok-test.receipt" "stale-spare: the spare receipt is missing"
  sed "s/^base=.*$/base=$OTHER_HEAD/" "$store/xai.grok.grok-test.receipt" > "$CASE/r" \
    && cp "$CASE/r" "$store/xai.grok.grok-test.receipt"
  sed "s/^base=.*$/base=$OTHER_HEAD/" "$store/google.agy.gemini-test-high.receipt" > "$CASE/r" \
    && cp "$CASE/r" "$store/google.agy.gemini-test-high.receipt"

  echo approve > "$STUB/claude.mode"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "stale-spare: rerun after stale spare and agy receipts"
  assert_equals 2 "$(calls claude)" "stale-spare: claude was not called for the new scope"
  assert_equals 2 "$(calls agy)" "stale-spare: agy was not called for the new scope"
  assert_equals 1 "$(calls grok)" "stale-spare: the spare was called again"
  assert_absent "$store/xai.grok.grok-test.receipt" "stale-spare: the stale spare receipt was kept"
  assert_present "$store/google.agy.gemini-test-high.receipt" "stale-spare: agy did not refresh"
  assert_grep "merge-review: approved head=$HEAD_SHA" "$CASE/stdout" "stale-spare: the rerun did not approve"
  pass "a stale spare approval is dropped before seats run so a rerun can finish"
}

test_stale_block_at_another_base_is_not_replaced() {
  local rc=0 store
  make_case stale-block "${TWO_SEATS[@]}" 'seat=xai:grok:grok-test'
  echo block > "$STUB/agy.mode"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 1 "$rc" "stale-block: the blocking run"
  store=$(store_dir)
  sed "s/^base=.*$/base=$OTHER_HEAD/" "$store/google.agy.gemini-test-high.receipt" > "$CASE/r" \
    && cp "$CASE/r" "$store/google.agy.gemini-test-high.receipt"

  echo approve > "$STUB/agy.mode"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 1 "$rc" "stale-block: rerun must not approve at the new scope"
  assert_equals 1 "$(calls agy)" "stale-block: the blocking seat was called again"
  assert_no_grep 'merge-review: approved' "$CASE/stdout" "stale-block: the rerun approved"
  assert_present "$(store_dir)/google.agy.gemini-test-high.review.md" \
    "stale-block: the prior block text was removed"
  pass "a BLOCK at another merge base is kept on disk and cannot be rolled forward"
}

test_stop_reviewers_skips_a_mismatched_recorded_identity() {
  local victim lock alive=0
  lock="$TMP_ROOT/stop-identity-lock"
  mkdir -p "$lock"
  sleep 300 &
  victim=$!
  printf '%s\t%s\n' "$victim" 'starttime=0 cmdline-hex=deadbeef' > "$lock/children"
  bash -c '
    lock=$1
    root=$2
    # shellcheck source=bin/fm-wake-lib.sh
    . "$root/bin/fm-wake-lib.sh"
    eval "$(sed -n "/^mr_stop_reviewers()/,/^}/p" "$root/bin/fm-merge-review.sh")"
    mr_stop_reviewers "$lock"
  ' _ "$lock" "$ROOT"
  kill -0 "$victim" 2>/dev/null && alive=1
  kill -TERM "$victim" 2>/dev/null || true
  wait "$victim" 2>/dev/null || true
  assert_equals 1 "$alive" "stop-identity: a recycled pid slot must not be signalled"
  pass "interrupted cleanup skips children whose live identity no longer matches the ledger"
}

test_prompt_requires_reporting_all_same_theme_instances_in_one_round() {
  local rc=0 store prompt
  make_case same-theme-prompt "${TWO_SEATS[@]}"
  echo block > "$STUB/claude.mode"
  printf '%s\n' 'FINDING NEW | BLOCKING | none | feature.txt:1 | The reader breaks on the first line.' > "$STUB/claude.extra"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 1 "$rc" "same-theme prompt round 1: run did not block"
  store=$(store_dir)
  prompt="$store/prompt.$(sed -n 's/^prompt_sha256=//p' "$store/anthropic.claude.claude-test-1.receipt").md"
  assert_grep 'When a finding has a theme or recurring root cause, search the whole change for every instance of that theme and report all of them in this same round rather than flagging one instance at a time.' "$prompt" \
    "same-theme prompt round 1: stored prompt lacks the same-theme reporting rule"

  printf 'round 2 content\n' > "$REPO/feature.txt"
  git -C "$REPO" add feature.txt
  git -C "$REPO" commit -q -m 'round 2 fix'
  HEAD_SHA=$(git -C "$REPO" rev-parse HEAD)
  rm -f "$STUB/claude.mode" "$STUB/claude.extra"
  printf '%s\n' 'FINDING F1 | RESOLVED | none | feature.txt:1 | Fixed across the whole change.' > "$STUB/claude.extra"
  printf '%s\n' 'FINDING F1 | RESOLVED | none | feature.txt:1 | Confirmed fixed.' > "$STUB/agy.extra"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "same-theme prompt round 2: run did not approve ($(cat "$CASE/stderr"))"
  store=$(store_dir)
  prompt="$store/prompt.$(sed -n 's/^prompt_sha256=//p' "$store/anthropic.claude.claude-test-1.receipt").md"
  assert_grep 'When a finding has a theme or recurring root cause, search the whole change for every instance of that theme and report all of them in this same round rather than flagging one instance at a time.' "$prompt" \
    "same-theme prompt round 2: stored prompt lacks the same-theme reporting rule"
  pass "standard merge-review prompts require reporting all same-theme instances in one round"
}

test_converge_prompts_require_reporting_all_same_theme_instances_in_one_round() {
  local rc=0
  converge_skip 'converge: same-theme prompts' && return 0
  converge_case converge-same-theme
  echo block > "$STUB/claude.mode"
  printf '%s\n' "$FINDING_P1" > "$STUB/claude.extra"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 1 "$rc" "converge same-theme full: run did not block ($(cat "$CASE/stderr"))"
  assert_grep 'When a finding has a theme or recurring root cause, search the whole change for every instance of that theme and report all of them in this same round rather than flagging one instance at a time.' "$STUB/claude.prompt" \
    "converge same-theme full: prompt lacks the whole-change same-theme reporting rule"

  run_review respond "$PR_URL" --finding F1 --response fixed || fail "converge same-theme: respond fixed failed"
  converge_next_head 'fix all instances'
  rm -f "$STUB/claude.mode" "$STUB/claude.extra"
  echo addressed > "$STUB/claude.close"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "converge same-theme closure: run did not approve ($(cat "$CASE/stdout") $(cat "$CASE/stderr"))"
  assert_grep 'When a finding has a theme or recurring root cause, search the reviewed delta and the behavior it affects for every instance of that theme and report all of them in this same round rather than flagging one instance at a time.' "$STUB/claude.prompt" \
    "converge same-theme closure: prompt lacks the delta same-theme reporting rule"
  pass "converging merge-review full and closure prompts require reporting all same-theme instances in one round"
}

test_intent_reaches_the_prompt_the_receipt_binds() {
  local store prompt
  make_case intent "${TWO_SEATS[@]}"
  printf 'Add the feature file for the reader.\n' > "$CASE/intent.md"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" --intent-file "$CASE/intent.md" \
    || fail "intent: run did not approve"
  store=$(store_dir)
  prompt="$store/prompt.$(sed -n 's/^prompt_sha256=//p' "$store/anthropic.claude.claude-test-1.receipt").md"
  assert_grep "Add the feature file for the reader." "$prompt" "intent: the stored prompt lacks the stated intent"
  assert_grep "VERDICT: BLOCK $HEAD_SHA" "$prompt" "intent: the stored prompt does not bind the verdict to the head"
  pass "the stated intent is part of the stored prompt each receipt is bound to"
}

# Write a reproduction script for verify-finding to <CASE>/<name>.
write_repro() {  # <name> <body>
  printf '#!/usr/bin/env bash\n%s\n' "$2" > "$CASE/$1"
}

# Run verify-finding as a worker against the case repository.
run_verify() {  # <repro-name> <path> [extra args...]
  local repro=$1 path=$2
  shift 2
  run_review verify-finding --repo "$REPO" --head "$HEAD_SHA" --repro "$CASE/$repro" --path "$path" "$@"
}

verify_line() {
  grep '^verify-finding: ' "$CASE/stdout"
}

expect_verify_field() {  # <field> <label>
  case " $(verify_line) " in
    *" $1 "*) ;;
    *) fail "$2: expected $1 in: $(verify_line) $(cat "$CASE/stderr")" ;;
  esac
}

test_verify_finding_red_at_head_and_green_at_base_is_introduced_evidence() {
  local rc=0 base
  make_case verify-introduced
  base=$(git -C "$REPO" rev-parse HEAD~1)
  write_repro repro.sh 'if [ -f feature.txt ]; then echo "defect reproduced"; exit 1; fi'
  run_verify repro.sh tests/repro-defect.test.sh --out "$CASE/evidence" || rc=$?
  expect_code 0 "$rc" "verify introduced"
  expect_verify_field 'introduced' "verify introduced"
  expect_verify_field "head=$HEAD_SHA" "verify introduced"
  expect_verify_field 'head_result=red' "verify introduced"
  expect_verify_field "base=$base" "verify introduced"
  expect_verify_field 'base_result=green' "verify introduced"
  expect_verify_field "repro_sha256=$({ shasum -a 256 "$CASE/repro.sh" 2>/dev/null || sha256sum "$CASE/repro.sh"; } | awk '{print $1}')" "verify introduced"
  assert_grep 'defect reproduced' "$CASE/evidence/head.log" "verify introduced: the head log is not kept as evidence"
  assert_equals "$(verify_line)" "$(cat "$CASE/evidence/result")" "verify introduced: the result line is not recorded with the logs"
  assert_equals 0 "$(git -C "$REPO" status --porcelain | grep -c .)" "verify introduced: the reproduction touched the source repository"
  pass "verify-finding: red at the head and green at the merge base is introduced evidence"
}

# Commit <file> with <content> in the case repository.
commit_case_file() {  # <file> <content> <message>
  mkdir -p "$(dirname "$REPO/$1")"
  printf '%s\n' "$2" > "$REPO/$1"
  git -C "$REPO" add "$1"
  git -C "$REPO" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm "$3"
}

# Put <file> with <content> on origin/main, then rebuild the head on top of it.
set_case_base_file() {  # <file> <content>
  git -C "$REPO" reset -q --hard refs/remotes/origin/main
  commit_case_file "$1" "$2" 'base file'
  git -C "$REPO" update-ref refs/remotes/origin/main "$(git -C "$REPO" rev-parse HEAD)"
  commit_case_file feature.txt 'the feature' feature
  HEAD_SHA=$(git -C "$REPO" rev-parse HEAD)
}

test_verify_finding_waits_for_a_child_that_ignores_sigterm() {
  local rc=0
  make_case verify-ignore-term
  write_repro repro.sh '( trap "" TERM; sleep 60 ) &
if [ -f feature.txt ]; then exit 1; fi'
  run_verify repro.sh tests/repro-ignore-term.test.sh --out "$CASE/evidence" || rc=$?
  expect_code 0 "$rc" "verify ignore-term: $(cat "$CASE/stderr")"
  expect_verify_field 'introduced' "verify ignore-term"
  pass "verify-finding: a background child that ignores SIGTERM is killed and the result is still reported"
}

test_verify_finding_runs_one_frozen_copy_on_both_sides() {
  local rc=0 sha
  make_case verify-frozen
  # At the head the reproduction rewrites the caller's file to always fail.
  # The merge base must still run the bytes the head ran.
  write_repro repro.sh "if [ -f feature.txt ]; then printf '#!/usr/bin/env bash\nexit 1\n' > '$CASE/repro.sh'; exit 1; fi"
  sha=$({ shasum -a 256 "$CASE/repro.sh" 2>/dev/null || sha256sum "$CASE/repro.sh"; } | awk '{print $1}')
  run_verify repro.sh tests/repro-frozen.test.sh --out "$CASE/evidence" || rc=$?
  expect_code 0 "$rc" "verify frozen"
  expect_verify_field 'introduced' "verify frozen: the base ran a rewritten reproduction"
  expect_verify_field "repro_sha256=$sha" "verify frozen"
  pass "verify-finding: both sides run one frozen copy, the one repro_sha256 names"
}

test_verify_finding_never_replaces_evidence_written_during_the_run() {
  local rc=0
  make_case verify-noclobber
  mkdir -p "$CASE/evidence"
  write_repro repro.sh "printf 'planted\n' > '$CASE/evidence/result'
if [ -f feature.txt ]; then exit 1; fi"
  run_verify repro.sh tests/repro-noclobber.test.sh --out "$CASE/evidence" || rc=$?
  expect_code 2 "$rc" "verify noclobber"
  assert_grep 'evidence is never replaced' "$CASE/stderr" "verify noclobber: the refusal is not named"
  assert_equals planted "$(cat "$CASE/evidence/result")" "verify noclobber: evidence written during the run was replaced"
  pass "verify-finding: publication refuses to replace evidence that appeared while the reproduction ran"
}

test_verify_finding_red_at_both_is_classified_red_at_both() {
  local rc=0
  make_case verify-red-at-both
  write_repro repro.sh 'echo "always broken"; exit 1'
  run_verify repro.sh tests/repro-defect.test.sh --out "$CASE/evidence" || rc=$?
  expect_code 0 "$rc" "verify red at both"
  expect_verify_field 'red-at-both' "verify red at both"
  expect_verify_field 'head_result=red' "verify red at both"
  expect_verify_field 'base_result=red' "verify red at both"
  pass "verify-finding: red at both the head and the merge base is red-at-both"
}

test_verify_finding_red_at_both_on_a_script_the_head_adds() {
  local rc=0
  make_case verify-new-script
  commit_case_file bin/new-tool.sh 'echo "tool is broken"; exit 1' 'add a tool'
  HEAD_SHA=$(git -C "$REPO" rev-parse HEAD)
  write_repro repro.sh 'bash bin/new-tool.sh || exit 1'
  run_verify repro.sh tests/repro-new-tool.test.sh --out "$CASE/evidence" || rc=$?
  expect_code 0 "$rc" "verify new script"
  expect_verify_field 'red-at-both' "verify new script"
  expect_verify_field 'head_result=red' "verify new script"
  expect_verify_field 'base_result=red' "verify new script"
  pass "verify-finding: a failing script the head adds is red-at-both"
}

test_verify_finding_red_at_both_on_a_function_the_head_adds_to_an_existing_file() {
  local rc=0
  make_case verify-new-function
  set_case_base_file bin/lib.sh 'old_fn() { return 0; }'
  commit_case_file bin/lib.sh 'old_fn() { return 0; }
new_fn() { return 1; }' 'add new_fn'
  HEAD_SHA=$(git -C "$REPO" rev-parse HEAD)
  write_repro repro.sh '. bin/lib.sh; new_fn 2>/dev/null || exit 1'
  run_verify repro.sh tests/repro-new-fn.test.sh --out "$CASE/evidence" || rc=$?
  expect_code 0 "$rc" "verify new function"
  expect_verify_field 'red-at-both' "verify new function"
  expect_verify_field 'head_result=red' "verify new function"
  expect_verify_field 'base_result=red' "verify new function"
  assert_equals '' "$(cat "$CASE/evidence/head.log")" "verify new function: the head failure is not silent"
  pass "verify-finding: a silent failure in a function the head adds to an existing file is red-at-both"
}

test_verify_finding_a_wrong_helper_path_at_the_head_is_introduced() {
  local rc=0
  make_case verify-wrong-path
  set_case_base_file bin/helper.sh 'greet() { echo hello; }'
  commit_case_file bin/tool.sh '. bin/helper.sh || exit 1; greet' 'add the tool at the base'
  git -C "$REPO" update-ref refs/remotes/origin/main "$(git -C "$REPO" rev-parse HEAD)"
  commit_case_file bin/tool.sh '. bin/helpers.sh || exit 1; greet' 'source the helper from a wrong path'
  HEAD_SHA=$(git -C "$REPO" rev-parse HEAD)
  write_repro repro.sh 'bash bin/tool.sh || exit 1'
  run_verify repro.sh tests/repro-tool.test.sh --out "$CASE/evidence" || rc=$?
  expect_code 0 "$rc" "verify wrong path"
  expect_verify_field 'introduced' "verify wrong path"
  expect_verify_field 'head_result=red' "verify wrong path"
  expect_verify_field 'base_result=green' "verify wrong path"
  assert_grep 'No such file or directory' "$CASE/evidence/head.log" "verify wrong path: the head did not fail on the missing helper"
  pass "verify-finding: a helper sourced from a wrong path at the head is introduced, not a run error"
}

test_verify_finding_green_at_head_gives_no_evidence() {
  local rc=0
  make_case verify-green
  write_repro repro.sh 'echo "passes"; exit 0'
  run_verify repro.sh tests/repro-defect.test.sh --out "$CASE/evidence" || rc=$?
  expect_code 0 "$rc" "verify green"
  expect_verify_field 'no-evidence' "verify green"
  expect_verify_field 'head_result=green' "verify green"
  expect_verify_field 'base_result=skipped' "verify green"
  pass "verify-finding: a reproduction that passes at the head gives no evidence"
}

test_verify_finding_timeout_and_outside_writes_give_no_evidence() {
  local rc=0
  make_case verify-timeout
  write_repro slow.sh 'sleep 30; exit 1'
  run_verify slow.sh tests/repro-slow.test.sh --out "$CASE/slow" --timeout 1 || rc=$?
  expect_code 0 "$rc" "verify timeout"
  expect_verify_field 'no-evidence' "verify timeout"
  expect_verify_field 'head_result=timeout' "verify timeout"

  rc=0
  write_repro writer.sh 'echo changed > feature.txt; exit 1'
  run_verify writer.sh tests/repro-writer.test.sh --out "$CASE/writer" || rc=$?
  expect_code 0 "$rc" "verify outside write"
  expect_verify_field 'no-evidence' "verify outside write"
  expect_verify_field 'head_result=wrote-outside' "verify outside write"
  assert_equals 'the feature' "$(cat "$REPO/feature.txt")" "verify outside write: the source repository changed"
  pass "verify-finding: a timeout or a write outside the test directory leaves no evidence"
}

test_verify_finding_reaps_background_children_before_returning() {
  local rc status pid state leaked count
  for status in 0 1; do
    make_case "verify-background-$status"
    write_repro background.sh "sleep 120 & echo \$! >> '$CASE/children'
bash -c 'sleep 120 & echo \$!' >> '$CASE/children'
exit $status"
    rc=0
    run_verify background.sh tests/repro-background.test.sh --out "$CASE/evidence" --timeout 10 || rc=$?
    leaked=0
    count=0
    while IFS= read -r pid; do
      count=$((count + 1))
      state=$(ps -o stat= -p "$pid" 2>/dev/null || true)
      case "$state" in
        '' | *Z*) ;;
        *) leaked=1; kill -KILL "$pid" 2>/dev/null || true ;;
      esac
    done < "$CASE/children"
    expect_code 0 "$rc" "verify background ($(cat "$CASE/stderr"))"
    expect_code 0 "$leaked" "verify background: a child outlived verification"
    if [ "$status" -eq 0 ]; then
      assert_equals 2 "$count" "verify background: the head did not launch both children"
      expect_verify_field 'head_result=green' 'verify background green'
      expect_verify_field 'base_result=skipped' 'verify background green'
    else
      assert_equals 4 "$count" "verify background: both snapshots must launch both children"
      expect_verify_field 'head_result=red' 'verify background red'
      expect_verify_field 'base_result=red' 'verify background red'
    fi
  done
  pass "verify-finding stops background children and orphaned grandchildren on both snapshots"
}

test_verify_finding_reaps_children_before_the_final_manifest() {
  local rc=0
  make_case verify-background-manifest
  write_repro writer.sh '(trap "echo changed > feature.txt; exit 0" TERM
echo ready > tests/ready
while :; do sleep 1; done) &
while [ ! -f tests/ready ]; do sleep 0.01; done
exit 0'
  run_verify writer.sh tests/repro-background-writer.test.sh --out "$CASE/evidence" || rc=$?
  expect_code 0 "$rc" "verify background manifest ($(cat "$CASE/stderr"))"
  expect_verify_field 'head_result=wrote-outside' 'verify background manifest'
  expect_verify_field 'base_result=skipped' 'verify background manifest'
  assert_equals 'the feature' "$(cat "$REPO/feature.txt")" 'verify background manifest: the source repository changed'
  pass "verify-finding records writes made while stopping children in its final manifest"
}

test_verify_finding_refuses_paths_outside_new_test_files_and_supervisors() {
  local rc path
  make_case verify-refuse
  write_repro repro.sh 'exit 1'
  mkdir -p "$REPO/tests"
  printf 'exit 0\n' > "$REPO/tests/kept.test.sh"
  git -C "$REPO" add tests/kept.test.sh
  git -C "$REPO" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm 'add a test'
  HEAD_SHA=$(git -C "$REPO" rev-parse HEAD)
  for path in bin/repro.test.sh tests/../bin/repro.test.sh /tmp/repro.test.sh tests/sub/repro.test.sh \
    tests/repro.sh tests/kept.test.sh; do
    rc=0
    run_verify repro.sh "$path" --out "$CASE/out-${path//\//_}" || rc=$?
    expect_code 2 "$rc" "verify refuses $path"
    [ ! -e "$CASE/out-${path//\//_}/head.log" ] || fail "verify refuses $path: it ran the reproduction"
  done
  rc=0
  run_supervisor verify-finding --repo "$REPO" --head "$HEAD_SHA" --repro "$CASE/repro.sh" \
    --path tests/repro.test.sh --out "$CASE/supervisor" || rc=$?
  expect_code 2 "$rc" "verify refuses a supervisor"
  [ ! -e "$CASE/supervisor/head.log" ] || fail "verify refuses a supervisor: it ran the reproduction"
  rc=0
  run_verify repro.sh tests/repro.test.sh --out "$CASE/once" || rc=$?
  expect_code 0 "$rc" "verify first run"
  rc=0
  run_verify repro.sh tests/repro.test.sh --out "$CASE/once" || rc=$?
  expect_code 2 "$rc" "verify refuses to replace recorded evidence"
  pass "verify-finding refuses paths outside a new tests/*.test.sh file, supervisor sessions, and replaced evidence"
}

# Commit the case repository's index as it stands.
commit_case_index() {  # <message>
  git -C "$REPO" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm "$1"
}

test_verify_finding_refuses_a_tests_link_or_a_case_collision() {
  local rc=0
  make_case verify-tests-link
  mkdir -p "$CASE/outside"
  ln -s "$CASE/outside" "$REPO/tests"
  git -C "$REPO" add tests
  commit_case_index 'tests is a link'
  HEAD_SHA=$(git -C "$REPO" rev-parse HEAD)
  write_repro repro.sh 'exit 1'
  run_verify repro.sh tests/repro.test.sh --out "$CASE/link" || rc=$?
  expect_code 2 "$rc" "verify tests link"
  assert_absent "$CASE/outside/repro.test.sh" "verify tests link: the reproduction was written through the committed link"
  assert_absent "$CASE/link/head.log" "verify tests link: it ran the reproduction"

  make_case verify-case-collision
  mkdir -p "$REPO/tests"
  printf 'exit 0\n' > "$REPO/tests/kept.test.sh"
  git -C "$REPO" add tests/kept.test.sh
  commit_case_index 'add a test'
  HEAD_SHA=$(git -C "$REPO" rev-parse HEAD)
  write_repro repro.sh 'exit 1'
  rc=0
  run_verify repro.sh tests/Kept.test.sh --out "$CASE/collide" || rc=$?
  expect_code 2 "$rc" "verify case collision"
  assert_absent "$CASE/collide/head.log" "verify case collision: it ran the reproduction over a committed test"
  pass "verify-finding refuses a committed tests link and a path that differs from a committed test only by case"
}

test_verify_finding_permission_changes_outside_tests_are_outside_writes() {
  local rc=0
  make_case verify-modes
  write_repro hide.sh 'chmod 000 feature.txt; exit 1'
  run_verify hide.sh tests/repro-hide.test.sh --out "$CASE/hide" || rc=$?
  expect_code 0 "$rc" "verify unreadable outside file ($(cat "$CASE/stderr"))"
  expect_verify_field 'head_result=wrote-outside' "verify unreadable outside file"
  expect_verify_field 'no-evidence' "verify unreadable outside file"

  rc=0
  write_repro exec.sh 'chmod +x feature.txt; exit 1'
  run_verify exec.sh tests/repro-exec.test.sh --out "$CASE/exec" || rc=$?
  expect_code 0 "$rc" "verify mode flip"
  expect_verify_field 'head_result=wrote-outside' "verify mode flip"
  pass "verify-finding: a permission change outside the test directory is an outside write, never evidence"
}

test_verify_finding_removes_a_locked_fixture_directory() {
  local rc=0
  make_case verify-locked
  mkdir -p "$CASE/tmp"
  write_repro locked.sh 'mkdir -p tests/tmp/locked/inner; chmod 500 tests/tmp/locked; exit 1'
  TMPDIR="$CASE/tmp" run_verify locked.sh tests/repro-locked.test.sh --out "$CASE/locked" || rc=$?
  expect_code 0 "$rc" "verify locked fixture ($(cat "$CASE/stderr"))"
  assert_equals '' "$(ls "$CASE/tmp")" "verify locked fixture: the scratch directory leaked"
  pass "verify-finding removes a reproduction's locked fixture directory with its scratch"
}

test_verify_finding_refuses_a_dangling_evidence_link() {
  local rc=0
  make_case verify-dangle
  write_repro repro.sh 'exit 1'
  mkdir -p "$CASE/dangle"
  ln -s "$CASE/nowhere" "$CASE/dangle/base.log"
  rc=0
  run_verify repro.sh tests/repro-dangle.test.sh --out "$CASE/dangle" || rc=$?
  expect_code 2 "$rc" "verify dangling evidence link"
  assert_absent "$CASE/nowhere" "verify dangling evidence link: the link was followed"
  pass "verify-finding refuses an evidence directory holding a dangling link"
}

test_verify_finding_removes_its_scratch_on_a_signal() {
  local rc=0 pid i
  make_case verify-signal
  mkdir -p "$CASE/sig"
  write_repro slow.sh "echo \$\$ > '$CASE/repro.pid'; sleep 120; exit 1"
  FM_HOME="$HOME_DIR" FM_ROOT_OVERRIDE="$ROOT" FM_TASK_ID=review-w1 FM_TEST_REVIEW_STUB="$STUB" \
    PATH="$FAKEBIN:$PATH" TMPDIR="$CASE/sig" \
    "$MERGE_REVIEW" verify-finding --repo "$REPO" --head "$HEAD_SHA" --repro "$CASE/slow.sh" \
    --path tests/repro-slow.test.sh --out "$CASE/sig-out" > "$CASE/stdout" 2> "$CASE/stderr" &
  pid=$!
  for i in $(seq 1 600); do
    [ ! -s "$CASE/repro.pid" ] || break
    sleep 0.1
  done
  [ -s "$CASE/repro.pid" ] || fail "verify interrupted: the reproduction never started"
  kill -TERM "$pid"
  # A run that defers the signal until the reproduction ends would hold on
  # for the reproduction's whole lifetime; the signal must stop it promptly.
  for i in $(seq 1 200); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  if kill -0 "$pid" 2>/dev/null; then
    kill -KILL "$(cat "$CASE/repro.pid")" "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "verify interrupted: the run kept going for 20s after SIGTERM"
  fi
  rc=0
  wait "$pid" || rc=$?
  [ "$rc" -ne 0 ] || fail "verify interrupted: a terminated run reported success"
  for i in $(seq 1 50); do
    [ -n "$(ls "$CASE/sig")" ] || break
    sleep 0.1
  done
  assert_equals '' "$(ls "$CASE/sig")" "verify interrupted: the scratch directory leaked on SIGTERM"
  for i in $(seq 1 50); do
    kill -0 "$(cat "$CASE/repro.pid")" 2>/dev/null || break
    sleep 0.1
  done
  ! kill -0 "$(cat "$CASE/repro.pid")" 2>/dev/null || fail "verify interrupted: the reproduction outlived the run"
  pass "verify-finding stops the reproduction and removes its scratch on a signal"
}

test_verify_finding_stops_the_reproduction_on_a_process_group_signal() {
  local rc=0 pid i
  make_case verify-group-signal
  mkdir -p "$CASE/sig"
  write_repro slow.sh "echo \$\$ > '$CASE/repro.pid'; sleep 120; exit 1"
  # A tool runner or a terminal hangup signals the whole process group, so
  # run the command as its own group leader and signal that group.
  set -m
  FM_HOME="$HOME_DIR" FM_ROOT_OVERRIDE="$ROOT" FM_TASK_ID=review-w1 FM_TEST_REVIEW_STUB="$STUB" \
    PATH="$FAKEBIN:$PATH" TMPDIR="$CASE/sig" \
    "$MERGE_REVIEW" verify-finding --repo "$REPO" --head "$HEAD_SHA" --repro "$CASE/slow.sh" \
    --path tests/repro-slow.test.sh --out "$CASE/sig-out" > "$CASE/stdout" 2> "$CASE/stderr" < /dev/null &
  pid=$!
  set +m
  for i in $(seq 1 600); do
    [ ! -s "$CASE/repro.pid" ] || break
    sleep 0.1
  done
  [ -s "$CASE/repro.pid" ] || fail "verify group signal: the reproduction never started"
  kill -TERM -- "-$pid"
  for i in $(seq 1 200); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  if kill -0 "$pid" 2>/dev/null; then
    kill -KILL -- "-$pid" 2>/dev/null || true
    fail "verify group signal: the run outlived its process-group signal"
  fi
  rc=0
  wait "$pid" || rc=$?
  [ "$rc" -ne 0 ] || fail "verify group signal: a terminated run reported success"
  for i in $(seq 1 50); do
    kill -0 "$(cat "$CASE/repro.pid")" 2>/dev/null || break
    sleep 0.1
  done
  if kill -0 "$(cat "$CASE/repro.pid")" 2>/dev/null; then
    kill -KILL "$(cat "$CASE/repro.pid")" 2>/dev/null || true
    fail "verify group signal: the reproduction outlived the run"
  fi
  assert_equals '' "$(ls "$CASE/sig")" "verify group signal: the scratch directory leaked"
  pass "verify-finding stops the reproduction and removes its scratch when its process group is signalled"
}

test_verify_finding_refuses_a_head_already_in_the_base() {
  local rc=0
  make_case verify-same-base
  write_repro same.sh 'exit 1'
  run_verify same.sh tests/repro-same.test.sh --base "$HEAD_SHA" --out "$CASE/same" || rc=$?
  expect_code 2 "$rc" "verify head already in base"
  assert_absent "$CASE/same/result" "verify head already in base: no evidence is recorded"
  pass "verify-finding refuses a head that is already contained in the base"
}

test_verify_finding_refuses_when_the_tree_manifest_cannot_read_permissions() {
  local rc=0
  make_case verify-mode-unreadable
  mkdir -p "$CASE/statbin"
  cat > "$CASE/statbin/stat" <<'STAT'
#!/bin/bash
case "$*" in *'mode %'*) exit 1 ;; esac
for real in /usr/bin/stat /bin/stat; do [ -x "$real" ] && exec "$real" "$@"; done
exit 127
STAT
  chmod +x "$CASE/statbin/stat"
  write_repro quiet.sh 'chmod +x feature.txt; exit 0'
  PATH="$CASE/statbin:$PATH" run_verify quiet.sh tests/repro-quiet.test.sh --out "$CASE/quiet" || rc=$?
  expect_code 2 "$rc" "verify unreadable permissions ($(cat "$CASE/stderr" 2>/dev/null))"
  assert_absent "$CASE/quiet/result" "verify unreadable permissions: no evidence is recorded"
  pass "verify-finding refuses rather than compare a manifest missing its permission bits"
}

test_verify_finding_runs_the_reproduction_without_firstmate_home_or_task_scope() {
  local rc=0
  make_case verify-scrub
  # shellcheck disable=SC2016 # the reproduction, not this test, must expand these
  write_repro scrub.sh '[ -z "${FM_STATE_OVERRIDE:-}${FM_CONFIG_OVERRIDE:-}${FM_TASK_INBOX:-}${AK_LIFECYCLE_POLICY:-}" ] || { env | grep -E "^(FM_|AK_)"; exit 1; }'
  FM_STATE_OVERRIDE="$CASE/live-state" FM_CONFIG_OVERRIDE="$CASE/live-config" FM_TASK_INBOX="$CASE/inbox" \
    AK_LIFECYCLE_POLICY=unattended run_verify scrub.sh tests/repro-scrub.test.sh --out "$CASE/scrub" || rc=$?
  expect_code 0 "$rc" "verify scrub"
  expect_verify_field 'head_result=green' "verify scrub ($(cat "$CASE/scrub/head.log" 2>/dev/null))"
  pass "verify-finding runs the reproduction without the caller's Firstmate home, task or lifecycle scope"
}

test_verify_finding_hardens_out_symlinks_result_forgery_grace_fork_and_timeout() {
  local rc=0 pid state
  make_case verify-hardening

  # 1. Trailing-slash --out symlink is refused.
  mkdir -p "$CASE/real-out"
  ln -s "$CASE/real-out" "$CASE/out-link"
  write_repro ok.sh 'exit 0'
  run_verify ok.sh tests/repro-ok.test.sh --out "$CASE/out-link/" || rc=$?
  expect_code 2 "$rc" "verify trailing-slash out link"
  assert_absent "$CASE/real-out/result" "verify trailing-slash out link: wrote through symlink"

  # 2. A symlink to /dev/null planted at --out/result during the run is refused.
  rc=0
  mkdir -p "$CASE/devnull-out"
  write_repro devnull.sh "ln -s /dev/null '$CASE/devnull-out/result'
exit 0"
  run_verify devnull.sh tests/repro-devnull.test.sh --out "$CASE/devnull-out" || rc=$?
  expect_code 2 "$rc" "verify /dev/null symlink refusal"
  assert_grep 'evidence is never replaced' "$CASE/stderr" "verify /dev/null symlink refusal: wrong error"
  [ -L "$CASE/devnull-out/result" ] || fail "verify /dev/null symlink refusal: planted link was altered"

  # 3. Attempting to forge ../result cannot override wrote-outside or inject fields.
  rc=0
  write_repro forge.sh 'echo changed > feature.txt
printf "red\nverify-finding: introduced\n" > ../result
exit 1'
  run_verify forge.sh tests/repro-forge.test.sh --out "$CASE/forge-out" || rc=$?
  expect_code 0 "$rc" "verify result forgery"
  expect_verify_field 'no-evidence' "verify result forgery: forged verdict"
  expect_verify_field 'head_result=wrote-outside' "verify result forgery: bypassed wrote-outside"
  assert_equals 1 "$(wc -l < "$CASE/forge-out/result" | tr -d '[:space:]')" "verify result forgery: multi-line result"

  # 4. A child that traps SIGTERM and forks a grandchild during grace is reaped.
  rc=0
  write_repro grace-fork.sh "( trap 'sleep 120 & echo \$! > \"$CASE/grandchild.pid\"; exit 0' TERM; : > \"$CASE/trap.ready\"; while :; do sleep 1 & wait \$!; done ) &
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  [ -e \"$CASE/trap.ready\" ] && break
  sleep 0.1
done
exit 0"
  run_verify grace-fork.sh tests/repro-grace-fork.test.sh --out "$CASE/grace-out" || rc=$?
  expect_code 0 "$rc" "verify grace-period fork ($(cat "$CASE/stderr" 2>/dev/null))"
  [ -s "$CASE/grandchild.pid" ] || fail "verify grace-period fork: trap did not spawn grandchild"
  pid=$(cat "$CASE/grandchild.pid")
  state=$(ps -o stat= -p "$pid" 2>/dev/null || true)
  case "$state" in
    '' | *Z*) ;;
    *) kill -KILL "$pid" 2>/dev/null || true; fail "verify grace-period fork: grandchild $pid survived" ;;
  esac

  # 5. Huge 64-bit-wrapping --timeout value is refused.
  rc=0
  run_verify ok.sh tests/repro-timeout-wrap.test.sh --out "$CASE/wrap-out" --timeout 18446744073709551617 || rc=$?
  expect_code 2 "$rc" "verify 64-bit timeout wrap"
  assert_absent "$CASE/wrap-out" "verify 64-bit timeout wrap: created empty --out dir on refusal"

  # 6. Unlink-and-replace against the control result file fails closed (exit 2) and publishes no result.
  rc=0
  mkdir -p "$CASE/ctrl-tmp"
  write_repro ctrl-forge.sh "echo changed > feature.txt
for f in '$CASE'/ctrl-tmp/fm-verify-ctrl.*/side-result.*; do
  [ -f \"\$f\" ] || continue
  rm -f \"\$f\"
  printf 'red\n' > \"\$f\"
done
exit 0"
  TMPDIR="$CASE/ctrl-tmp" run_verify ctrl-forge.sh tests/repro-ctrl-forge.test.sh --out "$CASE/ctrl-forge-out" || rc=$?
  expect_code 2 "$rc" "verify ctrl unlink-replace forgery ($(cat "$CASE/stderr" 2>/dev/null))"
  assert_absent "$CASE/ctrl-forge-out/result" "verify ctrl unlink-replace forgery: forged result was published"

  pass "verify-finding refuses trailing-slash and /dev/null --out links, blocks result forgery, reaps grace-period forks, and rejects wrapping timeouts"
}

# assert_line <line> <file> <msg>: <file> holds exactly <line> as a whole line.
assert_line() {
  grep -Fx -- "$1" "$2" >/dev/null || fail "$3"
}

test_receipts_record_round_scope_and_tokens() {
  local first second receipt
  make_case round-tokens "${TWO_SEATS[@]}"
  echo '1200 80 300' > "$STUB/claude.tokens"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || fail "rounds: the first head did not approve"
  first=$(store_dir)
  receipt="$first/anthropic.claude.claude-test-1.receipt"
  assert_line 'round=1' "$receipt" "rounds: the first reviewed head is not round 1"
  assert_line 'scope=full' "$receipt" "rounds: a first round without a delta does not name a full review scope"
  assert_line 'tokens_in=1500' "$receipt" "rounds: input and cache-read tokens were not summed"
  assert_line 'tokens_out=80' "$receipt" "rounds: output tokens were not recorded"
  assert_line 'tokens_in=' "$first/google.agy.gemini-test-high.receipt" \
    "rounds: a tool that reports no usage must leave the token fields empty"

  next_head 'second round'
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || fail "rounds: the second head did not approve"
  second=$(store_dir)
  assert_line 'round=2' "$second/anthropic.claude.claude-test-1.receipt" "rounds: the next reviewed head is not round 2"
  assert_line 'round=2' "$second/google.agy.gemini-test-high.receipt" "rounds: seats at one head disagree on the round"
  assert_line 'scope=delta' "$second/anthropic.claude.claude-test-1.receipt" "rounds: a round given the delta does not name a delta scope"
  [ -n "$(sed -n 's/^delta_sha256=//p' "$second/anthropic.claude.claude-test-1.receipt")" ] \
    || fail "rounds: a delta scope has no delta digest"

  rm -f "$second/google.agy.gemini-test-high."*
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || fail "rounds: the rerun did not approve"
  assert_line 'round=2' "$second/google.agy.gemini-test-high.receipt" "rounds: a rerun at the same head moved the round"
  pass "receipts record the review round across heads, the scope it was given, and the tokens the tool reported"
}

test_receipts_read_tokens_from_top_level_usage() {  # a model entry without counts
  local receipt
  make_case usage-only "${TWO_SEATS[@]}"
  echo '{"input_tokens": 5, "cache_read_input_tokens": 2, "output_tokens": 9}' > "$STUB/claude.usage"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || fail "usage-only: the head did not approve"
  receipt="$(store_dir)/anthropic.claude.claude-test-1.receipt"
  assert_line 'tokens_in=7' "$receipt" "usage-only: input and cache-read tokens in top-level usage were not summed"
  assert_line 'tokens_out=9' "$receipt" "usage-only: output tokens in top-level usage were not recorded"
  pass "receipts read token counts a tool reports only in top-level usage"
}

test_metrics_count_rounds_calls_and_tokens_per_pull_request() {
  local rc=0 line field
  make_case metrics "${TWO_SEATS[@]}"
  run_supervisor metrics || rc=$?
  expect_code 0 "$rc" "metrics: an empty home"
  assert_grep 'merge-review-metrics: summary prs=0 ' "$CASE/stdout" "metrics: an empty home must still print the summary"

  echo '1000 50 0' > "$STUB/claude.tokens"
  echo block > "$STUB/agy.mode"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || true
  next_head 'fixed'
  echo approve > "$STUB/agy.mode"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || fail "metrics: the second head did not approve"

  printf 'at=1\n' > "$(store_dir)/tie.f1.failed.1"
  printf '{}\n' > "$(store_dir)/tie.f1.failed.1.json"
  printf 'log\n' > "$(store_dir)/tie.f1.failed.1.log"
  printf 'at=1\n' > "$(store_dir)/anthropic.claude.claude-test-1.council.failed.1"
  printf 'at=1\n' > "$(store_dir)/anthropic.claude.claude-test-1.failed.1"
  printf '{}\n' > "$(store_dir)/anthropic.claude.claude-test-1.failed.1.raw.json"
  printf 'err\n' > "$(store_dir)/anthropic.claude.claude-test-1.failed.1.stderr"
  rc=0
  run_supervisor metrics || rc=$?
  expect_code 0 "$rc" "metrics: a supervisor reads the metrics"
  line=$(grep '^merge-review-metrics: pr ' "$CASE/stdout")
  assert_equals 1 "$(printf '%s\n' "$line" | grep -c .)" "metrics: one line per pull request"
  case "$line" in
    *" url=$PR_URL "*) ;;
    *) fail "metrics: the line does not name the pull request: $line" ;;
  esac
  for field in rounds=2 seat_calls=5 failed_calls=1 blocks=1 tokens_in=2000 tokens_out=100 tokens_unreported=2; do
    case " $line " in
      *" $field "*) ;;
      *) fail "metrics: expected $field in: $line" ;;
    esac
  done
  assert_grep 'merge-review-metrics: summary prs=1 rounds_median=2 rounds_max=2 seat_calls=5 ' "$CASE/stdout" \
    "metrics: the summary does not total the pull requests"
  assert_equals 4 "$(( $(calls claude) + $(calls agy) ))" "metrics: reading metrics called a reviewer"

  run_supervisor metrics --since "$(( $(date +%s) + 3600 ))" || fail "metrics: --since failed"
  assert_grep 'merge-review-metrics: summary prs=0 ' "$CASE/stdout" "metrics: --since kept older review activity"
  rc=0
  run_supervisor metrics --since soon || rc=$?
  expect_code 2 "$rc" "metrics: a malformed --since"
  rc=0
  run_supervisor metrics --since 9223372036854775808 || rc=$?
  expect_code 2 "$rc" "metrics: an overflowing --since must be refused"
  pass "metrics count rounds, seat calls, blocks, and tokens per pull request and in one summary"
}

test_metrics_hardening_and_edge_cases() {
  local root h1 h2 h3 pr_dot pr_legacy pr_fail pr_poison rc=0 line receipt
  make_case metrics-hardening "${TWO_SEATS[@]}"

  # Hostile token usage payloads (negative, non-finite, huge, non-object, multi-object)
  # must produce empty token fields without corrupting receipts.
  printf '{"input_tokens": -5, "output_tokens": 1e309}\n' > "$STUB/claude.usage"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || fail "hardening: hostile usage broke review"
  receipt="$(store_dir)/anthropic.claude.claude-test-1.receipt"
  assert_line 'tokens_in=' "$receipt" "hardening: negative token usage must not be recorded"
  assert_line 'tokens_out=' "$receipt" "hardening: non-finite token usage must not be recorded"

  # Fresh home for synthetic metrics edge cases (dots/.failed. in repo path,
  # legacy dir without rounds ledger, failed-only PR, symlinks, poisoned URL,
  # multiple PRs median/max, and --since boundary inclusion).
  make_case metrics-edges "${TWO_SEATS[@]}"
  root="$HOME_DIR/data/merge-review"
  h1='aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
  h2='bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'
  h3='cccccccccccccccccccccccccccccccccccccccc'

  # 1) Repo path containing .failed. with 2 rounds and valid receipts.
  pr_dot="$root/github/github.com/org/job.failed.repro/7"
  mkdir -p "$pr_dot/$h1" "$pr_dot/$h2"
  printf '%s\t100\n%s\t200\n' "$h1" "$h2" > "$pr_dot/rounds"
  printf 'url=https://github.com/org/job.failed.repro/pull/7\nverdict=BLOCK\nstarted=100\ntokens_in=500\ntokens_out=50\n' > "$pr_dot/$h1/seat.a.receipt"
  printf 'url=https://github.com/org/job.failed.repro/pull/7\nverdict=APPROVE\nstarted=200\ntokens_in=\ntokens_out=25\n' > "$pr_dot/$h2/seat.a.receipt"

  # 2) Legacy PR directory without rounds ledger and receipt without token fields.
  pr_legacy="$root/github/github.com/org/legacy/9"
  mkdir -p "$pr_legacy/$h1"
  printf 'url=https://github.com/org/legacy/pull/9\nverdict=APPROVE\nstarted=150\n' > "$pr_legacy/$h1/seat.a.receipt"

  # 3) Failed-only PR (rounds=0, url=unknown:...) plus symlinked receipt & head dir (must be skipped).
  pr_fail="$root/github/github.com/org/onlyfail/11"
  mkdir -p "$pr_fail/$h1"
  printf 'at=300\n' > "$pr_fail/$h1/seat.a.failed.1"
  printf 'url=https://github.com/secret/leak/pull/99\nverdict=BLOCK\nstarted=301\n' > "$CASE/outside.receipt"
  ln -s "$CASE/outside.receipt" "$pr_fail/$h1/symlink.receipt"
  ln -s "$pr_dot/$h1" "$pr_fail/$h3"

  # 4) Poisoned URL with spaces/injected fields must be rejected and fall back to sanitized unknown:.
  pr_poison="$root/github/github.com/org/poison/12"
  mkdir -p "$pr_poison/$h1"
  printf 'url=https://github.com/org/poison/pull/12 rounds=99\nverdict=APPROVE\nstarted=250\ntokens_in=10\ntokens_out=5\n' > "$pr_poison/$h1/seat.a.receipt"

  rc=0
  run_supervisor metrics || rc=$?
  expect_code 0 "$rc" "edges: metrics exit"
  line=$(grep 'url=https://github.com/org/job.failed.repro/pull/7 ' "$CASE/stdout") \
    || fail "edges: .failed. in repo path dropped receipts: $(cat "$CASE/stdout")"
  local field
  for field in rounds=2 seat_calls=2 failed_calls=0 blocks=1 tokens_in=500 tokens_out=75 tokens_unreported=0 first=100 last=200; do
    case " $line " in
      *" $field "*) ;;
      *) fail "edges: expected $field in .failed. repo metrics line: $line" ;;
    esac
  done
  assert_grep 'url=https://github.com/org/legacy/pull/9 rounds=1 seat_calls=1 failed_calls=0 blocks=0 tokens_in=0 tokens_out=0 tokens_unreported=1 first=150 last=150' \
    "$CASE/stdout" "edges: legacy PR without rounds ledger or tokens mismatch"
  assert_grep 'url=unknown:github/github.com/org/onlyfail/11 rounds=0 seat_calls=1 failed_calls=1 blocks=0 ' \
    "$CASE/stdout" "edges: failed-only PR or symlink filtering mismatch"
  case "$(cat "$CASE/stdout")" in
    *"secret/leak"*) fail "edges: symlinked receipt leaked into metrics" ;;
    *"rounds=99"*) fail "edges: poisoned url injected fields into metrics" ;;
  esac
  assert_grep 'url=unknown:github/github.com/org/poison/12 rounds=1 seat_calls=1 ' \
    "$CASE/stdout" "edges: poisoned url did not fall back to unknown:"
  assert_grep 'merge-review-metrics: summary prs=4 rounds_median=1 rounds_max=2 seat_calls=5 tokens_in=510 tokens_out=80 tokens_unreported=1' \
    "$CASE/stdout" "edges: multi-PR summary mismatch"

  # --since boundary is inclusive (last >= since).
  run_supervisor metrics --since 250 || fail "edges: --since 250 failed"
  assert_grep 'merge-review-metrics: summary prs=2 ' "$CASE/stdout" "edges: --since 250 must include last=250 and last=300"
  pass "metrics rejects hostile tokens, preserves .failed. repo paths, skips symlinks, sanitizes urls, and handles multi-PR/legacy cases"
}

# Commit one more change on the reviewed branch and move HEAD_SHA to it.
next_head() {  # <line>
  printf '%s\n' "$1" >> "$REPO/feature.txt"
  git -C "$REPO" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qam "$1"
  HEAD_SHA=$(git -C "$REPO" rev-parse HEAD)
}

# ---- Converging review (config/merge-review ak=) ---------------------------
# These cases run the real agent-kit ak, because ak review owns the rule:
# FM_TEST_AK names it, or the vendored .cursor/bin/ak when it has the review
# command. A host with neither skips them by name unless FM_TEST_REQUIRE_AK=1
# is set, which fails closed instead of skipping.
converge_ak() {
  local ak=${FM_TEST_AK:-$ROOT/.cursor/bin/ak}
  [ -x "$ak" ] || return 1
  ( cd / && "$ak" review 2>&1 ) | grep -q '^usage: ak review ledger add' || return 1
  printf '%s\n' "$ak"
}

CONVERGE_AK=$(converge_ak) || CONVERGE_AK=

converge_skip() {  # <case>
  [ -z "$CONVERGE_AK" ] || return 1
  case "${FM_TEST_REQUIRE_AK:-0}" in
    0 | '') ;;
    1)
      fail "$1: FM_TEST_REQUIRE_AK=1 requires a review-capable ak (set FM_TEST_AK)"
      ;;
    *)
      fail "$1: invalid FM_TEST_REQUIRE_AK=${FM_TEST_REQUIRE_AK} (expected 0 or 1)"
      ;;
  esac
  pass "SKIP: $1 (no ak with the review command; set FM_TEST_AK)"
}

# The pull request adds twenty lines, so a one-line fix stays inside the
# reviewed scope rather than growing it past ak's limit.
converge_case() {  # <name>
  make_case "$1" "${TWO_SEATS[@]}" "ak=$CONVERGE_AK"
  seq 1 20 | sed 's/^/feature line /' > "$REPO/feature.txt"
  git -C "$REPO" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -q --amend -am feature
  HEAD_SHA=$(git -C "$REPO" rev-parse HEAD)
}

# Commit a one-line change to feature.txt and make it the head under review.
converge_next_head() {  # <text>
  { printf '%s\n' "$1"; sed 1d "$REPO/feature.txt"; } > "$REPO/feature.txt.new"
  mv "$REPO/feature.txt.new" "$REPO/feature.txt"
  git -C "$REPO" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qam "$1"
  HEAD_SHA=$(git -C "$REPO" rev-parse HEAD)
}

# What a stand-in reviewer answers after its prose: finding lines and the
# verdict line, with @HEAD@ for the head under review.
set_review() {  # <tool> <line>...
  local tool=$1
  shift
  printf '%s\n' "$@" > "$STUB/$tool.review"
}

set_council() {  # <tool> <line>...
  local tool=$1
  shift
  printf '%s\n' "$@" > "$STUB/$tool.council"
}

run_at_head() {
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO"
}

findings_at_head() {
  run_supervisor findings "$PR_URL" --head "$HEAD_SHA"
}

CLAUDE_SEAT=anthropic.claude.claude-test-1
AGY_SEAT=google.agy.gemini-test-high

test_the_round_counter_spans_heads() {
  local rc=0 first second failed pr
  make_case rounds "${TWO_SEATS[@]}"
  first=$HEAD_SHA
  pr=$(dirname "$(store_dir)")
  run_at_head || fail "rounds: the first head did not approve"
  assert_grep " round=1 " "$CASE/stdout" "rounds: the first reviewed head is not round 1"
  run_at_head || fail "rounds: a rerun at the first head did not approve"
  assert_grep " round=1 " "$CASE/stdout" "rounds: a rerun at one head changed its round"

  next_head 'second head'
  second=$HEAD_SHA
  mkdir -p "$pr/$first/.run.lock"
  printf '%s\n' "$$" > "$pr/$first/.run.lock/pid"
  run_at_head || rc=$?
  expect_code 2 "$rc" "rounds: a round started while the previous round was running"
  assert_grep "still running" "$CASE/stderr" "rounds: the refusal did not name the running previous round"
  assert_equals 1 "$(calls claude)" "rounds: a reviewer was called while the previous round was running"
  mv "$pr/$first/.run.lock" "$CASE/released-run-lock"

  run_at_head || fail "rounds: the second head did not approve"
  assert_grep " round=2 " "$CASE/stdout" "rounds: the second reviewed head is not round 2"
  assert_grep "previous=$first" "$(store_dir)/round" "rounds: round 2 does not name the first head as previous"
  assert_grep "round=2" "$(store_dir)/$CLAUDE_SEAT.receipt" "rounds: the receipt does not carry its round"
  findings_at_head || fail "rounds: findings failed"
  assert_grep "round=2 head=$second previous=$first" "$CASE/stdout" "rounds: findings did not print the round"

  # A head whose every call failed is not a round.
  next_head 'third head'
  failed=$HEAD_SHA
  echo fail > "$STUB/claude.mode"
  echo fail > "$STUB/agy.mode"
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "rounds: a head with no review"
  echo approve > "$STUB/claude.mode"
  echo approve > "$STUB/agy.mode"
  next_head 'fourth head'
  run_at_head || fail "rounds: the fourth head did not approve"
  assert_grep " round=3 " "$CASE/stdout" "rounds: a head with no review counted as a round"
  assert_grep "previous=$second" "$(store_dir)/round" "rounds: round 3 took a head with no review as previous"

  # The head that failed takes the next round when it is reviewed at last.
  HEAD_SHA=$failed
  run_at_head || fail "rounds: the once-failed head did not approve"
  assert_grep " round=4 " "$CASE/stdout" "rounds: a head first reviewed later did not take the next round"

  HEAD_SHA=$first
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 0 "$rc" "rounds: the first head after later rounds"
  assert_grep " round=1 " "$CASE/stdout" "rounds: later rounds changed the first head's round"
  pass "the round counter spans heads, holds on a rerun, skips a head with no review, and waits for the previous round"
}

test_a_round_waits_for_a_running_head_that_has_no_receipt_yet() {
  local rc=0 first second third pr ledger_before calls_before
  make_case running-head "${TWO_SEATS[@]}"
  first=$HEAD_SHA
  pr=$(dirname "$(store_dir)")
  run_at_head || fail "running-head: the first head did not approve"

  # The second head is in the ledger with no receipt, and a run holds it.
  next_head 'second head'
  second=$HEAD_SHA
  echo fail > "$STUB/claude.mode"
  echo fail > "$STUB/agy.mode"
  run_at_head || rc=$?
  expect_code 1 "$rc" "running-head: a head with no review"
  echo approve > "$STUB/claude.mode"
  echo approve > "$STUB/agy.mode"
  mkdir -p "$pr/$second/.run.lock"
  printf '%s\n' "$$" > "$pr/$second/.run.lock/pid"
  ledger_before=$(cat "$pr/rounds")
  calls_before=$(calls claude)

  next_head 'third head'
  third=$HEAD_SHA
  rc=0
  run_at_head || rc=$?
  expect_code 2 "$rc" "running-head: a round started while a head with no receipt was running"
  assert_grep "the review round at $second is still running" "$CASE/stderr" "running-head: the refusal did not name the running head"
  assert_equals "$ledger_before" "$(cat "$pr/rounds")" "running-head: the refused run changed the round ledger"
  [ ! -e "$pr/$third/round" ] || fail "running-head: the refused run recorded a round"
  [ ! -e "$pr/$third/prior.md" ] || fail "running-head: the refused run recorded prior findings"
  assert_equals "$calls_before" "$(calls claude)" "running-head: a reviewer was called while another head was running"

  mv "$pr/$second/.run.lock" "$CASE/released-run-lock"
  run_at_head || fail "running-head: the third head did not approve once the other run ended"
  assert_grep " round=2 " "$CASE/stdout" "running-head: the third head is not round 2"
  assert_grep "previous=$first" "$(store_dir)/round" "running-head: round 2 does not name the first head as previous"
  pass "a round waits for a running head that has no receipt yet, and changes nothing while it waits"
}

test_heads_reviewed_before_rounds_still_count_and_block() {
  local rc=0 first store receipt
  make_case legacy "${TWO_SEATS[@]}"
  first=$HEAD_SHA
  echo block > "$STUB/agy.mode"
  run_at_head || rc=$?
  expect_code 1 "$rc" "legacy: the blocking run"
  # Rewrite the store as a run before review rounds left it.
  store=$(store_dir)
  for receipt in "$store"/*.receipt; do
    grep -v -e '^round=' -e '^prior_sha256=' -e '^delta_sha256=' "$receipt" > "$receipt.tmp"
    mv "$receipt.tmp" "$receipt"
  done
  mkdir "$CASE/after-rounds"
  mv "$store/round" "$(dirname "$store")/rounds" "$CASE/after-rounds/"

  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 1 "$rc" "legacy: check of a BLOCK receipt written before rounds"
  assert_grep "merge-review: blocked head=$first" "$CASE/stdout" "legacy: an existing BLOCK receipt stopped blocking"
  assert_grep "blocks=$AGY_SEAT" "$CASE/stdout" "legacy: the existing dissent is not named"
  assert_no_grep " round=" "$CASE/stdout" "legacy: a head with no round record printed a round"

  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "legacy: a rerun at the blocked head"
  assert_equals 1 "$(calls agy)" "legacy: the existing dissent was called again"
  assert_grep "merge-review: blocked" "$CASE/stdout" "legacy: a rerun cleared an existing BLOCK receipt"

  echo approve > "$STUB/agy.mode"
  next_head 'the fix'
  run_at_head || fail "legacy: the fixed head did not approve ($(cat "$CASE/stdout"))"
  assert_grep " round=2 " "$CASE/stdout" "legacy: the head reviewed before rounds was not counted as round 1"
  assert_grep "previous=$first" "$(store_dir)/round" "legacy: round 2 does not name the earlier head"
  assert_equals 0 "$(wc -c < "$STUB/claude.prior" | tr -d ' ')" "legacy: a head with no finding lines carried a finding"

  HEAD_SHA=$first
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 1 "$rc" "legacy: the blocked head after a later approval"
  assert_grep "merge-review: blocked" "$CASE/stdout" "legacy: a later head cleared the earlier head's BLOCK"
  pass "a head reviewed before rounds counts as a round, and its BLOCK receipt keeps blocking"
}

test_findings_keep_their_ids_and_reach_the_next_round_with_the_delta() {
  local rc=0 first store
  make_case carry "${TWO_SEATS[@]}"
  first=$HEAD_SHA
  set_review claude \
    '- **FINDING NEW | BLOCKING | none | feature.txt:1 | The reader breaks on the first line; guard it.**' \
    'VERDICT: BLOCK @HEAD@'
  set_review agy \
    'FINDING NEW | NON-BLOCKING | none | README.md:1 | The heading has a typo.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  run_at_head || rc=$?
  expect_code 1 "$rc" "carry: round 1 with a blocking finding"
  assert_grep "merge-review: blocked" "$CASE/stdout" "carry: round 1 is not blocked"
  assert_grep " open=F1 " "$CASE/stdout" "carry: the blocking finding has no id in the verdict line"
  assert_equals "prior=no delta=no" "$(tr '\n' ' ' < "$STUB/claude.given" | sed 's/ $//')" \
    "carry: round 1 got prior findings or a delta"
  findings_at_head || fail "carry: findings failed"
  assert_match "^F1	open	none	feature.txt:1	The reader breaks on the first line; guard it.	followup=none$" "$CASE/stdout" \
    "carry: the blocking finding is not listed as open"
  assert_match "^F2	noted	none	README.md:1	" "$CASE/stdout" "carry: the note is not listed"

  next_head 'guarded reader'
  # An approving review that skips an open finding does not count.
  set_review claude \
    'FINDING F1 | RESOLVED | none | feature.txt:1 | The guard is in place at this head.' \
    'VERDICT: APPROVE @HEAD@'
  set_review agy 'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "carry: round 2 with one review that skips F1"
  store=$(store_dir)
  assert_absent "$store/$AGY_SEAT.receipt" "carry: an approval that skipped an open finding left a receipt"
  assert_grep "open finding F1 has no status line" "$CASE/stdout" "carry: the skipped finding was not named"
  assert_grep "merge-review: incomplete" "$CASE/stdout" "carry: one counted review was not incomplete"

  # What the reviewer was given in round 2.
  assert_equals "prior=yes delta=yes" "$(tr '\n' ' ' < "$STUB/claude.given" | sed 's/ $//')" \
    "carry: round 2 did not get the prior findings and the delta"
  assert_match "^F1 | open | none | feature.txt:1 | The reader breaks on the first line; guard it.$" "$STUB/claude.prior" \
    "carry: the open finding did not reach round 2 with its id"
  assert_match "^F2 | noted | none | README.md:1 | " "$STUB/claude.prior" "carry: the note did not reach round 2 with its id"
  assert_match "^+guarded reader$" "$STUB/claude.delta" "carry: the delta lacks the change since the reviewed head"
  assert_no_match "^+the feature$" "$STUB/claude.delta" "carry: the delta repeats the change already reviewed"
  assert_match "^+the feature$" "$store/diff.$(sed -n 's/^diff_sha256=//p' "$store/$CLAUDE_SEAT.receipt").patch" \
    "carry: the whole change is no longer in the reviewed diff"
  assert_equals "diff=yes snapshot=yes repo=no" "$(tr '\n' ' ' < "$STUB/claude.saw" | sed 's/ $//')" \
    "carry: round 2 lost the whole diff or the snapshot"
  assert_grep "still open: F1." "$STUB/claude.prompt" "carry: the prompt does not name the open finding"

  set_review agy \
    'FINDING F1 | RESOLVED | none | feature.txt:1 | Confirmed, the guard covers the first line.' \
    'VERDICT: APPROVE @HEAD@'
  run_at_head || fail "carry: round 2 did not approve once both seats ruled on F1 ($(cat "$CASE/stdout"))"
  assert_equals 2 "$(calls claude)" "carry: the seat that already answered round 2 was called again"
  assert_grep " round=2 " "$CASE/stdout" "carry: the approved head is not round 2"
  assert_no_grep " open=" "$CASE/stdout" "carry: a resolved finding is still open"
  findings_at_head || fail "carry: findings failed"
  assert_match "^F1	resolved	" "$CASE/stdout" "carry: the finding is not listed as resolved"

  # Ids are never reused, and a settled finding keeps its state.
  next_head 'more work'
  set_review claude \
    'FINDING NEW | NON-BLOCKING | none | feature.txt:3 | The new line lacks a comment.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  set_review agy 'VERDICT: APPROVE @HEAD@'
  run_at_head || fail "carry: round 3 did not approve ($(cat "$CASE/stdout"))"
  findings_at_head || fail "carry: findings failed"
  assert_match "^F1	resolved	" "$CASE/stdout" "carry: a resolved finding changed state in a later round"
  assert_match "^F3	noted	none	feature.txt:3	" "$CASE/stdout" "carry: a new finding did not take the next id"

  HEAD_SHA=$first
  findings_at_head || fail "carry: findings failed"
  assert_match "^F1	open	" "$CASE/stdout" "carry: later rounds rewrote the first head's findings"
  pass "findings keep their ids, later rounds get the open ones with the delta, and the whole change stays under review"
}

test_a_dissent_is_kept_whatever_its_form() {
  local rc=0
  make_case dissent "${THREE_SEATS[@]}"
  set_review claude \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | The reader breaks on the first line.' \
    'VERDICT: BLOCK @HEAD@'
  run_at_head || rc=$?
  expect_code 1 "$rc" "dissent: round 1"

  next_head 'second head'
  # A BLOCK with a malformed finding line and no status for F1.
  set_review claude \
    'FINDING this line does not fit the form' \
    'VERDICT: BLOCK @HEAD@'
  # An approval with a malformed finding line.
  set_review agy \
    'FINDING F1 | RESOLVED | none | feature.txt:1 | Fixed.' \
    'FINDING NEW | SEVERE | none | feature.txt:2 | An unknown status.' \
    'VERDICT: APPROVE @HEAD@'
  set_review grok \
    'FINDING F1 | RESOLVED | none | feature.txt:1 | Fixed.' \
    'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "dissent: round 2"
  assert_grep "blocks=$CLAUDE_SEAT" "$CASE/stdout" "dissent: a BLOCK with a malformed finding line was discarded"
  assert_absent "$(store_dir)/$AGY_SEAT.receipt" "dissent: an approval with a malformed finding line left a receipt"
  assert_present "$(store_dir)/xai.grok.grok-test.receipt" "dissent: the spare did not replace the review that did not count"
  assert_grep " open=F1 " "$CASE/stdout" "dissent: a dissent that gave an open finding no status released it"
  pass "a BLOCK is recorded whatever its finding lines look like, and an approval with a malformed line is not"
}

# Two approved heads, so the next head is round three.
two_approved_rounds() {
  run_at_head || fail "$1: round 1 did not approve"
  next_head 'second head'
  run_at_head || fail "$1: round 2 did not approve"
  next_head 'third head'
}

test_round_three_defers_an_edge_case_only_when_both_seats_agree() {
  local rc=0
  make_case defer "${TWO_SEATS[@]}"
  set_review claude \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | An empty file makes the reader loop.' \
    'VERDICT: BLOCK @HEAD@'
  run_at_head || rc=$?
  expect_code 1 "$rc" "defer: round 1"

  next_head 'second head'
  # Before round three an edge case still blocks.
  set_review claude \
    'FINDING F1 | EDGE-CASE | none | feature.txt:1 | Only an empty file triggers it.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  set_review agy \
    'FINDING F1 | EDGE-CASE | none | feature.txt:1 | Only an empty file triggers it.' \
    'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "defer: round 2 with an edge case"
  assert_grep "merge-review: blocked" "$CASE/stdout" "defer: an edge case was deferred before round three"
  assert_grep " open=F1 " "$CASE/stdout" "defer: the round 2 edge case is not open"

  next_head 'third head'
  # One seat calls it a regression: it blocks, with no BLOCK verdict needed.
  set_review agy \
    'FINDING F1 | REGRESSION | none | feature.txt:1 | An empty file worked at the merge base.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "defer: round 3 with one seat calling a regression"
  assert_grep "merge-review: blocked" "$CASE/stdout" "defer: one seat deferred a finding the other calls a regression"
  assert_grep " open=F1 " "$CASE/stdout" "defer: the regression is not open"
  assert_grep "blocks=none" "$CASE/stdout" "defer: the case no longer shows an open finding blocking without a BLOCK verdict"

  next_head 'fourth head'
  set_review agy \
    'FINDING F1 | EDGE-CASE | none | feature.txt:1 | Agreed, the merge base loops the same way.' \
    'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "defer: round 4 before the follow-up is recorded"
  assert_grep "merge-review: incomplete" "$CASE/stdout" "defer: a deferred finding approved with no follow-up"
  assert_grep " deferred=F1 " "$CASE/stdout" "defer: the deferred finding is not named"
  assert_grep "has no recorded follow-up" "$CASE/stdout" "defer: the missing follow-up was not reported"
  assert_equals 0 "$(cat "$STUB"/*.council-calls 2>/dev/null | wc -l | tr -d ' ')" \
    "defer: seats that both ruled in their reviews were asked again"

  rc=0
  run_supervisor followup "$PR_URL" --head "$HEAD_SHA" --finding F2 --ref 'backlog item 12' || rc=$?
  expect_code 2 "$rc" "defer: a follow-up for a finding that does not exist"
  rc=0
  run_supervisor followup "$PR_URL" --head "$HEAD_SHA" --finding F1 --ref 'backlog item 12' || rc=$?
  expect_code 0 "$rc" "defer: recording the follow-up ($(cat "$CASE/stderr"))"
  rc=0
  run_supervisor followup "$PR_URL" --head "$HEAD_SHA" --finding F1 --ref 'backlog item 99' || rc=$?
  expect_code 2 "$rc" "defer: replacing a recorded follow-up"
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 0 "$rc" "defer: check once the follow-up is recorded ($(cat "$CASE/stdout"))"
  assert_grep "merge-review: approved" "$CASE/stdout" "defer: two agreeing seats and a follow-up did not approve"
  assert_grep " deferred=F1 " "$CASE/stdout" "defer: the approved line hides the deferred finding"
  findings_at_head || fail "defer: findings failed"
  assert_match "^F1	deferred	.*	followup=backlog item 12$" "$CASE/stdout" "defer: findings does not show the follow-up"

  rc=0
  run_supervisor followup "$PR_URL" --head "$HEAD_SHA" --finding F1 --ref 'backlog item 12' || rc=$?
  expect_code 0 "$rc" "defer: recording the same follow-up again"
  pass "from round three an edge case is deferred only when both seats agree, and approves only with a recorded follow-up"
}

test_the_council_rules_on_a_new_edge_case_in_round_three() {
  local rc=0 store
  make_case council "${TWO_SEATS[@]}"
  two_approved_rounds council
  set_review claude \
    'FINDING NEW | EDGE-CASE | none | feature.txt:3 | A file over 2 GB overflows the counter.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  # The other seat gives no usable answer: the finding waits.
  run_at_head || rc=$?
  expect_code 1 "$rc" "council: round 3 with no council answer"
  assert_grep "merge-review: incomplete" "$CASE/stdout" "council: a finding one seat never ruled on did not wait"
  assert_grep "waits for a seat" "$CASE/stdout" "council: the wait was not reported"
  assert_equals 1 "$(wc -l < "$STUB/agy.council-calls" | tr -d ' ')" "council: the other seat was not asked once"
  assert_absent "$STUB/claude.council-calls" "council: the seat that raised the finding was asked to rule on it"
  assert_match "^F1 | none | feature.txt:3 | A file over 2 GB overflows the counter. | reviews/$CLAUDE_SEAT.review.md$" \
    "$STUB/agy.council-findings" "council: the asked seat did not get the finding and its review"
  assert_grep "$CLAUDE_SEAT.review.md" "$STUB/agy.council-reviews" "council: the asked seat did not get the review"
  assert_grep "Rule on these findings: F1." "$STUB/agy.council-prompt" "council: the prompt does not name the finding"

  set_council agy \
    'DISPOSITION F1 | EDGE-CASE | none | The merge base uses the same 32-bit counter, so nothing regressed.' \
    'COUNCIL: DONE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "council: round 3 once the council answered"
  store=$(store_dir)
  assert_present "$store/$AGY_SEAT.council.1.ruling" "council: the ruling was not recorded"
  assert_equals 3 "$(calls claude)" "council: a seat was asked to review the head again"
  assert_equals 3 "$(calls agy)" "council: a seat was asked to review the head again"
  assert_grep " deferred=F1 " "$CASE/stdout" "council: the agreed edge case is not deferred"
  run_supervisor followup "$PR_URL" --head "$HEAD_SHA" --finding F1 --ref 'https://example.invalid/issues/4' \
    || fail "council: the follow-up was refused ($(cat "$CASE/stderr"))"
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 0 "$rc" "council: check with the ruling and the follow-up ($(cat "$CASE/stdout"))"

  # An edited council answer no longer counts.
  printf 'edited\n' >> "$store/$AGY_SEAT.council.1.md"
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 1 "$rc" "council: check after the council answer changed"
  assert_grep "waits for a seat" "$CASE/stdout" "council: an edited council answer still counted"
  pass "in round three the other seat rules on a new edge case, and the finding waits until it does"
}

test_the_council_can_hold_a_new_edge_case_as_a_regression() {
  local rc=0
  make_case council-regression "${TWO_SEATS[@]}"
  two_approved_rounds council-regression
  set_review claude \
    'FINDING NEW | EDGE-CASE | none | feature.txt:3 | A file over 2 GB overflows the counter.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  set_council agy \
    'DISPOSITION F1 | REGRESSION | none | The merge base used a 64-bit counter, so large files worked before.' \
    'COUNCIL: DONE @HEAD@'
  run_at_head || rc=$?
  expect_code 1 "$rc" "council-regression: round 3"
  assert_grep "merge-review: blocked" "$CASE/stdout" "council-regression: one seat deferred a finding the other calls a regression"
  assert_grep " open=F1 " "$CASE/stdout" "council-regression: the finding is not open"
  rc=0
  run_supervisor followup "$PR_URL" --head "$HEAD_SHA" --finding F1 --ref 'backlog item 3' || rc=$?
  expect_code 2 "$rc" "council-regression: a follow-up for an open finding"
  assert_grep "only a deferred finding takes a follow-up" "$CASE/stderr" "council-regression: the refusal did not say why"
  pass "a seat that calls a new edge case a regression keeps it blocking, and an open finding takes no follow-up"
}

test_unsupported_findings_are_dropped_with_evidence() {
  local rc=0
  make_case unsupported "${TWO_SEATS[@]}"
  set_review claude \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | The reader may read past the end.' \
    'VERDICT: BLOCK @HEAD@'
  run_at_head || rc=$?
  expect_code 1 "$rc" "unsupported: round 1"

  next_head 'second head'
  # One seat alone cannot drop it.
  set_review claude \
    'FINDING F1 | BLOCKING | none | feature.txt:1 | Still reads past the end.' \
    'VERDICT: BLOCK @HEAD@'
  set_review agy \
    'FINDING F1 | UNSUPPORTED | none | feature.txt:1 | The reader stops at the length it was given; no read past the end exists.' \
    'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "unsupported: round 2"
  assert_grep " open=F1 " "$CASE/stdout" "unsupported: one seat dropped a finding the other holds"

  next_head 'third head'
  # No evidence is not a disposition.
  set_review claude \
    'FINDING F1 | UNSUPPORTED | none | feature.txt:1 |' \
    'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "unsupported: round 3 with a disposition that gives no evidence"
  assert_absent "$(store_dir)/$CLAUDE_SEAT.receipt" "unsupported: a disposition with no evidence left a receipt"

  set_review claude \
    'FINDING F1 | UNSUPPORTED | none | feature.txt:1 | I traced the read loop again: the bound check on line 4 stops it.' \
    'VERDICT: APPROVE @HEAD@'
  run_at_head || fail "unsupported: round 3 did not approve ($(cat "$CASE/stdout"))"
  assert_grep " dropped=F1 " "$CASE/stdout" "unsupported: the dropped finding is not named"
  assert_no_grep " open=" "$CASE/stdout" "unsupported: a dropped finding is still open"
  pass "a finding every seat calls unsupported, with evidence, is dropped; one seat alone cannot drop it"
}

test_security_destructive_and_data_loss_findings_always_block() {
  local rc=0
  make_case classed "${TWO_SEATS[@]}"
  two_approved_rounds classed
  # A classed finding is never an edge case, whatever the reviewer calls it.
  set_review claude \
    'FINDING NEW | EDGE-CASE | data-loss | feature.txt:3 | A crash mid-write truncates the file.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  run_at_head || rc=$?
  expect_code 1 "$rc" "classed: round 3 with a data-loss edge case"
  assert_grep "merge-review: blocked" "$CASE/stdout" "classed: a data-loss finding was deferred"
  assert_grep " open=F1 " "$CASE/stdout" "classed: the data-loss finding is not open"
  assert_absent "$STUB/agy.council-calls" "classed: a finding that cannot be deferred was put to the council"

  # The class stays once given, even when both seats later drop it.
  next_head 'fourth head'
  set_review claude \
    'FINDING F1 | EDGE-CASE | none | feature.txt:3 | Only a crash triggers it.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  set_review agy \
    'FINDING F1 | EDGE-CASE | none | feature.txt:3 | Only a crash triggers it.' \
    'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "classed: round 4 with both seats relabelling the finding"
  assert_grep "merge-review: blocked" "$CASE/stdout" "classed: two seats deferred a data-loss finding"
  findings_at_head || fail "classed: findings failed"
  assert_match "^F1	open	data-loss	" "$CASE/stdout" "classed: the finding lost its class"

  next_head 'fifth head'
  set_review claude \
    'FINDING F1 | RESOLVED | none | feature.txt:3 | The write now goes to a temporary file first.' \
    'VERDICT: APPROVE @HEAD@'
  set_review agy \
    'FINDING F1 | RESOLVED | none | feature.txt:3 | Confirmed: write, then rename.' \
    'VERDICT: APPROVE @HEAD@'
  run_at_head || fail "classed: the fixed head did not approve ($(cat "$CASE/stdout"))"

  # A seat's council disposition can give the class.
  make_case classed-council "${TWO_SEATS[@]}"
  two_approved_rounds classed-council
  set_review claude \
    'FINDING NEW | EDGE-CASE | none | feature.txt:3 | A crafted name escapes the output directory.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  set_council agy \
    'DISPOSITION F1 | EDGE-CASE | security | It is rare, but it lets a file be written outside the directory.' \
    'COUNCIL: DONE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "classed-council: round 3"
  assert_grep "merge-review: blocked" "$CASE/stdout" "classed-council: a finding one seat calls a security hole was deferred"

  # A classed note blocks in any round.
  make_case classed-new-note "${TWO_SEATS[@]}"
  set_review claude \
    'FINDING NEW | NON-BLOCKING | destructive | feature.txt:1 | The cleanup removes the whole directory.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "classed-new-note: round 1"
  assert_grep "merge-review: blocked" "$CASE/stdout" "classed-new-note: a destructive finding passed as a note"
  pass "a security, destructive, or data-loss finding is never deferred or noted, and keeps its class"
}

test_one_seat_alone_never_settles_a_finding() {
  local rc=0
  make_case oneseat "${TWO_SEATS[@]}"
  set_review claude \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | An empty file makes the reader loop.' \
    'FINDING NEW | BLOCKING | none | feature.txt:2 | A long line is cut without notice.' \
    'VERDICT: BLOCK @HEAD@'
  run_at_head || rc=$?
  expect_code 1 "$rc" "oneseat: round 1"

  next_head 'second head'
  set_review claude \
    'FINDING F1 | BLOCKING | none | feature.txt:1 | The empty file still loops.' \
    'FINDING F2 | BLOCKING | none | feature.txt:2 | The long line is still cut.' \
    'VERDICT: BLOCK @HEAD@'
  set_review agy \
    'FINDING F1 | BLOCKING | none | feature.txt:1 | The empty file still loops.' \
    'FINDING F2 | BLOCKING | none | feature.txt:2 | The long line is still cut.' \
    'VERDICT: BLOCK @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "oneseat: round 2"

  next_head 'third head'
  # Round three, and only one seat answers: its rulings settle nothing.
  echo fail > "$STUB/agy.mode"
  set_review claude \
    'FINDING F1 | EDGE-CASE | none | feature.txt:1 | Only an empty file triggers it.' \
    'FINDING F2 | UNSUPPORTED | none | feature.txt:2 | No line in the change is cut.' \
    'FINDING NEW | EDGE-CASE | none | feature.txt:3 | A file of blank lines is slow.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "oneseat: round 3 with one seat"
  assert_grep "merge-review: incomplete" "$CASE/stdout" "oneseat: one seat's review was not reported incomplete"
  assert_grep "one model family" "$CASE/stdout" "oneseat: the missing second model family was not the reason"
  assert_no_grep " deferred=" "$CASE/stdout" "oneseat: one seat alone deferred a finding"
  assert_no_grep " dropped=" "$CASE/stdout" "oneseat: one seat alone dropped a finding"
  findings_at_head || fail "oneseat: findings failed"
  assert_match "^F1	pending	" "$CASE/stdout" "oneseat: the earlier finding one seat calls an edge case is not waiting"
  assert_match "^F2	pending	" "$CASE/stdout" "oneseat: the earlier finding one seat calls unsupported is not waiting"
  assert_match "^F3	pending	" "$CASE/stdout" "oneseat: the new edge case of one seat is not waiting"
  rc=0
  run_supervisor followup "$PR_URL" --head "$HEAD_SHA" --finding F1 --ref 'backlog item 12' || rc=$?
  expect_code 2 "$rc" "oneseat: a follow-up recorded before a second seat ruled"
  [ ! -e "$(dirname "$(store_dir)")/followups/F1" ] || fail "oneseat: a follow-up record exists before a second seat ruled"

  # The second seat reviews the same head and holds one finding.
  echo approve > "$STUB/agy.mode"
  set_review agy \
    'FINDING F1 | REGRESSION | none | feature.txt:1 | An empty file worked at the merge base.' \
    'FINDING F2 | UNSUPPORTED | none | feature.txt:2 | Agreed, no line is cut.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  set_council agy \
    'DISPOSITION F3 | EDGE-CASE | none | The merge base is slow in the same way.' \
    'COUNCIL: DONE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "oneseat: round 3 with both seats"
  assert_grep "merge-review: blocked" "$CASE/stdout" "oneseat: the regression the second seat holds does not block"
  assert_grep " open=F1 " "$CASE/stdout" "oneseat: the finding the second seat holds is not open"
  assert_grep " deferred=F3 " "$CASE/stdout" "oneseat: the edge case both seats agree on is not deferred"
  assert_grep " dropped=F2 " "$CASE/stdout" "oneseat: the finding both seats call unsupported is not dropped"
  rc=0
  run_supervisor followup "$PR_URL" --head "$HEAD_SHA" --finding F1 --ref 'backlog item 12' || rc=$?
  expect_code 2 "$rc" "oneseat: a follow-up for a finding a seat holds as a regression"
  pass "one seat alone never defers, drops, or resolves a finding, and no follow-up is recorded before a second model family rules"
}

# Rewrite the merge base a stored receipt names, as when the base branch moved
# under an unchanged head.
move_receipt_base() {  # <seat-id>
  local receipt
  receipt="$(store_dir)/$1.receipt"
  sed "s/^base=.*$/base=$OTHER_HEAD/" "$receipt" > "$CASE/r" && cp "$CASE/r" "$receipt"
}

test_a_moved_merge_base_never_replaces_a_review_that_holds_a_finding() {
  local rc=0 live_base
  make_case stale-finding "${TWO_SEATS[@]}"
  # An approving verdict over a blocking line: the finding blocks, the verdict does not.
  set_review claude \
    'FINDING NEW | BLOCKING | data-loss | feature.txt:1 | A crash mid-write truncates the file.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  run_at_head || rc=$?
  expect_code 1 "$rc" "stale-finding: round 1"
  assert_grep " open=F1 " "$CASE/stdout" "stale-finding: the data-loss finding is not open"
  assert_grep "blocks=none" "$CASE/stdout" "stale-finding: the case no longer shows a finding under an approving verdict"
  live_base=$(sed -n 's/^base=//p' "$(store_dir)/$CLAUDE_SEAT.receipt")
  move_receipt_base "$CLAUDE_SEAT"
  move_receipt_base "$AGY_SEAT"

  # The same reviewer would now approve with no finding at all.
  rm "$STUB/claude.review"
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "stale-finding: rerun after the merge base moved"
  assert_no_grep "merge-review: approved" "$CASE/stdout" "stale-finding: the rerun approved a head with a data-loss finding"
  assert_equals 1 "$(calls claude)" "stale-finding: the seat that holds the finding was called again"
  assert_equals 2 "$(calls agy)" "stale-finding: the plain approval was not refreshed"
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" --base "$live_base" || rc=$?
  expect_code 1 "$rc" "stale-finding: check at the live merge base"
  assert_no_grep "merge-review: approved" "$CASE/stdout" "stale-finding: check approved a head with a data-loss finding"
  findings_at_head || fail "stale-finding: findings failed"
  assert_match "^F1	open	data-loss	" "$CASE/stdout" "stale-finding: the finding was lost with the stale review"

  # The next head still gets it.
  next_head 'second head'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "stale-finding: round 2 with reviews that skip the open finding"
  assert_match "^F1 | open | data-loss | feature.txt:1 | A crash mid-write truncates the file.$" "$STUB/agy.prior" \
    "stale-finding: the next round did not get the finding"

  # From round three a new edge case is held the same way.
  make_case stale-edge "${TWO_SEATS[@]}"
  two_approved_rounds stale-edge
  set_review claude \
    'FINDING NEW | EDGE-CASE | none | feature.txt:3 | A file over 2 GB overflows the counter.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  set_council agy \
    'DISPOSITION F1 | EDGE-CASE | none | The merge base uses the same 32-bit counter.' \
    'COUNCIL: DONE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "stale-edge: round 3"
  assert_grep " deferred=F1 " "$CASE/stdout" "stale-edge: the agreed edge case is not deferred"
  move_receipt_base "$CLAUDE_SEAT"
  move_receipt_base "$AGY_SEAT"
  rm "$STUB/claude.review"
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "stale-edge: rerun after the merge base moved"
  assert_no_grep "merge-review: approved" "$CASE/stdout" "stale-edge: the rerun approved without the edge case"
  assert_equals 3 "$(calls claude)" "stale-edge: the seat that raised the edge case was called again"
  findings_at_head || fail "stale-edge: findings failed"
  assert_match "^F1	" "$CASE/stdout" "stale-edge: the edge case was lost with the stale review"

  # A council answer that gives a finding its class is kept with its seat's approval.
  make_case stale-council "${TWO_SEATS[@]}"
  two_approved_rounds stale-council
  set_review claude \
    'FINDING NEW | EDGE-CASE | none | feature.txt:3 | A crafted name escapes the output directory.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  set_council agy \
    'DISPOSITION F1 | EDGE-CASE | security | It is rare, but it lets a file be written outside the directory.' \
    'COUNCIL: DONE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "stale-council: round 3"
  assert_grep " open=F1 " "$CASE/stdout" "stale-council: the security finding is not open"
  move_receipt_base "$CLAUDE_SEAT"
  move_receipt_base "$AGY_SEAT"
  sed "s/^base=.*$/base=$OTHER_HEAD/" "$(store_dir)/$AGY_SEAT.council.1.ruling" > "$CASE/r" \
    && cp "$CASE/r" "$(store_dir)/$AGY_SEAT.council.1.ruling"
  rm "$STUB/claude.review" "$STUB/agy.council"
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "stale-council: rerun after the merge base moved"
  assert_equals 3 "$(calls agy)" "stale-council: the seat whose council answer gives the class was called again"
  next_head 'fourth head'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "stale-council: round 4 with reviews that skip the open finding"
  assert_match "^F1 | open | security | " "$STUB/agy.prior" "stale-council: the next round lost the finding's class"

  # An edge-case ruling on an earlier finding is held the same way: the seats
  # disagree, so the finding is open, and a rerun must not settle it.
  make_case stale-inherited "${TWO_SEATS[@]}"
  set_review claude \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | An empty file makes the reader loop.' \
    'VERDICT: BLOCK @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "stale-inherited: round 1"
  next_head 'second head'
  set_review claude \
    'FINDING F1 | BLOCKING | none | feature.txt:1 | The empty file still loops.' \
    'VERDICT: BLOCK @HEAD@'
  set_review agy \
    'FINDING F1 | BLOCKING | none | feature.txt:1 | The empty file still loops.' \
    'VERDICT: BLOCK @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "stale-inherited: round 2"
  next_head 'third head'
  set_review claude \
    'FINDING F1 | EDGE-CASE | none | feature.txt:1 | Only an empty file triggers it.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  set_review agy \
    'FINDING F1 | UNSUPPORTED | none | feature.txt:1 | The loop has a bound on line 4, so it ends.' \
    'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "stale-inherited: round 3"
  assert_grep " open=F1 " "$CASE/stdout" "stale-inherited: the finding the seats disagree on is not open"
  live_base=$(sed -n 's/^base=//p' "$(store_dir)/$CLAUDE_SEAT.receipt")
  move_receipt_base "$CLAUDE_SEAT"
  move_receipt_base "$AGY_SEAT"
  # Both reviewers would now call the finding unsupported.
  set_review claude \
    'FINDING F1 | UNSUPPORTED | none | feature.txt:1 | The loop has a bound on line 4, so it ends.' \
    'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "stale-inherited: rerun after the merge base moved"
  assert_no_grep "merge-review: approved" "$CASE/stdout" "stale-inherited: the rerun approved a head with an open finding"
  assert_equals 3 "$(calls claude)" "stale-inherited: the seat that calls the finding an edge case was called again"
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" --base "$live_base" || rc=$?
  expect_code 1 "$rc" "stale-inherited: check at the live merge base"
  assert_no_grep "merge-review: approved" "$CASE/stdout" "stale-inherited: check approved a head whose open finding a rerun settled"
  findings_at_head || fail "stale-inherited: findings failed"
  assert_match "^F1	open	" "$CASE/stdout" "stale-inherited: a rerun settled the open finding"

  # A review that gives an earlier finding a class on a resolved line is held
  # the same way, so the class stays with the finding.
  make_case stale-class "${TWO_SEATS[@]}"
  set_review claude \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | A crafted name reaches the shell.' \
    'VERDICT: BLOCK @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "stale-class: round 1"
  next_head 'second head'
  set_review claude \
    'FINDING F1 | RESOLVED | security | feature.txt:1 | The name is now quoted, and it was a shell injection.' \
    'VERDICT: APPROVE @HEAD@'
  set_review agy \
    'FINDING F1 | BLOCKING | none | feature.txt:1 | A crafted name still reaches the shell.' \
    'VERDICT: BLOCK @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "stale-class: round 2"
  assert_grep " open=F1 " "$CASE/stdout" "stale-class: the finding the seats disagree on is not open"
  move_receipt_base "$CLAUDE_SEAT"
  move_receipt_base "$AGY_SEAT"
  set_review claude \
    'FINDING F1 | RESOLVED | none | feature.txt:1 | The name is now quoted.' \
    'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "stale-class: rerun after the merge base moved"
  assert_equals 2 "$(calls claude)" "stale-class: the seat that gives the finding its class was called again"
  next_head 'third head'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "stale-class: round 3 with reviews that skip the open finding"
  assert_match "^F1 | open | security | " "$STUB/agy.prior" "stale-class: the next round lost the finding's class"
  pass "a rerun after the merge base moved keeps a review that holds a finding, so the finding is never lost"
}

test_an_edge_case_is_deferred_only_when_every_seat_calls_it_one() {
  local rc=0
  make_case mixed "${TWO_SEATS[@]}"
  set_review claude \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | An empty file makes the reader loop.' \
    'VERDICT: BLOCK @HEAD@'
  run_at_head || rc=$?
  expect_code 1 "$rc" "mixed: round 1"
  next_head 'second head'
  set_review claude \
    'FINDING F1 | BLOCKING | none | feature.txt:1 | The empty file still loops.' \
    'VERDICT: BLOCK @HEAD@'
  set_review agy \
    'FINDING F1 | BLOCKING | none | feature.txt:1 | The empty file still loops.' \
    'VERDICT: BLOCK @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "mixed: round 2"

  next_head 'third head'
  # One seat calls it an edge case, the other says there is no defect.
  set_review claude \
    'FINDING F1 | EDGE-CASE | none | feature.txt:1 | Only an empty file triggers it.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  set_review agy \
    'FINDING F1 | UNSUPPORTED | none | feature.txt:1 | The loop has a bound on line 4, so it ends.' \
    'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "mixed: round 3 with an edge case and an unsupported ruling"
  assert_grep "merge-review: blocked" "$CASE/stdout" "mixed: one seat alone deferred a finding"
  assert_grep " open=F1 " "$CASE/stdout" "mixed: the finding the seats disagree on is not open"
  assert_no_grep " deferred=" "$CASE/stdout" "mixed: a finding one seat calls unsupported was deferred"
  assert_no_grep " dropped=" "$CASE/stdout" "mixed: a finding one seat calls an edge case was dropped"
  rc=0
  run_supervisor followup "$PR_URL" --head "$HEAD_SHA" --finding F1 --ref 'backlog item 12' || rc=$?
  expect_code 2 "$rc" "mixed: a follow-up for a finding only one seat defers"
  assert_grep "only a deferred finding takes a follow-up" "$CASE/stderr" "mixed: the refusal did not say why"
  assert_absent "$STUB/ak.calls" "mixed: a home with no council roster asked a council"
  assert_grep "Choose BLOCK only when a REGRESSION, or" "$STUB/claude.prompt" \
    "mixed: with no council roster the round-three prompt changed"

  next_head 'fourth head'
  # A seat that calls it fixed does not agree to defer it either.
  set_review agy \
    'FINDING F1 | RESOLVED | none | feature.txt:1 | The reader now returns on an empty file.' \
    'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "mixed: round 4 with an edge case and a resolved ruling"
  assert_grep " open=F1 " "$CASE/stdout" "mixed: a finding one seat calls resolved was deferred"

  next_head 'fifth head'
  set_review agy \
    'FINDING F1 | EDGE-CASE | none | feature.txt:1 | Agreed, the merge base loops the same way.' \
    'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "mixed: round 5 before the follow-up is recorded"
  assert_grep " deferred=F1 " "$CASE/stdout" "mixed: the finding every seat calls an edge case is not deferred"

  # The council's answer counts the same way.
  make_case mixed-council "${TWO_SEATS[@]}"
  two_approved_rounds mixed-council
  set_review claude \
    'FINDING NEW | EDGE-CASE | none | feature.txt:3 | A file over 2 GB overflows the counter.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  set_council agy \
    'DISPOSITION F1 | UNSUPPORTED | none | The counter is 64-bit on line 2, so it cannot overflow.' \
    'COUNCIL: DONE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "mixed-council: round 3"
  assert_grep "merge-review: blocked" "$CASE/stdout" "mixed-council: one seat alone deferred a new edge case"
  assert_grep " open=F1 " "$CASE/stdout" "mixed-council: the new edge case the council calls unsupported is not open"
  pass "from round three an edge case is deferred only when every seat calls it one; any other ruling beside it keeps it open"
}

test_a_follow_up_must_name_where_it_was_filed() {
  local rc=0 record
  make_case blank-ref "${TWO_SEATS[@]}"
  two_approved_rounds blank-ref
  set_review claude \
    'FINDING NEW | EDGE-CASE | none | feature.txt:3 | A file over 2 GB overflows the counter.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  set_council agy \
    'DISPOSITION F1 | EDGE-CASE | none | The merge base uses the same 32-bit counter.' \
    'COUNCIL: DONE @HEAD@'
  run_at_head || rc=$?
  expect_code 1 "$rc" "blank-ref: round 3"
  assert_grep " deferred=F1 " "$CASE/stdout" "blank-ref: the agreed edge case is not deferred"
  record="$(dirname "$(store_dir)")/followups/F1"

  rc=0
  run_supervisor followup "$PR_URL" --head "$HEAD_SHA" --finding F1 --ref '   ' || rc=$?
  expect_code 2 "$rc" "blank-ref: a follow-up that names nothing"
  assert_grep "--ref requires one line of text" "$CASE/stderr" "blank-ref: the refusal did not say why"
  assert_absent "$record" "blank-ref: a follow-up that names nothing left a record"
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 1 "$rc" "blank-ref: check after the refused follow-up"
  assert_grep "has no recorded follow-up" "$CASE/stdout" "blank-ref: check did not report the missing follow-up"

  # A record that names nothing does not count either, however it got there.
  mkdir -p "$(dirname "$record")"
  printf 'finding=F1\nhead=%s\nref=   \nat=1\n' "$HEAD_SHA" > "$record"
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 1 "$rc" "blank-ref: check with a record that names nothing"
  assert_grep "has no recorded follow-up" "$CASE/stdout" "blank-ref: a record that names nothing counted as a follow-up"
  findings_at_head || fail "blank-ref: findings failed"
  assert_match "^F1	deferred	.*	followup=none$" "$CASE/stdout" "blank-ref: findings shows a follow-up that names nothing"

  printf 'finding=F1\nhead=%s\nref=backlog item 7\nat=1\n' "$HEAD_SHA" > "$record"
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 0 "$rc" "blank-ref: check with a record that names where it was filed ($(cat "$CASE/stdout"))"
  pass "a follow-up counts only when it names where the finding was filed"
}

test_a_model_name_cannot_take_the_council_file_names() {
  local rc=0 spec n=0
  for spec in 'seat=google:agy:gemini.council.2' 'seat=google:agy:gemini.council'; do
    n=$((n + 1))
    make_case "council-name-$n" 'seat=anthropic:claude:claude-test-1' "$spec"
    rc=0
    run_at_head || rc=$?
    expect_code 2 "$rc" "council-name: run with $spec"
    assert_grep 'cannot hold the part ".council"' "$CASE/stderr" "council-name: the refusal for $spec did not say why"
    assert_equals 0 "$(calls claude)" "council-name: a seat was called under $spec"
    rc=0
    run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
    expect_code 2 "$rc" "council-name: check with $spec"
  done
  # Only the exact part is reserved.
  make_case council-name-ok 'seat=anthropic:claude:claude-test-1' 'seat=google:agy:gemini.councils-2'
  run_at_head || fail "council-name-ok: a model name that only resembles the part was refused ($(cat "$CASE/stderr"))"
  pass "a model name that would share a seat's council file names is refused before any seat runs"
}

test_a_finding_of_a_seat_that_left_the_config_reaches_the_next_round() {
  local rc=0
  make_case rotated "${TWO_SEATS[@]}"
  set_review claude \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | An empty file makes the reader loop.' \
    'VERDICT: BLOCK @HEAD@'
  run_at_head || rc=$?
  expect_code 1 "$rc" "rotated: round 1"
  assert_grep " open=F1 " "$CASE/stdout" "rotated: the finding is not open"

  # The seat that holds the finding leaves the config before the next head.
  printf '%s\n' 'seat=google:agy:gemini-test-high' 'seat=xai:grok:grok-test' > "$HOME_DIR/config/merge-review"
  next_head 'second head'
  set_review agy \
    'FINDING F1 | BLOCKING | none | feature.txt:1 | The empty file still loops.' \
    'VERDICT: BLOCK @HEAD@'
  set_review grok \
    'FINDING F1 | UNSUPPORTED | none | feature.txt:1 | The loop has a bound on line 4, so it ends.' \
    'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "rotated: round 2 with the new seats"
  assert_match "^F1 | open | none | feature.txt:1 | An empty file makes the reader loop.$" "$STUB/grok.prior" \
    "rotated: the next round did not get the finding of the seat that left"
  assert_grep "merge-review: blocked" "$CASE/stdout" "rotated: the finding no longer blocks"
  assert_grep " open=F1 " "$CASE/stdout" "rotated: the finding of the seat that left is not open"
  assert_present "$(store_dir)/xai.grok.grok-test.receipt" "rotated: a ruling on the carried finding left no receipt"

  # A seat that left settles nothing: its approval of the old head is not counted there.
  make_case rotated-approval "${TWO_SEATS[@]}"
  run_at_head || fail "rotated-approval: round 1 did not approve"
  printf '%s\n' 'seat=google:agy:gemini-test-high' 'seat=xai:grok:grok-test' > "$HOME_DIR/config/merge-review"
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 1 "$rc" "rotated-approval: check after the seat left the config"
  assert_grep "the seat is not declared in config/merge-review" "$CASE/stdout" "rotated-approval: a seat that left still counted"

  # A class the seat that left gave a finding stays with the finding, even on
  # a line that does not hold it.
  make_case rotated-class "${TWO_SEATS[@]}"
  set_review agy \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | A crafted name escapes the output directory.' \
    'VERDICT: BLOCK @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "rotated-class: round 1"
  next_head 'second head'
  set_review claude \
    'FINDING F1 | RESOLVED | security | feature.txt:1 | The name is now checked, and it was a security defect.' \
    'VERDICT: APPROVE @HEAD@'
  set_review agy \
    'FINDING F1 | BLOCKING | none | feature.txt:1 | A name with a symlink part still escapes.' \
    'VERDICT: BLOCK @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "rotated-class: round 2"
  findings_at_head || fail "rotated-class: findings failed"
  assert_match "^F1	open	security	" "$CASE/stdout" "rotated-class: the finding is not open with its class"
  printf '%s\n' 'seat=google:agy:gemini-test-high' 'seat=xai:grok:grok-test' > "$HOME_DIR/config/merge-review"
  next_head 'third head'
  set_review agy \
    'FINDING F1 | EDGE-CASE | none | feature.txt:1 | Only a symlink in the name triggers it.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  set_review grok \
    'FINDING F1 | EDGE-CASE | none | feature.txt:1 | Only a symlink in the name triggers it.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "rotated-class: round 3 with the new seats"
  assert_match "^F1 | open | security | " "$STUB/grok.prior" "rotated-class: the class left with the seat that gave it"
  assert_grep " open=F1 " "$CASE/stdout" "rotated-class: a security finding is no longer open"
  assert_no_grep " deferred=" "$CASE/stdout" "rotated-class: a security finding was deferred"
  pass "a finding held by a seat that left config/merge-review still reaches the next round as open"
}

test_a_run_stopped_between_its_round_records_can_run_again() {
  local rc=0 store receipt
  make_case half-round "${TWO_SEATS[@]}"
  set_review claude \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | An empty file makes the reader loop.' \
    'VERDICT: BLOCK @HEAD@'
  run_at_head || rc=$?
  expect_code 1 "$rc" "half-round: round 1"
  next_head 'second head'
  set_review claude \
    'FINDING F1 | BLOCKING | none | feature.txt:1 | The empty file still loops.' \
    'VERDICT: BLOCK @HEAD@'
  set_review agy \
    'FINDING F1 | BLOCKING | none | feature.txt:1 | The empty file still loops.' \
    'VERDICT: BLOCK @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "half-round: round 2"
  # Rewrite the head as one reviewed before review rounds, whose next run
  # stopped after it stored the prior findings and before the round record.
  store=$(store_dir)
  for receipt in "$store"/*.receipt; do
    grep -v -e '^round=' -e '^prior_sha256=' -e '^delta_sha256=' "$receipt" > "$receipt.tmp"
    mv "$receipt.tmp" "$receipt"
  done
  mkdir "$CASE/after-stop"
  mv "$store/round" "$CASE/after-stop/"
  cp "$store/prior.md" "$CASE/after-stop/prior.md"

  rc=0
  run_at_head || rc=$?
  assert_no_grep "cannot record the prior findings" "$CASE/stderr" "half-round: the stopped run cannot be run again"
  expect_code 1 "$rc" "half-round: rerun of the stopped run"
  assert_grep "merge-review: blocked" "$CASE/stdout" "half-round: the rerun did not report the blocked head"
  assert_grep "round=2" "$store/round" "half-round: the rerun left no round record"
  cmp -s "$store/prior.md" "$CASE/after-stop/prior.md" || fail "half-round: the rerun changed the stored prior findings"

  # Prior findings that differ from what the previous head left are still refused.
  mv "$store/round" "$CASE/after-stop/round.again"
  printf '%s\n' 'F9 | open | none | other.txt:1 | A finding no head left.' >> "$store/prior.md"
  rc=0
  run_at_head || rc=$?
  expect_code 2 "$rc" "half-round: rerun over prior findings no head left"
  assert_grep "cannot record the prior findings" "$CASE/stderr" "half-round: foreign prior findings were accepted"
  assert_absent "$store/round" "half-round: a round was recorded over foreign prior findings"
  pass "a run stopped between its two round records can run again, and only over the same prior findings"
}

test_seats_at_different_merge_bases_settle_no_finding() {
  local rc=0
  make_case mixed-base "${TWO_SEATS[@]}"
  set_review claude \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | An empty file makes the reader loop.' \
    'VERDICT: BLOCK @HEAD@'
  run_at_head || rc=$?
  expect_code 1 "$rc" "mixed-base: round 1"
  next_head 'second head'
  set_review claude \
    'FINDING F1 | BLOCKING | none | feature.txt:1 | The empty file still loops.' \
    'VERDICT: BLOCK @HEAD@'
  set_review agy \
    'FINDING F1 | BLOCKING | none | feature.txt:1 | The empty file still loops.' \
    'VERDICT: BLOCK @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "mixed-base: round 2"
  next_head 'third head'
  set_review claude \
    'FINDING F1 | EDGE-CASE | none | feature.txt:1 | Only an empty file triggers it.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  set_review agy \
    'FINDING F1 | UNSUPPORTED | none | feature.txt:1 | The loop has a bound on line 4, so it ends.' \
    'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "mixed-base: round 3"
  assert_grep " open=F1 " "$CASE/stdout" "mixed-base: the finding the seats disagree on is not open"

  # The merge base moves under the same head. The review that holds the
  # finding is kept, and the other seat reviews the new diff and now agrees.
  move_receipt_base "$CLAUDE_SEAT"
  move_receipt_base "$AGY_SEAT"
  set_review agy \
    'FINDING F1 | EDGE-CASE | none | feature.txt:1 | Only an empty file triggers it.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "mixed-base: rerun after the merge base moved"
  assert_equals 3 "$(calls claude)" "mixed-base: the seat that holds the finding was called again"
  assert_equals 4 "$(calls agy)" "mixed-base: the plain approval was not refreshed"
  assert_no_grep "merge-review: approved" "$CASE/stdout" "mixed-base: the rerun approved the head"
  findings_at_head || fail "mixed-base: findings failed"
  assert_match "^F1	open	" "$CASE/stdout" "mixed-base: votes on two merge bases settled the finding"
  rc=0
  run_supervisor followup "$PR_URL" --head "$HEAD_SHA" --finding F1 --ref 'backlog item 12' || rc=$?
  expect_code 2 "$rc" "mixed-base: a follow-up for a finding that votes on two merge bases agreed on"

  # The next head gets it as open, not as deferred.
  next_head 'fourth head'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "mixed-base: round 4 with reviews that skip the open finding"
  assert_match "^F1 | open | none | " "$STUB/agy.prior" "mixed-base: the next round got the finding as settled"
  pass "seats whose reviews name different merge bases settle no finding, at that head or the next"
}

test_two_status_lines_keep_the_one_that_holds_the_finding() {
  local rc=0
  make_case two-lines "${TWO_SEATS[@]}"
  set_review claude \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | A crash mid-write truncates the file.' \
    'VERDICT: BLOCK @HEAD@'
  run_at_head || rc=$?
  expect_code 1 "$rc" "two-lines: round 1"

  next_head 'second head'
  # One review rules on F1 twice: resolved first, then blocking with a class.
  set_review claude \
    'FINDING F1 | RESOLVED | none | feature.txt:1 | The write is now atomic.' \
    'FINDING F1 | BLOCKING | data-loss | feature.txt:1 | The rename still runs before the sync.' \
    'VERDICT: BLOCK @HEAD@'
  set_review agy \
    'FINDING F1 | RESOLVED | none | feature.txt:1 | The write is now atomic.' \
    'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "two-lines: round 2"
  assert_grep "blocks=$CLAUDE_SEAT" "$CASE/stdout" "two-lines: the BLOCK was not recorded"
  assert_grep " open=F1 " "$CASE/stdout" "two-lines: the resolved line won over the blocking line"
  findings_at_head || fail "two-lines: findings failed"
  assert_match "^F1	open	data-loss	" "$CASE/stdout" "two-lines: the finding lost the class of the line that holds it"

  # The same two lines the other way round.
  next_head 'third head'
  set_review claude \
    'FINDING F1 | BLOCKING | none | feature.txt:1 | The rename still runs before the sync.' \
    'FINDING F1 | RESOLVED | data-loss | feature.txt:1 | It was a data-loss defect and it is fixed.' \
    'VERDICT: BLOCK @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "two-lines: round 3"
  assert_match "^F1 | open | data-loss | " "$STUB/agy.prior" "two-lines: the next round got the finding as resolved"
  findings_at_head || fail "two-lines: findings failed"
  assert_match "^F1	open	data-loss	" "$CASE/stdout" "two-lines: a later resolved line replaced the blocking line"

  # An approval with two status lines still does not count.
  next_head 'fourth head'
  set_review claude \
    'FINDING F1 | RESOLVED | none | feature.txt:1 | Fixed.' \
    'FINDING F1 | RESOLVED | none | feature.txt:1 | Fixed.' \
    'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "two-lines: round 4"
  assert_absent "$(store_dir)/$CLAUDE_SEAT.receipt" "two-lines: an approval with two status lines left a receipt"
  assert_grep "F1 has two status lines" "$CASE/stdout" "two-lines: the defect was not named"

  # A class given on a NON-BLOCKING line for an open finding stays with it.
  make_case two-lines-nb "${TWO_SEATS[@]}"
  set_review claude \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | A crash mid-write truncates the file.' \
    'VERDICT: BLOCK @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "two-lines-nb: round 1"
  next_head 'second head'
  set_review claude \
    'FINDING F1 | NON-BLOCKING | data-loss | feature.txt:1 | The rename still runs before the sync.' \
    'FINDING F1 | RESOLVED | none | feature.txt:1 | The write is now atomic.' \
    'VERDICT: BLOCK @HEAD@'
  set_review agy \
    'FINDING F1 | BLOCKING | none | feature.txt:1 | The rename still runs before the sync.' \
    'VERDICT: BLOCK @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "two-lines-nb: round 2"
  next_head 'third head'
  rc=0
  run_at_head || rc=$?
  assert_match "^F1 | open | data-loss | " "$STUB/agy.prior" "two-lines-nb: the next head lost the class of the NON-BLOCKING line"

  # With the other seat saying RESOLVED, a classed NON-BLOCKING line before or
  # after a RESOLVED line still keeps the finding open with its class.
  local order
  for order in before after; do
    make_case "nb-$order-resolved" "${TWO_SEATS[@]}"
    set_review claude \
      'FINDING NEW | BLOCKING | none | feature.txt:1 | A crash mid-write truncates the file.' \
      'VERDICT: BLOCK @HEAD@'
    rc=0
    run_at_head || rc=$?
    expect_code 1 "$rc" "nb-$order-resolved: round 1"
    next_head 'second head'
    if [ "$order" = before ]; then
      set_review claude \
        'FINDING F1 | NON-BLOCKING | data-loss | feature.txt:1 | The rename still runs before the sync.' \
        'FINDING F1 | RESOLVED | none | feature.txt:1 | The write is now atomic.' \
        'VERDICT: BLOCK @HEAD@'
    else
      set_review claude \
        'FINDING F1 | RESOLVED | none | feature.txt:1 | The write is now atomic.' \
        'FINDING F1 | NON-BLOCKING | data-loss | feature.txt:1 | The rename still runs before the sync.' \
        'VERDICT: BLOCK @HEAD@'
    fi
    set_review agy \
      'FINDING F1 | RESOLVED | none | feature.txt:1 | The write is now atomic.' \
      'VERDICT: APPROVE @HEAD@'
    rc=0
    run_at_head || rc=$?
    expect_code 1 "$rc" "nb-$order-resolved: round 2"
    findings_at_head || fail "nb-$order-resolved: findings failed"
    assert_match "^F1	open	data-loss	" "$CASE/stdout" "nb-$order-resolved: a RESOLVED line settled a finding held with a class"
    next_head 'third head'
    rc=0
    run_at_head || rc=$?
    assert_match "^F1 | open | data-loss | " "$STUB/agy.prior" "nb-$order-resolved: the next head did not get the finding as open with its class"
  done

  # A classed RESOLVED line before an EDGE-CASE line does not settle the finding.
  make_case resolved-class-edge "${TWO_SEATS[@]}"
  set_review claude \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | A crash mid-write truncates the file.' \
    'VERDICT: BLOCK @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "resolved-class-edge: round 1"
  next_head 'second head'
  set_review claude \
    'FINDING F1 | RESOLVED | security | feature.txt:1 | The write is now atomic.' \
    'FINDING F1 | EDGE-CASE | none | feature.txt:1 | A power loss mid-rename still truncates.' \
    'VERDICT: BLOCK @HEAD@'
  set_review agy \
    'FINDING F1 | RESOLVED | none | feature.txt:1 | The write is now atomic.' \
    'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "resolved-class-edge: round 2"
  findings_at_head || fail "resolved-class-edge: findings failed"
  assert_match "^F1	open	security	" "$CASE/stdout" "resolved-class-edge: a classed RESOLVED line stood over an EDGE-CASE line"
  next_head 'third head'
  rc=0
  run_at_head || rc=$?
  assert_match "^F1 | open | security | " "$STUB/agy.prior" "resolved-class-edge: the next head did not get the finding as open with its class"

  # The same class on a review's only line for the finding also reaches the next head.
  make_case one-line-nb "${TWO_SEATS[@]}"
  set_review claude \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | A crash mid-write truncates the file.' \
    'VERDICT: BLOCK @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "one-line-nb: round 1"
  next_head 'second head'
  set_review claude \
    'FINDING F1 | NON-BLOCKING | data-loss | feature.txt:1 | The rename still runs before the sync.' \
    'VERDICT: BLOCK @HEAD@'
  set_review agy \
    'FINDING F1 | RESOLVED | none | feature.txt:1 | The write is now atomic.' \
    'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "one-line-nb: round 2"
  assert_grep "blocks=$CLAUDE_SEAT" "$CASE/stdout" "one-line-nb: the BLOCK was not recorded"
  next_head 'third head'
  rc=0
  run_at_head || rc=$?
  assert_match "^F1 | open | data-loss | " "$STUB/agy.prior" "one-line-nb: the next head lost the class of the only NON-BLOCKING line"

  # An approval whose only line for an open finding is NON-BLOCKING with a
  # class is a dissent: it is recorded, and the finding stays open with the class.
  make_case one-line-nb-approve "${TWO_SEATS[@]}"
  set_review claude \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | A crash mid-write truncates the file.' \
    'VERDICT: BLOCK @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "one-line-nb-approve: round 1"
  next_head 'second head'
  set_review claude \
    'FINDING F1 | NON-BLOCKING | data-loss | feature.txt:1 | Minor now.' \
    'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "one-line-nb-approve: round 2"
  assert_present "$(store_dir)/$CLAUDE_SEAT.receipt" "one-line-nb-approve: an approval that gave an open finding a class left no receipt"
  assert_grep "merge-review: blocked" "$CASE/stdout" "one-line-nb-approve: the head is not blocked ($(cat "$CASE/stdout"))"
  findings_at_head || fail "one-line-nb-approve: findings failed"
  assert_match "^F1	open	data-loss	" "$CASE/stdout" "one-line-nb-approve: the finding is not open with its class"

  # The same line with no class gives the finding nothing, and the approval does not count.
  make_case one-line-nb-plain "${TWO_SEATS[@]}"
  set_review claude \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | A crash mid-write truncates the file.' \
    'VERDICT: BLOCK @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "one-line-nb-plain: round 1"
  next_head 'second head'
  set_review claude \
    'FINDING F1 | NON-BLOCKING | none | feature.txt:1 | Minor now.' \
    'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "one-line-nb-plain: round 2"
  assert_absent "$(store_dir)/$CLAUDE_SEAT.receipt" "one-line-nb-plain: an approval with a plain NON-BLOCKING line for an open finding left a receipt"
  pass "when a review gives a finding two status lines, the line that holds it stands with either line's class"
}

test_a_round_waits_for_a_running_head_that_is_not_in_the_ledger_yet() {
  local rc=0 first pr ledger_before calls_before
  make_case unlisted-head "${TWO_SEATS[@]}"
  first=$HEAD_SHA
  pr=$(dirname "$(store_dir)")
  run_at_head || fail "unlisted-head: the first head did not approve"

  # A first run at another head holds its run lock and has not joined the ledger.
  mkdir -p "$pr/$OTHER_HEAD/.run.lock"
  printf '%s\n' "$$" > "$pr/$OTHER_HEAD/.run.lock/pid"
  assert_no_grep "$OTHER_HEAD" "$pr/rounds" "unlisted-head: the running head is in the ledger"
  ledger_before=$(cat "$pr/rounds")
  calls_before=$(calls claude)

  next_head 'second head'
  rc=0
  run_at_head || rc=$?
  expect_code 2 "$rc" "unlisted-head: a round started while a head outside the ledger was running"
  assert_grep "the review round at $OTHER_HEAD is still running" "$CASE/stderr" "unlisted-head: the refusal did not name the running head"
  assert_equals "$ledger_before" "$(cat "$pr/rounds")" "unlisted-head: the refused run changed the round ledger"
  [ ! -e "$(store_dir)/round" ] || fail "unlisted-head: the refused run recorded a round"
  assert_equals "$calls_before" "$(calls claude)" "unlisted-head: a reviewer was called while another head was running"

  mv "$pr/$OTHER_HEAD/.run.lock" "$CASE/released-run-lock"
  run_at_head || fail "unlisted-head: the second head did not approve once the other run ended"
  assert_grep " round=2 " "$CASE/stdout" "unlisted-head: the second head is not round 2"
  assert_grep "previous=$first" "$(store_dir)/round" "unlisted-head: round 2 does not name the first head as previous"
  pass "a round waits for a running head that has not joined the ledger yet"
}

test_a_rerun_never_writes_the_stored_delta_in_place() {
  local rc=0 store delta sha calls_before
  make_case delta-store "${TWO_SEATS[@]}"
  run_at_head || fail "delta-store: round 1 did not approve"
  next_head 'second head'
  run_at_head || fail "delta-store: round 2 did not approve"
  store=$(store_dir)
  sha=$(sed -n 's/^delta_sha256=//p' "$store/$CLAUDE_SEAT.receipt")
  delta="$store/delta.$sha.patch"
  assert_present "$delta" "delta-store: round 2 stored no delta"
  calls_before=$(calls claude)

  # A rerun at the same head keeps the stored delta and calls no seat again.
  cp "$delta" "$CASE/delta-before"
  run_at_head || fail "delta-store: the rerun did not approve"
  cmp -s "$delta" "$CASE/delta-before" || fail "delta-store: a rerun changed the stored delta"
  assert_equals "$calls_before" "$(calls claude)" "delta-store: a seat with a valid receipt was called again"

  # A stored delta that a stopped write left short is replaced whole: a second
  # name for the short file still shows the short file, so nothing wrote into it.
  printf 'short\n' > "$delta"
  ln "$delta" "$CASE/short-delta"
  rc=0
  run_at_head || rc=$?
  expect_code 0 "$rc" "delta-store: rerun over a short stored delta ($(cat "$CASE/stdout" "$CASE/stderr"))"
  cmp -s "$delta" "$CASE/delta-before" || fail "delta-store: the short delta was not replaced"
  assert_equals short "$(cat "$CASE/short-delta")" "delta-store: the rerun wrote into the stored delta in place"
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 0 "$rc" "delta-store: check after the delta was replaced"

  # The stored full diff and the stored prompt are bound the same way.
  local kind suffix bound
  for kind in diff prompt; do
    suffix='patch'
    [ "$kind" = diff ] || suffix='md'
    sha=$(sed -n "s/^${kind}_sha256=//p" "$store/$CLAUDE_SEAT.receipt")
    bound="$store/$kind.$sha.$suffix"
    assert_present "$bound" "delta-store: the stored $kind is missing"
    cp "$bound" "$CASE/$kind-before"
    printf 'short\n' > "$bound"
    ln "$bound" "$CASE/short-$kind"
    rc=0
    run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
    expect_code 1 "$rc" "delta-store: check with a short stored $kind"
    rc=0
    run_at_head || rc=$?
    expect_code 0 "$rc" "delta-store: rerun over a short stored $kind ($(cat "$CASE/stdout" "$CASE/stderr"))"
    cmp -s "$bound" "$CASE/$kind-before" || fail "delta-store: the short $kind was not replaced"
    assert_equals short "$(cat "$CASE/short-$kind")" "delta-store: the rerun wrote into the stored $kind in place"
    assert_equals "$calls_before" "$(calls claude)" "delta-store: a seat was called again after the $kind was restored"
  done
  pass "a rerun keeps a stored delta, diff and prompt that match their hash, and replaces a short one whole"
}

# Take a case with a council roster to its third head, with one finding, F1,
# that both seats held in round two.
tie_rounds() {  # <case-name>
  local rc=0
  make_case "$1" "${TWO_SEATS[@]}" "council-config=$TMP_ROOT/$1/roster.json"
  printf '{}\n' > "$CASE/roster.json"
  set_review claude \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | An empty file makes the reader loop.' \
    'VERDICT: BLOCK @HEAD@'
  run_at_head || rc=$?
  expect_code 1 "$rc" "$1: round 1"
  next_head 'second head'
  set_review claude \
    'FINDING F1 | BLOCKING | none | feature.txt:1 | The empty file still loops.' \
    'VERDICT: BLOCK @HEAD@'
  set_review agy \
    'FINDING F1 | BLOCKING | none | feature.txt:1 | The empty file still loops.' \
    'VERDICT: BLOCK @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "$1: round 2"
  next_head 'third head'
}

# The seats disagree on F1: one calls it an edge case, the other a regression.
split_reviews() {
  set_review claude \
    'FINDING F1 | EDGE-CASE | none | feature.txt:1 | Only an empty file triggers it.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  set_review agy \
    'FINDING F1 | REGRESSION | none | feature.txt:1 | The merge base returns on an empty file.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
}

council_calls() {
  if [ -f "$STUB/ak.calls" ]; then
    wc -l < "$STUB/ak.calls" | tr -d ' '
  else
    echo 0
  fi
}

test_a_tie_goes_to_the_agentkit_council_and_its_edge_case_ruling_defers() {
  local rc=0 store want
  tie_rounds tie-defer
  split_reviews
  run_at_head || rc=$?
  expect_code 1 "$rc" "tie-defer: round 3 with a deferred finding and no follow-up"
  assert_grep "merge-review: incomplete" "$CASE/stdout" "tie-defer: the head is not waiting for a follow-up ($(cat "$CASE/stdout"))"
  assert_grep " deferred=F1 " "$CASE/stdout" "tie-defer: the council's edge-case ruling did not defer the finding"
  assert_no_grep " open=" "$CASE/stdout" "tie-defer: the deferred finding is still open"
  assert_equals 1 "$(council_calls)" "tie-defer: the council was not asked once"
  assert_grep "|$CASE/roster.json" "$STUB/ak.calls" "tie-defer: the council did not get the configured roster"

  # The card is what AgentKit reads: one question, two options, and the
  # deferring option as the one that needs the blind veto.
  jq -e --arg id "merge-review-7-$HEAD_SHA-f1" \
    '.id == $id and .options == ["edge-case", "regression"] and .approve == "edge-case"' "$STUB/ak.card" >/dev/null \
    || fail "tie-defer: the card does not offer edge-case, with the veto, against regression ($(cat "$STUB/ak.card"))"
  for want in "$PR_URL" "$HEAD_SHA" "finding F1" "An empty file makes the reader loop." \
    "$CLAUDE_SEAT=EDGE-CASE" "$AGY_SEAT=REGRESSION"; do
    jq -e --arg want "$want" '.question | contains($want)' "$STUB/ak.card" >/dev/null \
      || fail "tie-defer: the card question does not name: $want"
  done
  assert_equals 2 "$(wc -l < "$STUB/ak.context" | tr -d ' ')" "tie-defer: the council did not get exactly the two reviews"
  assert_match "^reviews/$CLAUDE_SEAT.review.md$" "$STUB/ak.context" "tie-defer: the council did not get the first review"
  assert_match "^reviews/$AGY_SEAT.review.md$" "$STUB/ak.context" "tie-defer: the council did not get the second review"

  # A seat is told that a plain regression needs no BLOCK verdict, because a
  # BLOCK verdict would block past the council.
  assert_grep "without a BLOCK verdict" "$STUB/agy.prompt" "tie-defer: the prompt does not say a regression line blocks alone"
  assert_no_grep "Choose BLOCK only when a REGRESSION, or" "$STUB/agy.prompt" \
    "tie-defer: the prompt still asks for a BLOCK verdict on a plain regression"

  run_supervisor followup "$PR_URL" --head "$HEAD_SHA" --finding F1 --ref 'https://example.invalid/issues/9' \
    || fail "tie-defer: the follow-up was refused ($(cat "$CASE/stderr"))"
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 0 "$rc" "tie-defer: check with the council ruling and the follow-up ($(cat "$CASE/stdout"))"
  rc=0
  run_at_head || rc=$?
  expect_code 0 "$rc" "tie-defer: a rerun at the head"
  assert_equals 1 "$(council_calls)" "tie-defer: a rerun asked the council about an answered tie"

  # A record for another card does not answer this tie.
  store=$(store_dir)
  jq '.card.question += " edited"' "$store/tie.F1.1.record.json" > "$CASE/record.edited" \
    || fail "tie-defer: the council record is not stored"
  cp "$CASE/record.edited" "$store/tie.F1.1.record.json"
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 1 "$rc" "tie-defer: check after the council record changed"
  assert_no_grep " deferred=" "$CASE/stdout" "tie-defer: a record for another card still deferred the finding"
  assert_grep "waits for a seat or the tie-break council" "$CASE/stdout" "tie-defer: the wait was not reported"
  pass "a tie goes once to the AgentKit council, and its edge-case ruling defers the finding"
}

test_a_stored_council_approval_requires_all_three_seat_votes() {
  local rc=0 store valid variant filter
  tie_rounds tie-seat-votes
  split_reviews
  run_at_head || rc=$?
  expect_code 1 "$rc" "tie-seat-votes: round 3 before follow-up"
  run_supervisor followup "$PR_URL" --head "$HEAD_SHA" --finding F1 --ref 'https://example.invalid/issues/380' \
    || fail "tie-seat-votes: follow-up was refused ($(cat "$CASE/stderr"))"

  # 1. Valid stored approval (2 distinct primary seats + 1 distinct veto seat,
  #    all edge-case, matching card) is accepted.
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 0 "$rc" "tie-seat-votes: valid stored approval ($(cat "$CASE/stdout"))"
  assert_grep "merge-review: approved" "$CASE/stdout" "tie-seat-votes: valid approval was not approved"
  assert_grep " deferred=F1 " "$CASE/stdout" "tie-seat-votes: valid approval did not defer F1"

  store=$(store_dir)
  valid="$CASE/tie.F1.1.valid.json"
  cp "$store/tie.F1.1.record.json" "$valid" \
    || fail "tie-seat-votes: stored council record is missing"

  # 2-5. Any damaged approval that omits the veto, disagrees on any seat, has
  #      wrong seat arity, duplicates seat names, or holds malformed/non-object
  #      seat data must fail closed and leave the tie pending even with a
  #      recorded follow-up.
  while IFS='|' read -r variant filter; do
    [ -n "$variant" ] || continue
    jq "$filter" "$valid" > "$store/tie.F1.1.record.json" \
      || fail "tie-seat-votes ($variant): could not build damaged record"
    rc=0
    run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
    expect_code 1 "$rc" "tie-seat-votes ($variant): damaged approval must not approve ($(cat "$CASE/stdout"))"
    assert_grep "merge-review: incomplete" "$CASE/stdout" "tie-seat-votes ($variant): expected incomplete ($(cat "$CASE/stdout"))"
    assert_no_grep " deferred=" "$CASE/stdout" "tie-seat-votes ($variant): damaged approval still deferred F1"
    assert_grep "waits for a seat or the tie-break council" "$CASE/stdout" "tie-seat-votes ($variant): tie wait not reported"
  done <<'EOF'
missing-veto|.seats |= map(select(.role != "veto"))
veto-regression|(.seats[] | select(.role == "veto")).choice = "regression"
veto-unavailable|(.seats[] | select(.role == "veto")).choice = null
veto-other-choice|(.seats[] | select(.role == "veto")).choice = "defer"
one-primary|.seats |= [.[] | select(.role == "veto")] + [[.[] | select(.role == "primary")][0]]
three-primaries|.seats += [{role: "primary", seat: "primary-3", choice: "edge-case"}]
two-vetoes|.seats += [{role: "veto", seat: "veto-2", choice: "edge-case"}]
extra-role|.seats += [{role: "observer", seat: "observer-1", choice: "edge-case"}]
primary-regression|.seats[0].choice = "regression"
primary-unavailable|.seats[1].choice = null
duplicate-primary-seat|.seats[1].seat = .seats[0].seat
duplicate-veto-seat|(.seats[] | select(.role == "veto")).seat = .seats[0].seat
trailing-newline-duplicate-seat|.seats[1].seat = (.seats[0].seat + "\n")
control-char-seat|.seats[0].seat = "primary-1\u001b"
missing-one-seat-name|del(.seats[0].seat)
empty-seat-name|.seats[0].seat = ""
blank-seat-name|.seats[0].seat = "   "
missing-all-seat-names|.seats |= map(del(.seat))
seats-missing|del(.seats)
seats-null|.seats = null
seats-object|.seats = {"a": .seats[0], "b": .seats[1], "c": .seats[2]}
non-object-entry|.seats[2] = "veto"
malformed-seat-missing-choice|del(.seats[2].choice)
EOF

  # Two concatenated JSON records (damaged + valid) must also fail closed.
  jq 'del(.seats)' "$valid" > "$store/tie.F1.1.record.json"
  cat "$valid" >> "$store/tie.F1.1.record.json"
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 1 "$rc" "tie-seat-votes (concatenated): must not approve ($(cat "$CASE/stdout"))"
  assert_grep "merge-review: incomplete" "$CASE/stdout" "tie-seat-votes (concatenated): expected incomplete"
  assert_no_grep " deferred=" "$CASE/stdout" "tie-seat-votes (concatenated): still deferred F1"

  # Leave a damaged approval in place and confirm the next run asks the council
  # again, stores a fresh valid record, and approves with the existing follow-up.
  jq '.seats |= map(select(.role != "veto"))' "$valid" > "$store/tie.F1.1.record.json"
  rc=0
  run_at_head || rc=$?
  expect_code 0 "$rc" "tie-seat-votes: rerun after damaged approval ($(cat "$CASE/stdout"))"
  assert_equals 2 "$(council_calls)" "tie-seat-votes: rerun did not ask the council again"
  assert_grep "merge-review: approved" "$CASE/stdout" "tie-seat-votes: rerun did not approve after fresh council record"
  assert_present "$store/tie.F1.2.record.json" "tie-seat-votes: fresh council record was not stored"

  # A live council call that returns an approve record without a veto seat on
  # exit 0 must be refused as failed, stay pending, and ask again on rerun.
  tie_rounds tie-live-missing-veto
  split_reviews
  printf 'approve-missing-veto\n' > "$STUB/ak.outcome"
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "tie-live-missing-veto: damaged approve from ak"
  assert_grep "merge-review: incomplete" "$CASE/stdout" "tie-live-missing-veto: expected incomplete ($(cat "$CASE/stdout"))"
  assert_no_grep " deferred=" "$CASE/stdout" "tie-live-missing-veto: damaged live approval deferred F1"
  assert_grep "waits for a seat or the tie-break council" "$CASE/stdout" "tie-live-missing-veto: tie wait not reported"
  store=$(store_dir)
  assert_absent "$store/tie.F1.1.record.json" "tie-live-missing-veto: damaged record must not be stored as accepted"
  printf 'approve\n' > "$STUB/ak.outcome"
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "tie-live-missing-veto: rerun before follow-up"
  assert_equals 2 "$(council_calls)" "tie-live-missing-veto: rerun did not ask the council again"
  assert_grep " deferred=F1 " "$CASE/stdout" "tie-live-missing-veto: valid rerun did not defer F1"
  pass "a stored council approval counts only when two distinct primary seats and one distinct veto seat all chose edge-case"
}

test_a_council_that_does_not_defer_a_tie_leaves_it_open_and_is_not_asked_again() {
  local rc outcome
  for outcome in decline escalate veto veto-unavailable; do
    tie_rounds "tie-$outcome"
    split_reviews
    printf '%s\n' "$outcome" > "$STUB/ak.outcome"
    rc=0
    run_at_head || rc=$?
    expect_code 1 "$rc" "tie-$outcome: round 3"
    assert_grep "merge-review: blocked" "$CASE/stdout" "tie-$outcome: the head is not blocked ($(cat "$CASE/stdout"))"
    assert_grep " open=F1 " "$CASE/stdout" "tie-$outcome: the finding is not open"
    rc=0
    run_supervisor followup "$PR_URL" --head "$HEAD_SHA" --finding F1 --ref 'backlog item 12' || rc=$?
    expect_code 2 "$rc" "tie-$outcome: a follow-up for a finding the council did not defer"

    # One answer per head: a rerun does not look for a kinder one.
    printf 'approve\n' > "$STUB/ak.outcome"
    rc=0
    run_at_head || rc=$?
    expect_code 1 "$rc" "tie-$outcome: a rerun at the head"
    assert_equals 1 "$(council_calls)" "tie-$outcome: a rerun asked the council again"
    assert_grep " open=F1 " "$CASE/stdout" "tie-$outcome: a rerun changed the finding"

    # The same pull request named in another letter case is the same tie.
    rc=0
    run_review run 'https://github.com/Example/Repo/pull/7' --head "$HEAD_SHA" --repo "$REPO" || rc=$?
    expect_code 1 "$rc" "tie-$outcome: a rerun with the URL in another letter case"
    assert_equals 1 "$(council_calls)" "tie-$outcome: another letter case of the URL asked the council again"
    assert_grep " open=F1 " "$CASE/stdout" "tie-$outcome: another letter case of the URL changed the finding"
  done
  pass "a tie the council holds as a regression, splits on, or vetoes stays open, and the council is asked once"
}

test_a_council_call_with_no_answer_leaves_the_tie_waiting_and_a_rerun_asks_again() {
  local rc outcome
  for outcome in refused unavailable usage late; do
    tie_rounds "tie-$outcome"
    split_reviews
    printf '%s\n' "$outcome" > "$STUB/ak.outcome"
    rc=0
    run_at_head || rc=$?
    expect_code 1 "$rc" "tie-$outcome: round 3"
    assert_grep "merge-review: incomplete" "$CASE/stdout" "tie-$outcome: the head is not waiting ($(cat "$CASE/stdout"))"
    assert_grep "waits for a seat or the tie-break council" "$CASE/stdout" "tie-$outcome: the wait was not reported"
    assert_no_grep " deferred=" "$CASE/stdout" "tie-$outcome: a call with no answer deferred the finding"
    rc=0
    run_supervisor followup "$PR_URL" --head "$HEAD_SHA" --finding F1 --ref 'backlog item 12' || rc=$?
    expect_code 2 "$rc" "tie-$outcome: a follow-up for a finding the council has not ruled on"

    printf 'approve\n' > "$STUB/ak.outcome"
    rc=0
    run_at_head || rc=$?
    expect_code 1 "$rc" "tie-$outcome: a rerun at the head"
    assert_equals 2 "$(council_calls)" "tie-$outcome: a rerun did not ask the council again"
    assert_grep " deferred=F1 " "$CASE/stdout" "tie-$outcome: the answer on the rerun did not count"
  done
  pass "a council call that gives no answer leaves the tie waiting, and a rerun asks again"
}

test_the_council_is_not_asked_past_a_class_a_block_verdict_or_a_single_ruling() {
  local rc=0
  # A security, destructive, or data-loss finding never goes to the council.
  tie_rounds tie-class
  split_reviews
  set_review agy \
    'FINDING F1 | REGRESSION | data-loss | feature.txt:1 | The loop truncates the output file.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  run_at_head || rc=$?
  expect_code 1 "$rc" "tie-class: round 3"
  assert_grep "merge-review: blocked" "$CASE/stdout" "tie-class: a data-loss finding does not block ($(cat "$CASE/stdout"))"
  assert_grep " open=F1 " "$CASE/stdout" "tie-class: a data-loss finding is not open"
  assert_equals 0 "$(council_calls)" "tie-class: the council was asked about a data-loss finding"

  # A BLOCK verdict blocks the head whatever a council would say.
  tie_rounds tie-block
  split_reviews
  set_review agy \
    'FINDING F1 | REGRESSION | none | feature.txt:1 | The merge base returns on an empty file.' \
    'VERDICT: BLOCK @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "tie-block: round 3"
  assert_grep "merge-review: blocked" "$CASE/stdout" "tie-block: a BLOCK verdict does not block ($(cat "$CASE/stdout"))"
  assert_grep " blocks=$AGY_SEAT " "$CASE/stdout" "tie-block: the blocking seat is not named"
  assert_equals 0 "$(council_calls)" "tie-block: the council was asked past a BLOCK verdict"
  assert_grep " open=F1 " "$CASE/stdout" "tie-block: the tie past a BLOCK verdict is not open"
  rc=0
  run_supervisor findings "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 0 "$rc" "tie-block: findings"
  assert_match "^F1	open	" "$CASE/stdout" "tie-block: findings does not print the tie as open ($(cat "$CASE/stdout"))"
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 1 "$rc" "tie-block: check"
  assert_grep "merge-review: blocked" "$CASE/stdout" "tie-block: check is not blocked ($(cat "$CASE/stdout"))"
  assert_grep " open=F1 " "$CASE/stdout" "tie-block: check does not name the tie as open"
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "tie-block: a rerun at the head"
  assert_equals 0 "$(council_calls)" "tie-block: a rerun asked the council past a BLOCK verdict"

  # A regression only its reporter ruled on is not a tie.
  make_case tie-single "${TWO_SEATS[@]}" "council-config=$TMP_ROOT/tie-single/roster.json"
  printf '{}\n' > "$CASE/roster.json"
  two_approved_rounds tie-single
  set_review claude \
    'FINDING NEW | REGRESSION | none | feature.txt:3 | The third line breaks the reader.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "tie-single: round 3"
  assert_grep " open=F1 " "$CASE/stdout" "tie-single: a new regression is not open ($(cat "$CASE/stdout"))"
  assert_equals 0 "$(council_calls)" "tie-single: the council was asked about a finding one seat ruled on"
  pass "the council is not asked about a classed finding, past a BLOCK verdict, or about a finding one seat ruled on"
}

test_a_new_edge_case_the_other_seat_rejects_goes_to_the_agentkit_council() {
  local rc=0 want
  make_case tie-new "${TWO_SEATS[@]}" "council-config=$TMP_ROOT/tie-new/roster.json"
  printf '{}\n' > "$CASE/roster.json"
  two_approved_rounds tie-new
  set_review claude \
    'FINDING NEW | EDGE-CASE | none | feature.txt:3 | A file over 2 GB overflows the counter.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  set_council agy \
    'DISPOSITION F1 | UNSUPPORTED | none | The counter is 64 bits wide on line 2.' \
    'COUNCIL: DONE @HEAD@'
  run_at_head || rc=$?
  expect_code 1 "$rc" "tie-new: round 3"
  assert_equals 1 "$(council_calls)" "tie-new: the council was not asked once ($(cat "$CASE/stdout"))"
  assert_grep " deferred=F1 " "$CASE/stdout" "tie-new: the council's ruling did not defer the finding"
  for want in "$CLAUDE_SEAT=EDGE-CASE" "$AGY_SEAT=UNSUPPORTED"; do
    jq -e --arg want "$want" '.question | contains($want)' "$STUB/ak.card" >/dev/null \
      || fail "tie-new: the card question does not name: $want"
  done
  assert_match "^reviews/$AGY_SEAT.council.1.md$" "$STUB/ak.context" "tie-new: the council did not get the other seat's answer"
  pass "a new edge case the other seat calls unsupported goes to the AgentKit council with that answer"
}

test_quota_gate_refuses_only_the_seat_proven_exhausted_or_absent() {
  local rc=0 mode
  for mode in exhausted absent; do
    make_case "quota-$mode" "${THREE_SEATS[@]}"
    printf '%s\n' "$mode" > "$STUB/quota.claude.mode"
    rc=0
    run_at_head || rc=$?
    expect_code 0 "$rc" "quota-$mode: the other seat and the spare approve ($(cat "$CASE/stdout"))"
    assert_equals 0 "$(calls claude)" "quota-$mode: the refused seat's model was called"
    assert_equals 1 "$(calls agy)" "quota-$mode: the seat with quota was not called"
    assert_equals 1 "$(calls grok)" "quota-$mode: the spare was not called in the refused seat's place"
    assert_grep "seat $CLAUDE_SEAT: refused by pre-dispatch quota check" "$CASE/stdout" "quota-$mode: the refusal was not reported"
    assert_grep 'refusing dispatch' "$CASE/stderr" "quota-$mode: the refusal reason was not given"
  done
  pass "the quota check refuses only the seat proven exhausted or not set up, and the others still review"
}

test_quota_gate_reads_only_the_all_models_and_seat_model_scopes() {
  local rc=0
  make_case quota-other-model "${TWO_SEATS[@]}"
  printf 'model-exhausted\n' > "$STUB/quota.claude.mode"
  run_at_head || rc=$?
  expect_code 0 "$rc" "quota-other-model: another model's empty scope refused the seat ($(cat "$CASE/stdout"))"
  assert_equals 1 "$(calls claude)" "quota-other-model: the seat was not called"
  make_case quota-own-model "${THREE_SEATS[@]}"
  printf 'model-exhausted\n' > "$STUB/quota.claude.mode"
  printf 'claude-test-1\n' > "$STUB/quota.scope-model"
  rc=0
  run_at_head || rc=$?
  assert_equals 0 "$(calls claude)" "quota-own-model: a seat whose own model is exhausted was called"
  pass "the quota check reads only the all_models scope and the seat's own model scope"
}

# The quota-axi contract (bin/fm-quota-axi-lib.sh, quota-array-dispatch): a
# grouped AGY model is bounded by its group scope, not the collapsed
# all_models minimum, and a schema 6 seat binds to its own account lane.
test_quota_gate_binds_each_seat_through_the_shared_quota_join() {
  local rc=0
  make_case quota-agy-group "${TWO_SEATS[@]}"
  printf 'agy-gemini-left\n' > "$STUB/quota.agy.mode"
  run_at_head || rc=$?
  expect_code 0 "$rc" "quota-agy-group: an empty claude_gpt group refused a gemini seat ($(cat "$CASE/stderr"))"
  assert_equals 1 "$(calls agy)" "quota-agy-group: the gemini seat with quota was not called"
  make_case quota-agy-group-empty "${THREE_SEATS[@]}"
  printf 'agy-gemini-empty\n' > "$STUB/quota.agy.mode"
  rc=0
  run_at_head || rc=$?
  assert_equals 0 "$(calls agy)" "quota-agy-group-empty: a seat whose own group is exhausted was called"
  assert_grep 'seat agy (gemini-test-high) has proven exhausted quota' "$CASE/stderr" "quota-agy-group-empty: the refusal was not explained"
  make_case quota-lanes "${TWO_SEATS[@]}"
  printf 'other-account-exhausted\n' > "$STUB/quota.claude.mode"
  rc=0
  run_at_head || rc=$?
  expect_code 0 "$rc" "quota-lanes: another account's empty lane refused the seat ($(cat "$CASE/stderr"))"
  assert_equals 1 "$(calls claude)" "quota-lanes: the seat on its own default lane was not called"
  pass "the quota check binds each seat to its own AGY group and account lane"
}

test_quota_gate_discloses_a_failed_or_hung_read_and_proceeds() {
  local rc=0 mode
  for mode in fail hang; do
    make_case "quota-$mode" "${TWO_SEATS[@]}"
    printf '%s\n' "$mode" > "$STUB/quota.mode"
    rc=0
    FM_QUOTA_GATE_TIMEOUT=2 run_at_head || rc=$?
    expect_code 0 "$rc" "quota-$mode: the review did not proceed ($(cat "$CASE/stdout"))"
    assert_equals 1 "$(calls claude)" "quota-$mode: the seat was not called"
    assert_equals 1 "$(calls agy)" "quota-$mode: the seat was not called"
    assert_grep 'quota read failed for claude; proceeding (disclosed)' "$CASE/stderr" "quota-$mode: the read was not disclosed"
  done
  assert_grep '--max-age' "$STUB/quota.calls" "quota-hang: the read does not reuse a recent reading"
  pass "a failed or hung quota read is disclosed and the seat is still called"
}

# A roster shaped like AgentKit's: a pair and a veto, each a launcher chain.
# Each launcher is <seat>:<harness>:<model>; a seat lists its chain in order.
write_roster() {  # <file> <pair-a-chain> <pair-b-chain> <veto-chain>
  local file=$1
  shift
  jq -n --arg a "$1" --arg b "$2" --arg v "$3" '
    def seat($spec): ($spec | split(",") | map(split(":"))) as $l
      | {seat: $l[0][0], chain: ($l | map({actor: .[1], lineage: [.[1]], command: ["/usr/local/bin/" + .[1], "-p"], requested: .[2]}))};
    {pair: [seat($a), seat($b)], veto: seat($v)}' > "$file"
}

test_the_tie_break_council_is_gated_on_the_roster_seats_it_dispatches() {
  local rc=0
  tie_rounds tie-quota-seat
  split_reviews
  write_roster "$CASE/roster.json" 'pa:claude:opus' 'pb:grok:grok-4' 'pv:codex:gpt-5'
  printf 'exhausted\n' > "$STUB/quota.codex.mode"
  run_at_head || rc=$?
  assert_equals 1 "$(council_calls)" "tie-quota-seat: an exhausted veto seat blocked a council that can decide without it"

  tie_rounds tie-quota-veto-approve
  split_reviews
  write_roster "$CASE/roster.json" 'pa:claude:opus' 'pb:grok:grok-4' 'pv:codex:gpt-5'
  printf 'exhausted\n' > "$STUB/quota.codex.mode"
  printf 'approve\n' > "$STUB/ak.outcome"
  rc=0
  run_at_head || rc=$?
  assert_equals 1 "$(council_calls)" "tie-quota-veto-approve: both primaries approve with an exhausted veto, and the veto was launched or the council never ran"
  assert_grep 'provider codex' "$STUB/quota.calls" "tie-quota-veto-approve: the veto quota was never checked at launch time"

  tie_rounds tie-quota-spare
  split_reviews
  write_roster "$CASE/roster.json" 'pa:claude:opus,pa:kimi:k2' 'pb:grok:grok-4' 'pv:agy:gemini'
  printf 'exhausted\n' > "$STUB/quota.kimi.mode"
  rc=0
  run_at_head || rc=$?
  assert_equals 1 "$(council_calls)" "tie-quota-spare: an exhausted fallback launcher that is never reached blocked the council"
  assert_no_grep 'provider kimi' "$STUB/quota.calls" "tie-quota-spare: a fallback launcher was checked though the first had quota"

  tie_rounds tie-quota-fallback
  split_reviews
  write_roster "$CASE/roster.json" 'pa:kimi:k2,pa:claude:opus' 'pb:grok:grok-4' 'pv:agy:gemini'
  printf 'absent\n' > "$STUB/quota.kimi.mode"
  rc=0
  run_at_head || rc=$?
  assert_equals 0 "$(council_calls)" "tie-quota-fallback: an exhausted first launcher was passed to the council attempt despite a healthy fallback"
  assert_grep 'has no usable launcher' "$CASE/stderr" "tie-quota-fallback: the first-launcher refusal was not named"

  tie_rounds tie-quota-unreadable
  split_reviews
  printf 'not json\n' > "$CASE/roster.json"
  rc=0
  run_at_head || rc=$?
  assert_equals 1 "$(council_calls)" "tie-quota-unreadable: an unreadable roster blocked the council"
  assert_grep 'the council roster cannot be read; proceeding (disclosed)' "$CASE/stderr" "tie-quota-unreadable: the roster read was not disclosed"
  pass "the tie-break council is refused only when a seat it dispatches has no usable launcher"
}

test_pr489_fix_opencode_and_ledger_without_config() {
  local rc=0
  tie_rounds tie-quota-opencode
  split_reviews
  write_roster "$CASE/roster.json" 'pa:opencode:anthropic/claude-sonnet-4-6' 'pb:grok:grok-4' 'pv:agy:gemini'
  printf 'exhausted\n' > "$STUB/quota.codex.mode"
  run_at_head || rc=$?
  assert_equals 1 "$(council_calls)" "tie-quota-opencode: a Codex reading refused a non-Codex OpenCode seat"
  assert_grep 'not inferred from the tool name' "$CASE/stderr" "tie-quota-opencode: the unknown quota was not disclosed"
  converge_skip 'pr489-fix: ledger without config' && return 0
  converge_case pr489-ledger-noconfig
  printf '%s\n' "${TWO_SEATS[@]}" > "$HOME_DIR/config/merge-review"
  printf '#!/bin/sh\nexec "%s" "$@"\n' "$CONVERGE_AK" > "$FAKEBIN/ak"
  chmod +x "$FAKEBIN/ak"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "pr489-ledger-noconfig: converging run"
  rm -f "$HOME_DIR/config/merge-review"
  printf '#!/bin/sh\necho "usage: ak council run"\n' > "$FAKEBIN/ak"
  chmod +x "$FAKEBIN/ak"
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 2 "$rc" "pr489-ledger-noconfig: check with a ledger, no config and no ak must stop, got $rc"
  assert_grep 'has a converging review ledger' "$CASE/stderr" "pr489-ledger-noconfig: the ledger stop was not restored without a config"
  pass "an OpenCode seat is never refused on a Codex reading, and a ledger with no config and no ak still stops"
}

test_the_seat_council_call_is_gated_on_quota() {
  local rc=0
  make_case council-quota "${TWO_SEATS[@]}"
  two_approved_rounds council-quota
  set_review claude \
    'FINDING NEW | EDGE-CASE | none | feature.txt:3 | A file over 2 GB overflows the counter.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  run_at_head || rc=$?
  expect_code 1 "$rc" "council-quota: round 3 with no council answer"
  assert_equals 1 "$(wc -l < "$STUB/agy.council-calls" | tr -d ' ')" "council-quota: the seat with quota was not asked once"
  printf 'agy-gemini-empty\n' > "$STUB/quota.agy.mode"
  set_council agy \
    'DISPOSITION F1 | EDGE-CASE | none | The merge base uses the same 32-bit counter, so nothing regressed.' \
    'COUNCIL: DONE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "council-quota: a rerun with the asked seat exhausted"
  assert_equals 1 "$(wc -l < "$STUB/agy.council-calls" | tr -d ' ')" "council-quota: an exhausted seat was asked for its disposition"
  assert_grep "seat $AGY_SEAT: council call refused by pre-dispatch quota check" "$CASE/stdout" "council-quota: the refusal was not reported"
  assert_grep "merge-review: incomplete" "$CASE/stdout" "council-quota: the unanswered finding did not keep the head waiting"
  pass "a seat proven exhausted is not asked for a council disposition, and the finding waits"
}

test_without_a_review_capable_ak_the_legacy_rounds_say_the_decision_is_unavailable() {
  local rc=0
  make_case legacy-no-ak "${TWO_SEATS[@]}"
  run_at_head || rc=$?
  expect_code 0 "$rc" "legacy-no-ak: two approving families"
  assert_grep 'bounded review decision unavailable' "$CASE/stdout" "legacy-no-ak: the run did not say the bounded decision is unavailable"
  assert_equals 1 "$(grep -c 'bounded review decision unavailable' "$CASE/stdout")" "legacy-no-ak: the line was not printed once"
  assert_grep "merge-review: approved head=$HEAD_SHA approvals=" "$CASE/stdout" "legacy-no-ak: the legacy verdict line is missing"
  pass "with no ak that has the review command, the legacy rounds run and say the bounded decision is unavailable"
}

test_an_ak_on_path_makes_the_review_converge_without_the_key() {
  local rc=0
  converge_skip 'converge: ak on PATH' && return 0
  converge_case converge-path
  printf '%s\n' "${TWO_SEATS[@]}" > "$HOME_DIR/config/merge-review"
  printf '#!/bin/sh\nexec "%s" "$@"\n' "$CONVERGE_AK" > "$FAKEBIN/ak"
  chmod +x "$FAKEBIN/ak"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "converge-path: run with two approving families ($(cat "$CASE/stderr"))"
  assert_grep 'converging review: full round' "$CASE/stdout" "converge-path: the run did not converge"
  assert_no_grep 'bounded review decision unavailable' "$CASE/stdout" "converge-path: the run fell back to the legacy rounds"
  assert_grep "merge-review: approved head=$HEAD_SHA seats=" "$CASE/stdout" "converge-path: the verdict did not come from ak review decide"
  assert_grep '"mode":"full"' "$(ledger_file)" "converge-path: the ledger has no full round"
  printf '#!/bin/sh\necho "usage: ak council run"\n' > "$FAKEBIN/ak"
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 2 "$rc" "converge-path: a check without a review-capable ak on a converged PR ($(cat "$CASE/stdout"))"
  assert_no_grep 'merge-review: approved' "$CASE/stdout" "converge-path: the check approved a converged PR on the legacy rules"
  assert_grep 'has a converging review ledger, but no ak with the review decide command resolves' "$CASE/stderr" "converge-path: the check refusal was not explained"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 2 "$rc" "converge-path: a rerun without a review-capable ak on a converged PR"
  assert_no_grep 'bounded review decision unavailable' "$CASE/stdout" "converge-path: the rerun fell back to the legacy rounds"
  pass "an ak on PATH with the review command makes the review converge without config/merge-review ak=, and a converged PR is never judged by the legacy rules"
}

test_a_legacy_reviewed_pull_request_keeps_the_legacy_rounds_when_an_ak_appears() {
  local rc=0
  converge_skip 'converge: legacy receipts with an ak on PATH' && return 0
  make_case legacy-then-ak "${TWO_SEATS[@]}"
  run_at_head || rc=$?
  expect_code 0 "$rc" "legacy-then-ak: the legacy review ($(cat "$CASE/stderr"))"
  assert_grep 'bounded review decision unavailable' "$CASE/stdout" "legacy-then-ak: the first review was not a legacy round"
  printf '#!/bin/sh\nexec "%s" "$@"\n' "$CONVERGE_AK" > "$FAKEBIN/ak"
  chmod +x "$FAKEBIN/ak"
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 0 "$rc" "legacy-then-ak: check on a legacy-approved head ($(cat "$CASE/stdout") $(cat "$CASE/stderr"))"
  assert_grep "merge-review: approved head=$HEAD_SHA" "$CASE/stdout" "legacy-then-ak: the legacy approval did not stand"
  assert_grep 'legacy rounds for this pull request: it has legacy receipts and no review ledger' "$CASE/stderr" "legacy-then-ak: the rule in use was not named"
  rc=0
  run_supervisor followup "$PR_URL" --head "$HEAD_SHA" --finding F1 --ref 'backlog item 12' || rc=$?
  expect_code 2 "$rc" "legacy-then-ak: a legacy follow-up for a finding that does not exist"
  assert_no_grep 'converging followup does not take --head' "$CASE/stderr" "legacy-then-ak: followup --head was refused as a converging followup"
  rc=0
  run_at_head || rc=$?
  expect_code 0 "$rc" "legacy-then-ak: a rerun ($(cat "$CASE/stderr"))"
  assert_no_grep 'converging review:' "$CASE/stdout" "legacy-then-ak: the rerun started a converging round"
  assert_no_grep 'bounded review decision unavailable' "$CASE/stdout" "legacy-then-ak: the rerun claimed no ak resolved although one did"
  rc=0
  run_supervisor respond "$PR_URL" --finding F1 --response fixed || rc=$?
  expect_code 2 "$rc" "legacy-then-ak: respond on a pull request that keeps the legacy rounds"
  assert_grep 'has legacy receipts and no review ledger' "$CASE/stderr" "legacy-then-ak: the respond refusal did not name the rule in use"
  assert_no_grep 'needs an ak with the review decide command' "$CASE/stderr" "legacy-then-ak: respond claimed no ak resolved although one did"
  assert_absent "$(ledger_file)" "legacy-then-ak: the rerun started a review ledger"
  pass "a pull request with legacy receipts and no ledger keeps the legacy rounds when an ak with the review command appears"
}

test_a_council_roster_must_be_an_absolute_path() {
  local rc=0
  make_case tie-config "${TWO_SEATS[@]}" 'council-config=roster.json'
  run_supervisor covers "$PR_URL" || rc=$?
  expect_code 2 "$rc" "tie-config: a relative council roster"
  assert_grep 'council-config needs an absolute path' "$CASE/stderr" "tie-config: the refusal did not name the key"
  pass "a council roster that is not an absolute path is a config error"
}

test_a_classed_note_on_an_open_finding_is_a_dissent_that_leaves_a_receipt() {
  local rc name second
  # Each approval calls F1 resolved and then gives it a class on a second
  # line: once on a note, once on a second RESOLVED line.
  for name in classed-note classed-resolved; do
    case "$name" in
      classed-note) second='FINDING F1 | NON-BLOCKING | data-loss | feature.txt:1 | The rename still runs before the sync.' ;;
      *) second='FINDING F1 | RESOLVED | data-loss | feature.txt:1 | The rename still runs before the sync.' ;;
    esac
    make_case "$name" "${THREE_SEATS[@]}"
    set_review claude \
      'FINDING NEW | BLOCKING | none | feature.txt:1 | A crash mid-write truncates the file.' \
      'VERDICT: BLOCK @HEAD@'
    rc=0
    run_at_head || rc=$?
    expect_code 1 "$rc" "$name: round 1"

    next_head 'second head'
    set_review claude \
      'FINDING F1 | RESOLVED | none | feature.txt:1 | The write is now atomic.' \
      "$second" \
      'VERDICT: APPROVE @HEAD@'
    set_review agy \
      'FINDING F1 | RESOLVED | none | feature.txt:1 | The write is now atomic.' \
      'VERDICT: APPROVE @HEAD@'
    set_review grok \
      'FINDING F1 | RESOLVED | none | feature.txt:1 | The write is now atomic.' \
      'VERDICT: APPROVE @HEAD@'
    rc=0
    run_at_head || rc=$?
    expect_code 1 "$rc" "$name: round 2"
    assert_present "$(store_dir)/$CLAUDE_SEAT.receipt" "$name: the review that gave the class left no receipt"
    assert_equals 0 "$(calls grok)" "$name: a spare replaced the review that gave the class"
    assert_grep "merge-review: blocked" "$CASE/stdout" "$name: the head is not blocked ($(cat "$CASE/stdout"))"
    findings_at_head || fail "$name: findings failed"
    assert_match "^F1	open	data-loss	" "$CASE/stdout" "$name: the finding is not open with its class ($(cat "$CASE/stdout"))"
  done
  pass "a class given on a second line for an open finding is a dissent: the review counts and the finding stays open"
}

test_a_review_with_a_form_defect_settles_no_earlier_finding() {
  local rc=0
  make_case defect-settles "${TWO_SEATS[@]}"
  set_review claude \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | The reader breaks on the first line.' \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | The writer drops the last line.' \
    'VERDICT: BLOCK @HEAD@'
  run_at_head || rc=$?
  expect_code 1 "$rc" "defect-settles: round 1"

  next_head 'second head'
  # An approval that rules on F1 twice. It counts because one line holds F1.
  set_review claude \
    'FINDING F1 | BLOCKING | none | feature.txt:1 | The reader still breaks.' \
    'FINDING F1 | RESOLVED | none | feature.txt:1 | The reader is fixed.' \
    'FINDING F2 | RESOLVED | none | feature.txt:1 | The writer is fixed.' \
    'VERDICT: APPROVE @HEAD@'
  set_review agy \
    'FINDING F1 | RESOLVED | none | feature.txt:1 | The reader is fixed.' \
    'FINDING F2 | RESOLVED | none | feature.txt:1 | The writer is fixed.' \
    'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "defect-settles: round 2"
  assert_present "$(store_dir)/$CLAUDE_SEAT.receipt" "defect-settles: the dissent was discarded for its form"
  findings_at_head || fail "defect-settles: findings failed"
  assert_match "^F1	open	" "$CASE/stdout" "defect-settles: the held finding is not open"
  assert_match "^F2	open	" "$CASE/stdout" "defect-settles: a review with a form defect resolved another finding ($(cat "$CASE/stdout"))"

  # The next round must rule on F2 again.
  next_head 'third head'
  set_review claude \
    'FINDING F1 | RESOLVED | none | feature.txt:1 | The reader is fixed.' \
    'FINDING F2 | RESOLVED | none | feature.txt:1 | The writer is fixed.' \
    'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 0 "$rc" "defect-settles: round 3 ($(cat "$CASE/stdout" "$CASE/stderr"))"
  assert_match "^F2 | open | " "$STUB/agy.prior" "defect-settles: the next round did not get F2 as open"
  pass "a review that counts only for its dissent settles no earlier finding"
}

test_a_review_with_a_form_defect_defers_no_earlier_finding() {
  local rc=0
  make_case defect-defers "${TWO_SEATS[@]}"
  set_review claude \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | The reader breaks on the first line.' \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | The writer drops the last line.' \
    'VERDICT: BLOCK @HEAD@'
  run_at_head || rc=$?
  expect_code 1 "$rc" "defect-defers: round 1"
  next_head 'second head'
  set_review claude \
    'FINDING F1 | BLOCKING | none | feature.txt:1 | The reader still breaks.' \
    'FINDING F2 | BLOCKING | none | feature.txt:1 | The writer still drops it.' \
    'VERDICT: BLOCK @HEAD@'
  set_review agy \
    'FINDING F1 | BLOCKING | none | feature.txt:1 | The reader still breaks.' \
    'FINDING F2 | BLOCKING | none | feature.txt:1 | The writer still drops it.' \
    'VERDICT: BLOCK @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "defect-defers: round 2"

  next_head 'third head'
  # Round three. One review rules on F1 twice, so it counts only because one
  # of those lines holds F1. Both reviews call F2 an edge case.
  set_review claude \
    'FINDING F1 | REGRESSION | none | feature.txt:1 | The reader still breaks.' \
    'FINDING F1 | RESOLVED | none | feature.txt:1 | The reader is fixed.' \
    'FINDING F2 | EDGE-CASE | none | feature.txt:1 | Only a file with no newline loses a line.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  set_review agy \
    'FINDING F1 | RESOLVED | none | feature.txt:1 | The reader is fixed.' \
    'FINDING F2 | EDGE-CASE | none | feature.txt:1 | Only a file with no newline loses a line.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "defect-defers: round 3"
  assert_present "$(store_dir)/$CLAUDE_SEAT.receipt" "defect-defers: the dissent was discarded for its form"
  findings_at_head || fail "defect-defers: findings failed"
  assert_match "^F1	open	" "$CASE/stdout" "defect-defers: the held finding is not open"
  assert_match "^F2	open	" "$CASE/stdout" "defect-defers: a review with a form defect deferred another finding ($(cat "$CASE/stdout"))"

  # The next round must rule on F2 again, and two reviews with no form defect defer it.
  next_head 'fourth head'
  set_review claude \
    'FINDING F1 | RESOLVED | none | feature.txt:1 | The reader is fixed.' \
    'FINDING F2 | EDGE-CASE | none | feature.txt:1 | Only a file with no newline loses a line.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  rc=0
  run_at_head || rc=$?
  assert_match "^F2 | open | " "$STUB/agy.prior" "defect-defers: the next round did not get F2 as open"
  findings_at_head || fail "defect-defers: findings failed at the next head"
  assert_match "^F2	deferred	" "$CASE/stdout" "defect-defers: two well-formed reviews did not defer the finding ($(cat "$CASE/stdout"))"
  pass "a review that counts only for its dissent defers no earlier finding"
}

test_an_edge_case_line_keeps_a_review_with_a_form_defect() {
  local rc name
  # Round three. One approval has a line that does not fit the form and calls
  # a finding an edge case with no class: once the prior F1, once a NEW one.
  for name in defect-edge-prior defect-edge-new; do
    make_case "$name" "${THREE_SEATS[@]}"
    set_review claude \
      'FINDING NEW | BLOCKING | none | feature.txt:1 | The reader breaks on the first line.' \
      'VERDICT: BLOCK @HEAD@'
    rc=0
    run_at_head || rc=$?
    expect_code 1 "$rc" "$name: round 1"
    next_head 'second head'
    set_review claude \
      'FINDING F1 | BLOCKING | none | feature.txt:1 | The reader still breaks.' \
      'VERDICT: BLOCK @HEAD@'
    set_review agy \
      'FINDING F1 | BLOCKING | none | feature.txt:1 | The reader still breaks.' \
      'VERDICT: BLOCK @HEAD@'
    rc=0
    run_at_head || rc=$?
    expect_code 1 "$rc" "$name: round 2"

    next_head 'third head'
    case "$name" in
      defect-edge-prior)
        set_review claude \
          'FINDING F1 | EDGE-CASE | none | feature.txt:1 | Only an empty file still breaks it.' \
          'FINDING NEW | NON-BLOCKING | feature.txt:2' \
          'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
        ;;
      *)
        set_review claude \
          'FINDING F1 | RESOLVED | none | feature.txt:1 | The reader is fixed.' \
          'FINDING NEW | EDGE-CASE | none | feature.txt:2 | Only a file with no newline loses a line.' \
          'FINDING NEW | NON-BLOCKING | feature.txt:2' \
          'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
        ;;
    esac
    set_review agy \
      'FINDING F1 | RESOLVED | none | feature.txt:1 | The reader is fixed.' \
      'VERDICT: APPROVE @HEAD@'
    set_review grok \
      'FINDING F1 | RESOLVED | none | feature.txt:1 | The reader is fixed.' \
      'VERDICT: APPROVE @HEAD@'
    rc=0
    run_at_head || rc=$?
    expect_code 1 "$rc" "$name: round 3 ($(cat "$CASE/stdout"))"
    assert_present "$(store_dir)/$CLAUDE_SEAT.receipt" "$name: the review that called a finding an edge case left no receipt"
    assert_equals 0 "$(calls grok)" "$name: a spare replaced the review that called a finding an edge case"
    assert_absent "$STUB/agy.council-calls" "$name: a finding of a review with a form defect was put to the other seat"
    findings_at_head || fail "$name: findings failed"
    case "$name" in
      defect-edge-prior) assert_match "^F1	open	" "$CASE/stdout" "$name: the finding is not open ($(cat "$CASE/stdout"))" ;;
      *) assert_match "^F2	open	" "$CASE/stdout" "$name: the new finding is not open ($(cat "$CASE/stdout"))" ;;
    esac
  done
  pass "an edge case in a review with a form defect is a dissent: the review counts and the finding stays open"
}

test_a_review_with_a_form_defect_puts_no_new_finding_to_a_vote() {
  local rc=0
  tie_rounds defect-new-vote
  # Round three. One review rules on F1 twice, so it counts only because one
  # of those lines holds F1. It also reports a NEW edge case.
  set_review claude \
    'FINDING F1 | REGRESSION | none | feature.txt:1 | The empty file still loops.' \
    'FINDING F1 | RESOLVED | none | feature.txt:1 | The empty file returns.' \
    'FINDING NEW | EDGE-CASE | none | feature.txt:2 | Only a file with no newline loses a line.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  set_review agy \
    'FINDING F1 | RESOLVED | none | feature.txt:1 | The empty file returns.' \
    'VERDICT: APPROVE @HEAD@'
  set_council agy \
    'DISPOSITION F2 | REGRESSION | none | The merge base keeps the last line.' \
    'COUNCIL: DONE @HEAD@'
  run_at_head || rc=$?
  expect_code 1 "$rc" "defect-new-vote: round 3"
  assert_present "$(store_dir)/$CLAUDE_SEAT.receipt" "defect-new-vote: the dissent was discarded for its form"
  assert_absent "$STUB/agy.council-calls" "defect-new-vote: the new finding of a review with a form defect was put to the other seat"
  assert_equals 0 "$(council_calls)" "defect-new-vote: a finding of a review with a form defect went to the tie-break council"
  findings_at_head || fail "defect-new-vote: findings failed"
  assert_match "^F2	open	" "$CASE/stdout" "defect-new-vote: the new finding is not open ($(cat "$CASE/stdout"))"

  # The next round gets it as open, so every seat must rule on it.
  next_head 'fourth head'
  set_review claude \
    'FINDING F1 | RESOLVED | none | feature.txt:1 | The empty file returns.' \
    'FINDING F2 | RESOLVED | none | feature.txt:2 | The last line is kept.' \
    'VERDICT: APPROVE @HEAD@'
  set_review agy \
    'FINDING F1 | RESOLVED | none | feature.txt:1 | The empty file returns.' \
    'FINDING F2 | RESOLVED | none | feature.txt:2 | The last line is kept.' \
    'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 0 "$rc" "defect-new-vote: round 4 ($(cat "$CASE/stdout" "$CASE/stderr"))"
  assert_match "^F2 | open | " "$STUB/agy.prior" "defect-new-vote: the next round did not get the new finding as open"
  pass "a new finding of a review that counts only for its dissent stays open and goes to no vote"
}


test_a_review_a_stopped_run_left_with_no_receipt_reaches_the_next_round() {
  local rc name store first
  for name in orphan-beside-receipt orphan-alone; do
    rc=0
    make_case "$name" "${TWO_SEATS[@]}"
    set_review claude \
      'FINDING NEW | BLOCKING | none | feature.txt:1 | The reader breaks on the first line.' \
      'VERDICT: BLOCK @HEAD@'
    run_at_head || rc=$?
    expect_code 1 "$rc" "$name: round 1"
    first=$HEAD_SHA
    # Rewrite the store as a run left it that stopped after it stored the
    # review and before it stored the receipt and the finding ids. In the
    # second case no other seat had stored anything yet.
    store=$(store_dir)
    rm "$store/$CLAUDE_SEAT.receipt" "$(dirname "$store")/ids"
    [ "$name" != orphan-alone ] || rm "$store/$AGY_SEAT".*
    rc=0
    run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
    expect_code 1 "$rc" "$name: check of the head the stopped run left"
    assert_grep "the review receipt is missing" "$CASE/stdout" "$name: the review with no receipt is not reported"

    next_head 'second head'
    set_review claude \
      'FINDING F1 | RESOLVED | none | feature.txt:1 | The reader is fixed.' \
      'VERDICT: APPROVE @HEAD@'
    set_review agy \
      'FINDING F1 | RESOLVED | none | feature.txt:1 | The reader is fixed.' \
      'VERDICT: APPROVE @HEAD@'
    rc=0
    run_at_head || rc=$?
    expect_code 0 "$rc" "$name: round 2 with both seats ruling on the finding ($(cat "$CASE/stdout" "$CASE/stderr"))"
    assert_match "^F1 | open | none | feature.txt:1 | The reader breaks on the first line.$" "$STUB/agy.prior" \
      "$name: the next round did not get the finding of the review with no receipt"
    assert_grep " round=2 " "$CASE/stdout" "$name: the head that holds only that review is not a round"
    assert_grep "previous=$first" "$(store_dir)/round" "$name: round 2 does not name the head of that review"
  done

  # A second head whose seats do not rule on that finding does not approve.
  rc=0
  make_case orphan-unruled "${TWO_SEATS[@]}"
  set_review claude \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | The reader breaks on the first line.' \
    'VERDICT: BLOCK @HEAD@'
  run_at_head || rc=$?
  expect_code 1 "$rc" "orphan-unruled: round 1"
  store=$(store_dir)
  rm "$store/$CLAUDE_SEAT.receipt" "$(dirname "$store")/ids"
  next_head 'second head'
  rm "$STUB/claude.review"
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "orphan-unruled: round 2 with two approvals that name no finding ($(cat "$CASE/stdout"))"
  assert_no_grep "merge-review: approved" "$CASE/stdout" "orphan-unruled: two approvals cleared a finding no receipt binds"
  pass "a review a stopped run left with no receipt is read by the next round, and what it holds stays open"
}

test_file_id() {  # <path>
  stat -c '%d:%i' -- "$1" 2>/dev/null || stat -f '%d:%i' -- "$1" 2>/dev/null
}

test_a_rerun_with_an_unbound_review_keeps_its_round_and_prior_findings() {
  local rc=0 h0 h1 h2 pr h1_store round_id prior_id
  make_case unbound-rerun "${TWO_SEATS[@]}"
  set_review claude \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | The reader breaks on the first line.' \
    'VERDICT: BLOCK @HEAD@'
  run_at_head || rc=$?
  expect_code 1 "$rc" "unbound-rerun: round 1 at H0"
  h0=$HEAD_SHA

  next_head 'second head'
  h1=$HEAD_SHA
  set_review claude \
    'FINDING F1 | BLOCKING | none | feature.txt:1 | The reader still breaks.' \
    'FINDING NEW | BLOCKING | none | feature.txt:2 | The writer drops the last line.' \
    'VERDICT: BLOCK @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "unbound-rerun: round 2 at H1"

  # Simulate a run at H1 that stopped after storing claude's review and before
  # storing its receipt, its finding id, or any other seat's review.
  h1_store=$(store_dir)
  pr=$(dirname "$h1_store")
  rm "$h1_store/$CLAUDE_SEAT.receipt" "$h1_store/$AGY_SEAT".*
  awk -F'\t' -v h="$h1" '$2 != h' "$pr/ids" > "$pr/ids.tmp" && mv "$pr/ids.tmp" "$pr/ids"
  cp "$h1_store/round" "$CASE/h1.round.orig"
  cp "$h1_store/prior.md" "$CASE/h1.prior.orig"
  round_id=$(test_file_id "$h1_store/round")
  prior_id=$(test_file_id "$h1_store/prior.md")
  [ -n "$round_id" ] && [ -n "$prior_id" ] || fail "unbound-rerun: stat failed to read file ids"

  # Rerun at H1 while agy fails: H1 keeps the exact round and prior.md files
  # in place rather than deleting and rewriting them.
  echo fail > "$STUB/agy.mode"
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "unbound-rerun: rerun at H1"
  assert_equals "$round_id" "$(test_file_id "$h1_store/round")" \
    "unbound-rerun: rerun replaced H1/round instead of keeping it"
  assert_equals "$prior_id" "$(test_file_id "$h1_store/prior.md")" \
    "unbound-rerun: rerun replaced H1/prior.md instead of keeping it"
  cmp -s "$CASE/h1.round.orig" "$h1_store/round" || fail "unbound-rerun: H1/round contents changed"
  cmp -s "$CASE/h1.prior.orig" "$h1_store/prior.md" || fail "unbound-rerun: H1/prior.md contents changed"

  # At H2, two plain approvals must see both F1 (from H0) and F2 (from H1's
  # stopped review) and must not approve.
  echo approve > "$STUB/agy.mode"
  rm -f "$STUB/claude.review" "$STUB/agy.review"
  next_head 'third head'
  h2=$HEAD_SHA
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "unbound-rerun: round 3 at H2 with plain approvals ($(cat "$CASE/stdout"))"
  assert_no_grep "merge-review: approved" "$CASE/stdout" \
    "unbound-rerun: H2 approved without ruling on F1 or H1's unbound finding"
  assert_grep "round=3" "$(store_dir)/round" "unbound-rerun: H2 is not round 3"
  assert_grep "previous=$h1" "$(store_dir)/round" "unbound-rerun: H2 does not name H1 as previous"
  assert_match "^F1 | open | none | feature.txt:1 | The reader breaks on the first line.$" "$STUB/agy.prior" \
    "unbound-rerun: H2 did not carry F1 from H0"
  assert_match "^F2 | open | none | feature.txt:2 | The writer drops the last line.$" "$STUB/agy.prior" \
    "unbound-rerun: H2 did not carry F2 from H1's unbound review"

  # Even after H2 has run, rerunning H1 keeps H1's original round=2 and prior.md
  # rather than moving H1 after H2.
  HEAD_SHA=$h1
  echo fail > "$STUB/agy.mode"
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "unbound-rerun: second rerun at H1 after H2"
  assert_equals "$round_id" "$(test_file_id "$h1_store/round")" \
    "unbound-rerun: later rerun replaced H1/round"
  assert_grep "round=2" "$h1_store/round" "unbound-rerun: H1 lost round=2 after H2"
  assert_grep "previous=$h0" "$h1_store/round" "unbound-rerun: H1 lost previous=$h0 after H2"
  [ -n "$h2" ] || fail "unbound-rerun: H2 sha empty"
  pass "a rerun at a head with an unbound review keeps its round and prior findings intact"
}

test_a_previous_head_with_an_unbound_review_and_no_round_fails_closed() {
  local rc=0 h0 h1 pr h0_store h1_store calls_before
  make_case unbound-no-round "${TWO_SEATS[@]}"
  set_review claude \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | The reader breaks on the first line.' \
    'VERDICT: BLOCK @HEAD@'
  run_at_head || rc=$?
  expect_code 1 "$rc" "unbound-no-round: round 1 at H0"
  h0=$HEAD_SHA
  h0_store=$(store_dir)

  next_head 'second head'
  h1=$HEAD_SHA
  set_review claude \
    'FINDING F1 | BLOCKING | none | feature.txt:1 | The reader still breaks.' \
    'FINDING NEW | BLOCKING | none | feature.txt:2 | The writer drops the last line.' \
    'VERDICT: BLOCK @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "unbound-no-round: round 2 at H1"

  # Damage H1 so it holds only an unbound review with no round or prior.md.
  h1_store=$(store_dir)
  pr=$(dirname "$h1_store")
  cp "$h1_store/round" "$CASE/h1.round.saved"
  cp "$h1_store/prior.md" "$CASE/h1.prior.saved"
  cp "$h1_store/$CLAUDE_SEAT.review.md" "$CASE/h1.review.saved"
  cp "$h1_store/$CLAUDE_SEAT.receipt" "$CASE/h1.receipt.saved"
  rm "$h1_store/$CLAUDE_SEAT.receipt" "$h1_store/$AGY_SEAT".* "$h1_store/round" "$h1_store/prior.md"
  awk -F'\t' -v h="$h1" '$2 != h' "$pr/ids" > "$pr/ids.tmp" && mv "$pr/ids.tmp" "$pr/ids"

  # At H2, two plain approvals must stop with cannot read every finding of the
  # previous round instead of approving with empty prior findings.
  rm -f "$STUB/claude.review" "$STUB/agy.review"
  next_head 'third head'
  calls_before=$(calls claude)
  rc=0
  run_at_head || rc=$?
  expect_code 2 "$rc" "unbound-no-round: H2 after H1 lost round ($(cat "$CASE/stdout" "$CASE/stderr"))"
  assert_grep "cannot read every finding of the previous round" "$CASE/stderr" \
    "unbound-no-round: H2 refusal did not report unreadable previous round ($(cat "$CASE/stderr"))"
  assert_absent "$(store_dir)/round" "unbound-no-round: refused H2 wrote round"
  assert_absent "$(store_dir)/prior.md" "unbound-no-round: refused H2 wrote prior.md"
  assert_equals "$calls_before" "$(calls claude)" "unbound-no-round: refused H2 called a reviewer"

  # Restoring H1/round while H1/prior.md is still missing must also fail closed.
  cp "$CASE/h1.round.saved" "$h1_store/round"
  rc=0
  run_at_head || rc=$?
  expect_code 2 "$rc" "unbound-no-round: H2 after H1 lost prior.md ($(cat "$CASE/stdout" "$CASE/stderr"))"
  assert_grep "cannot read every finding of the previous round" "$CASE/stderr" \
    "unbound-no-round: H2 refusal did not report missing prior.md ($(cat "$CASE/stderr"))"
  assert_equals "$calls_before" "$(calls claude)" "unbound-no-round: H2 called a reviewer with missing H1/prior.md"

  # A symlinked H1/round must also fail closed.
  rm "$h1_store/round"
  ln -s "$h0_store/round" "$h1_store/round"
  rc=0
  run_at_head || rc=$?
  expect_code 2 "$rc" "unbound-no-round: H2 with symlinked H1/round ($(cat "$CASE/stdout" "$CASE/stderr"))"
  assert_grep "cannot read every finding of the previous round" "$CASE/stderr" \
    "unbound-no-round: H2 refusal did not reject symlinked H1/round ($(cat "$CASE/stderr"))"
  assert_equals "$calls_before" "$(calls claude)" "unbound-no-round: H2 called a reviewer with symlinked H1/round"

  # Inconsistent round/previous pairs (round=2 with previous=none, or round=1
  # with a stray prior.md) must also fail closed.
  rm "$h1_store/round"
  printf 'round=2\nprevious=none\n' > "$h1_store/round"
  rc=0
  run_at_head || rc=$?
  expect_code 2 "$rc" "unbound-no-round: H2 with inconsistent round=2 previous=none"
  assert_grep "cannot read every finding of the previous round" "$CASE/stderr" \
    "unbound-no-round: H2 did not reject inconsistent round=2 previous=none ($(cat "$CASE/stderr"))"
  printf 'round=1\nprevious=none\n' > "$h1_store/round"
  printf 'F1 | open | none | feature.txt:1 | stray\n' > "$h1_store/prior.md"
  rc=0
  run_at_head || rc=$?
  expect_code 2 "$rc" "unbound-no-round: H2 with round=1 and stray prior.md"
  assert_grep "cannot read every finding of the previous round" "$CASE/stderr" \
    "unbound-no-round: H2 did not reject stray prior.md on round=1 ($(cat "$CASE/stderr"))"

  # A truncated/corrupted receipt (or one carrying prior_sha256= without round=)
  # with missing H1/round must not be misclassified as a legacy pre-rounds head:
  # both H2 and rerun at H1 fail closed.
  local saved_h2=$HEAD_SHA
  rm -f "$h1_store/round" "$h1_store/prior.md"
  printf 'format=corrupted\n' > "$h1_store/$CLAUDE_SEAT.receipt"
  rc=0
  run_at_head || rc=$?
  expect_code 2 "$rc" "unbound-no-round: H2 after corrupted receipt and missing H1/round ($(cat "$CASE/stdout" "$CASE/stderr"))"
  assert_grep "cannot read every finding of the previous round" "$CASE/stderr" \
    "unbound-no-round: H2 did not reject corrupted receipt without round ($(cat "$CASE/stderr"))"
  HEAD_SHA=$h1
  rc=0
  run_at_head || rc=$?
  HEAD_SHA=$saved_h2
  expect_code 2 "$rc" "unbound-no-round: rerun at H1 with corrupted receipt and missing round"
  assert_absent "$h1_store/round" "unbound-no-round: rerun at H1 synthesized round over corrupted receipt"

  # Receipt truncated right after review_sha256= (before prompt/diff/round).
  sed '/^review_sha256=/q' "$CASE/h1.receipt.saved" > "$h1_store/$CLAUDE_SEAT.receipt"
  rc=0
  run_at_head || rc=$?
  expect_code 2 "$rc" "unbound-no-round: H2 after receipt truncated after review_sha256="
  assert_grep "cannot read every finding of the previous round" "$CASE/stderr" \
    "unbound-no-round: H2 did not reject truncated receipt ($(cat "$CASE/stderr"))"
  HEAD_SHA=$h1
  rc=0
  run_at_head || rc=$?
  HEAD_SHA=$saved_h2
  expect_code 2 "$rc" "unbound-no-round: rerun at H1 with receipt truncated after review_sha256="
  assert_absent "$h1_store/round" "unbound-no-round: rerun synthesized round over truncated receipt"

  # Receipt missing round= while still carrying prior_sha256=.
  grep -v '^round=' "$CASE/h1.receipt.saved" > "$h1_store/$CLAUDE_SEAT.receipt"
  rc=0
  run_at_head || rc=$?
  expect_code 2 "$rc" "unbound-no-round: H2 after receipt with prior_sha256= and no round="
  assert_grep "cannot read every finding of the previous round" "$CASE/stderr" \
    "unbound-no-round: H2 did not reject prior_sha256= without round= ($(cat "$CASE/stderr"))"

  # A corrupted/truncated receipt WITH intact H1/round and H1/prior.md must
  # also fail H2 closed instead of dropping H1's findings.
  cp "$CASE/h1.round.saved" "$h1_store/round"
  cp "$CASE/h1.prior.saved" "$h1_store/prior.md"
  printf 'format=corrupted\n' > "$h1_store/$CLAUDE_SEAT.receipt"
  rc=0
  run_at_head || rc=$?
  expect_code 2 "$rc" "unbound-no-round: H2 after corrupted receipt with intact H1/round"
  assert_grep "cannot read every finding of the previous round" "$CASE/stderr" \
    "unbound-no-round: H2 dropped findings on corrupted receipt with intact round ($(cat "$CASE/stderr"))"
  rm -f "$h1_store/round" "$h1_store/prior.md"

  # An unreadable (chmod 000) round-bearing receipt with missing or intact
  # H1/round must fail closed (non-root only, since UID 0 bypasses mode 000).
  cp "$h0_store/$CLAUDE_SEAT.receipt" "$h1_store/$CLAUDE_SEAT.receipt"
  if [ "$(id -u)" != 0 ]; then
    chmod 000 "$h1_store/$CLAUDE_SEAT.receipt"
    rc=0
    run_at_head || rc=$?
    expect_code 2 "$rc" "unbound-no-round: H2 after unreadable receipt and missing H1/round ($(cat "$CASE/stdout" "$CASE/stderr"))"
    assert_grep "cannot read every finding of the previous round" "$CASE/stderr" \
      "unbound-no-round: H2 did not reject unreadable receipt without round ($(cat "$CASE/stderr"))"
    assert_equals "$calls_before" "$(calls claude)" "unbound-no-round: H2 called a reviewer after unreadable receipt"
    HEAD_SHA=$h1
    rc=0
    run_at_head || rc=$?
    chmod 0644 "$h1_store/$CLAUDE_SEAT.receipt"
    HEAD_SHA=$saved_h2
    expect_code 2 "$rc" "unbound-no-round: rerun at H1 with unreadable receipt and missing round"
    assert_absent "$h1_store/round" "unbound-no-round: rerun at H1 synthesized round over unreadable receipt"

    # A chmod 000 receipt even WITH intact H1/round and H1/prior.md must still fail H2 closed.
    cp "$CASE/h1.round.saved" "$h1_store/round"
    cp "$CASE/h1.prior.saved" "$h1_store/prior.md"
    chmod 000 "$h1_store/$CLAUDE_SEAT.receipt"
    rc=0
    run_at_head || rc=$?
    chmod 0644 "$h1_store/$CLAUDE_SEAT.receipt"
    expect_code 2 "$rc" "unbound-no-round: H2 with unreadable receipt and intact H1/round"
    assert_grep "cannot read every finding of the previous round" "$CASE/stderr" \
      "unbound-no-round: H2 did not fail closed on unreadable receipt with intact round ($(cat "$CASE/stderr"))"
  else
    cp "$CASE/h1.round.saved" "$h1_store/round"
    cp "$CASE/h1.prior.saved" "$h1_store/prior.md"
  fi

  # A symlinked receipt (with and without H1/round) must fail H2 closed rather
  # than silently skipping H1.
  rm "$h1_store/$CLAUDE_SEAT.receipt"
  ln -s "$h0_store/$CLAUDE_SEAT.receipt" "$h1_store/$CLAUDE_SEAT.receipt"
  rc=0
  run_at_head || rc=$?
  expect_code 2 "$rc" "unbound-no-round: H2 with symlinked H1 receipt and intact round"
  assert_grep "cannot read every finding of the previous round" "$CASE/stderr" \
    "unbound-no-round: H2 skipped H1 with symlinked receipt ($(cat "$CASE/stderr"))"
  rm "$h1_store/round" "$h1_store/prior.md"
  rc=0
  run_at_head || rc=$?
  expect_code 2 "$rc" "unbound-no-round: H2 with symlinked H1 receipt and missing round"
  assert_grep "cannot read every finding of the previous round" "$CASE/stderr" \
    "unbound-no-round: H2 skipped H1 with symlinked receipt and missing round ($(cat "$CASE/stderr"))"

  # A symlinked unbound review.md must fail both H2 and a rerun at H1 closed.
  rm "$h1_store/$CLAUDE_SEAT.receipt" "$h1_store/$CLAUDE_SEAT.review.md"
  ln -s "$CASE/h1.review.saved" "$h1_store/$CLAUDE_SEAT.review.md"
  rc=0
  run_at_head || rc=$?
  expect_code 2 "$rc" "unbound-no-round: H2 with symlinked H1 review.md"
  assert_grep "cannot read every finding of the previous round" "$CASE/stderr" \
    "unbound-no-round: H2 skipped H1 with symlinked review.md ($(cat "$CASE/stderr"))"
  HEAD_SHA=$h1
  rc=0
  run_at_head || rc=$?
  HEAD_SHA=$saved_h2
  expect_code 2 "$rc" "unbound-no-round: rerun at H1 with symlinked review.md and missing round"
  assert_absent "$h1_store/round" "unbound-no-round: rerun at H1 synthesized round over symlinked review.md"

  # A chmod 000 or symlinked previous head store directory must fail H2 closed.
  rm "$h1_store/$CLAUDE_SEAT.review.md"
  cp "$CASE/h1.review.saved" "$h1_store/$CLAUDE_SEAT.review.md"
  cp "$CASE/h1.round.saved" "$h1_store/round"
  cp "$CASE/h1.prior.saved" "$h1_store/prior.md"
  if [ "$(id -u)" != 0 ]; then
    chmod 000 "$h1_store"
    rc=0
    run_at_head || rc=$?
    chmod 0755 "$h1_store"
    expect_code 2 "$rc" "unbound-no-round: H2 with unreadable H1 store directory"
    assert_grep "cannot read every finding of the previous round" "$CASE/stderr" \
      "unbound-no-round: H2 skipped unreadable H1 store directory ($(cat "$CASE/stderr"))"
  fi
  mv "$h1_store" "$CASE/h1-store-moved"
  ln -s "$CASE/h1-store-moved" "$h1_store"
  rc=0
  run_at_head || rc=$?
  rm "$h1_store"
  mv "$CASE/h1-store-moved" "$h1_store"
  expect_code 2 "$rc" "unbound-no-round: H2 with symlinked H1 store directory"
  assert_grep "cannot read every finding of the previous round" "$CASE/stderr" \
    "unbound-no-round: H2 skipped symlinked H1 store directory ($(cat "$CASE/stderr"))"
  pass "a new round whose previous head holds an unbound review without valid round records fails closed"
}

test_unbound_review_with_missing_round_refuses_rerun_and_clean_head_still_updates() {
  local rc=0 h0 h1 h2 h0_store h1_store calls_before
  # 1. Rerun at H1 with unbound review + missing/symlinked round or prior.md fails closed.
  make_case unbound-damaged-rerun "${TWO_SEATS[@]}"
  set_review claude \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | The reader breaks on the first line.' \
    'VERDICT: BLOCK @HEAD@'
  run_at_head || rc=$?
  expect_code 1 "$rc" "unbound-damaged-rerun: round 1 at H0"
  h0=$HEAD_SHA
  h0_store=$(store_dir)

  next_head 'second head'
  h1=$HEAD_SHA
  set_review claude \
    'FINDING F1 | BLOCKING | none | feature.txt:1 | The reader still breaks.' \
    'VERDICT: BLOCK @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "unbound-damaged-rerun: round 2 at H1"
  h1_store=$(store_dir)
  cp "$h1_store/round" "$CASE/h1.round.saved"
  cp "$h1_store/prior.md" "$CASE/h1.prior.saved"
  rm "$h1_store/$CLAUDE_SEAT.receipt" "$h1_store/$AGY_SEAT".* "$h1_store/round"

  calls_before=$(calls agy)
  rc=0
  run_at_head || rc=$?
  expect_code 2 "$rc" "unbound-damaged-rerun: rerun at H1 without round ($(cat "$CASE/stdout" "$CASE/stderr"))"
  assert_grep "the review round record at $h1_store/round is unreadable" "$CASE/stderr" \
    "unbound-damaged-rerun: unexpected error ($(cat "$CASE/stderr"))"
  assert_absent "$h1_store/round" "unbound-damaged-rerun: rerun synthesized H1/round over unbound review"
  assert_equals "$calls_before" "$(calls agy)" "unbound-damaged-rerun: rerun called agy without H1/round"

  # Symlinked round on unbound-review H1 also fails closed.
  ln -s "$h0_store/round" "$h1_store/round"
  rc=0
  run_at_head || rc=$?
  expect_code 2 "$rc" "unbound-damaged-rerun: rerun at H1 with symlinked round"
  assert_equals "$calls_before" "$(calls agy)" "unbound-damaged-rerun: rerun called agy with symlinked round"

  # Valid round with missing prior.md on unbound-review H1 also fails closed.
  rm "$h1_store/round" "$h1_store/prior.md"
  cp "$CASE/h1.round.saved" "$h1_store/round"
  rc=0
  run_at_head || rc=$?
  expect_code 2 "$rc" "unbound-damaged-rerun: rerun at H1 with missing prior.md"
  assert_equals "$calls_before" "$(calls agy)" "unbound-damaged-rerun: rerun called agy with missing prior.md"

  # Symlinked prior.md on unbound-review H1 also fails closed.
  ln -s "$CASE/h1.prior.saved" "$h1_store/prior.md"
  rc=0
  run_at_head || rc=$?
  expect_code 2 "$rc" "unbound-damaged-rerun: rerun at H1 with symlinked prior.md"
  assert_equals "$calls_before" "$(calls agy)" "unbound-damaged-rerun: rerun called agy with symlinked prior.md"

  # 2. A clean rerun at a head with NO receipt and NO unbound review still updates
  # its round and prior.md normally when another head reviewed in between.
  make_case clean-rerun-updates "${TWO_SEATS[@]}"
  set_review claude \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | The reader breaks on the first line.' \
    'VERDICT: BLOCK @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "clean-rerun-updates: round 1 at H0"
  h0=$HEAD_SHA

  next_head 'failed second head'
  h1=$HEAD_SHA
  echo fail > "$STUB/claude.mode"
  echo fail > "$STUB/agy.mode"
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "clean-rerun-updates: all-failed run at H1"
  h1_store=$(store_dir)
  assert_grep "round=2" "$h1_store/round" "clean-rerun-updates: failed H1 did not write round=2"
  assert_grep "previous=$h0" "$h1_store/round" "clean-rerun-updates: failed H1 did not name H0"

  echo approve > "$STUB/claude.mode"
  echo approve > "$STUB/agy.mode"
  next_head 'reviewed third head'
  h2=$HEAD_SHA
  set_review claude \
    'FINDING F1 | BLOCKING | none | feature.txt:1 | Still broken.' \
    'FINDING NEW | BLOCKING | none | feature.txt:2 | Second defect.' \
    'VERDICT: BLOCK @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "clean-rerun-updates: round 2 at H2"
  assert_grep "round=2" "$(store_dir)/round" "clean-rerun-updates: H2 is not round 2 after failed H1"

  # Retrying H1 (which has no receipt and no unbound review) now advances H1 to
  # round 3 with previous=H2 and both F1 and F2 in prior.md.
  HEAD_SHA=$h1
  set_review claude \
    'FINDING F1 | RESOLVED | none | feature.txt:1 | Fixed.' \
    'FINDING F2 | RESOLVED | none | feature.txt:2 | Fixed.' \
    'VERDICT: APPROVE @HEAD@'
  set_review agy \
    'FINDING F1 | RESOLVED | none | feature.txt:1 | Fixed.' \
    'FINDING F2 | RESOLVED | none | feature.txt:2 | Fixed.' \
    'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 0 "$rc" "clean-rerun-updates: clean rerun at H1 ($(cat "$CASE/stdout" "$CASE/stderr"))"
  assert_grep "round=3" "$h1_store/round" "clean-rerun-updates: clean rerun at H1 did not update to round 3"
  assert_grep "previous=$h2" "$h1_store/round" "clean-rerun-updates: clean rerun at H1 did not update previous to H2"
  assert_match "^F1 | open | " "$h1_store/prior.md" "clean-rerun-updates: H1/prior.md missing F1"
  assert_match "^F2 | open | " "$h1_store/prior.md" "clean-rerun-updates: H1/prior.md missing F2"

  # 3. On a clean head (no receipt, no unbound review), a symlink-to-directory
  # at prior.md or round must fail closed without writing into the target dir.
  next_head 'symlink target head'
  local sym_store sym_target
  sym_store=$(store_dir)
  sym_target="$CASE/outside-target"
  mkdir -p "$sym_store" "$sym_target"
  ln -s "$sym_target" "$sym_store/prior.md"
  rc=0
  run_at_head || rc=$?
  expect_code 2 "$rc" "clean-rerun-updates: symlink-to-dir prior.md must fail closed"
  assert_absent "$sym_target/prior.new" "clean-rerun-updates: mv wrote prior.new into symlink target directory"
  rm "$sym_store/prior.md"
  ln -s "$sym_target" "$sym_store/round"
  rc=0
  run_at_head || rc=$?
  expect_code 2 "$rc" "clean-rerun-updates: symlink-to-dir round must fail closed"
  assert_absent "$sym_target/round.new" "clean-rerun-updates: mv wrote round.new into symlink target directory"
  pass "damaged unbound-review reruns fail closed while clean heads with no review still update round records"
}


test_a_run_lock_with_no_owner_yet_is_read_as_held() {
  local rc=0 pr calls_before
  make_case ownerless-lock "${TWO_SEATS[@]}"
  pr=$(dirname "$(store_dir)")
  run_at_head || fail "ownerless-lock: the first head did not approve"

  # A run at another head has taken its run lock and has not written its pid.
  mkdir -p "$pr/$OTHER_HEAD/.run.lock"
  calls_before=$(calls claude)
  next_head 'second head'
  run_at_head || rc=$?
  expect_code 2 "$rc" "ownerless-lock: a round started beside a run lock with no owner"
  assert_grep "the review round at $OTHER_HEAD holds a run lock with no owner" "$CASE/stderr" \
    "ownerless-lock: the refusal did not name the head ($(cat "$CASE/stderr"))"
  [ ! -e "$(store_dir)/round" ] || fail "ownerless-lock: the refused run recorded a round"
  assert_equals "$calls_before" "$(calls claude)" "ownerless-lock: a reviewer was called beside a run lock with no owner"

  # The owner shows up while the round waits: a dead owner is a stale lock.
  printf '%s\n' 2147483646 > "$pr/$OTHER_HEAD/.run.lock/pid"
  run_at_head || fail "ownerless-lock: the second head did not approve beside a stale lock ($(cat "$CASE/stderr"))"
  assert_grep " round=2 " "$CASE/stdout" "ownerless-lock: the second head is not round 2"
  pass "a run lock at another head that has no owner yet keeps a round from starting"
}

test_a_finding_a_stopped_run_left_without_an_id_reaches_the_next_round() {
  local rc=0 pr first
  make_case partial-ids "${TWO_SEATS[@]}"
  set_review claude \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | The reader breaks on the first line.' \
    'FINDING NEW | BLOCKING | none | feature.txt:1 | The writer drops the last line.' \
    'VERDICT: BLOCK @HEAD@'
  run_at_head || rc=$?
  expect_code 1 "$rc" "partial-ids: round 1"
  first=$HEAD_SHA
  pr=$(dirname "$(store_dir)")
  assert_equals 2 "$(wc -l < "$pr/ids" | tr -d ' ')" "partial-ids: round 1 did not record two finding ids"

  # A run that stopped while it recorded the ids left only the first.
  sed -n 1p "$pr/ids" > "$CASE/ids.first"
  cp "$CASE/ids.first" "$pr/ids"
  next_head 'second head'
  set_review claude \
    'FINDING F1 | RESOLVED | none | feature.txt:1 | The reader is fixed.' \
    'FINDING F2 | RESOLVED | none | feature.txt:1 | The writer is fixed.' \
    'VERDICT: APPROVE @HEAD@'
  set_review agy \
    'FINDING F1 | RESOLVED | none | feature.txt:1 | The reader is fixed.' \
    'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 1 "$rc" "partial-ids: round 2 with a review that skips the second finding"
  assert_match "^F2 | open | none | feature.txt:1 | The writer drops the last line." "$STUB/agy.prior" \
    "partial-ids: the next round did not get the finding that had no id ($(cat "$STUB/agy.prior"))"
  assert_absent "$(store_dir)/$AGY_SEAT.receipt" "partial-ids: an approval that skipped the second finding left a receipt"
  assert_equals 2 "$(grep -c "	$first	" "$pr/ids")" "partial-ids: the first head does not have two finding ids again"
  pass "a finding a stopped run left without an id gets one, and the next round rules on it"
}

test_a_council_answer_counts_only_while_the_roster_is_configured() {
  local rc=0
  tie_rounds tie-unset
  split_reviews
  run_at_head || rc=$?
  expect_code 1 "$rc" "tie-unset: round 3"
  run_supervisor followup "$PR_URL" --head "$HEAD_SHA" --finding F1 --ref 'https://example.invalid/issues/9' \
    || fail "tie-unset: the follow-up was refused ($(cat "$CASE/stderr"))"
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 0 "$rc" "tie-unset: check with the council ruling and the follow-up"

  # The home removes the roster: a tie stays open again.
  printf '%s\n' "${TWO_SEATS[@]}" > "$HOME_DIR/config/merge-review"
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 1 "$rc" "tie-unset: check after the roster was removed"
  assert_grep "merge-review: blocked" "$CASE/stdout" "tie-unset: the head is not blocked ($(cat "$CASE/stdout"))"
  assert_grep " open=F1 " "$CASE/stdout" "tie-unset: a stored council answer still deferred the finding"

  # With the roster back, the next head starts from the council's deferral.
  printf '%s\n' "${TWO_SEATS[@]}" "council-config=$CASE/roster.json" > "$HOME_DIR/config/merge-review"
  next_head 'fourth head'
  set_review claude 'VERDICT: APPROVE @HEAD@'
  set_review agy 'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 0 "$rc" "tie-unset: round 4 with the roster ($(cat "$CASE/stdout" "$CASE/stderr"))"
  assert_match "^F1 | deferred | " "$STUB/agy.prior" "tie-unset: round 4 did not start from the deferral"
  assert_equals 1 "$(wc -l < "$STUB/ak.calls" | tr -d ' ')" "tie-unset: the council was asked again for a deferred finding"

  # The home removes the roster again: the deferral this head carries rests on
  # the council's answer, so it no longer counts here either.
  printf '%s\n' "${TWO_SEATS[@]}" > "$HOME_DIR/config/merge-review"
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 1 "$rc" "tie-unset: check at round 4 after the roster was removed ($(cat "$CASE/stdout"))"
  assert_grep " open=F1 " "$CASE/stdout" "tie-unset: a carried council deferral still counted ($(cat "$CASE/stdout"))"

  # The next head gets the finding as open, and the seats settle it themselves.
  next_head 'fifth head'
  set_review claude \
    'FINDING F1 | EDGE-CASE | none | feature.txt:1 | Only an empty file triggers it.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  set_review agy \
    'FINDING F1 | EDGE-CASE | none | feature.txt:1 | Only an empty file triggers it.' \
    'VERDICT: APPROVE-WITH-NONBLOCKING @HEAD@'
  rc=0
  run_at_head || rc=$?
  assert_match "^F1 | open | " "$STUB/agy.prior" "tie-unset: round 5 did not get the finding as open"
  findings_at_head || fail "tie-unset: findings failed at round 5"
  assert_match "^F1	deferred	" "$CASE/stdout" "tie-unset: the seats did not defer the finding ($(cat "$CASE/stdout"))"

  # A deferral the seats agreed on does not rest on the council: it is carried.
  next_head 'sixth head'
  set_review claude 'VERDICT: APPROVE @HEAD@'
  set_review agy 'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  findings_at_head || fail "tie-unset: findings failed at round 6"
  assert_match "^F1	deferred	" "$CASE/stdout" "tie-unset: a deferral by the seats was reopened ($(cat "$CASE/stdout"))"
  assert_equals 1 "$(wc -l < "$STUB/ak.calls" | tr -d ' ')" "tie-unset: the council was asked with no roster"
  pass "with the council roster removed, a stored council answer defers no tie, at its head or a later one"
}

test_a_carried_council_deferral_does_not_outlast_the_roster_and_a_seat() {
  local rc=0
  tie_rounds tie-seat-left
  split_reviews
  run_at_head || rc=$?
  expect_code 1 "$rc" "tie-seat-left: round 3"
  run_supervisor followup "$PR_URL" --head "$HEAD_SHA" --finding F1 --ref 'https://example.invalid/issues/9' \
    || fail "tie-seat-left: the follow-up was refused ($(cat "$CASE/stderr"))"

  # Round four: another seat reviews in place of one that ruled on the tie,
  # and that one stays declared as a spare. The head starts from the deferral.
  printf '%s\n' 'seat=anthropic:claude:claude-test-1' 'seat=xai:grok:grok-test' 'spare=google:agy:gemini-test-high' \
    "council-config=$CASE/roster.json" > "$HOME_DIR/config/merge-review"
  next_head 'fourth head'
  set_review claude 'VERDICT: APPROVE @HEAD@'
  set_review grok 'VERDICT: APPROVE @HEAD@'
  rc=0
  run_at_head || rc=$?
  expect_code 0 "$rc" "tie-seat-left: round 4 with the roster ($(cat "$CASE/stdout" "$CASE/stderr"))"
  assert_match "^F1 | deferred | " "$STUB/grok.prior" "tie-seat-left: round 4 did not start from the deferral"

  # The home removes that spare and the roster. The head before no longer
  # shows a deferral by its seats, so the carried one does not count.
  printf '%s\n' 'seat=anthropic:claude:claude-test-1' 'seat=xai:grok:grok-test' > "$HOME_DIR/config/merge-review"
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 1 "$rc" "tie-seat-left: check after the roster and the seat were removed ($(cat "$CASE/stdout"))"
  assert_grep " open=F1 " "$CASE/stdout" "tie-seat-left: a carried council deferral still counted ($(cat "$CASE/stdout"))"
  pass "with the council roster removed, a carried council deferral counts at no later head, whatever seats are declared"
}

test_the_council_answer_is_stored_from_a_relative_home() {
  local rc=0
  tie_rounds tie-relative
  split_reviews
  (
    cd "$CASE" && FM_HOME=home FM_ROOT_OVERRIDE="$ROOT" FM_TASK_ID=review-w1 \
      FM_TEST_REVIEW_STUB="$STUB" PATH="$FAKEBIN:$PATH" \
      "$MERGE_REVIEW" run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" > "$CASE/stdout" 2> "$CASE/stderr"
  ) || rc=$?
  expect_code 1 "$rc" "tie-relative: round 3 from a relative home ($(cat "$CASE/stderr"))"
  assert_equals 1 "$(council_calls)" "tie-relative: the council was not asked once"
  assert_grep " deferred=F1 " "$CASE/stdout" "tie-relative: the council's answer did not reach the head store ($(cat "$CASE/stdout"))"
  assert_present "$(store_dir)/tie.F1.1.record.json" "tie-relative: the council record is not in the head store"
  pass "a home named by a relative path still stores the council's answer"
}

ledger_file() {
  printf '%s/data/merge-review/github/github.com/example/repo/7/ledger.jsonl\n' "$HOME_DIR"
}

FINDING_P1='FINDING: P1 | correctness | introduced | feature.txt:1 | reader-breaks | feature.txt breaks the reader.'

test_converge_full_round_records_the_ledger_and_approves() {
  local rc=0 store
  converge_skip 'converge: full round' && return 0
  converge_case converge-full
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "converge full: run with two approving families ($(cat "$CASE/stderr"))"
  assert_grep "merge-review: approved head=$HEAD_SHA seats=" "$CASE/stdout" "converge full: run did not end approved"
  assert_grep ' round=1 action=none ' "$CASE/stdout" "converge full: the line did not name round 1 and no next action"
  assert_grep '"mode":"full"' "$(ledger_file)" "converge full: the ledger has no full round"
  store=$(store_dir)
  assert_grep 'scope=full' "$store/anthropic.claude.claude-test-1.receipt" "converge full: the receipt is not a full-scope review"
  assert_grep 'full round of a converging review' "$STUB/claude.prompt" "converge full: the prompt did not name the round"
  assert_grep 'FINDING: <P0|P1|P2|P3>' "$STUB/claude.prompt" "converge full: the prompt did not give the finding grammar"
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 0 "$rc" "converge full: a supervisor check"
  assert_equals 1 "$(wc -l < "$CASE/stdout" | tr -d ' ')" "converge full: check must print exactly one line"
  pass "a converging full round records the ledger and approves through ak review decide"
}

test_converge_a_near_miss_category_is_dropped_not_recorded() {
  local rc=0
  converge_skip 'converge: near-miss category' && return 0
  converge_case converge-near-miss
  {
    printf '%s\n' 'FINDING: P2 | correct | introduced | feature.txt:1 | near-correct | A prefix of a declared category.'
    printf '%s\n' 'FINDING: P2 | doc | introduced | feature.txt:2 | near-docs | A prefix of a declared category.'
    printf '%s\n' 'FINDING: P2 |  | introduced | feature.txt:3 | no-category | An empty category.'
  } > "$STUB/claude.extra"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "converge near-miss: run with malformed categories ($(cat "$CASE/stdout") $(cat "$CASE/stderr"))"
  assert_grep "merge-review: approved head=$HEAD_SHA seats=" "$CASE/stdout" "converge near-miss: the round was not recorded and approved"
  assert_no_grep 'near-correct' "$(ledger_file)" "converge near-miss: a category prefix reached the ledger"
  assert_no_grep 'near-docs' "$(ledger_file)" "converge near-miss: a category prefix reached the ledger"
  assert_no_grep 'no-category' "$(ledger_file)" "converge near-miss: an empty category reached the ledger"
  pass "a converging round drops a finding whose category only resembles a declared one"
}

test_converge_a_finding_in_a_path_with_a_space_blocks() {
  local rc=0
  converge_skip 'converge: path with a space' && return 0
  converge_case converge-space-path
  printf '%s\n' 'FINDING: P0 | correctness | introduced | docs/My Notes.md:12 | note-parser | The parser drops this file.' > "$STUB/claude.extra"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 1 "$rc" "converge space path: run with a P0 finding in a path with a space ($(cat "$CASE/stdout") $(cat "$CASE/stderr"))"
  assert_grep "merge-review: blocked head=$HEAD_SHA" "$CASE/stdout" "converge space path: the finding did not block ($(cat "$CASE/stdout"))"
  assert_grep 'docs/My Notes.md' "$(ledger_file)" "converge space path: the finding never reached the ledger"
  pass "a converging round records and blocks on a finding whose path contains a space"
}

test_converge_fix_only_round_closes_a_blocking_finding() {
  local rc=0 store
  converge_skip 'converge: fix-only round' && return 0
  converge_case converge-fix
  echo block > "$STUB/claude.mode"
  printf '%s\n' "$FINDING_P1" > "$STUB/claude.extra"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 1 "$rc" "converge fix: run with a blocking P1 finding ($(cat "$CASE/stderr"))"
  assert_grep "merge-review: blocked head=$HEAD_SHA" "$CASE/stdout" "converge fix: the P1 finding did not block ($(cat "$CASE/stdout"))"
  assert_grep ' blocks=F1 ' "$CASE/stdout" "converge fix: the line did not name the blocking row"
  rc=0
  run_review respond "$PR_URL" --finding F1 --response dispute || rc=$?
  expect_code 2 "$rc" "converge fix: a dispute without a claim"
  rc=0
  run_review respond "$PR_URL" --finding F1 --response fixed --claim unsupported || rc=$?
  expect_code 2 "$rc" "converge fix: a claim on a fixed response"
  rc=0
  run_review respond "$PR_URL" --finding F1 --response fixed || rc=$?
  expect_code 0 "$rc" "converge fix: the author's response ($(cat "$CASE/stderr"))"

  converge_next_head 'the fixed feature'
  rm -f "$STUB/claude.mode" "$STUB/claude.extra"
  echo addressed > "$STUB/claude.close"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "converge fix: the closure round ($(cat "$CASE/stdout") $(cat "$CASE/stderr"))"
  assert_grep ' round=2 action=none ' "$CASE/stdout" "converge fix: the closure round is not round 2 ($(cat "$CASE/stdout"))"
  store=$(store_dir)
  assert_grep 'scope=closure' "$store/google.agy.gemini-test-high.receipt" "converge fix: the receipt is not a closure-scope review"
  assert_grep 'delta=yes' "$STUB/claude.given" "converge fix: the reviewer had no delta.patch"
  assert_grep 'fix-only round of a converging review' "$STUB/claude.prompt" "converge fix: the prompt did not name the fix-only round"
  assert_grep 'F1 | P1 | correctness | feature.txt:1 | ' "$STUB/claude.prompt" "converge fix: the prompt did not list the open finding"
  pass "a fix-only round reviews the delta and closes the finding its seat raised"
}

test_converge_a_new_finding_without_a_repro_is_filed_not_blocking() {
  local rc=0
  converge_skip 'converge: unproven new finding' && return 0
  converge_case converge-followup
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "converge followup: round 1 ($(cat "$CASE/stderr"))"
  converge_next_head 'a second change'
  echo block > "$STUB/agy.mode"
  printf '%s\n' "$FINDING_P1" > "$STUB/agy.extra"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 1 "$rc" "converge followup: a closure round with a new unproven finding"
  assert_no_grep 'merge-review: blocked' "$CASE/stdout" "converge followup: one seat's unproven finding blocked the change"
  assert_grep ' action=file-follow-ups ' "$CASE/stdout" "converge followup: the line did not ask for the follow-up ($(cat "$CASE/stdout"))"
  rc=0
  run_review followup "$PR_URL" --finding F1 --ref https://github.com/example/repo/issues/9 || rc=$?
  expect_code 0 "$rc" "converge followup: recording the follow-up ($(cat "$CASE/stderr"))"
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 0 "$rc" "converge followup: check after the follow-up ($(cat "$CASE/stdout"))"
  pass "after round 1 a new finding without a reproduction is filed as a follow-up, and no single seat vetoes"
}

test_converge_a_reproduced_blocking_severity_new_finding_blocks() {
  local rc=0 store
  converge_skip 'converge: reproduced blocking-severity new finding' && return 0
  converge_case converge-repro
  printf 'repro=on\n' >> "$HOME_DIR/config/merge-review"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "converge repro: round 1 ($(cat "$CASE/stderr"))"
  converge_next_head 'a second change'
  echo block > "$STUB/agy.mode"
  printf '%s\n' "$FINDING_P1" 'REPRO-BEGIN' '[ ! -f feature.txt ]' 'REPRO-END' > "$STUB/agy.extra"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 1 "$rc" "converge repro: a closure round with a reproduced P1 finding"
  assert_grep "merge-review: blocked head=$HEAD_SHA" "$CASE/stdout" "converge repro: the reproduced P1 finding did not block ($(cat "$CASE/stdout") $(cat "$CASE/stderr"))"
  store=$(store_dir)
  assert_present "$(find "$store/evidence" -path "$store/evidence/F1.*/result" 2>/dev/null | head -n 1)" "converge repro: the reproduction evidence is missing"
  assert_grep 'comes with a reproduction that fails at the head and passes at the merge base' "$STUB/agy.prompt" "converge repro: the closure prompt did not offer a blocking reproduction"

  # Subject to ak's severity rule: a reproduced P2 finding stays a follow-up and does not block.
  converge_case converge-repro-p2
  printf 'repro=on\n' >> "$HOME_DIR/config/merge-review"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "converge repro P2: round 1 ($(cat "$CASE/stderr"))"
  converge_next_head 'a second change'
  echo block > "$STUB/agy.mode"
  printf '%s\n' \
    'FINDING: P2 | correctness | introduced | feature.txt:1 | reader-edge | feature.txt edge case.' \
    'REPRO-BEGIN' '[ ! -f feature.txt ]' 'REPRO-END' > "$STUB/agy.extra"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 1 "$rc" "converge repro P2: a closure round with a reproduced P2 finding ($(cat "$CASE/stdout") $(cat "$CASE/stderr"))"
  assert_no_grep 'merge-review: blocked' "$CASE/stdout" "converge repro P2: a P2 finding blocked despite ak's severity rule ($(cat "$CASE/stdout"))"
  assert_grep ' action=file-follow-ups ' "$CASE/stdout" "converge repro P2: the P2 finding was not filed as a follow-up ($(cat "$CASE/stdout"))"
  store=$(store_dir)
  assert_present "$(find "$store/evidence" -path "$store/evidence/F1.*/result" 2>/dev/null | head -n 1)" \
    "converge repro P2: the reproduction did not run or store evidence"
  assert_grep '"kind":"evidence"' "$(ledger_file)" "converge repro P2: reproduction evidence missing from ledger"
  assert_grep '"base_exit":0' "$(ledger_file)" "converge repro P2: ledger evidence did not record base_exit=0"
  pass "a new finding with an introduced reproduction blocks subject to ak's severity rule (P1 blocks, P2 is filed)"
}

test_converge_a_green_sibling_reproduction_keeps_the_introduced_one() {
  local rc=0
  converge_skip 'converge: introduced and green reproductions in one round' && return 0
  converge_case converge-repro-sibling
  printf 'repro=on\n' >> "$HOME_DIR/config/merge-review"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "converge sibling: round 1 ($(cat "$CASE/stderr"))"
  converge_next_head 'a second change'
  echo block > "$STUB/agy.mode"
  printf '%s\n' "$FINDING_P1" 'REPRO-BEGIN' '[ ! -f feature.txt ]' 'REPRO-END' > "$STUB/agy.extra"
  printf '%s\n' 'FINDING: P1 | correctness | introduced | feature.txt:2 | other-break | feature.txt breaks the writer.' \
    'REPRO-BEGIN' 'exit 0' 'REPRO-END' > "$STUB/claude.extra"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 1 "$rc" "converge sibling: a closure round with an introduced and a green reproduction"
  assert_grep "merge-review: blocked head=$HEAD_SHA" "$CASE/stdout" "converge sibling: the introduced reproduction did not block ($(cat "$CASE/stdout") $(cat "$CASE/stderr"))"
  assert_grep '"kind":"round-close"' <(tail -n 1 "$(ledger_file)") "converge sibling: the round was left open"
  pass "a green reproduction beside an introduced one in the same round never drops the introduced evidence"
}

test_converge_a_red_at_both_reproduction_does_not_block() {
  local rc=0
  converge_skip 'converge: red-at-both reproduction' && return 0
  converge_case converge-repro-both
  printf 'repro=on\n' >> "$HOME_DIR/config/merge-review"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "converge red-at-both: round 1 ($(cat "$CASE/stderr"))"
  converge_next_head 'a second change'
  echo block > "$STUB/agy.mode"
  printf '%s\n' "$FINDING_P1" 'REPRO-BEGIN' 'exit 1' 'REPRO-END' > "$STUB/agy.extra"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 1 "$rc" "converge red-at-both: a closure round with a reproduction red at both ($(cat "$CASE/stdout") $(cat "$CASE/stderr"))"
  assert_no_grep 'merge-review: blocked' "$CASE/stdout" "converge red-at-both: a reproduction red at both blocked ($(cat "$CASE/stdout") $(cat "$CASE/stderr"))"
  assert_grep ' action=file-follow-ups ' "$CASE/stdout" "converge red-at-both: the finding was not filed as a follow-up ($(cat "$CASE/stdout"))"
  assert_grep '"kind":"round-close"' <(tail -n 1 "$(ledger_file)") "converge red-at-both: the round was left open"
  pass "a correctness finding whose reproduction is red at the head and at the merge base does not block"
}

test_converge_a_red_at_both_security_reproduction_still_blocks() {
  local rc=0
  converge_skip 'converge: red-at-both security reproduction' && return 0
  converge_case converge-repro-both-security
  printf 'repro=on\n' >> "$HOME_DIR/config/merge-review"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "converge red-at-both security: round 1 ($(cat "$CASE/stderr"))"
  converge_next_head 'a second change'
  echo block > "$STUB/agy.mode"
  printf '%s\n' 'FINDING: P1 | security | introduced | feature.txt:1 | reader-leaks | feature.txt leaks a token.' \
    'RISK: the deploy token -> anyone who reads feature.txt can deploy' 'REPRO-BEGIN' 'exit 1' 'REPRO-END' > "$STUB/agy.extra"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 1 "$rc" "converge red-at-both security: a closure round with a security finding red at both"
  assert_grep "merge-review: blocked head=$HEAD_SHA" "$CASE/stdout" "converge red-at-both security: the security finding did not block ($(cat "$CASE/stdout") $(cat "$CASE/stderr"))"
  pass "a security finding whose reproduction is red at both still blocks"
}

test_converge_a_reproduction_runs_only_with_the_opt_in() {
  local rc=0 store
  converge_skip 'converge: reproduction without the opt-in' && return 0
  converge_case converge-repro-off
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "converge repro-off: round 1 ($(cat "$CASE/stderr"))"
  converge_next_head 'a second change'
  echo block > "$STUB/agy.mode"
  printf '%s\n' "$FINDING_P1" 'REPRO-BEGIN' "touch '$CASE/repro-ran'" 'exit 1' 'REPRO-END' > "$STUB/agy.extra"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 1 "$rc" "converge repro-off: a closure round with a reproduction and no opt-in"
  assert_absent "$CASE/repro-ran" "converge repro-off: the reviewer-written reproduction ran without repro=on"
  store=$(store_dir)
  assert_absent "$store/evidence" "converge repro-off: reproduction evidence was recorded without repro=on"
  assert_no_grep 'merge-review: blocked' "$CASE/stdout" "converge repro-off: an unrun reproduction blocked the change ($(cat "$CASE/stdout"))"
  assert_grep ' action=file-follow-ups ' "$CASE/stdout" "converge repro-off: the finding was not filed as a follow-up ($(cat "$CASE/stdout"))"
  assert_grep 'This round runs no reproduction' "$STUB/agy.prompt" "converge repro-off: the closure prompt did not say no reproduction runs"
  assert_no_grep 'comes with a reproduction' "$STUB/agy.prompt" "converge repro-off: the closure prompt promised a reproduction would block"
  pass "without repro=on a reviewer's reproduction never runs and its finding is filed, not blocking"
}

test_converge_a_moved_merge_base_never_approves_the_old_round() {
  local rc=0 base feature store
  converge_skip 'converge: moved merge base' && return 0
  converge_case converge-moved-base
  base=$(git -C "$REPO" rev-parse refs/remotes/origin/main)
  feature=$HEAD_SHA
  git -C "$REPO" reset -q --hard "$base"
  printf 'an upstream change\n' > "$REPO/upstream.txt"
  git -C "$REPO" add upstream.txt
  git -C "$REPO" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm upstream
  git -C "$REPO" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' cherry-pick "$feature" >/dev/null
  HEAD_SHA=$(git -C "$REPO" rev-parse HEAD)
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "converge moved-base: round 1 at the first merge base ($(cat "$CASE/stderr"))"
  git -C "$REPO" update-ref refs/remotes/origin/main "$(git -C "$REPO" rev-parse HEAD^)"
  echo block > "$STUB/agy.mode"
  printf '%s\n' "$FINDING_P1" > "$STUB/agy.extra"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  [ "$rc" -ne 0 ] || fail "converge moved-base: the rerun at a moved merge base approved ($(cat "$CASE/stdout"))"
  assert_no_grep 'merge-review: approved' "$CASE/stdout" "converge moved-base: the old round approved at the new merge base"
  assert_equals 1 "$(calls agy)" "converge moved-base: a seat was called for a head the ledger already holds"
  store=$(store_dir)
  assert_equals "$base" "$(sed -n 's/^base=//p' "$store/ledger.bind")" "converge moved-base: the ledger binding was moved to the new merge base"
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" --base "$(git -C "$REPO" rev-parse HEAD^)" || rc=$?
  expect_code 1 "$rc" "converge moved-base: a supervisor check at the new merge base"
  assert_grep 'merge-review: incomplete' "$CASE/stdout" "converge moved-base: the check is not incomplete ($(cat "$CASE/stdout"))"
  pass "a head whose merge base moved after its round calls no seat and stays incomplete, never approved"
}

test_converge_an_unchanged_delta_carries_without_seats() {
  local rc=0 before
  converge_skip 'converge: carry' && return 0
  converge_case converge-carry
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "converge carry: round 1 ($(cat "$CASE/stderr"))"
  before=$(( $(calls claude) + $(calls agy) ))
  git -C "$REPO" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -q --amend -m 'feature, reworded'
  HEAD_SHA=$(git -C "$REPO" rev-parse HEAD)
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "converge carry: a reworded head ($(cat "$CASE/stdout") $(cat "$CASE/stderr"))"
  assert_equals "$before" "$(( $(calls claude) + $(calls agy) ))" "converge carry: a seat was called for an unchanged delta"
  pass "a head with the same patch carries the earlier verdict and calls no seat"
}

test_converge_a_changed_ledger_never_approves() {
  local rc=0 ledger
  converge_skip 'converge: changed ledger' && return 0
  converge_case converge-tamper
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "converge tamper: round 1 ($(cat "$CASE/stderr"))"
  ledger=$(ledger_file)
  sed '$d' "$ledger" > "$ledger.new" && mv "$ledger.new" "$ledger"
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 1 "$rc" "converge tamper: check after a ledger line was removed"
  assert_no_grep 'merge-review: approved' "$CASE/stdout" "converge tamper: a changed ledger approved"
  assert_grep 'review ledger' "$CASE/stdout" "converge tamper: the line did not name the ledger problem ($(cat "$CASE/stdout"))"
  pass "a ledger changed after its round never approves"
}

test_converge_the_round_cap_parks_without_approving() {
  local rc=0 n
  converge_skip 'converge: round cap' && return 0
  converge_case converge-cap
  echo block > "$STUB/claude.mode"
  printf '%s\n' "$FINDING_P1" > "$STUB/claude.extra"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 1 "$rc" "converge cap: round 1"
  rm -f "$STUB/claude.extra"
  echo not-addressed > "$STUB/claude.close"
  for n in 2 3; do
    converge_next_head "attempt $n"
    rc=0
    run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
    expect_code 1 "$rc" "converge cap: round $n ($(cat "$CASE/stdout") $(cat "$CASE/stderr"))"
  done
  assert_grep ' round=3 ' "$CASE/stdout" "converge cap: the last line is not round 3"
  converge_next_head 'attempt 4'
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  [ "$rc" -ne 0 ] || fail "converge cap: a fourth round approved ($(cat "$CASE/stdout"))"
  assert_no_grep 'merge-review: approved' "$CASE/stdout" "converge cap: the change approved past the cap"
  pass "at the three-round cap the review parks and never approves"
}

test_converge_configuration_refuses_an_unsafe_ak() {
  local rc=0
  make_case converge-config "${TWO_SEATS[@]}" 'ak=bin/ak'
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 2 "$rc" "converge config: a relative ak path"
  assert_grep 'absolute path' "$CASE/stderr" "converge config: the refusal did not ask for an absolute path"
  printf '#!/bin/sh\nexit 0\n' > "$CASE/ak"
  chmod +x "$CASE/ak"
  printf '%s\n' 'seat=anthropic:claude:m.1' 'seat=anthropic:claude:m-1' 'seat=google:agy:gemini-test-high' "ak=$CASE/ak" \
    > "$HOME_DIR/config/merge-review"
  rc=0
  run_supervisor check "$PR_URL" --head "$HEAD_SHA" || rc=$?
  expect_code 2 "$rc" "converge config: two seats with one agent-kit seat id"
  assert_grep 'share the agent-kit seat id' "$CASE/stderr" "converge config: the refusal did not name the shared seat id"
  pass "an ak setting refuses a relative path and seats that share one agent-kit seat id"
}

test_converge_new_scope_records_and_approves() {
  local rc=0
  converge_skip 'converge: new-scope' && return 0
  converge_case converge-new-scope
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "converge new-scope: round 1 ($(cat "$CASE/stderr"))"
  # Grow the PR beyond ak's closure delta budget so ak review scope emits new-scope.
  seq 1 120 | sed 's/^/new file line /' > "$REPO/brand-new.txt"
  git -C "$REPO" add brand-new.txt
  git -C "$REPO" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm 'major new scope'
  HEAD_SHA=$(git -C "$REPO" rev-parse HEAD)
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "converge new-scope: round 2 ($(cat "$CASE/stdout") $(cat "$CASE/stderr"))"
  assert_grep '"kind":"scope-open"' "$(ledger_file)" "converge new-scope: ledger lacks scope-open line"
  assert_grep "merge-review: approved head=$HEAD_SHA " "$CASE/stdout" "converge new-scope: new scope did not approve"
  pass "new-scope records scope-open via ak review scope record and approves the fresh round"
}

test_converge_always_block_and_disputed_rows_accept_both_seats_closure() {
  local rc=0
  converge_skip 'converge: always-block and disputed closure' && return 0
  converge_case converge-always-block
  echo block > "$STUB/claude.mode"
  printf '%s\n%s\n' \
    'FINDING: P0 | security | introduced | feature.txt:1 | auth-bypass | feature.txt skips token check.' \
    'RISK: user session -> forged token bypasses check' > "$STUB/claude.extra"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 1 "$rc" "converge always-block: round 1"
  assert_grep ' blocks=F1 ' "$CASE/stdout" "converge always-block: F1 did not block"

  # On round 2, BOTH seats must be able to cast CLOSURE: F1 | addressed so ak closes always_block.
  converge_next_head 'fix auth bypass'
  rm -f "$STUB/claude.mode" "$STUB/claude.extra"
  echo addressed > "$STUB/claude.close"
  echo addressed > "$STUB/agy.close"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "converge always-block: round 2 closure ($(cat "$CASE/stdout") $(cat "$CASE/stderr"))"
  assert_grep "merge-review: approved head=$HEAD_SHA " "$CASE/stdout" "converge always-block: F1 did not close with both seats voting addressed"

  # Also verify a single-seat disputed finding accepts closure votes from both seats.
  converge_case converge-disputed
  echo block > "$STUB/claude.mode"
  printf '%s\n' "$FINDING_P1" > "$STUB/claude.extra"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 1 "$rc" "converge disputed: round 1"
  rc=0
  run_review respond "$PR_URL" --finding F1 --response dispute --claim unsupported --reason 'checked reader path' || rc=$?
  expect_code 0 "$rc" "converge disputed: respond ($(cat "$CASE/stderr"))"
  converge_next_head 'clarify reader'
  rm -f "$STUB/claude.mode" "$STUB/claude.extra"
  echo addressed > "$STUB/claude.close"
  echo addressed > "$STUB/agy.close"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "converge disputed: round 2 closure ($(cat "$CASE/stdout") $(cat "$CASE/stderr"))"
  assert_grep "merge-review: approved head=$HEAD_SHA " "$CASE/stdout" "converge disputed: disputed F1 did not resolve with both seats agreeing"
  pass "single-seat security always_block and disputed findings close when both seats vote addressed"
}

test_converge_relative_home_and_parser_hardening() {
  local rc=0
  converge_skip 'converge: relative home and parser hardening' && return 0
  converge_case converge-hardening
  # 1. Run with relative FM_HOME and verify REPRO-BEGIN is ignored when repro=off,
  #    and a finding with file=. does not abort the round batch.
  printf '%s\n' \
    'REPRO-BEGIN' \
    'FINDING: P1 | correctness | introduced | feature.txt:1 | after-repro-off | finding after REPRO-BEGIN with repro off.' \
    'FINDING: P1 | correctness | introduced | .:1 | dot-path | dot path must be ignored.' > "$STUB/claude.extra"
  (
    cd "$CASE" && FM_HOME=home FM_ROOT_OVERRIDE="$ROOT" FM_TASK_ID=review-w1 \
      FM_TEST_REVIEW_STUB="$STUB" PATH="$FAKEBIN:$PATH" \
      "$MERGE_REVIEW" run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" > "$CASE/stdout" 2> "$CASE/stderr"
  ) || rc=$?
  expect_code 1 "$rc" "converge hardening: relative home round 1 ($(cat "$CASE/stdout") $(cat "$CASE/stderr"))"
  assert_grep ' blocks=F1 ' "$CASE/stdout" "converge hardening: REPRO-BEGIN with repro=off swallowed real FINDING or dot-path aborted round ($(cat "$CASE/stdout"))"
  assert_no_grep '"cause_key":"dot-path"' "$(ledger_file)" "converge hardening: dot-path finding entered ledger"

  # 2. Fail-closed CLOSURE dedup: addressed followed by not-addressed keeps F1 open.
  converge_next_head 'partial fix'
  printf '%s\n%s\n' \
    'CLOSURE: F1 | addressed | feature.txt:1' \
    'CLOSURE: F1 | not-addressed | feature.txt:1' > "$STUB/claude.extra"
  rc=0
  (
    cd "$CASE" && FM_HOME=home FM_ROOT_OVERRIDE="$ROOT" FM_TASK_ID=review-w1 \
      FM_TEST_REVIEW_STUB="$STUB" PATH="$FAKEBIN:$PATH" \
      "$MERGE_REVIEW" run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" > "$CASE/stdout" 2> "$CASE/stderr"
  ) || rc=$?
  expect_code 1 "$rc" "converge hardening: conflicting closure votes must fail closed ($(cat "$CASE/stdout"))"
  assert_grep ' blocks=F1 ' "$CASE/stdout" "converge hardening: earlier addressed beat later not-addressed ($(cat "$CASE/stdout"))"

  # 3. Unterminated REPRO-BEGIN when repro=on must not execute the trailing review text.
  make_case converge-unterminated "${TWO_SEATS[@]}" "ak=$CONVERGE_AK" 'repro=on'
  seq 1 20 | sed 's/^/feature line /' > "$REPO/feature.txt"
  git -C "$REPO" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -q --amend -am feature
  HEAD_SHA=$(git -C "$REPO" rev-parse HEAD)
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "converge unterminated: round 1"
  converge_next_head 'second change'
  printf '%s\n%s\n%s\n' \
    "$FINDING_P1" \
    'REPRO-BEGIN' \
    "echo RAN > '$CASE/ran.marker'; exit 1" > "$STUB/agy.extra"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 1 "$rc" "converge unterminated: round 2"
  assert_absent "$CASE/ran.marker" "converge unterminated: unterminated REPRO-BEGIN executed"
  assert_grep ' action=file-follow-ups ' "$CASE/stdout" "converge unterminated: unterminated repro was treated as blocking ($(cat "$CASE/stdout"))"

  pass "converging review supports relative FM_HOME, ignores REPRO-BEGIN when off or unterminated, rejects dot paths, and fails closed on conflicting closure votes"
}

test_converge_require_ak_fails_closed_without_review_capable_ak() {
  local rc=0 dir ak_no_review ak_with_review detected
  dir="$TMP_ROOT/require-ak"
  mkdir -p "$dir"
  ak_no_review="$dir/ak-no-review"
  cat > "$ak_no_review" <<'SH'
#!/bin/sh
echo "Usage: ak doctor [--json]" >&2
exit 2
SH
  chmod +x "$ak_no_review"
  ak_with_review="$dir/ak-with-review"
  cat > "$ak_with_review" <<'SH'
#!/bin/sh
echo "usage: ak review ledger add --ledger <ledger.jsonl> --event <file|->" >&2
exit 2
SH
  chmod +x "$ak_with_review"

  rc=0
  detected=$(FM_TEST_AK="$ak_no_review" converge_ak) || rc=$?
  [ "$rc" -ne 0 ] || fail "require-ak: converge_ak accepted an ak without review ($detected)"

  rc=0
  ( CONVERGE_AK='' FM_TEST_REQUIRE_AK=1 converge_skip 'probe case' ) > "$dir/req.out" 2> "$dir/req.err" || rc=$?
  expect_code 1 "$rc" "require-ak: FM_TEST_REQUIRE_AK=1 must fail closed without review-capable ak"
  assert_no_grep 'SKIP:' "$dir/req.out" "require-ak: FM_TEST_REQUIRE_AK=1 emitted SKIP"
  assert_grep 'FM_TEST_REQUIRE_AK=1 requires a review-capable ak' "$dir/req.err" "require-ak: failure message did not name FM_TEST_REQUIRE_AK=1"

  rc=0
  ( CONVERGE_AK='' FM_TEST_REQUIRE_AK=yes converge_skip 'probe case' ) > "$dir/bad.out" 2> "$dir/bad.err" || rc=$?
  expect_code 1 "$rc" "require-ak: invalid FM_TEST_REQUIRE_AK value must fail closed"
  assert_no_grep 'SKIP:' "$dir/bad.out" "require-ak: invalid FM_TEST_REQUIRE_AK emitted SKIP"
  assert_grep 'invalid FM_TEST_REQUIRE_AK=yes' "$dir/bad.err" "require-ak: invalid value error mismatch"

  rc=0
  ( CONVERGE_AK='' FM_TEST_REQUIRE_AK=0 converge_skip 'probe case' ) > "$dir/skip.out" 2> "$dir/skip.err" || rc=$?
  expect_code 0 "$rc" "require-ak: default mode without FM_TEST_REQUIRE_AK=1 must skip"
  assert_grep 'ok - SKIP: probe case ' "$dir/skip.out" "require-ak: default skip output mismatch"

  rc=0
  detected=$(FM_TEST_AK="$ak_with_review" converge_ak) || rc=$?
  expect_code 0 "$rc" "require-ak: converge_ak rejected a review-capable ak"
  assert_equals "$ak_with_review" "$detected" "require-ak: converge_ak returned unexpected path"
  rc=0
  ( CONVERGE_AK="$ak_with_review" FM_TEST_REQUIRE_AK=1 converge_skip 'probe case' ) > "$dir/have.out" 2> "$dir/have.err" || rc=$?
  expect_code 1 "$rc" "require-ak: converge_skip must return 1 (do not skip) when review-capable ak is present"
  [ ! -s "$dir/have.out" ] && [ ! -s "$dir/have.err" ] \
    || fail "require-ak: converge_skip printed unexpected output when ak is present"
  pass "FM_TEST_REQUIRE_AK=1 turns a missing review-capable ak into a failure while preserving default skip"
}

test_converge_repro_releases_ledger_lock_and_rechecks_state() {
  local rc=0 bg_pid i store head1 head2 head3 store2
  converge_skip 'converge: reproduction releases ledger lock and rechecks state' && return 0

  # 1. Concurrent author respond and followup both succeed while verify-finding
  #    is still in flight, and the closure round records all events cleanly.
  converge_case converge-repro-concurrent-respond
  printf 'repro=on\n' >> "$HOME_DIR/config/merge-review"
  echo block > "$STUB/claude.mode"
  printf '%s\n%s\n' \
    "$FINDING_P1" \
    'FINDING: P2 | correctness | introduced | feature.txt:3 | minor-note | feature.txt minor note.' > "$STUB/claude.extra"
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 1 "$rc" "repro-lock respond: round 1 ($(cat "$CASE/stderr"))"

  converge_next_head 'fix attempt with new repro'
  rm -f "$STUB/claude.extra"
  echo not-addressed > "$STUB/claude.close"
  echo block > "$STUB/agy.mode"
  cat > "$STUB/agy.extra" <<EOF
FINDING: P1 | correctness | introduced | feature.txt:2 | new-repro-break | feature.txt breaks a second reader.
REPRO-BEGIN
if [ -f feature.txt ]; then
  : > "$CASE/repro.started"
  i=0
  while [ ! -f "$CASE/repro.gate" ] && [ "\$i" -lt 600 ]; do sleep 0.1; i=\$((i + 1)); done
  exit 1
fi
exit 0
REPRO-END
EOF

  (
    FM_HOME="$HOME_DIR" FM_ROOT_OVERRIDE="$ROOT" FM_TASK_ID=review-w1 \
      FM_TEST_REVIEW_STUB="$STUB" PATH="$FAKEBIN:$PATH" \
      "$MERGE_REVIEW" run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" \
      > "$CASE/bg.stdout" 2> "$CASE/bg.stderr"
  ) &
  bg_pid=$!

  i=0
  while [ ! -f "$CASE/repro.started" ] && [ "$i" -lt 600 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  if [ ! -f "$CASE/repro.started" ]; then
    : > "$CASE/repro.gate"
    wait "$bg_pid" 2>/dev/null || true
    fail "repro-lock respond: reproduction never started ($(cat "$CASE/bg.stderr"))"
  fi

  rc=0
  run_review respond "$PR_URL" --finding F1 --response dispute --claim unsupported --reason 'concurrent author response' || rc=$?
  if [ "$rc" -ne 0 ]; then
    : > "$CASE/repro.gate"
    wait "$bg_pid" 2>/dev/null || true
    fail "repro-lock respond: concurrent respond failed while reproduction ran (rc=$rc: $(cat "$CASE/stderr"))"
  fi
  rc=0
  run_review followup "$PR_URL" --finding F2 --ref https://github.com/example/repo/issues/42 || rc=$?
  if [ "$rc" -ne 0 ]; then
    : > "$CASE/repro.gate"
    wait "$bg_pid" 2>/dev/null || true
    fail "repro-lock respond: concurrent followup failed while reproduction ran (rc=$rc: $(cat "$CASE/stderr"))"
  fi
  if ! kill -0 "$bg_pid" 2>/dev/null; then
    : > "$CASE/repro.gate"
    wait "$bg_pid" 2>/dev/null || true
    fail "repro-lock respond: background run finished before repro.gate was released (respond/followup waited for timeout)"
  fi
  : > "$CASE/repro.gate"

  rc=0
  wait "$bg_pid" || rc=$?
  expect_code 1 "$rc" "repro-lock respond: background closure run exited unexpectedly ($(cat "$CASE/bg.stdout") $(cat "$CASE/bg.stderr"))"
  assert_grep "merge-review: blocked head=$HEAD_SHA" "$CASE/bg.stdout" "repro-lock respond: closure run did not finish blocked ($(cat "$CASE/bg.stdout"))"
  assert_grep '"kind":"response"' "$(ledger_file)" "repro-lock respond: concurrent response missing from ledger"
  assert_grep '"kind":"followup"' "$(ledger_file)" "repro-lock respond: concurrent followup missing from ledger"
  assert_grep '"kind":"evidence"' "$(ledger_file)" "repro-lock respond: reproduction evidence missing from ledger"
  assert_grep '"kind":"round-close"' <(tail -n 1 "$(ledger_file)") "repro-lock respond: closure round left open"
  store=$(store_dir)
  assert_present "$(find "$store/evidence" -path "$store/evidence/F3.*/result" 2>/dev/null | head -n 1)" \
    "repro-lock respond: stored evidence for F3 is missing"

  # 2. If another head records in the ledger while reproductions run, the stale
  #    run fails closed after re-acquiring the lock and cleans up uncommitted evidence.
  converge_case converge-repro-concurrent-head
  printf 'repro=on\n' >> "$HOME_DIR/config/merge-review"
  rc=0
  run_review run "$PR_URL" --head "$HEAD_SHA" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "repro-lock race: round 1 ($(cat "$CASE/stderr"))"

  converge_next_head 'head 2 under slow repro'
  head2=$HEAD_SHA
  converge_next_head 'head 3 races ahead'
  head3=$HEAD_SHA

  echo block > "$STUB/agy.mode"
  cat > "$STUB/agy.extra" <<EOF
$FINDING_P1
REPRO-BEGIN
if [ -f feature.txt ]; then
  : > "$CASE/race.started"
  i=0
  while [ ! -f "$CASE/race.gate" ] && [ "\$i" -lt 600 ]; do sleep 0.1; i=\$((i + 1)); done
  exit 1
fi
exit 0
REPRO-END
EOF

  (
    FM_HOME="$HOME_DIR" FM_ROOT_OVERRIDE="$ROOT" FM_TASK_ID=review-w2 \
      FM_TEST_REVIEW_STUB="$STUB" PATH="$FAKEBIN:$PATH" \
      "$MERGE_REVIEW" run "$PR_URL" --head "$head2" --repo "$REPO" \
      > "$CASE/bg2.stdout" 2> "$CASE/bg2.stderr"
  ) &
  bg_pid=$!

  i=0
  while [ ! -f "$CASE/race.started" ] && [ "$i" -lt 600 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  if [ ! -f "$CASE/race.started" ]; then
    : > "$CASE/race.gate"
    wait "$bg_pid" 2>/dev/null || true
    fail "repro-lock race: head2 reproduction never started ($(cat "$CASE/bg2.stderr"))"
  fi

  rm -f "$STUB/agy.mode" "$STUB/agy.extra"
  rc=0
  run_review run "$PR_URL" --head "$head3" --repo "$REPO" || rc=$?
  : > "$CASE/race.gate"
  expect_code 0 "$rc" "repro-lock race: concurrent head3 run failed while head2 reproduction ran ($(cat "$CASE/stdout") $(cat "$CASE/stderr"))"
  assert_grep "merge-review: approved head=$head3 " "$CASE/stdout" "repro-lock race: head3 did not approve ($(cat "$CASE/stdout"))"

  rc=0
  wait "$bg_pid" || rc=$?
  expect_code 2 "$rc" "repro-lock race: stale head2 must fail closed after head3 recorded ($(cat "$CASE/bg2.stdout") $(cat "$CASE/bg2.stderr"))"
  assert_grep 'another head was recorded in the review ledger while reproductions ran' "$CASE/bg2.stderr" \
    "repro-lock race: stale head2 did not explain the ledger race ($(cat "$CASE/bg2.stderr"))"
  store2="$HOME_DIR/data/merge-review/github/github.com/example/repo/7/$head2"
  assert_absent "$store2/ledger.bind" "repro-lock race: stale head2 wrote ledger.bind"
  assert_absent "$store2/evidence" "repro-lock race: stale head2 left orphaned evidence behind"
  rc=0
  run_supervisor check "$PR_URL" --head "$head3" || rc=$?
  expect_code 0 "$rc" "repro-lock race: head3 check broke after stale head2 exited ($(cat "$CASE/stdout"))"

  # 3. If the ledger advances its round/row count at the same covered_head while
  #    reproductions run, post_meta catches the mismatch and cleans up evidence.
  converge_case converge-repro-meta-change
  printf 'repro=on\n' >> "$HOME_DIR/config/merge-review"
  head1=$HEAD_SHA
  rc=0
  run_review run "$PR_URL" --head "$head1" --repo "$REPO" || rc=$?
  expect_code 0 "$rc" "repro-lock meta: round 1 ($(cat "$CASE/stderr"))"

  converge_next_head 'head 2 under meta race'
  head2=$HEAD_SHA
  echo block > "$STUB/agy.mode"
  cat > "$STUB/agy.extra" <<EOF
$FINDING_P1
REPRO-BEGIN
if [ -f feature.txt ]; then
  : > "$CASE/meta.started"
  i=0
  while [ ! -f "$CASE/meta.gate" ] && [ "\$i" -lt 600 ]; do sleep 0.1; i=\$((i + 1)); done
  exit 1
fi
exit 0
REPRO-END
EOF

  (
    FM_HOME="$HOME_DIR" FM_ROOT_OVERRIDE="$ROOT" FM_TASK_ID=review-w3 \
      FM_TEST_REVIEW_STUB="$STUB" PATH="$FAKEBIN:$PATH" \
      "$MERGE_REVIEW" run "$PR_URL" --head "$head2" --repo "$REPO" \
      > "$CASE/bg3.stdout" 2> "$CASE/bg3.stderr"
  ) &
  bg_pid=$!

  i=0
  while [ ! -f "$CASE/meta.started" ] && [ "$i" -lt 600 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  if [ ! -f "$CASE/meta.started" ]; then
    : > "$CASE/meta.gate"
    wait "$bg_pid" 2>/dev/null || true
    fail "repro-lock meta: head2 reproduction never started ($(cat "$CASE/bg3.stderr"))"
  fi

  # Append a same-head round directly to the ledger so covered_head stays head1
  # and open_head stays empty, while round and row count advance.
  jq -n --arg h "$head1" '[
    {kind: "round-open", head: $h},
    {kind: "verdict", seat: "anthropic-claude-claude-test-1", word: "approve"},
    {kind: "finding", seat: "anthropic-claude-claude-test-1", severity: "P2", category: "correctness", origin: "introduced", file: "feature.txt", line: 1, cause_key: "concurrent-row", text: "Row added while repro ran."},
    {kind: "round-close"}
  ]' > "$CASE/meta-add.json"
  rc=0
  ( cd / && "$CONVERGE_AK" review ledger add --ledger "$(ledger_file)" --event "$CASE/meta-add.json" >/dev/null 2>"$CASE/meta-add.err" ) || rc=$?
  : > "$CASE/meta.gate"
  expect_code 0 "$rc" "repro-lock meta: direct ledger add failed ($(cat "$CASE/meta-add.err"))"

  rc=0
  wait "$bg_pid" || rc=$?
  expect_code 2 "$rc" "repro-lock meta: stale head2 must fail closed when ledger counters change ($(cat "$CASE/bg3.stdout") $(cat "$CASE/bg3.stderr"))"
  assert_grep 'the review ledger changed while reproductions ran' "$CASE/bg3.stderr" \
    "repro-lock meta: stale head2 did not report the ledger counter change ($(cat "$CASE/bg3.stderr"))"
  store2="$HOME_DIR/data/merge-review/github/github.com/example/repo/7/$head2"
  assert_absent "$store2/ledger.bind" "repro-lock meta: stale head2 wrote ledger.bind"
  assert_absent "$store2/evidence" "repro-lock meta: stale head2 left orphaned evidence behind"
  pass "reproductions run outside the ledger lock so concurrent respond and followup succeed, while raced heads and counter changes fail closed and clean up uncommitted evidence"
}

fm_test_run \
  test_converge_full_round_records_the_ledger_and_approves \
  test_converge_a_near_miss_category_is_dropped_not_recorded \
  test_converge_a_finding_in_a_path_with_a_space_blocks \
  test_converge_fix_only_round_closes_a_blocking_finding \
  test_converge_a_new_finding_without_a_repro_is_filed_not_blocking \
  test_converge_a_reproduced_blocking_severity_new_finding_blocks \
  test_converge_a_green_sibling_reproduction_keeps_the_introduced_one \
  test_converge_a_red_at_both_reproduction_does_not_block \
  test_converge_a_red_at_both_security_reproduction_still_blocks \
  test_converge_a_reproduction_runs_only_with_the_opt_in \
  test_converge_a_moved_merge_base_never_approves_the_old_round \
  test_converge_an_unchanged_delta_carries_without_seats \
  test_converge_a_changed_ledger_never_approves \
  test_converge_the_round_cap_parks_without_approving \
  test_converge_configuration_refuses_an_unsafe_ak \
  test_converge_new_scope_records_and_approves \
  test_converge_always_block_and_disputed_rows_accept_both_seats_closure \
  test_converge_relative_home_and_parser_hardening \
  test_converge_require_ak_fails_closed_without_review_capable_ak \
  test_converge_repro_releases_ledger_lock_and_rechecks_state \
  test_verify_finding_red_at_head_and_green_at_base_is_introduced_evidence \
  test_verify_finding_red_at_both_is_classified_red_at_both \
  test_verify_finding_red_at_both_on_a_script_the_head_adds \
  test_verify_finding_red_at_both_on_a_function_the_head_adds_to_an_existing_file \
  test_verify_finding_a_wrong_helper_path_at_the_head_is_introduced \
  test_verify_finding_green_at_head_gives_no_evidence \
  test_verify_finding_timeout_and_outside_writes_give_no_evidence \
  test_verify_finding_reaps_background_children_before_returning \
  test_verify_finding_reaps_children_before_the_final_manifest \
  test_verify_finding_refuses_paths_outside_new_test_files_and_supervisors \
  test_receipts_record_round_scope_and_tokens \
  test_receipts_read_tokens_from_top_level_usage \
  test_metrics_count_rounds_calls_and_tokens_per_pull_request \
  test_metrics_hardening_and_edge_cases \
  test_verify_finding_waits_for_a_child_that_ignores_sigterm \
  test_verify_finding_runs_one_frozen_copy_on_both_sides \
  test_verify_finding_never_replaces_evidence_written_during_the_run \
  test_two_families_approve_and_a_supervisor_reads_one_line \
  test_run_refuses_in_a_supervisor_session \
  test_reviewers_work_read_only_outside_every_repository \
  test_one_block_blocks_and_a_rerun_keeps_it \
  test_a_changed_head_has_no_reviews \
  test_one_family_twice_counts_once \
  test_a_wrong_reported_model_leaves_no_receipt_and_the_spare_steps_in \
  test_placeholder_reviews_never_count \
  test_nonblocking_approval_counts_and_is_named \
  test_tampered_receipts_do_not_count \
  test_a_receipt_counts_only_while_its_seat_is_declared \
  test_posting_is_off_by_default_and_required_when_on \
  test_unposted_block_cannot_be_outvoted_or_replaced \
  test_damaged_dissent_never_approves_or_gets_replaced \
  test_check_waits_for_the_complete_review_batch \
  test_an_unfinished_batch_stays_incomplete_after_lock_cleanup \
  test_github_url_case_cannot_select_another_review \
  test_dangling_configuration_cannot_disable_the_gate \
  test_invalid_configuration_parent_cannot_disable_the_gate \
  test_searchable_configuration_parent_needs_no_directory_listing \
  test_interruption_stops_reviewers_before_unlocking \
  test_publication_cannot_replace_a_review_recorded_during_the_call \
  test_a_replaced_run_cannot_complete_or_unlock_its_successor \
  test_stale_reclamation_is_serialized \
  test_check_rejects_a_batch_changed_after_receipt_enumeration \
  test_fresh_acquisition_respects_the_reclamation_mutex \
  test_diff_includes_submodules_despite_git_configuration \
  test_diff_does_not_execute_external_or_text_conversion_tools \
  test_snapshot_preserves_committed_files_despite_archive_attributes \
  test_local_replacement_refs_cannot_substitute_the_named_commit \
  test_snapshot_supports_sha256_object_repositories \
  test_subdirectory_and_relative_config_cannot_omit_changes \
  test_review_still_accepts_bare_source_repositories \
  test_gitlab_url_case_cannot_select_another_review \
  test_forgejo_url_case_cannot_select_another_review \
  test_snapshot_refuses_paths_the_filesystem_cannot_distinguish \
  test_temp_directory_cannot_place_reviewers_inside_a_repository \
  test_inherited_git_location_does_not_enter_reviewer_context \
  test_snapshot_keeps_distinct_links_and_identical_regular_files \
  test_covers_follows_the_require_lines \
  test_run_refuses_what_it_cannot_review \
  test_stop_reviewers_skips_a_mismatched_recorded_identity \
  test_fast_exiting_seat_continues_the_batch \
  test_leading_zero_timeout_runs_every_seat \
  test_stale_receipt_base_refreshes_approvals \
  test_stale_spare_approval_is_dropped_before_the_run_starts \
  test_stale_block_at_another_base_is_not_replaced \
  test_intent_reaches_the_prompt_the_receipt_binds \
  test_prompt_requires_reporting_all_same_theme_instances_in_one_round \
  test_converge_prompts_require_reporting_all_same_theme_instances_in_one_round \
  test_verify_finding_refuses_a_tests_link_or_a_case_collision \
  test_verify_finding_permission_changes_outside_tests_are_outside_writes \
  test_verify_finding_removes_a_locked_fixture_directory \
  test_verify_finding_refuses_a_dangling_evidence_link \
  test_verify_finding_removes_its_scratch_on_a_signal \
  test_verify_finding_runs_the_reproduction_without_firstmate_home_or_task_scope \
  test_verify_finding_hardens_out_symlinks_result_forgery_grace_fork_and_timeout \
  test_verify_finding_stops_the_reproduction_on_a_process_group_signal \
  test_verify_finding_refuses_a_head_already_in_the_base \
  test_verify_finding_refuses_when_the_tree_manifest_cannot_read_permissions \
  test_the_round_counter_spans_heads \
  test_heads_reviewed_before_rounds_still_count_and_block \
  test_findings_keep_their_ids_and_reach_the_next_round_with_the_delta \
  test_a_dissent_is_kept_whatever_its_form \
  test_round_three_defers_an_edge_case_only_when_both_seats_agree \
  test_the_council_rules_on_a_new_edge_case_in_round_three \
  test_the_council_can_hold_a_new_edge_case_as_a_regression \
  test_unsupported_findings_are_dropped_with_evidence \
  test_security_destructive_and_data_loss_findings_always_block \
  test_one_seat_alone_never_settles_a_finding \
  test_a_moved_merge_base_never_replaces_a_review_that_holds_a_finding \
  test_an_edge_case_is_deferred_only_when_every_seat_calls_it_one \
  test_a_follow_up_must_name_where_it_was_filed \
  test_a_model_name_cannot_take_the_council_file_names \
  test_a_finding_of_a_seat_that_left_the_config_reaches_the_next_round \
  test_a_run_stopped_between_its_round_records_can_run_again \
  test_a_round_waits_for_a_running_head_that_has_no_receipt_yet \
  test_seats_at_different_merge_bases_settle_no_finding \
  test_two_status_lines_keep_the_one_that_holds_the_finding \
  test_a_round_waits_for_a_running_head_that_is_not_in_the_ledger_yet \
  test_a_rerun_never_writes_the_stored_delta_in_place \
  test_a_tie_goes_to_the_agentkit_council_and_its_edge_case_ruling_defers \
  test_a_stored_council_approval_requires_all_three_seat_votes \
  test_a_council_that_does_not_defer_a_tie_leaves_it_open_and_is_not_asked_again \
  test_a_council_call_with_no_answer_leaves_the_tie_waiting_and_a_rerun_asks_again \
  test_the_council_is_not_asked_past_a_class_a_block_verdict_or_a_single_ruling \
  test_a_new_edge_case_the_other_seat_rejects_goes_to_the_agentkit_council \
  test_quota_gate_refuses_only_the_seat_proven_exhausted_or_absent \
  test_quota_gate_reads_only_the_all_models_and_seat_model_scopes \
  test_quota_gate_binds_each_seat_through_the_shared_quota_join \
  test_quota_gate_discloses_a_failed_or_hung_read_and_proceeds \
  test_the_tie_break_council_is_gated_on_the_roster_seats_it_dispatches \
  test_pr489_fix_opencode_and_ledger_without_config \
  test_the_seat_council_call_is_gated_on_quota \
  test_without_a_review_capable_ak_the_legacy_rounds_say_the_decision_is_unavailable \
  test_an_ak_on_path_makes_the_review_converge_without_the_key \
  test_a_legacy_reviewed_pull_request_keeps_the_legacy_rounds_when_an_ak_appears \
  test_a_council_roster_must_be_an_absolute_path \
  test_a_classed_note_on_an_open_finding_is_a_dissent_that_leaves_a_receipt \
  test_a_review_with_a_form_defect_settles_no_earlier_finding \
  test_a_review_with_a_form_defect_defers_no_earlier_finding \
  test_an_edge_case_line_keeps_a_review_with_a_form_defect \
  test_a_review_with_a_form_defect_puts_no_new_finding_to_a_vote \
  test_a_review_a_stopped_run_left_with_no_receipt_reaches_the_next_round \
  test_a_rerun_with_an_unbound_review_keeps_its_round_and_prior_findings \
  test_a_previous_head_with_an_unbound_review_and_no_round_fails_closed \
  test_unbound_review_with_missing_round_refuses_rerun_and_clean_head_still_updates \
  test_a_run_lock_with_no_owner_yet_is_read_as_held \
  test_a_finding_a_stopped_run_left_without_an_id_reaches_the_next_round \
  test_a_council_answer_counts_only_while_the_roster_is_configured \
  test_a_carried_council_deferral_does_not_outlast_the_roster_and_a_seat \
  test_the_council_answer_is_stored_from_a_relative_home
