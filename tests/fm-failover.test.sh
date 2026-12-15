#!/usr/bin/env bash
# tests/fm-failover.test.sh - provider failover (bin/fm-failover.sh): the
# order file, the refusal detector, the Claude StopFailure record, a worker
# and a captain moved off a 429 or billing refusal with no lost work, the
# bounds and skips, the preflight night plan, and the watcher moving an idle
# ship within one poll. The runtimes, quota-axi, fm-control, the handoff
# launcher, and the ledger are stand-ins; every decision and record is the
# real script's.
set -u
# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"
TMP_ROOT=$(fm_test_tmproot fm-failover)
FAKE_OWNER=''
trap '[ -z "$FAKE_OWNER" ] || { kill "$FAKE_OWNER" 2>/dev/null || true; wait "$FAKE_OWNER" 2>/dev/null || true; }; fm_test_cleanup' EXIT
FO="$ROOT/bin/fm-failover.sh"
LAB="$TMP_ROOT/home"
FAKEBIN="$TMP_ROOT/fakebin"
DELEGATES="$TMP_ROOT/delegates"
QUOTA="$TMP_ROOT/quota"
ACCTS="$TMP_ROOT/accounts"
mkdir -p "$FAKEBIN" "$DELEGATES" "$QUOTA" "$TMP_ROOT/user" "$ACCTS"

# A runtime stand-in answers a one-line call with OK, or with the refusal
# row its probe-reply file holds. `claude auth status` passes when the
# account root holds a signed-in marker.
for h in codex droid claude; do
  cat > "$FAKEBIN/$h" <<'SH'
#!/usr/bin/env bash
name=$(basename "$0")
if [ "$name" = claude ] && [ "${1:-}" = auth ]; then
  [ -n "${CLAUDE_CONFIG_DIR:-}" ] && [ -e "$CLAUDE_CONFIG_DIR/signed-in" ]
  exit
fi
reply="$FM_TEST_QUOTA/$name.probe"
[ "$name" != claude ] || reply="${CLAUDE_CONFIG_DIR:-/nonexistent}/probe"
if [ -f "$reply" ]; then cat "$reply"; exit 1; fi
echo OK
SH
done
cat > "$FAKEBIN/quota-axi" <<'SH'
#!/usr/bin/env bash
provider='' profile=0
while [ $# -gt 0 ]; do
  case "$1" in --provider) provider=$2; shift 2 ;; --profile-only) profile=1; shift ;; *) shift ;; esac
done
[ -z "${FM_TEST_QUOTA_CALL_LOG:-}" ] || printf '%s\n' "$provider" >> "$FM_TEST_QUOTA_CALL_LOG"
if [ "$profile" = 1 ]; then cat "$CLAUDE_CONFIG_DIR/quota.json" 2>/dev/null || exit 1; exit 0; fi
cat "$FM_TEST_QUOTA/$provider.json" 2>/dev/null || exit 1
SH
cat > "$DELEGATES/fm-control.sh" <<'SH'
#!/usr/bin/env bash
n=$(( $(cat "$FM_HOME/control.n" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$FM_HOME/control.n"
if [ -n "${FM_TEST_REPLACEMENT_REFUSAL:-}" ]; then
  [ ! -e "$FM_HOME/state/$1.provider-error" ] || exit 91
  gen=$(bash "$FM_TEST_SCRIPT_ROOT/bin/fm-busy-event.sh" arm "$FM_HOME/state" "$1") || exit 92
  bash "$FM_TEST_SCRIPT_ROOT/bin/fm-busy-event.sh" apply "$FM_HOME/state" "$1" idle --gen "$gen" --source claude-hook --event stop-failure >/dev/null || exit 93
  printf '{"error":"billing_error"}' | bash "$FM_TEST_SCRIPT_ROOT/bin/fm-failover.sh" hook "$1" --gen "$gen" --state "$FM_HOME/state" || exit 94
fi
printf '%s\n' "$@" > "$FM_HOME/control.argv.$n"
printf '%s\n' "${FM_CONTROL_EXPECTED_SPAWN_GEN-unset}" > "$FM_HOME/control.gen.$n"
if [ -n "${FM_TEST_CONTROL_PUBLISH_GEN:-}" ]; then
  sed -e "s/^spawn_gen=.*/spawn_gen=$FM_TEST_CONTROL_PUBLISH_GEN/" \
    -e "s/^harness=.*/harness=${FM_TEST_CONTROL_PUBLISH_HARNESS:-codex}/" \
    "$FM_HOME/state/$1.meta" > "$FM_HOME/state/$1.meta.next"
  mv "$FM_HOME/state/$1.meta.next" "$FM_HOME/state/$1.meta"
fi
rc=$(printf '%s' "${FM_TEST_CONTROL_RCS:-0}" | cut -d, -f"$n")
[ "${rc:-0}" = 0 ] || { echo "error: ${FM_TEST_CONTROL_MSG:-relaunch refused for the test}" >&2; exit "$rc"; }
[ -z "${FM_TEST_CONTROL_DELAY:-}" ] || sleep "$FM_TEST_CONTROL_DELAY"
echo "relaunched $1"
SH
cat > "$DELEGATES/fm-handoff-launch.sh" <<'SH'
#!/usr/bin/env bash
if [ "${FM_TEST_HANDOFF_VERIFY_ACTOR:-}" = 1 ]; then
  . "$FM_TEST_SCRIPT_ROOT/bin/fm-wake-lib.sh"
  . "$FM_TEST_SCRIPT_ROOT/bin/fm-session-lock-lib.sh"
  fm_session_lock_handoff_actor_authorized "$FM_STATE_OVERRIDE" "$FM_HOME" "$FM_TEST_SCRIPT_ROOT/bin/fm-watch.sh" || exit 6
fi
n=$(( $(cat "$FM_HOME/handoff.n" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$FM_HOME/handoff.n"
printf '%s\n' "$@" > "$FM_HOME/handoff.argv.$n"
if [ -n "${FM_TEST_REPLACEMENT_REFUSAL:-}" ]; then
  [ ! -e "$FM_HOME/state/captain.provider-error" ] || exit 91
  . "$FM_TEST_SCRIPT_ROOT/bin/fm-failover-lib.sh"
  fm_failover_record_write "$FM_HOME/state" captain billing claude-hook - billing_error || exit 94
fi
exit "${FM_TEST_HANDOFF_RC:-0}"
SH
cat > "$DELEGATES/fm-ledger.sh" <<'SH'
#!/usr/bin/env bash
doc='' note=''
while [ $# -gt 0 ]; do
  case "$1" in --doc) doc=$2; shift 2 ;; --note) note=$2; shift 2 ;; *) shift ;; esac
done
mkdir -p "$(dirname "$doc")"
printf '# handoff\n%s\n' "$note" > "$doc"
SH
# The claude-tooling check fm-control.sh runs before moving a task off Claude:
# exit 1 (nothing blocks the move) unless a test writes another code.
cat > "$DELEGATES/quota-reroute.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_TOOLING_LOG"
exit "$(cat "$FM_TEST_TOOLING_RC_FILE" 2>/dev/null || echo 1)"
SH
chmod +x "$FAKEBIN"/* "$DELEGATES"/*

export FM_HOME="$LAB" FM_STATE_OVERRIDE="$LAB/state" FM_CONFIG_OVERRIDE="$LAB/config" FM_DATA_OVERRIDE="$LAB/data"
export FM_FAILOVER_TEST_BIN="$DELEGATES" FM_TEST_QUOTA="$QUOTA" FM_TEST_SCRIPT_ROOT="$ROOT" HOME="$TMP_ROOT/user"
export FM_TEST_QUOTA_REROUTE="$DELEGATES/quota-reroute.sh" FM_TEST_TOOLING_RC_FILE="$TMP_ROOT/tooling.rc" FM_TEST_TOOLING_LOG="$TMP_ROOT/tooling.log"
export PATH="$FAKEBIN:$PATH"
unset FM_BACKEND QUOTA_AXI_SNAPSHOT CLAUDE_CONFIG_DIR FM_CONTROL_BIN FM_TEST_CONTROL_RCS FM_TEST_CONTROL_MSG
unset FM_TEST_HANDOFF_RC FM_FAILOVER_TEST_HARNESS FM_FAILOVER_TEST_LOCK_OWNER
# The new session's screen comes from this directory; the launch check is off
# unless a test turns it on.
SCREENS="$TMP_ROOT/screens"
mkdir -p "$SCREENS"
export FM_FAILOVER_TEST_SCREENS="$SCREENS" FM_FAILOVER_SETTLE_SECS=0 FM_FAILOVER_SETTLE_POLL=1

# quota_fixture <provider> <five-hour-left> <weekly-left> [runway]: one
# snapshot both readers accept, the verdict reader and the preflight's
# five-hour and weekly window reader.
quota_fixture() {
  jq -n --arg p "$1" --argjson fh "$2" --argjson wk "$3" --arg r "${4:-through_reset}" '
    {schemaVersion: 5, providers: [{provider: $p,
      windows: [{id: "five_hour", kind: "session", percentRemaining: $fh},
                {id: "seven_day", kind: "weekly", percentRemaining: $wk}],
      quotaSemantics: {status: "known", effectiveAvailability: [{scope: "all_models", status: "known",
        effectivePercentRemaining: ([$fh, $wk] | min), runway: {status: $r}}]}}]}'
}

reset_lab() {
  rm -rf "$LAB"
  mkdir -p "$LAB/state" "$LAB/config" "$LAB/data"
  printf 'tmux\n' > "$LAB/config/backend"
  # The evaluation tests below run against this explicit order; the shipped
  # default is tested on its own (test_default_order_prefers_another_claude_account).
  printf 'codex host=hetzner\ncodex\ndroid\nclaude@next\n' > "$LAB/config/failover-order"
  rm -f "$QUOTA"/* "$TMP_ROOT/tooling.rc"
  quota_fixture codex 80 60 > "$QUOTA/codex.json"
}

OUT='' RC=0
fo() {  # <args...>: run the entry point, keeping its output and exit code
  RC=0
  OUT=$(bash "$FO" "$@" 2>&1) || RC=$?
}

record_class() {
  RC=0
  OUT=$(bash -c '. "$1/bin/fm-busy-lib.sh"; . "$1/bin/fm-failover-lib.sh"; fm_failover_record_class "$2" "$3"' _ "$ROOT" "$LAB/state" "$1") || RC=$?
}

pane_class() {
  RC=0
  OUT=$(bash -c '. "$1/bin/fm-watchdog-lib.sh"; fm_wd_provider_error_screen "$(cat "$2")"' _ "$ROOT" "$1") || RC=$?
}

control_calls() { cat "$LAB/control.n" 2>/dev/null || echo 0; }
control_arg() {  # <call> <index from 0>
  awk -v i="$2" 'NR == i + 1' "$LAB/control.argv.$1"
}

# make_worker <id> <harness> [account]: a ship with a real branch, a commit,
# and uncommitted work in its local copy.
make_worker() {
  local id=$1 wt="$TMP_ROOT/wt-$1"
  rm -rf "$wt" "$wt.repo" "$wt.repo.origin.git"
  fm_git_worktree "$wt.repo" "$wt" "fm/$id" >/dev/null 2>&1 || fail "fixture: no worktree for $id"
  printf 'half-done edit\n' > "$wt/work-in-progress.txt"
  fm_write_meta "$LAB/state/$id.meta" "window=fm:fm-$id" kind=ship "harness=$2" "worktree=$wt" \
    backend=tmux "spawn_gen=s1.$id" "branch=fm/$id" ${3:+"account=$3"}
  printf 'working: wiring the parser [at=1]\n' > "$LAB/state/$id.status"
}

payload() {  # <error> [last-assistant-message] [extra-json]
  local extra='{}'
  [ -z "${3:-}" ] || extra=$3
  jq -cn --arg e "$1" --arg m "${2:-}" --argjson x "$extra" \
    '{session_id: "s", transcript_path: "/tmp/s.jsonl", cwd: "/tmp", hook_event_name: "StopFailure", error: $e, last_assistant_message: $m} + $x'
}

GEN=''
# stop_failure_turn <id> <payload>: one busy turn ending on StopFailure, with
# both Claude hooks fm-spawn installs: the busy writer and the failover record.
stop_failure_turn() {
  GEN=$(bash "$ROOT/bin/fm-busy-event.sh" arm "$LAB/state" "$1") || fail "fixture: arm failed"
  bash "$ROOT/bin/fm-busy-event.sh" apply "$LAB/state" "$1" busy --gen "$GEN" --source claude-hook --event user-prompt-submit >/dev/null
  bash "$ROOT/bin/fm-busy-event.sh" apply "$LAB/state" "$1" idle --gen "$GEN" --source claude-hook --event stop-failure >/dev/null
  printf '%s' "$2" | bash "$FO" hook "$1" --gen "$GEN" --state "$LAB/state" || fail "the hook must always exit 0"
}

lab_dispatch() {  # <goal> <task>: the goal that dispatched <task>
  bash "$ROOT/bin/fm-dispatch-log.sh" received "$1" --summary 'parser work' >/dev/null
  bash "$ROOT/bin/fm-dispatch-log.sh" dispatched "$1" --task "$2" >/dev/null
}

no_lost_work() {  # <id> <label>
  local wt="$TMP_ROOT/wt-$1"
  [ "$(cat "$wt/work-in-progress.txt" 2>/dev/null)" = 'half-done edit' ] || fail "$2: the uncommitted work changed"
  [ "$(git -C "$wt" rev-parse --abbrev-ref HEAD)" = "fm/$1" ] || fail "$2: the branch changed"
  [ "$(git -C "$wt" log --oneline | wc -l | tr -d ' ')" = 1 ] || fail "$2: the commits changed"
}

test_refusal_detector() {
  local row want got
  # shellcheck source=bin/fm-watchdog-lib.sh
  . "$ROOT/bin/fm-watchdog-lib.sh"
  while IFS='|' read -r want row; do
    got=$(fm_wd_provider_error_class "$row") || got=none
    [ "$got" = "$want" ] || fail "row '$row' classed $got, expected $want"
  done <<'ROWS'
rate_limit|⏺ API Error: Request rejected (429) · This request would exceed your account's rate limit.
rate_limit|■ stream error: unexpected status 429 Too Many Requests: rate_limit_exceeded
rate_limit|API Error: 429 {"type":"error","error":{"type":"rate_limit_error"}}
rate_limit|API Error: Rate limit reached for requests
rate_limit|API Error: status=429
rate_limit|⏺ API Error: code=429 Too Many Requests
rate_limit|API Error: HTTP_STATUS_429
rate_limit|■ stream error: unexpected status:429
rate_limit|Error: rate limit exceeded, retry later
rate_limit|  ⎿  Error: rate_limit_exceeded
billing|⏺ Credit balance is too low
billing|  ⎿  Credit balance too low · Add funds: https://platform.claude.com/settings/billing
billing|API Error: 402 {"error":{"message":"Your payment is past due"}}
billing|Claude Code can't use your Claude subscription right now
billing|Claude Code can't use your Claude subscription, usually because a payment is past due · Pay or renew at https://claude.ai/settings/billing
billing|You're out of extra usage · resets 5pm
billing|■ error: insufficient_quota - You exceeded your current quota
usage_limit|You've hit your limit · resets 3pm (Europe/Madrid)
usage_limit|⎿ Usage limit reached ∙ resets 9pm
usage_limit|Claude usage limit reached. Your limit will reset at 5pm
usage_limit|■ You've hit your usage limit. Upgrade to Pro or try again in 2 hours.
usage_limit|You've reached your 5-hour Droid Core usage limit (resets in 1h 9min).
none|API Error: 529 overloaded
none|I fixed the rate limit handling and the 429 path in the API error code
none|12 + API Error: Request rejected (429)
none|- Credit balance is too low
none|The credit balance too low path now returns 402
none|+ API Error: Request rejected (429)
none|  ⎿  Error: File content (34291 tokens) exceeds maximum allowed tokens (25000)
none|Error: build failed after 14290ms
none|    error: unexpected status 4290 from mock
none|• API Error: 500 {"type":"error"} at line 429
none|     Error: Request failed with status code 429
none|⏺ Error: rate limit test fixture now returns 429 as expected
none|Error: too many requests to npm registry
none|API Error: HTTP_STATUS_4290
none|API Error: code=14290
none|Error: request failed, status=429 from the mock server
none|Error: rate limit fixture exceeded its budget
none|Error: billing tests failed after the past due fixture changed
none|Usage limit reached for the GitHub API in my test, retrying later
none|You have hit your limit on PRs today, so I stopped
none|Credit balance too low responses now map to billing
none|  ⎿  API Error (429 {"type":"error"}) · Retrying in 5 seconds… (attempt 2/10)
none|API Error: Request rejected (14290)
ROWS
  got=$(fm_wd_provider_error_screen $'You\047ve hit your usage limit.\nResets at 3pm\n\n❯ ') || got=none
  [ "$got" = usage_limit ] || fail "adjacent limit and reset lines classed $got, expected usage_limit"
  got=$(fm_wd_provider_error_screen $'API Error: Request rejected (429)\nRetrying in 1 second...\nRequest succeeded\n\n❯ ') || got=none
  [ "$got" = none ] || fail "a successful retry retained an old refusal: $got"
  got=$(fm_wd_provider_error_screen $'API Error: Request rejected (429)\nRetrying in 1 second...\nAPI Error: Request rejected (429)\n\n❯ ') || got=none
  [ "$got" = rate_limit ] || fail "a new refusal after a retry was lost: $got"
  got=$(fm_wd_provider_error_screen "$(printf 'API Error: Request rejected (429)\n'; for row in 1 2 3 4 5 6 7 8 9 10 11 12; do printf 'later output %s\n' "$row"; done)") || got=none
  [ "$got" = none ] || fail "a refusal above the last 12 rows must not count, got $got"
  got=$(fm_wd_provider_error_screen "$(printf 'older\n\n⏺ Credit balance is too low\n\n❯ \n')") || got=none
  [ "$got" = billing ] || fail "an idle screen ending on a billing refusal must class billing, got $got"
  pass 'detector: 429, rate-limit, usage-limit, billing, past-due, subscription, and quota rows class; prose, tool errors, digit substrings, retry rows, diff rows, and old rows do not'
}

test_stop_failure_record() {
  reset_lab
  make_worker w1 claude
  stop_failure_turn w1 "$(payload rate_limit 'API Error: Request rejected (429)')"
  record_class w1
  expect_code 0 "$RC" "a recorded 429"
  assert_equals rate_limit "$OUT" 'the StopFailure 429 is recorded for this turn end'
  stop_failure_turn w1 "$(payload rate_limit "You've hit your limit · resets 3pm")"
  record_class w1
  assert_equals usage_limit "$OUT" 'a rate_limit payload stating a usage limit records usage_limit'
  stop_failure_turn w1 "$(payload billing_error 'Credit balance is too low')"
  record_class w1
  assert_equals billing "$OUT" 'a billing_error payload records billing'
  bash "$ROOT/bin/fm-busy-event.sh" apply "$LAB/state" w1 busy --gen "$GEN" --source claude-hook --event user-prompt-submit >/dev/null
  record_class w1
  expect_code 1 "$RC" "a record after the worker started a new turn"
  bash "$ROOT/bin/fm-busy-event.sh" apply "$LAB/state" w1 idle --gen "$GEN" --source claude-hook --event stop-failure >/dev/null
  bash "$ROOT/bin/fm-busy-event.sh" arm "$LAB/state" w1 >/dev/null
  record_class w1
  expect_code 1 "$RC" "a record from a replaced incarnation"
  rm -f "$LAB/state/w1.provider-error"
  local p
  for p in "$(payload server_error 'API Error: 500')" "$(payload authentication_failed)" \
    "$(payload rate_limit '' '{"cursor_version":"1.0"}')" "$(payload rate_limit '' '{"transcript_path":"/h/.pi/x.jsonl"}')" 'not json'; do
    stop_failure_turn w1 "$p"
    [ ! -e "$LAB/state/w1.provider-error" ] || fail "payload '$p' must record nothing"
  done
  printf 'API Error: Request rejected (429)\n❯ \n' > "$TMP_ROOT/screen.txt"
  pane_class "$TMP_ROOT/screen.txt"
  assert_equals rate_limit "$OUT" 'with no record the idle screen still classes the refusal'
  printf '%s' "$(payload rate_limit)" | bash "$FO" hook captain
  [ ! -e "$LAB/state/captain.provider-error" ] || fail 'the captain hook outside a primary checkout must record nothing'
  pass 'record: the StopFailure hook records 429, usage-limit, and billing for the current turn end only, and nothing else'
}

test_worker_429_moves_to_the_next_runtime() {
  reset_lab
  make_worker w1 claude
  mkdir -p "$ACCTS/later"
  touch "$ACCTS/later/signed-in"
  quota_fixture claude 70 70 > "$ACCTS/later/quota.json"
  printf '%s\n' "$ACCTS/later" > "$LAB/config/claude-accounts"
  lab_dispatch g-parser w1
  stop_failure_turn w1 "$(payload rate_limit 'API Error: Request rejected (429)')"
  FM_TEST_QUOTA_CALL_LOG="$LAB/quota.calls" fo worker w1
  expect_code 0 "$RC" "worker failover after a 429: $OUT"
  assert_not_contains "$(cat "$LAB/quota.calls")" 'claude' 'later accounts are not measured before the first replacement starts'
  assert_contains "$OUT" 'candidate runtime=codex eligible verdict=ok' 'codex is measured and eligible'
  assert_contains "$(cat "$LAB/state/dispatch-log.tsv")" 'reason=host worktree handoff not implemented' 'the host handoff limit is recorded before local failover'
  assert_contains "$OUT" 'switched task=w1 from=claude to=codex reason=rate_limit' 'the switch names both runtimes and the reason'
  expect_code 1 "$(control_calls)" "one relaunch"
  assert_equals "w1 relaunch --harness codex --provider-failover --note" "$(control_arg 1 0) $(control_arg 1 1) $(control_arg 1 2) $(control_arg 1 3) $(control_arg 1 4) $(control_arg 1 5)" 'the relaunch goes through fm-control in place'
  assert_equals s1.w1 "$(cat "$LAB/control.gen.1")" 'the relaunch is bound to the refused incarnation'
  local note
  note=$(sed -n '6,$p' "$LAB/control.argv.1")
  assert_contains "$note" 'rate_limit refusal' 'the note names the refusal'
  assert_contains "$note" 'its branch fm/w1' 'the note carries the branch'
  assert_contains "$note" 'working: wiring the parser' 'the note carries the task status'
  assert_contains "$note" 'no-mistakes axi status' 'the note carries the gates'
  assert_contains "$(cat "$LAB/state/dispatch-log.tsv")" $'\tfailover\tg-parser\ttask=w1 from=claude to=codex reason=rate_limit' \
    'the dispatch log records the switch under the goal that dispatched the task'
  assert_contains "$(bash "$ROOT/bin/fm-dispatch-log.sh" show g-parser)" 'STATE g-parser event=dispatched' 'the switch does not change the goal state'
  [ ! -e "$LAB/state/w1.provider-error" ] || fail 'the record must be cleared after the switch'
  assert_contains "$(cat "$LAB/state/.failover-w1")" $'attempt\tclaude\tcodex\trate_limit' 'the attempt is in the ledger'
  no_lost_work w1 'a 429 failover'
  reset_lab
  make_worker w1 claude
  printf '%s\n' '- hz - test (host: hetzner; root: /tmp/root; home: /tmp/home; scope: test; projects: none; added 2026-11-20)' > "$LAB/data/secondmates.md"
  fo worker w1 --reason rate_limit
  expect_code 0 "$RC" "a configured host is skipped before local failover: $OUT"
  [ ! -e "$LAB/remote.calls" ] || fail 'host skip must not contact a remote route'
  assert_contains "$(cat "$LAB/state/dispatch-log.tsv")" 'reason=host worktree handoff not implemented' 'an available route without the task worktree is recorded'
  pass 'worker 429: relaunched on codex in the same local copy, branch, and gates, recorded, nothing lost'
}

test_worker_billing_moves_past_its_own_runtime() {
  reset_lab
  make_worker w2 codex
  printf '■ error: insufficient_quota - You exceeded your current quota\n› \n' > "$TMP_ROOT/screen.txt"
  pane_class "$TMP_ROOT/screen.txt"
  assert_equals billing "$OUT" 'the codex billing screen classes billing'
  fo worker w2 --reason billing
  expect_code 0 "$RC" "worker failover after a billing error: $OUT"
  assert_not_contains "$OUT" 'candidate runtime=codex eligible' 'the refused runtime is never the target'
  assert_contains "$OUT" 'switched task=w2 from=codex to=droid reason=billing' 'billing moves the worker to droid'
  assert_equals droid "$(control_arg 1 3)" 'fm-control relaunches on droid'
  assert_contains "$(cat "$LAB/state/dispatch-log.tsv")" $'\tfailover\tw2\ttask=w2 from=codex to=droid reason=billing' \
    'an undispatched task is logged under its own id'
  no_lost_work w2 'a billing failover'
  pass 'worker billing: relaunched on the next runtime after its own, recorded, nothing lost'
}

test_worker_stall_check_classes() {
  local class why note
  for class in stalled api_error; do
    reset_lab
    make_worker w5 claude
    fo worker w5 --reason "$class"
    expect_code 0 "$RC" "worker failover with --reason $class: $OUT"
    assert_contains "$OUT" "switched task=w5 from=claude to=codex reason=$class" "--reason $class moves the worker on"
    note=$(sed -n '6,$p' "$LAB/control.argv.1")
    why='ended its turn on an API error from its provider'
    [ "$class" = api_error ] || why='stayed idle with open work after a stall-check nudge'
    assert_contains "$note" "$why" "the note names what stopped the worker for $class"
    assert_not_contains "$note" 'refusal' "the $class note does not call it a refusal"
    no_lost_work w5 "a $class failover"
  done
  reset_lab
  make_worker w5 claude
  fo worker w5 --reason idle
  expect_code 2 "$RC" "an unknown --reason is a usage error: $OUT"
  assert_contains "$OUT" '--reason must be rate_limit, usage_limit, billing, api_error, or stalled' 'the usage error names every class'
  expect_code 0 "$(control_calls)" 'no relaunch for an unknown reason'
  pass 'worker stall-check classes: api_error and stalled relaunch with an accurate note; unknown reasons refused'
}

test_worker_walks_the_order() {
  reset_lab
  make_worker w3 claude
  FM_TEST_CONTROL_RCS=1,0 fo worker w3
  expect_code 0 "$RC" "a failed first relaunch: $OUT"
  assert_contains "$OUT" 'failed task=w3 to=codex rc=1' 'the failed relaunch is reported'
  assert_contains "$OUT" 'switched task=w3 from=claude to=droid' 'the next runtime takes over'
  reset_lab
  mkdir -p "$ACCTS/after-droid"
  touch "$ACCTS/after-droid/signed-in"
  quota_fixture claude 70 70 > "$ACCTS/after-droid/quota.json"
  printf '%s\n' "$ACCTS/after-droid" > "$LAB/config/claude-accounts"
  make_worker w3 droid
  fo worker w3 --reason rate_limit
  expect_code 0 "$RC" "a refused droid proceeds to the next Claude account: $OUT"
  assert_contains "$OUT" 'switched task=w3 from=droid to=claude@after-droid' 'a later failure never returns to codex'
  assert_not_contains "$OUT" 'candidate runtime=codex eligible' 'codex is before the refused runtime'
  reset_lab
  make_worker w3 claude
  printf '%s\tattempt\tcodex\tunavailable\trate_limit\n' "$(date +%s)" > "$LAB/state/.failover-w3"
  fo worker w3 --reason rate_limit
  expect_code 0 "$RC" "a prior refusal is not retried after the order changes: $OUT"
  assert_contains "$OUT" 'candidate runtime=codex skip=refused_in_window' 'a runtime already refused in the window stays excluded'
  reset_lab
  make_worker w3 claude
  printf '%s\tattempt\tclaude\tcodex\trate_limit\n' "$(date +%s)" > "$LAB/state/.failover-w3"
  fo worker w3 --reason rate_limit
  expect_code 0 "$RC" "an attempted target is not retried after a timeout: $OUT"
  assert_contains "$OUT" 'candidate runtime=codex skip=refused_in_window' 'an attempt target is excluded without a failed row'
  reset_lab
  make_worker w3 claude
  FM_TEST_CONTROL_RCS=1,0 FM_TEST_CONTROL_PUBLISH_GEN=s2.w3 fo worker w3
  expect_code 0 "$RC" "a published replacement after a nonzero confirmation: $OUT"
  assert_contains "$OUT" 'switched task=w3 from=claude to=codex' 'the published replacement counts as the switch'
  expect_code 1 "$(control_calls)" 'a published replacement prevents another relaunch'
  assert_contains "$(cat "$LAB/state/dispatch-log.tsv")" 'task=w3 from=claude to=codex reason=rate_limit' 'the published replacement is logged'
  reset_lab
  make_worker w3 claude
  FM_TEST_CONTROL_RCS=7,0 fo worker w3
  expect_code 1 "$RC" "a pre-stop refusal"
  expect_code 1 "$(control_calls)" "relaunches after a pre-stop refusal"
  reset_lab
  make_worker w3 claude
  FM_TEST_CONTROL_RCS=1,0 FM_TEST_CONTROL_MSG='task w3 is at a usage-limit screen that is not live-verified' fo worker w3
  expect_code 1 "$RC" "an unverified usage-limit picker"
  expect_code 1 "$(control_calls)" "relaunches at an unverified usage-limit picker"
  assert_contains "$OUT" 'none task=w3 from=claude reason=rate_limit why=every_relaunch_failed' 'no runtime took over'
  reset_lab
  make_worker w3 claude
  FM_FAILOVER_DEADLINE=$(( $(date +%s) + 10 )) FM_FAILOVER_MIN_RELAUNCH_SECS=30 fo worker w3
  expect_code 1 "$RC" "a walk with less than the minimum relaunch time left"
  assert_contains "$OUT" 'none task=w3 from=claude reason=rate_limit why=deadline_before_codex' 'the walk stops before a relaunch it cannot finish'
  expect_code 0 "$(control_calls)" "relaunches started past the deadline"
  reset_lab
  make_worker w3 claude
  FM_FAILOVER_DEADLINE=$(( $(date +%s) + 200 )) fo worker w3
  expect_code 0 "$RC" "a walk with time left: $OUT"
  assert_contains "$OUT" 'switched task=w3 from=claude to=codex' 'a relaunch inside the deadline runs'
  pass 'walk: a failed relaunch moves on, a pre-stop refusal, an unverified usage-limit picker, or the deadline stops'
}

test_worker_candidates_and_skips() {
  reset_lab
  local a
  for a in A B C; do mkdir -p "$ACCTS/$a"; quota_fixture claude 70 70 > "$ACCTS/$a/quota.json"; done
  touch "$ACCTS/A/signed-in" "$ACCTS/B/signed-in"
  printf '%s\n' "$ACCTS/A" "$ACCTS/C" "$ACCTS/B" > "$LAB/config/claude-accounts"
  make_worker w4 claude "$ACCTS/A"
  quota_fixture codex 0 0 exhausted_now > "$QUOTA/codex.json"
  printf '%s\tdroid\texcluded\tfail:rate_limit\tunknown\tunknown\tcall_rate_limit\n' "$(date +%s)" > "$LAB/state/failover-preflight.tsv"
  fo worker w4
  expect_code 0 "$RC" "claude account failover: $OUT"
  assert_not_contains "$OUT" 'candidate runtime=codex eligible' 'the walk does not return to codex before the refused Claude account'
  assert_not_contains "$OUT" 'candidate runtime=droid eligible' 'the walk does not return to droid before the refused Claude account'
  assert_contains "$OUT" 'candidate runtime=claude@C skip=not_signed_in' 'a signed-out account is skipped, never signed in'
  assert_not_contains "$OUT" 'runtime=claude@A' 'the refused account is never a candidate'
  assert_contains "$OUT" 'switched task=w4 from=claude@A to=claude@B' 'another signed-in account takes over'
  assert_equals "--account $ACCTS/B" "$(control_arg 1 4) $(control_arg 1 5)" 'the account goes to fm-control'

  rm -f "$LAB/control.n"
  make_worker w4u claude
  CLAUDE_CONFIG_DIR="$ACCTS/A" fo worker w4u
  expect_code 0 "$RC" "an unpinned claude worker: $OUT"
  assert_not_contains "$OUT" 'runtime=claude@A ' 'the inherited account that refused an unpinned worker is never a candidate'
  assert_contains "$OUT" 'switched task=w4u from=claude to=claude@B' 'an unpinned worker moves off the inherited account'

  reset_lab
  make_worker w5 claude
  printf 'done: PR https://example.test/pr/1\n' >> "$LAB/state/w5.status"
  rm -f "$LAB/config/failover-order"
  fo worker w5
  expect_code 6 "$RC" "a finished task"
  make_worker w5 claude
  touch "$LAB/state/.crew-stopped-w5"
  fo worker w5
  expect_code 6 "$RC" "a task stopped on purpose"
  make_worker w6 claude
  printf 'remote_host=hz1\n' >> "$LAB/state/w6.meta"
  fo worker w6
  expect_code 6 "$RC" "a remote task"
  expect_code 0 "$(control_calls)" "relaunches for skipped targets"
  make_worker w7 claude
  now=$(date +%s)
  printf '%s\tattempt\tclaude\tcodex\trate_limit\n' "$now" "$now" "$now" > "$LAB/state/.failover-w7"
  fo worker w7
  expect_code 3 "$RC" "the attempt bound"
  bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_try_acquire "$2" && touch "$3"; sleep 30' _ "$ROOT" "$LAB/state/.failover-w6x.lock" "$TMP_ROOT/held" &
  local holder=$!
  make_worker w6x claude
  local i=0
  while [ ! -e "$TMP_ROOT/held" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  [ -e "$TMP_ROOT/held" ] || fail 'fixture: the lock holder never took the lock'
  fo worker w6x
  kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
  expect_code 5 "$RC" "a failover already holding the lock"
  expect_code 0 "$(control_calls)" "relaunches under a bound or a held lock"
  pass 'candidates and skips: quota, night plan, sign-in, accounts, finished, stopped, remote, bound, lock'
}

captain_world() {
  reset_lab
  fm_write_meta "$LAB/state/live.meta" window=fm:fm-live kind=ship harness=codex
  export FM_FAILOVER_TEST_LOCK_OWNER=1 FM_FAILOVER_TEST_HARNESS=claude
}

test_captain_429_and_billing_start_a_successor() {
  captain_world
  lab_dispatch g-night captain
  fo captain --reason rate_limit
  expect_code 0 "$RC" "captain failover after a 429: $OUT"
  assert_not_contains "$OUT" 'candidate runtime=droid ' 'later runtimes are not checked after the first captain successor'
  assert_contains "$OUT" 'switched task=captain from=claude@ordinary to=codex reason=rate_limit' 'a codex successor takes over'
  local doc
  doc=$(sed -n 's/^handoff doc=//p' <<< "$OUT")
  [ -f "$doc" ] || fail "the handoff document was not written: $OUT"
  assert_contains "$(cat "$doc")" 'rate_limit refusal' 'the handoff says why the successor started'
  assert_equals "--harness codex --reason failover_rate_limit $doc" "$(tr '\n' ' ' < "$LAB/handoff.argv.1" | sed 's/ $//')" \
    'the successor starts through the verified handoff launcher with the handoff'
  assert_contains "$(cat "$LAB/state/dispatch-log.tsv")" 'task=captain from=claude@ordinary to=codex reason=rate_limit' 'the dispatch log records the captain switch'
  [ ! -e "$LAB/state/captain.provider-error" ] || fail 'the captain record must be cleared after the switch'

  captain_world
  fo captain --reason billing
  expect_code 0 "$RC" "captain failover after a billing error: $OUT"
  assert_contains "$OUT" 'switched task=captain from=claude@ordinary to=codex reason=billing' 'billing starts a successor too'
  assert_contains "$(cat "$LAB/state/supervisor-failover.log")" 'event=provider_failover_result scope=primary from=claude@ordinary to=codex result=replaced' \
    'the supervisor failover log records the replacement'

  captain_world
  printf '%s\n' '- hz - test (host: hetzner; root: /tmp/root; home: /tmp/home; scope: test; projects: none; added 2026-11-20)' > "$LAB/data/secondmates.md"
  fo captain --reason rate_limit
  expect_code 0 "$RC" "a configured host is skipped before a captain successor: $OUT"
  [ ! -e "$LAB/remote.calls" ] || fail 'captain host skip must not contact a remote route'
  assert_contains "$(cat "$LAB/state/dispatch-log.tsv")" 'task=captain from=claude@ordinary to=codex@hetzner reason=host worktree handoff not implemented' 'the captain host skip is recorded'

  captain_world
  mkdir -p "$ACCTS/after-droid"
  touch "$ACCTS/after-droid/signed-in"
  quota_fixture claude 70 70 > "$ACCTS/after-droid/quota.json"
  printf '%s\n' "$ACCTS/after-droid" > "$LAB/config/claude-accounts"
  FM_FAILOVER_TEST_HARNESS=droid fo captain --reason billing
  expect_code 0 "$RC" "a captain refused on droid proceeds forward: $OUT"
  assert_contains "$OUT" 'switched task=captain from=droid to=claude@after-droid' 'a captain failure never returns to codex'

  captain_world
  mkdir -p "$ACCTS/final-claude"
  touch "$ACCTS/final-claude/signed-in"
  quota_fixture claude 70 70 > "$ACCTS/final-claude/quota.json"
  printf '%s\n' "$ACCTS/final-claude" > "$LAB/config/claude-accounts"
  CLAUDE_CONFIG_DIR="$ACCTS/final-claude" fo captain --reason rate_limit
  expect_code 0 "$RC" "the last Claude account wraps to the first available captain runtime: $OUT"
  assert_contains "$OUT" 'switched task=captain from=claude@final-claude to=codex' 'captain order wraps past its final entry'
  captain_world
  printf '%s\n' "$ACCTS/final-claude" > "$LAB/config/claude-accounts"
  printf '%s\tattempt\tclaude@final-claude\tcodex\trate_limit\n' "$(date +%s)" > "$LAB/state/.failover-captain"
  CLAUDE_CONFIG_DIR="$ACCTS/final-claude" fo captain --reason rate_limit
  expect_code 1 "$RC" 'the wrapped captain order excludes an attempted target'
  assert_contains "$OUT" 'candidate runtime=codex skip=refused_in_window' 'captain wrap does not retry Codex'

  captain_world
  mkdir -p "$ACCTS/after-timeout"
  touch "$ACCTS/after-timeout/signed-in"
  quota_fixture claude 70 70 > "$ACCTS/after-timeout/quota.json"
  printf '%s\n' "$ACCTS/after-timeout" > "$LAB/config/claude-accounts"
  printf '%s\tattempt\tclaude@ordinary\tcodex\trate_limit\n' "$(date +%s)" > "$LAB/state/.failover-captain"
  fo captain --reason rate_limit
  expect_code 0 "$RC" "a captain attempt without a failed row is skipped: $OUT"
  assert_contains "$OUT" 'candidate runtime=codex skip=refused_in_window' 'the captain does not repeat a timed-out target'

  captain_world
  FM_TEST_HANDOFF_RC=4 fo captain --reason billing
  expect_code 1 "$RC" "a handoff missing an open captain order"
  expect_code 1 "$(cat "$LAB/handoff.n")" "successor attempts after a missing order"
  captain_world
  rm "$LAB/state/live.meta"
  fo captain
  expect_code 6 "$RC" "a captain with no open work"
  captain_world
  unset FM_FAILOVER_TEST_LOCK_OWNER
  fo captain
  expect_code 6 "$RC" "a session that does not hold the lock"
  [ ! -e "$LAB/handoff.n" ] || fail 'no successor may start without work or the lock'
  unset FM_FAILOVER_TEST_HARNESS
  pass 'captain 429 and billing: a handoff and a verified successor on the next runtime, recorded; refused without the lock, work, or every order'
}

# hook_primary: a plain checkout that passes the primary-home check, so the
# captain StopFailure hook acts on it.
hook_primary() {
  local p="$TMP_ROOT/primary"
  rm -rf "$p"
  mkdir -p "$p/bin"
  printf '# lab\n' > "$p/AGENTS.md"
  git -C "$p" init -q >/dev/null 2>&1 || fail 'fixture: no primary checkout'
  printf '%s\n' "$p"
}

test_captain_hook_429_and_billing_start_a_successor() {
  local primary class err doc
  primary=$(hook_primary)
  for class in rate_limit billing; do
    captain_world
    err=rate_limit; [ "$class" = rate_limit ] || err=billing_error
    lab_dispatch "g-hook-$class" captain
    printf '%s' "$(payload "$err" 'API Error')" | FM_ROOT_OVERRIDE="$primary" bash "$FO" hook captain
    expect_code 0 "$?" "the captain hook exits 0 after $err"
    assert_contains "$(cat "$LAB/state/failover-captain.log")" "switched task=captain from=claude@ordinary to=codex reason=$class" \
      "the $err hook starts a codex successor in its own process"
    doc=$(sed -n 's/^handoff doc=//p' "$LAB/state/failover-captain.log")
    [ -f "$doc" ] || fail "the $err hook wrote no handoff document"
    assert_contains "$(cat "$doc")" "$class refusal" "the handoff after $err says why the successor started"
    assert_equals "--harness codex --reason failover_$class $doc" "$(tr '\n' ' ' < "$LAB/handoff.argv.1" | sed 's/ $//')" \
      "the $err successor starts through the verified handoff launcher"
    assert_contains "$(cat "$LAB/state/dispatch-log.tsv")" "task=captain from=claude@ordinary to=codex reason=$class" \
      "the dispatch log records the $err captain switch"
    [ ! -e "$LAB/state/captain.provider-error" ] || fail "the captain record must be cleared after the $err switch"
  done

  captain_world
  printf '%s' "$(payload rate_limit)" | FM_ROOT_OVERRIDE="$TMP_ROOT/wt-none" bash "$FO" hook captain
  [ ! -e "$LAB/handoff.n" ] || fail 'a hook outside a primary checkout must not start a successor'
  [ ! -e "$LAB/state/captain.provider-error" ] || fail 'a hook outside a primary checkout must not record'
  captain_world
  unset FM_FAILOVER_TEST_LOCK_OWNER
  printf '%s' "$(payload rate_limit)" | FM_ROOT_OVERRIDE="$primary" bash "$FO" hook captain
  [ ! -e "$LAB/handoff.n" ] || fail 'a hook in a session without the lock must not start a successor'
  captain_world
  printf '%s' "$(payload server_error)" | FM_ROOT_OVERRIDE="$primary" bash "$FO" hook captain
  [ ! -e "$LAB/handoff.n" ] || fail 'a non-provider error must not start a successor'
  unset FM_FAILOVER_TEST_HARNESS FM_FAILOVER_TEST_LOCK_OWNER
  pass 'captain hook: a 429 or billing StopFailure in the primary checkout hands off to a successor in one step; elsewhere, without the lock, or for another error it does nothing'
}
test_preflight_night_plan() {
  reset_lab
  local a
  for a in A B; do mkdir -p "$ACCTS/p$a"; touch "$ACCTS/p$a/signed-in"; done
  quota_fixture claude 20 80 > "$ACCTS/pA/quota.json"
  quota_fixture claude 75 50 > "$ACCTS/pB/quota.json"
  printf '%s\n' "$ACCTS/pA" "$ACCTS/pB" > "$LAB/config/claude-accounts"
  printf 'API Error: Request rejected (429)\n' > "$QUOTA/droid.probe"
  fo preflight
  expect_code 0 "$RC" "the preflight: $OUT"
  assert_contains "$OUT" 'preflight runtime=codex verdict=unmeasured call=skipped five_hour=unknown weekly=unknown why=host_worktree_handoff_not_implemented' 'the host stays unmeasured'
  assert_contains "$(cat "$LAB/state/dispatch-log.tsv")" 'reason=host worktree handoff not implemented' 'preflight records the host skip'
  assert_contains "$OUT" 'preflight runtime=codex verdict=eligible call=ok five_hour=80 weekly=60' 'a working runtime with headroom is eligible'
  assert_contains "$OUT" 'preflight runtime=droid verdict=excluded call=fail:rate_limit' 'a runtime whose real call is refused is excluded'
  assert_contains "$OUT" 'preflight runtime=claude@pA verdict=excluded call=ok five_hour=20 weekly=80 why=five_hour_below_30' 'an account under the five-hour floor is excluded'
  assert_contains "$OUT" 'preflight runtime=claude@pB verdict=eligible call=ok five_hour=75 weekly=50' 'an account above it is eligible'
  fo plan
  assert_contains "$OUT" 'plan runtime=droid verdict=excluded why=call_rate_limit' 'the plan carries the exclusion'
  assert_contains "$OUT" 'plan runtime=claude@pB verdict=eligible' 'the plan carries the eligible account'
  printf '%s\tclaude@pA\teligible\tok\t20\t80\tok\n' "$(date +%s)" >> "$LAB/state/failover-preflight.tsv"
  fo plan
  assert_contains "$OUT" 'plan runtime=claude@pA verdict=excluded why=five_hour_below_30' 'an older eligible verdict cannot weaken the fixed floor'
  quota_fixture codex 80 0 > "$QUOTA/codex.json"
  printf 'codex\nclaude@next\n' > "$LAB/config/failover-order"
  fo preflight
  assert_contains "$OUT" 'preflight runtime=codex verdict=excluded call=ok five_hour=80 weekly=0 why=weekly_exhausted' 'a spent weekly window excludes after a real call'
  assert_contains "$OUT" 'preflight runtime=claude@pA verdict=excluded call=ok five_hour=20 weekly=80 why=five_hour_below_30' 'the fixed five-hour floor still applies'
  fo preflight --no-call
  expect_code 2 "$RC" 'the operational preflight rejects skipping provider calls'
  reset_lab
  printf 'agy\n' > "$LAB/config/failover-order"
  fo preflight
  expect_code 0 "$RC" 'a runtime with no provider probe'
  assert_contains "$OUT" 'preflight runtime=agy verdict=unmeasured call=unsupported' 'a runtime with no probe is disclosed as unmeasured, not excluded'
  fo plan
  assert_not_contains "$OUT" 'plan runtime=agy verdict=excluded' 'the night plan does not exclude a runtime it cannot probe'
  reset_lab
  printf '%s\n' '- hz - test (host: hetzner; root: /tmp/root; home: /tmp/home; scope: test; projects: none; added 2026-11-20)' > "$LAB/data/secondmates.md"
  fo preflight
  expect_code 0 "$RC" 'preflight with a configured host route'
  assert_contains "$OUT" 'preflight runtime=codex verdict=unmeasured call=skipped five_hour=unknown weekly=unknown why=host_worktree_handoff_not_implemented' 'preflight names the remote handoff limit'
  assert_contains "$(cat "$LAB/state/dispatch-log.tsv")" 'task=captain from=preflight to=codex@hetzner reason=host worktree handoff not implemented' 'preflight records the configured host skip'
  fo worker w1 --dry-run
  expect_code 2 "$RC" 'the worker command rejects the removed choice path'
  pass 'preflight: a real call and the 5h and weekly windows per runtime and account set the night plan'
}

# --- the watcher moves an idle refused ship within one poll ---
watch_case() {  # <name> <screen> -> case dir with a claude ship and a fake fm-control
  local dir
  dir=$(make_case "$1")
  printf '%s\n' "$2" > "$dir/pane.txt"
  mkdir -p "$dir/config" "$dir/home"
  printf 'codex host=hetzner\ncodex\ndroid\nclaude@next\n' > "$dir/config/failover-order"
  fm_git_worktree "$dir/repo" "$dir/wt" fm/fo >/dev/null 2>&1 || fail 'fixture: no worktree'
  fm_write_meta "$dir/state/fo.meta" window=test:fm-fo kind=ship harness=claude "worktree=$dir/wt" spawn_gen=s1.fo
  printf 'working: wiring the parser\n' > "$dir/state/fo.status"
  printf '%s' "$(seen_sig "$dir/state/fo.status")" > "$dir/state/.seen-fo_status"
  cat > "$dir/fake-control" <<SH
#!/usr/bin/env bash
printf '%s %s %s %s %s %s\n' "\$1" "\$2" "\$3" "\$4" "\$5" "\$6" >> "$dir/control.calls"
printf '%s %s\n' "\${FM_FAILOVER_RELAUNCH_TIMEOUT:-}" "\$(( \${FM_FAILOVER_DEADLINE:-0} - \$(date +%s) ))" >> "$dir/control.bounds"
printf 'replacement is starting\n' > "$dir/pane.txt"
SH
  chmod +x "$dir/fake-control"
  printf '%s\n' "$dir"
}

watch_once() {  # <dir> [env assignments...]: run the watcher until it exits, at most 30 polls
  local dir=$1 pid
  shift
  FM_CONTROL_BIN="$dir/fake-control" FM_HOME="$dir/home" FM_CONFIG_OVERRIDE="$dir/config" FM_DATA_OVERRIDE="$dir/home/data" \
    watch_bg "$dir/state" "$dir/fakebin" "$dir/watch.out" env FM_FAKE_TMUX_WINDOW=test:fm-fo FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" "$@"
  pid=$!
  wait_for_exit "$pid" 300 >/dev/null 2>&1 || true
}

test_watcher_moves_an_idle_refused_ship_in_one_poll() {
  local dir key before
  rm -f "$QUOTA"/*
  quota_fixture codex 80 60 > "$QUOTA/codex.json"
  dir=$(watch_case watch-429 $'⏺ API Error: Request rejected (429) · This request would exceed your account\'s rate limit.\n\n❯ Resend your message to try again\n  ⏵⏵ auto mode on')
  key=$(watch_window_key test:fm-fo)
  [ ! -e "$dir/state/.hash-$key" ] || fail 'fixture: the pane must be unseen'
  watch_once "$dir"
  assert_contains "$(cat "$dir/watch.out")" 'check: fo moved to the next runtime after a rate_limit refusal from its provider (task=fo from=claude to=codex reason=rate_limit)' \
    'the first idle poll of a 429 screen moves the ship and wakes with the switch'
  assert_equals 'fo relaunch --harness codex --provider-failover --note' "$(cat "$dir/control.calls")" 'one relaunch on codex'
  assert_contains "$(cat "$dir/state/dispatch-log.tsv")" 'task=fo from=claude to=codex reason=rate_limit' 'the watcher switch is in the dispatch log'
  assert_contains "$(awk -F '\t' '$3 == "check"' "$dir/state/.wake-queue")" 'failover-fo-' 'the check wake is queued'

  dir=$(watch_case watch-billing $'All done for now.\n\n❯ \n  ⏵⏵ auto mode on')
  local gen
  gen=$(bash "$ROOT/bin/fm-busy-event.sh" arm "$dir/state" fo)
  bash "$ROOT/bin/fm-busy-event.sh" apply "$dir/state" fo idle --gen "$gen" --source claude-hook --event stop-failure >/dev/null
  printf '%s' "$(payload billing_error 'Credit balance is too low')" | bash "$FO" hook fo --gen "$gen" --state "$dir/state"
  watch_once "$dir"
  assert_contains "$(cat "$dir/watch.out")" 'check: fo moved to the next runtime after a billing refusal' \
    'a billing record from the StopFailure hook moves the ship on its first idle poll'

  dir=$(watch_case watch-usage $'You\047ve hit your usage limit.\nResets at 3pm\n\n❯ \n  ⏵⏵ auto mode on')
  watch_once "$dir"
  assert_contains "$(cat "$dir/watch.out")" 'check: fo moved to the next runtime after a usage_limit refusal' \
    'adjacent usage-limit and reset lines move the ship on its first idle poll'

  dir=$(watch_case watch-usage-limit-waiting $'You\047ve hit your usage limit.\nResets at 3pm\n\n❯ \n  ⏵⏵ auto mode on')
  printf '%s\n' 'Read the brief and started on the parser.' '' '❯ ' "You've hit your usage limit. Continuing automatically at 5pm" > "$SCREENS/fo.screen"
  watch_once "$dir" FM_FAILOVER_SETTLE_SECS=3 FM_FAILOVER_SETTLE_POLL=1
  assert_contains "$(cat "$dir/watch.out")" 'do not type into that usage-limit pane' \
    'a replacement on a usage-limit screen wakes without telling a person to type into it'
  assert_not_contains "$(cat "$dir/watch.out")" 'answer the prompt' \
    'a usage-limit replacement is never reported with answer-the-prompt wording'
  assert_contains "$(cat "$dir/watch.out")" 'waiting=usage-limit' 'the usage-limit replacement names its wait'
  rm -f "$SCREENS/fo.screen"

  dir=$(watch_case watch-recovered $'API Error: Request rejected (429)\nRetrying in 1 second...\nRequest succeeded\n\n❯ \n  ⏵⏵ auto mode on')
  watch_once "$dir" FM_WATCH_ONCE=1
  [ ! -e "$dir/control.calls" ] || fail 'a successful retry relaunched the worker from an old refusal'

  dir=$(watch_case watch-held $'⏺ API Error: Request rejected (429)\n\n❯ \n  ⏵⏵ auto mode on')
  before=$(cat "$dir/pane.txt")
  printf 'captain-held: awaiting decision\n' >> "$dir/state/fo.status"
  printf '%s' "$(seen_sig "$dir/state/fo.status")" > "$dir/state/.seen-fo_status"
  watch_once "$dir" FM_WATCH_ONCE=1
  [ ! -e "$dir/state/fo.failover-judged" ] || fail 'a captain-held screen was marked judged'
  [ ! -e "$dir/control.calls" ] || fail 'a captain-held worker was relaunched'
  assert_equals "$before" "$(cat "$dir/pane.txt")" 'the held screen stays unchanged'
  printf 'working: decision released\n' >> "$dir/state/fo.status"
  printf '%s' "$(seen_sig "$dir/state/fo.status")" > "$dir/state/.seen-fo_status"
  watch_once "$dir"
  assert_contains "$(cat "$dir/watch.out")" 'check: fo moved to the next runtime after a rate_limit refusal' \
    'the unchanged screen is retried after the captain hold clears'

  dir=$(watch_case watch-remote $'⏺ API Error: Request rejected (429)\n\n❯ \n  ⏵⏵ auto mode on')
  before=$(cat "$dir/pane.txt")
  printf 'remote_host=hz1\n' >> "$dir/state/fo.meta"
  watch_once "$dir" FM_WATCH_ONCE=1
  [ ! -e "$dir/state/fo.failover-judged" ] || fail 'a remote screen was marked judged'
  [ ! -e "$dir/control.calls" ] || fail 'a remote worker was relaunched locally'
  assert_equals "$before" "$(cat "$dir/pane.txt")" 'the remote screen stays unchanged'
  grep -v '^remote_host=' "$dir/state/fo.meta" > "$dir/state/fo.meta.next"
  mv "$dir/state/fo.meta.next" "$dir/state/fo.meta"
  watch_once "$dir"
  assert_contains "$(cat "$dir/watch.out")" 'check: fo moved to the next runtime after a rate_limit refusal' \
    'the unchanged screen is retried after local eligibility returns'

  dir=$(watch_case watch-prose $'I fixed the API error path that returned 429 for rate limits.\n\n❯ \n  ⏵⏵ auto mode on')
  watch_once "$dir"
  [ ! -e "$dir/control.calls" ] || fail "prose about a 429 must not relaunch: $(cat "$dir/control.calls")"
  assert_not_contains "$(cat "$dir/watch.out")" 'moved to the next runtime' 'prose is not a refusal'

  dir=$(watch_case watch-hook-stop $'⏺ API Error: Request rejected (429) · This request would exceed your account\'s rate limit.\n\n❯ \n  ⏵⏵ auto mode on')
  gen=$(bash "$ROOT/bin/fm-busy-event.sh" arm "$dir/state" fo)
  bash "$ROOT/bin/fm-busy-event.sh" apply "$dir/state" fo idle --gen "$gen" --source claude-hook --event stop >/dev/null \
    || fail 'fixture: the ordinary Stop hook record was not applied'
  watch_once "$dir"
  [ -e "$dir/state/fo.failover-judged" ] || fail 'fixture: the watcher never judged the hook-stop screen'
  [ ! -e "$dir/control.calls" ] || fail "a Claude turn end its hook recorded as an ordinary stop must not relaunch from old screen rows: $(cat "$dir/control.calls")"
  pass 'watcher: an idle ship refused by its provider moves on its first idle poll, from the screen or the hook record; prose and a hook-recorded ordinary stop do not'
}

test_watcher_moves_an_idle_refused_secondmate_from_its_hook_record() {
  local dir gen
  rm -f "$QUOTA"/*
  quota_fixture codex 80 60 > "$QUOTA/codex.json"
  # A refusal-looking row with no hook record and no usage-limit menu does
  # not move a mate.
  dir=$(watch_case watch-mate-screen $'⏺ API Error: Request rejected (429)\n\n❯ \n  ⏵⏵ auto mode on')
  sed 's/^kind=ship$/kind=secondmate/' "$dir/state/fo.meta" > "$dir/state/fo.meta.next"
  mv "$dir/state/fo.meta.next" "$dir/state/fo.meta"
  watch_once "$dir" FM_WATCH_ONCE=1
  [ ! -e "$dir/control.calls" ] || fail "a mate without a hook record was relaunched: $(cat "$dir/control.calls")"

  # A paused mate reaches the ordinary pane-stale path; a refusal row there
  # still does not move it without a hook record.
  dir=$(watch_case watch-mate-paused-screen $'⏺ API Error: Request rejected (429)\n\n❯ \n  ⏵⏵ auto mode on')
  sed 's/^kind=ship$/kind=secondmate/' "$dir/state/fo.meta" > "$dir/state/fo.meta.next"
  mv "$dir/state/fo.meta.next" "$dir/state/fo.meta"
  printf 'paused: waiting on the upstream release\n' >> "$dir/state/fo.status"
  printf '%s' "$(seen_sig "$dir/state/fo.status")" > "$dir/state/.seen-fo_status"
  watch_once "$dir" FM_WATCH_ONCE=1
  [ ! -e "$dir/control.calls" ] || fail "a paused mate without a hook record was relaunched from a refusal row: $(cat "$dir/control.calls")"
  assert_not_contains "$(cat "$dir/watch.out")" 'moved to the next runtime' 'a paused mate is not moved on a refusal row alone'

  dir=$(watch_case watch-mate-record $'All done for now.\n\n❯ \n  ⏵⏵ auto mode on')
  sed 's/^kind=ship$/kind=secondmate/' "$dir/state/fo.meta" > "$dir/state/fo.meta.next"
  mv "$dir/state/fo.meta.next" "$dir/state/fo.meta"
  printf 'done: answered the last request\n' >> "$dir/state/fo.status"
  printf '%s' "$(seen_sig "$dir/state/fo.status")" > "$dir/state/.seen-fo_status"
  gen=$(bash "$ROOT/bin/fm-busy-event.sh" arm "$dir/state" fo)
  bash "$ROOT/bin/fm-busy-event.sh" apply "$dir/state" fo idle --gen "$gen" --source claude-hook --event stop-failure >/dev/null
  printf '%s' "$(payload rate_limit "You've hit your usage limit")" | bash "$FO" hook fo --gen "$gen" --state "$dir/state"
  watch_once "$dir"
  assert_contains "$(cat "$dir/watch.out")" 'check: fo moved to the next runtime after a usage_limit refusal' \
    'a usage-limited idle mate moves on its first idle poll from its hook record'
  assert_equals 'fo relaunch --harness codex --provider-failover --note' "$(cat "$dir/control.calls")" 'one guarded relaunch'
  pass 'watcher: an idle second mate refused by its provider moves from its hook record; a refusal row alone does not move it'
}

test_watcher_moves_a_secondmate_on_a_bare_usage_limit_menu() {
  local dir calls
  rm -f "$QUOTA"/*
  quota_fixture codex 80 60 > "$QUOTA/codex.json"
  # Claude's usage-limit menu with no reset hint and no hook record: the
  # classifier alone misses it, so the dialog itself is the refusal.
  dir=$(watch_case watch-mate-menu $' You have hit your limit\n\n \xe2\x9d\xaf 1. Add funds\n   2. Wait for reset\n\n Enter to confirm \xc2\xb7 Esc to cancel')
  sed 's/^kind=ship$/kind=secondmate/' "$dir/state/fo.meta" > "$dir/state/fo.meta.next"
  mv "$dir/state/fo.meta.next" "$dir/state/fo.meta"
  [ ! -e "$dir/state/fo.provider-error" ] || fail 'the fixture must start with no hook record'
  cp "$dir/pane.txt" "$dir/pane.menu"
  watch_once "$dir" FM_WATCH_ONCE=1
  assert_contains "$(cat "$dir/watch.out")" 'check: fo moved to the next runtime after a usage_limit refusal' \
    'an idle mate on the bare usage-limit menu moves with no hook record'
  assert_equals 'fo relaunch --harness codex --provider-failover --note' "$(cat "$dir/control.calls")" 'one guarded relaunch, no keys typed'
  calls=$(cat "$dir/control.calls")
  cp "$dir/pane.menu" "$dir/pane.txt"
  watch_once "$dir" FM_WATCH_ONCE=1
  assert_equals "$calls" "$(cat "$dir/control.calls")" 'the same menu screen is judged once'

  # A paused second mate must never fail over on a usage-limit menu or a StopFailure hook record.
  dir=$(watch_case watch-mate-paused-menu $' You have hit your limit\n\n \xe2\x9d\xaf 1. Add funds\n   2. Wait for reset\n\n Enter to confirm \xc2\xb7 Esc to cancel')
  sed 's/^kind=ship$/kind=secondmate/' "$dir/state/fo.meta" > "$dir/state/fo.meta.next"
  mv "$dir/state/fo.meta.next" "$dir/state/fo.meta"
  printf 'paused: waiting on operator\n' > "$dir/state/fo.status"
  watch_once "$dir" FM_WATCH_ONCE=1
  [ ! -e "$dir/control.calls" ] || fail "a paused mate must not fail over on a usage-limit menu: $(cat "$dir/control.calls")"
  printf 'All done for now.\n\n❯ \n  ⏵⏵ auto mode on\n' > "$dir/pane.txt"
  local gen
  gen=$(bash "$ROOT/bin/fm-busy-event.sh" arm "$dir/state" fo)
  bash "$ROOT/bin/fm-busy-event.sh" apply "$dir/state" fo idle --gen "$gen" --source claude-hook --event stop-failure >/dev/null
  printf '%s' "$(payload rate_limit "You've hit your usage limit")" | bash "$FO" hook fo --gen "$gen" --state "$dir/state"
  watch_once "$dir" FM_WATCH_ONCE=1
  [ ! -e "$dir/control.calls" ] || fail "a paused mate must not fail over on a StopFailure hook record: $(cat "$dir/control.calls")"
  pass 'watcher: an idle second mate on the bare usage-limit menu moves once, with no hook record, and a paused mate never moves'
}

test_watcher_moves_an_idle_refused_captain_in_one_poll() {
  local dir class err owner start rc out owner_h from_label to_label
  for class in rate_limit billing usage_limit recovered; do
    err='⏺ API Error: Request rejected (429)'
    owner_h=claude from_label=claude@ordinary to_label=codex
    if [ "$class" = billing ]; then
      err='⏺ Credit balance is too low'
      owner_h=codex from_label=codex to_label=claude@fallback
    elif [ "$class" = usage_limit ]; then
      err=$'You\047ve hit your usage limit.\nResets at 3pm'
    elif [ "$class" = recovered ]; then
      err=$'API Error: Request rejected (429)\nRetrying in 1 second...\nRequest succeeded'
    fi
    dir=$(watch_case "captain-$class" "$err"$'\n\n❯ \n  ⏵⏵ auto mode on')
    ln -s "$(command -v sleep)" "$dir/$owner_h"
    # The rate-limit case runs several watcher cycles before the handoff.
    # Keep its lock owner alive on loaded hosts; each case explicitly reaps it.
    "$dir/$owner_h" 1800 &
    owner=$!
    FAKE_OWNER=$owner
    start=$(bash -c '. "$1/bin/fm-session-lock-lib.sh"; fm_session_process_start "$2"' _ "$ROOT" "$owner") || fail 'the owner process has no identity'
    printf '%s\n' "$owner" > "$dir/state/.lock"
    printf 'test-session\nanchor_pid=%s\nanchor_start=%s\nbackend=tmux\nterminal=test:fm-fo\nworktree=%s\n' "$owner" "$start" "$dir/home" > "$dir/state/.lock-session"
    FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/state" bash "$ROOT/bin/fm-dispatch-log.sh" received "g-$class" --summary 'open captain work' >/dev/null
    if [ "$class" = billing ]; then
      FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/state" bash "$ROOT/bin/fm-dispatch-log.sh" dispatched "g-$class" --task fo >/dev/null
      mkdir -p "$ACCTS/fallback"
      touch "$ACCTS/fallback/signed-in"
      quota_fixture claude 70 70 > "$ACCTS/fallback/quota.json"
      printf '%s\n' "$ACCTS/fallback" > "$dir/config/claude-accounts"
    fi
    rc=0
    out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/state" FM_CONFIG_OVERRIDE="$dir/config" FM_DATA_OVERRIDE="$dir/home/data" \
      FM_CAPTAIN_WATCHER_FAILOVER=1 bash "$FO" captain --reason "$class" 2>&1) || rc=$?
    if [ "$class" = recovered ]; then
      watch_once "$dir" FM_WATCH_ONCE=1 FM_TEST_HANDOFF_VERIFY_ACTOR=1
      [ ! -e "$dir/home/handoff.n" ] || fail 'a recovered captain was handed off from an old refusal'
      [ ! -e "$dir/control.calls" ] || fail 'a recovered screen relaunched the worker'
      kill "$owner" 2>/dev/null || true
      wait "$owner" 2>/dev/null || true
      FAKE_OWNER=''
      continue
    fi
    expect_code 6 "$rc" 'a process outside the watcher cannot claim watcher authority'
    if [ "$class" = rate_limit ]; then
      sed 's/^kind=ship$/kind=secondmate/' "$dir/state/fo.meta" > "$dir/state/fo.meta.next"
      mv "$dir/state/fo.meta.next" "$dir/state/fo.meta"
      printf 'mate\n' > "$dir/home/.fm-secondmate-home"
      watch_once "$dir" FM_WATCH_ONCE=1 FM_TEST_HANDOFF_VERIFY_ACTOR=1
      [ ! -e "$dir/state/.captain-failover-seen" ] || fail 'a skipped captain screen was marked seen'
      [ ! -e "$dir/home/handoff.n" ] || fail 'a secondmate home started a captain successor'
      rm "$dir/home/.fm-secondmate-home"
      printf '⏺ API Error: Request rejected (429)\n\n❯ \nWorking (2s · esc to interrupt)\n' > "$dir/pane.txt"
      watch_once "$dir" FM_WATCH_ONCE=1 FM_TEST_HANDOFF_VERIFY_ACTOR=1
      [ ! -e "$dir/home/handoff.n" ] || fail 'a busy captain was handed off behind an old refusal'
      printf '⏺ API Error: Request rejected (429)\n\n❯ \n  ⏵⏵ auto mode on\n' > "$dir/pane.txt"
    fi
    watch_once "$dir" FM_TEST_HANDOFF_VERIFY_ACTOR=1
    assert_contains "$(cat "$dir/watch.out")" "check: captain moved to the next runtime after a $class refusal" \
      "the watcher hands off a $class refusal from an idle captain pane"
    assert_contains "$(cat "$dir/state/dispatch-log.tsv")" "task=captain from=$from_label to=$to_label reason=$class" \
      "the captain switch is recorded"
    [ -n "$(find "$dir/home/data/handoffs" -type f -size +0c 2>/dev/null)" ] || fail 'the captain handoff is missing'
    kill "$owner" 2>/dev/null || true
    wait "$owner" 2>/dev/null || true
    FAKE_OWNER=''
  done
  pass 'watcher: idle captain 429, billing, and usage-limit screens with open goals hand off in one poll'
}

# A due P0 blocker alarm and an idle refused captain in the same poll: the
# captain still moves in that poll, and the P0 alarm stays queued for the
# supervisor instead of ending the poll before the captain check runs.
test_watcher_moves_a_refused_captain_in_a_poll_with_a_due_p0_alarm() {
  local dir owner start opened
  rm -f "$QUOTA"/*
  quota_fixture codex 80 60 > "$QUOTA/codex.json"
  dir=$(watch_case captain-p0 $'⏺ API Error: Request rejected (429)\n\n❯ \n  ⏵⏵ auto mode on')
  opened=$(( $(date +%s) - 700 ))
  fm_write_meta "$dir/state/p0w.meta" window=test:fm-p0w kind=ship harness=codex priority=0 spawn_gen=s1.p0w
  printf 'blocked [at=%s]: deployment key is unavailable\n' "$opened" > "$dir/state/p0w.status"
  printf '%s' "$(seen_sig "$dir/state/p0w.status")" > "$dir/state/.seen-p0w_status"
  ln -s "$(command -v sleep)" "$dir/claude"
  "$dir/claude" 120 &
  owner=$!
  FAKE_OWNER=$owner
  start=$(bash -c '. "$1/bin/fm-session-lock-lib.sh"; fm_session_process_start "$2"' _ "$ROOT" "$owner") || fail 'the owner process has no identity'
  printf '%s\n' "$owner" > "$dir/state/.lock"
  printf 'test-session\nanchor_pid=%s\nanchor_start=%s\nbackend=tmux\nterminal=test:fm-fo\nworktree=%s\n' "$owner" "$start" "$dir/home" > "$dir/state/.lock-session"
  FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/state" bash "$ROOT/bin/fm-dispatch-log.sh" received g-p0 --summary 'open captain work' >/dev/null
  watch_once "$dir" FM_WATCH_ONCE=1 FM_TEST_HANDOFF_VERIFY_ACTOR=1
  assert_contains "$(cat "$dir/watch.out")" 'check: captain moved to the next runtime after a rate_limit refusal' \
    "a due P0 alarm ended the poll before the captain failover check ran: $(cat "$dir/watch.out")"
  assert_contains "$(awk -F '\t' '$3 == "stale"' "$dir/state/.wake-queue")" "P0 blocker open for" \
    'the P0 alarm raised in the same poll was not kept for the supervisor'
  kill "$owner" 2>/dev/null || true
  wait "$owner" 2>/dev/null || true
  FAKE_OWNER=''
  pass 'watcher: a due P0 alarm does not stop an idle refused captain from moving in the same poll'
}

# Every stale grace, from the floor to well past the default, and explicit
# timeouts above and below the cap: the whole call stays strictly inside the
# grace and each relaunch inside fm-failover.sh's deadline.
test_watch_bounds_stay_inside_the_stale_grace() {
  local grace t r m
  # shellcheck source=bin/fm-wake-lib.sh
  . "$ROOT/bin/fm-wake-lib.sh"
  assert_equals '240 220 15' "$(fm_failover_watch_bounds 300)" 'the default grace keeps the historical bounds'
  assert_equals '240 220 15' "$(fm_failover_watch_bounds '')" 'an unset grace reads as the 300s default'
  assert_equals '240 225 15' "$(fm_failover_watch_bounds 300 900 900)" 'explicit bounds past the grace are capped'
  assert_equals '100 80 15' "$(fm_failover_watch_bounds 300 100)" 'an explicit timeout under the cap holds'
  assert_equals '100 50 15' "$(fm_failover_watch_bounds 300 100 50)" 'an explicit relaunch bound under the deadline holds'
  for grace in 2 3 10 30 59 60 61 100 119 120 121 180 300 600 3600; do
    read -r t r m <<< "$(fm_failover_watch_bounds "$grace")"
    [ "$t" -lt "$grace" ] || fail "grace $grace: the call timeout $t is not inside the grace"
    [ "$t" -ge 1 ] || fail "grace $grace: the call timeout $t is not positive"
    [ "$m" -le $((t / 4)) ] || fail "grace $grace: the deadline margin $m eats the call"
    [ "$r" -ge 1 ] && [ "$r" -le $((t - m)) ] || fail "grace $grace: the relaunch bound $r does not fit inside the deadline (t=$t m=$m)"
    read -r t r m <<< "$(fm_failover_watch_bounds "$grace" 99999 99999)"
    [ "$t" -lt "$grace" ] || fail "grace $grace: an explicit timeout $t escapes the grace"
    [ "$r" -le $((t - m)) ] || fail "grace $grace: an explicit relaunch bound $r escapes the deadline"
  done

  # A real watcher on a short grace hands fm-failover.sh a deadline and a
  # relaunch bound inside it; the floor of the earlier clamp gave 45s and 40s.
  rm -f "$QUOTA"/*
  quota_fixture codex 80 60 > "$QUOTA/codex.json"
  local dir
  dir=$(watch_case watch-grace $'⏺ API Error: Request rejected (429) · This request would exceed your account\'s rate limit.\n\n❯ \n  ⏵⏵ auto mode on')
  watch_once "$dir" FM_WATCHER_STALE_GRACE=30
  [ -s "$dir/control.bounds" ] || fail "the short-grace watcher never relaunched: $(cat "$dir/watch.out")"
  read -r r t < "$dir/control.bounds"
  [ "$r" -lt 30 ] || fail "the relaunch bound $r is not inside a 30s grace"
  [ "$t" -lt 30 ] || fail "the failover deadline is ${t}s away, not inside a 30s grace"
  pass 'watch bounds: the failover call, its deadline, and each relaunch stay inside every stale grace'
}

# `ordinary` and $HOME/.claude name one Claude account, with or without a
# trailing slash, so neither spelling hands a refused worker back to it.
test_worker_account_identity_is_its_config_root() {
  reset_lab
  local me="$HOME/.claude" spelling
  mkdir -p "$me" "$ACCTS/D"
  touch "$me/signed-in" "$ACCTS/D/signed-in"
  quota_fixture claude 70 70 > "$me/quota.json"
  quota_fixture claude 70 70 > "$ACCTS/D/quota.json"
  printf '%s\n' "$me" "$ACCTS/D" > "$LAB/config/claude-accounts"
  printf 'claude@next\n' > "$LAB/config/failover-order"
  for spelling in unset "$me" "$me/"; do
    rm -f "$LAB/control.n"
    rm -f "$LAB/state/.failover-w8"
    make_worker w8 claude
    if [ "$spelling" = unset ]; then
      fo worker w8
    else
      CLAUDE_CONFIG_DIR=$spelling fo worker w8
    fi
    expect_code 0 "$RC" "the inherited account spelled $spelling: $OUT"
    assert_not_contains "$OUT" 'runtime=claude@.claude ' "the refused account spelled $spelling is never a candidate"
    assert_contains "$OUT" 'to=claude@D' "a worker refused on the account spelled $spelling moves to the other account"
  done
  make_worker w8p claude "$me/"
  rm -f "$LAB/control.n"
  fo worker w8p
  assert_not_contains "$OUT" 'runtime=claude@.claude ' 'a pinned account with a trailing slash is the same account'
  assert_contains "$OUT" 'to=claude@D' 'the pinned worker moves to the other account'
  make_worker w8c codex
  printf 'claude@next\n' > "$LAB/config/failover-order"
  rm -f "$LAB/control.n"
  fo worker w8c
  assert_contains "$OUT" 'switched task=w8c from=codex to=claude@.claude' 'a codex worker has no Claude account to exclude'
  printf 'codex host=hetzner\ncodex\ndroid\nclaude@next\n' > "$LAB/config/failover-order"
  make_worker w8last claude "$ACCTS/D"
  fo worker w8last --reason rate_limit
  expect_code 0 "$RC" "the last Claude account wraps to the first Claude account: $OUT"
  assert_contains "$OUT" 'switched task=w8last from=claude@D to=claude@.claude' 'the last declared account wraps to the earlier one before any other runtime'
  make_worker w8last2 claude "$ACCTS/D"
  printf '%s\tattempt\tclaude@D\tclaude@.claude\trate_limit\n' "$(date +%s)" > "$LAB/state/.failover-w8last2"
  fo worker w8last2 --reason rate_limit
  expect_code 0 "$RC" "with the other Claude account attempted, the order wraps to a local worker runtime: $OUT"
  assert_contains "$OUT" 'switched task=w8last2 from=claude@D to=codex' 'worker order wraps past its final entry'
  make_worker w8last3 claude "$ACCTS/D"
  printf '%s\tattempt\tclaude@D\tclaude@.claude\trate_limit\n%s\tattempt\tclaude@D\tcodex\trate_limit\n' "$(date +%s)" "$(date +%s)" > "$LAB/state/.failover-w8last3"
  fo worker w8last3 --reason rate_limit
  expect_code 0 "$RC" 'the wrapped worker order excludes an attempted target'
  assert_contains "$OUT" 'switched task=w8last3 from=claude@D to=droid' 'worker wrap skips attempted Codex'
  pass 'account identity: ordinary, the home config root, and a trailing slash are one account'
}

# default_order_lab: the shipped order (no config/failover-order), an
# ordinary account and a second signed-in Claude account named charlie, and
# stand-ins for the comparable runtimes after it, each made unusable by its
# quota-axi reading.
default_order_lab() {
  reset_lab
  rm -f "$LAB/config/failover-order"
  rm -rf "$ACCTS/charlie"
  mkdir -p "$ACCTS/charlie"
  touch "$ACCTS/charlie/signed-in"
  quota_fixture claude 70 70 > "$ACCTS/charlie/quota.json"
  printf 'ordinary\n%s\n' "$ACCTS/charlie" > "$LAB/config/claude-accounts"
  local h
  for h in agy muse kimi; do cp "$FAKEBIN/codex" "$FAKEBIN/$h"; done
}
drop_runtimes() { rm -f "$FAKEBIN/agy" "$FAKEBIN/muse" "$FAKEBIN/kimi"; }

relaunch_line() {  # <call>: the relaunch arguments before --note, on one line
  awk '$0 == "--note" { exit } { printf "%s%s", (NR > 1 ? " " : ""), $0 }' "$LAB/control.argv.$1"
}

test_default_order_prefers_another_claude_account() {
  default_order_lab
  make_worker d1 claude
  stop_failure_turn d1 "$(payload rate_limit "You've hit your usage limit")"
  fo worker d1
  expect_code 0 "$RC" "a usage-limited ordinary worker: $OUT"
  assert_contains "$OUT" 'switched task=d1 from=claude to=claude@charlie reason=usage_limit' 'the ordinary account moves to charlie first'
  assert_equals "d1 relaunch --harness claude --account $ACCTS/charlie --provider-failover" "$(relaunch_line 1)" 'charlie is reached through the guarded relaunch'
  no_lost_work d1 'the move to charlie'

  # Charlie at its limit: the next entry is Gemini Neon on agy.
  quota_fixture claude 0 0 > "$ACCTS/charlie/quota.json"
  make_worker d2 claude
  rm -f "$LAB/control.n"
  fo worker d2 --reason usage_limit
  expect_code 0 "$RC" "charlie exhausted: $OUT"
  assert_contains "$OUT" 'candidate runtime=claude@charlie skip=quota_exhausted' 'an exhausted charlie is measured and skipped'
  assert_contains "$OUT" 'switched task=d2 from=claude to=agy:gemini-4-neon-high' 'gemini neon follows charlie'
  assert_equals 'd2 relaunch --harness agy --model gemini-4-neon-high --provider-failover' "$(relaunch_line 1)" 'gemini neon is named by its catalog model'

  # Each later entry takes over in order when the one before cannot run.
  quota_fixture agy 0 0 | jq '.providers[0].quotaSemantics.effectiveAvailability[0].scope = "model:gemini-4-neon-high"' > "$QUOTA/agy.json"
  make_worker d3 claude
  rm -f "$LAB/control.n"
  fo worker d3 --reason usage_limit
  assert_contains "$OUT" 'candidate runtime=agy:gemini-4-neon-high skip=quota_exhausted' 'an exhausted gemini neon is skipped'
  assert_contains "$OUT" 'switched task=d3 from=claude to=muse:muse-wonder-1.0' 'muse wonder follows gemini neon'
  quota_fixture meta 0 0 > "$QUOTA/meta.json"
  make_worker d4 claude
  rm -f "$LAB/control.n"
  fo worker d4 --reason usage_limit
  assert_contains "$OUT" 'switched task=d4 from=claude to=codex:gpt-6.2-sol' 'gpt sol follows muse wonder'
  quota_fixture codex 0 0 > "$QUOTA/codex.json"
  make_worker d5 claude
  rm -f "$LAB/control.n"
  fo worker d5 --reason usage_limit
  assert_contains "$OUT" 'switched task=d5 from=claude to=kimi:kimi-code/k3.1-pro' 'kimi k3.1 pro is last'
  assert_equals 'd5 relaunch --harness kimi --model kimi-code/k3.1-pro --provider-failover' "$(relaunch_line 1)" 'kimi is named by its provider model'
  drop_runtimes
  pass 'default order: ordinary Claude moves to charlie, then gemini neon, muse wonder, gpt sol, and kimi k3.1 pro'
}

# Either declared account moves to the other one first, whichever order the
# accounts are listed in, so gmail -> charlie and charlie -> gmail both hold.
test_default_order_tries_the_other_claude_account_in_any_list_order() {
  default_order_lab
  rm -rf "$ACCTS/gmail"
  mkdir -p "$ACCTS/gmail"
  touch "$ACCTS/gmail/signed-in"
  quota_fixture claude 70 70 > "$ACCTS/gmail/quota.json"
  printf '%s\n' "$ACCTS/charlie" "$ACCTS/gmail" > "$LAB/config/claude-accounts"
  make_worker g1 claude "$ACCTS/gmail"
  fo worker g1 --reason usage_limit
  expect_code 0 "$RC" "gmail listed last: $OUT"
  assert_contains "$OUT" 'switched task=g1 from=claude@gmail to=claude@charlie' 'gmail moves to charlie listed before it'
  assert_not_contains "$OUT" 'runtime=agy:' 'no other runtime is weighed before charlie'
  printf '%s\n' "$ACCTS/gmail" "$ACCTS/charlie" > "$LAB/config/claude-accounts"
  make_worker g2 claude "$ACCTS/charlie"
  rm -f "$LAB/control.n"
  fo worker g2 --reason usage_limit
  expect_code 0 "$RC" "charlie listed last: $OUT"
  assert_contains "$OUT" 'switched task=g2 from=claude@charlie to=claude@gmail' 'charlie on the last account moves to gmail listed before it'
  assert_not_contains "$OUT" 'runtime=agy:' 'no other runtime is weighed before gmail'
  drop_runtimes
  pass 'default order: the agent on either Claude account, listed first or last, moves to the other account before any other runtime'
}

test_worker_skips_a_move_off_claude_that_fm_control_would_refuse() {
  default_order_lab
  quota_fixture claude 0 0 > "$ACCTS/charlie/quota.json"
  printf '0\n' > "$TMP_ROOT/tooling.rc"
  : > "$TMP_ROOT/tooling.log"
  make_worker t1 claude
  fo worker t1 --reason usage_limit
  expect_code 1 "$RC" "every move off Claude refused: $OUT"
  assert_contains "$OUT" 'candidate runtime=agy:gemini-4-neon-high skip=claude_tooling_blocks_leaving_claude' 'the claude-tooling refusal is disclosed per runtime'
  assert_contains "$OUT" 'candidate runtime=kimi:kimi-code/k3.1-pro skip=claude_tooling_blocks_leaving_claude' 'every non-Claude runtime is skipped'
  assert_contains "$OUT" 'none task=t1' 'nothing is relaunched'
  expect_code 0 "$(control_calls)" 'relaunches fm-control would refuse'
  assert_equals 1 "$(wc -l < "$TMP_ROOT/tooling.log" | tr -d ' ')" 'the check runs once per failover'
  assert_contains "$(cat "$TMP_ROOT/tooling.log")" "claude-tooling --worktree $TMP_ROOT/wt-t1" 'the check reads the task local copy'
  assert_not_contains "$(cat "$LAB/state/.failover-t1")" $'\tattempt\t' 'a refused move spends no attempt'
  printf '1\n' > "$TMP_ROOT/tooling.rc"
  make_worker t2 claude
  fo worker t2 --reason usage_limit
  assert_contains "$OUT" 'switched task=t2 from=claude to=agy:gemini-4-neon-high' 'an allowed move proceeds'
  rm -f "$TMP_ROOT/tooling.rc"
  drop_runtimes
  pass 'claude-tooling: a move off Claude that fm-control would refuse is skipped before any stop and spends no attempt'
}

test_secondmate_follows_the_same_order_on_its_pin() {
  local home="$TMP_ROOT/mate-home" pin before
  default_order_lab
  rm -rf "$home"
  mkdir -p "$home" "$LAB/config/secondmate-accounts/m1"
  pin="$LAB/config/secondmate-accounts/m1/claude-account"
  printf 'ordinary\n' > "$pin"
  before=$(cksum < "$pin")
  fm_write_secondmate_meta "$LAB/state/m1.meta" "$home" '' alpha claude
  printf 'done: answered the last request [at=1]\n' > "$LAB/state/m1.status"
  fo worker m1 --reason usage_limit
  expect_code 0 "$RC" "a usage-limited second mate: $OUT"
  assert_contains "$OUT" 'switched task=m1 from=claude to=claude@charlie' 'a mate on its ordinary pin moves to charlie first'
  assert_equals "m1 relaunch --harness claude --account $ACCTS/charlie --provider-failover" "$(relaunch_line 1)" 'the mate is relaunched with a one-launch account'
  assert_contains "$(sed -n '6,$p' "$LAB/control.argv.1")" 'Re-read your charter' 'the note speaks to a second mate'
  assert_equals "$before" "$(cksum < "$pin")" 'the mate pin file is never edited'

  # Charlie at its limit: muse and kimi are not second-mate runtimes.
  quota_fixture claude 0 0 > "$ACCTS/charlie/quota.json"
  quota_fixture agy 0 0 | jq '.providers[0].quotaSemantics.effectiveAvailability[0].scope = "model:gemini-4-neon-high"' > "$QUOTA/agy.json"
  rm -f "$LAB/control.n" "$LAB/state/.failover-m1"
  fo worker m1 --reason usage_limit
  expect_code 0 "$RC" "a mate past charlie: $OUT"
  assert_contains "$OUT" 'candidate runtime=muse:muse-wonder-1.0 skip=not_verified_for_secondmate' 'muse is skipped for a mate'
  assert_contains "$OUT" 'switched task=m1 from=claude to=codex:gpt-6.2-sol' 'the mate continues to gpt sol'
  assert_equals "$before" "$(cksum < "$pin")" 'the mate pin file is still unchanged'

  # With codex exhausted too, kimi is also skipped for a second mate.
  quota_fixture codex 0 0 > "$QUOTA/codex.json"
  rm -f "$LAB/control.n" "$LAB/state/.failover-m1"
  fo worker m1 --reason usage_limit
  expect_code 1 "$RC" "with codex exhausted, kimi is not verified for secondmate: $OUT"
  assert_contains "$OUT" 'candidate runtime=kimi:kimi-code/k3.1-pro skip=not_verified_for_secondmate' 'kimi is skipped for a mate'
  drop_runtimes
  pass 'secondmate: the same order, charlie first on a one-launch account, its pin file untouched, mate-unverified runtimes skipped'
}

test_worker_relaunch_launch_screen_is_not_switched() {
  # A changed screen alone is not a started session: boot to an auto-wait
  # footer, boot to an empty screen, and a changing boot spinner all stay
  # relaunched and waiting, never switched.
  reset_lab
  rm -f "$SCREENS"/*
  make_worker w9 claude
  printf '%s\n' '⠋ Loading the new session' > "$SCREENS/w9.screen"
  printf '%s\n' 'Read the brief and started on the parser.' '' '❯ ' "You've hit your usage limit. Continuing automatically at 5pm" > "$SCREENS/w9.later"
  ( until [ -e "$LAB/control.n" ]; do sleep 0.2; done; sleep 1; cp "$SCREENS/w9.later" "$SCREENS/w9.screen" ) &
  local swap=$!
  FM_FAILOVER_SETTLE_SECS=12 FM_FAILOVER_SETTLE_POLL=1 fo worker w9 --reason rate_limit
  kill "$swap" 2>/dev/null || true
  wait "$swap" 2>/dev/null || true
  expect_code 0 "$RC" "a relaunch onto an auto-wait footer is a runtime change: $OUT"
  assert_contains "$OUT" 'relaunched task=w9 from=claude to=codex reason=rate_limit waiting=usage-limit' 'an auto-wait footer waits as usage-limit'
  assert_not_contains "$OUT" 'switched task=w9' 'an auto-wait footer is not reported as switched'
  expect_code 1 "$(control_calls)" 'no second runtime is tried for an auto-wait session'

  reset_lab
  rm -f "$SCREENS"/*
  make_worker w9 claude
  printf '%s\n' '⠋ Loading the new session' > "$SCREENS/w9.screen"
  ( until [ -e "$LAB/control.n" ]; do sleep 0.2; done; sleep 1; : > "$SCREENS/w9.screen" ) &
  swap=$!
  FM_FAILOVER_SETTLE_SECS=12 FM_FAILOVER_SETTLE_POLL=1 fo worker w9 --reason rate_limit
  kill "$swap" 2>/dev/null || true
  wait "$swap" 2>/dev/null || true
  expect_code 0 "$RC" "a relaunch onto an empty screen is a runtime change: $OUT"
  assert_contains "$OUT" 'relaunched task=w9 from=claude to=codex reason=rate_limit waiting=launch_screen' 'an empty screen waits on its launch screen'
  assert_not_contains "$OUT" 'switched task=w9' 'an empty screen is not reported as switched'

  reset_lab
  rm -f "$SCREENS"/*
  make_worker w9 claude
  printf '%s\n' '⠋ Loading the new session' > "$SCREENS/w9.screen"
  printf '%s\n' '⠋ Loading the new session' > "$SCREENS/w9.a"
  printf '%s\n' '⠙ Loading the new session' > "$SCREENS/w9.b"
  ( until [ -e "$LAB/control.n" ]; do sleep 0.2; done
    i=0; while [ "$i" -lt 30 ]; do cp "$SCREENS/w9.b" "$SCREENS/w9.screen"; sleep 0.4; cp "$SCREENS/w9.a" "$SCREENS/w9.screen"; sleep 0.4; i=$((i + 1)); done ) &
  swap=$!
  FM_FAILOVER_SETTLE_SECS=12 FM_FAILOVER_SETTLE_POLL=1 fo worker w9 --reason rate_limit
  kill "$swap" 2>/dev/null || true
  wait "$swap" 2>/dev/null || true
  expect_code 0 "$RC" "a relaunch onto a changing spinner is a runtime change: $OUT"
  assert_contains "$OUT" 'relaunched task=w9 from=claude to=codex reason=rate_limit waiting=launch_screen' 'a changing spinner waits on its launch screen'
  assert_not_contains "$OUT" 'switched task=w9' 'a changing spinner is not reported as switched'

  # A usage-limit picker waits as usage-limit, so its relays never tell a
  # person to answer that prompt.
  reset_lab
  rm -f "$SCREENS"/*
  make_worker w9 claude
  cat > "$SCREENS/w9.screen" <<'SCREEN'
You've hit your usage limit.

❯ 1. Wait until reset
  2. Switch accounts

Enter to confirm · Esc to cancel
SCREEN
  FM_FAILOVER_SETTLE_SECS=8 FM_FAILOVER_SETTLE_POLL=1 fo worker w9 --reason rate_limit
  expect_code 0 "$RC" "a relaunch onto a usage-limit picker is a runtime change: $OUT"
  assert_contains "$OUT" 'relaunched task=w9 from=claude to=codex reason=rate_limit waiting=usage-limit' 'a usage-limit picker waits as usage-limit'
  assert_not_contains "$OUT" 'switched task=w9' 'a usage-limit picker is not reported as switched'

  # A session that moves past its boot frame to its composer is switched.
  reset_lab
  rm -f "$SCREENS"/*
  make_worker w9 claude
  printf '%s\n' '⠋ Loading the new session' > "$SCREENS/w9.screen"
  printf '%s\n' 'Finished working on the parser.' 'The spinner glyph ⠋ is transcript content.' '' '❯ ' '  ? for shortcuts' > "$SCREENS/w9.later"
  ( until [ -e "$LAB/control.n" ]; do sleep 0.2; done; sleep 1; cp "$SCREENS/w9.later" "$SCREENS/w9.screen" ) &
  swap=$!
  FM_FAILOVER_SETTLE_SECS=12 FM_FAILOVER_SETTLE_POLL=1 fo worker w9 --reason rate_limit
  kill "$swap" 2>/dev/null || true
  wait "$swap" 2>/dev/null || true
  expect_code 0 "$RC" "a relaunch that reaches its composer: $OUT"
  assert_equals 'switched task=w9 from=claude to=codex reason=rate_limit' "$(printf '%s\n' "$OUT" | tail -n 1)" 'a session past its launch screen is switched'
  reset_lab
  rm -f "$SCREENS"/*
  make_worker w9 claude
  FM_FAILOVER_SETTLE_SECS=12 FM_FAILOVER_SETTLE_POLL=1 fo worker w9 --reason rate_limit
  expect_code 0 "$RC" "an unreadable replacement is still a runtime change: $OUT"
  assert_contains "$OUT" 'relaunched task=w9 from=claude to=codex reason=rate_limit launch=unverified' 'failed captures never prove startup'
  assert_not_contains "$OUT" 'switched task=w9' 'an unreadable replacement is not switched'

  reset_lab
  make_worker w9 claude
  FM_TEST_CONTROL_PUBLISH_GEN=s2.w9 FM_TEST_CONTROL_PUBLISH_HARNESS=codex FM_TEST_CONTROL_DELAY=15 FM_FAILOVER_DEADLINE=$(( $(date +%s) + 15 )) FM_FAILOVER_MIN_RELAUNCH_SECS=1 FM_FAILOVER_SETTLE_SECS=12 fo worker w9 --reason rate_limit
  expect_code 0 "$RC" "a replacement published at the deadline: $OUT"
  assert_contains "$OUT" 'relaunched task=w9 from=claude to=codex reason=rate_limit launch=unverified' 'an exhausted reading budget never proves startup'
  assert_not_contains "$OUT" 'switched task=w9' 'a deadline-limited replacement is not switched'
  rm -f "$SCREENS"/*
  pass 'worker relaunch: an auto-wait footer, an empty screen, a changing spinner, and a usage-limit picker are relaunched not switched; a session that reaches its composer is switched'
}


test_watcher_preserves_complete_failover_result() {
  local id label state result expected rc report
  id=$(printf '%064d' 1)
  label=$(printf '%060d' 2)
  for state in waiting=usage-limit waiting=launch_screen launch=unverified waiting=trust; do
    reset_lab
    make_worker "$id" claude
    result="relaunched task=$id from=$label to=$label reason=rate_limit $state"
    case "$state" in
      waiting=usage-limit) expected='do not type into that usage-limit pane' ;;
      waiting=trust) expected='answer the prompt in its terminal' ;;
      *) expected='check its terminal' ;;
    esac
    rc=0
    bash -c '
      . "$1/bin/fm-watch.sh"
      result=$3
      bash() {
        if [ "${1:-}" = "$SCRIPT_DIR/fm-failover.sh" ]; then
          printf "%s\n" "$result"
        else
          command bash "$@"
        fi
      }
      wake() { :; }
      provider_failover_check test:worker "$2" ship "API Error: 429 rate limit" frame
    ' _ "$ROOT" "$id" "$result" || rc=$?
    expect_code 0 "$rc" "watcher accepted the $state result"
    report=$(cat "$LAB/state/.wake-queue")
    assert_contains "$report" "$expected" "watcher classification uses the complete $state result"
    if [ "$state" != waiting=trust ]; then
      assert_not_contains "$report" 'answer the prompt' "watcher never invents a prompt for $state"
    fi
  done
  pass 'watcher classifies complete failover protocol lines before shortening detail'
}


test_structured_launch_spinners() {
  local row composer swap
  for row in '• Working (6s • esc to interrupt)' '✶ Cogitating… (2m 14s · ↓ 3.1k tokens · esc to interrupt)' '⣾ 11s' '○ Contemplificating… esc to interrupt • 2s • ↓ 41' '✶ Cogitating…'; do
    for composer in yes no; do
      reset_lab
      rm -f "$SCREENS"/*
      make_worker spinner claude
      printf '%s\n' '⠋ Loading the new session' > "$SCREENS/spinner.screen"
      printf '%s\n' "$row" > "$SCREENS/spinner.later"
      [ "$composer" = no ] || printf '\n❯ \n' >> "$SCREENS/spinner.later"
      ( until [ -e "$LAB/control.n" ]; do sleep 0.2; done; sleep 1; cp "$SCREENS/spinner.later" "$SCREENS/spinner.screen" ) &
      swap=$!
      FM_FAILOVER_SETTLE_SECS=12 FM_FAILOVER_SETTLE_POLL=1 fo worker spinner --reason rate_limit
      kill "$swap" 2>/dev/null || true
      wait "$swap" 2>/dev/null || true
      expect_code 0 "$RC" "spinner $row with composer=$composer: $OUT"
      assert_contains "$OUT" 'waiting=launch_screen' 'a structured spinner remains at launch'
      assert_not_contains "$OUT" 'switched task=spinner' 'neither composer nor stable-screen acceptance bypasses a spinner'
    done
  done
  reset_lab
  rm -f "$SCREENS"/*
  make_worker prose claude
  printf '%s\n' 'Finished working on the parser.' 'The status read • Working (6s • esc to interrupt).' 'The spinner glyph ⠋ is transcript content.' '' '❯ ' > "$SCREENS/prose.screen"
  FM_FAILOVER_SETTLE_SECS=12 FM_FAILOVER_SETTLE_POLL=1 fo worker prose --reason rate_limit
  expect_code 0 "$RC" "ordinary transcript above the composer: $OUT"
  assert_contains "$OUT" 'switched task=prose' 'ordinary transcript is not a structured status row'
  pass 'structured spinners block both acceptance paths while ordinary prose permits startup'
}

test_grok_launch_usage_picker() {
  reset_lab
  rm -f "$SCREENS"/*
  make_worker grok-limit claude
  ln -sf "$FAKEBIN/codex" "$FAKEBIN/grok"
  printf 'grok\n' > "$LAB/config/failover-order"
  cat > "$SCREENS/grok-limit.screen" <<'SCREEN'
  ┃
  ┃  You hit your weekly limit.
  ┃
  ┃  1 (○) Buy more credits  Purchase credits to keep using Grok Build
  ┃  2 (○) Try Again         Resubmit the last prompt once you have usage again
  ┃
  ┃  ↑/↓ navigate · y copy                                                  Enter:submit
  ┃

  Tab:next answer  │  Esc:scrollback  │  Shift+x:dismiss
SCREEN
  FM_FAILOVER_SETTLE_SECS=12 FM_FAILOVER_SETTLE_POLL=1 fo worker grok-limit --reason rate_limit
  expect_code 0 "$RC" "a Grok weekly-limit replacement: $OUT"
  assert_contains "$OUT" 'to=grok reason=rate_limit waiting=usage-limit' 'the recorded Grok picker uses the shared usage-limit protocol'
  assert_not_contains "$OUT" 'switched task=grok-limit' 'a Grok picker does not prove startup'
  pass 'Grok weekly-limit launch emits the usage-limit token understood by both watchers'
}

test_replacement_refusal_survives_failover() {
  reset_lab
  rm -f "$SCREENS"/*
  make_worker fresh codex
  mkdir -p "$ACCTS/replacement"
  touch "$ACCTS/replacement/signed-in"
  quota_fixture claude 80 70 > "$ACCTS/replacement/quota.json"
  printf '%s\n' "$ACCTS/replacement" > "$LAB/config/claude-accounts"
  printf 'claude@%s\n' "$ACCTS/replacement" > "$LAB/config/failover-order"
  printf '%s\n' 'The replacement read the brief.' '' '❯ ' > "$SCREENS/fresh.screen"
  stop_failure_turn fresh "$(payload rate_limit)"
  FM_TEST_REPLACEMENT_REFUSAL=1 FM_TEST_CONTROL_PUBLISH_GEN=s2.fresh FM_TEST_CONTROL_PUBLISH_HARNESS=claude FM_FAILOVER_SETTLE_SECS=12 FM_FAILOVER_SETTLE_POLL=1 fo worker fresh
  expect_code 0 "$RC" "a replacement that publishes a record-only refusal: $OUT"
  assert_contains "$OUT" 'switched task=fresh' 'the replacement reached its composer'
  record_class fresh
  expect_code 0 "$RC" 'the replacement refusal remains readable'
  assert_equals billing "$OUT" 'the current replacement billing refusal survives settle cleanup'

  captain_world
  printf 'v1\t%s\trate_limit\tclaude-hook\t-\told\n' "$(date +%s)" > "$LAB/state/captain.provider-error"
  FM_TEST_REPLACEMENT_REFUSAL=1 fo captain --reason rate_limit
  expect_code 0 "$RC" "a primary replacement that publishes a fresh refusal: $OUT"
  record_class captain
  expect_code 0 "$RC" 'the primary replacement refusal remains readable'
  assert_equals billing "$OUT" 'handoff cleanup preserves the primary replacement refusal'
  unset FM_FAILOVER_TEST_LOCK_OWNER FM_FAILOVER_TEST_HARNESS
  pass 'worker and primary failover retire old refusals before publication and preserve replacement refusals'
}

test_worker_unresponsive_backend_is_bounded() {
  reset_lab
  make_worker timeout claude
  # The settle contract requires unverified when no observation completes.
  # A real stopped tmux server must not retain a pipe that defeats the bound.
  python3 - "$ROOT" "$LAB" "$TMP_ROOT" <<'PY' || fail 'unresponsive backend exceeded the settle bound'
import os, pathlib, signal, subprocess, sys

root, home, scratch = map(pathlib.Path, sys.argv[1:])
lab = scratch / 'timeout-lab'
server = None
worker = None

def lab_command(*args):
    return subprocess.run(
        ['bash', str(root / 'bin/fm-lab-home.sh'), *map(str, args)],
        check=True, capture_output=True, text=True, timeout=10).stdout.strip()

def tmux(*args):
    return lab_command('tmux', lab, *args)

try:
    lab_command('create', lab)
    tmux('new-session', '-d', '-s', 'fm-lab-timeout', 'sleep 120')
    server = int(tmux('display-message', '-p', '#{pid}'))
    socket = tmux('display-message', '-p', '#{socket_path}')
    meta = home / 'state/timeout.meta'
    meta.write_text(meta.read_text().replace('window=fm:fm-timeout', 'window=fm-lab-timeout:0'))
    control = scratch / 'pause-control'
    control.write_text('#!/usr/bin/env bash\n'
                       'bash "$FM_FAILOVER_TEST_BIN/fm-control.sh" "$@" || exit $?\n'
                       'kill -STOP "$FM_TEST_TMUX_SERVER_PID"\n')
    control.chmod(0o700)
    env = os.environ.copy()
    env.pop('FM_FAILOVER_TEST_SCREENS', None)
    env.update(TMUX=f'{socket},{server},0', FM_CONTROL_BIN=str(control),
               FM_TEST_TMUX_SERVER_PID=str(server), FM_FAILOVER_SETTLE_SECS='4',
               FM_FAILOVER_SETTLE_POLL='1')
    output = scratch / 'timeout-output'
    with output.open('w') as log:
        worker = subprocess.Popen(
            ['bash', str(root / 'bin/fm-failover.sh'), 'worker', 'timeout', '--reason', 'rate_limit'],
            env=env, stdout=log, stderr=subprocess.STDOUT)
        worker.wait(timeout=15)
    assert worker.returncode == 0, output.read_text()
    result = output.read_text()
    assert 'relaunched task=timeout from=claude to=codex reason=rate_limit launch=unverified' in result, result
    assert 'switched task=' not in result, result
finally:
    if server is not None:
        os.kill(server, signal.SIGCONT)
    if worker is not None and worker.poll() is None:
        try:
            worker.wait(timeout=10)
        except subprocess.TimeoutExpired:
            worker.kill()
            worker.wait()
    if server is not None:
        tmux('kill-server')
    lab_command('teardown', lab)
PY
  pass 'an unresponsive tmux backend returns unverified within the settle bound'
}

if [ "$#" -gt 0 ]; then
  fm_test_run "$@"
  exit
fi

fm_test_run \
  test_worker_unresponsive_backend_is_bounded \
  test_structured_launch_spinners \
  test_grok_launch_usage_picker \
  test_replacement_refusal_survives_failover \
  test_refusal_detector \
  test_stop_failure_record \
  test_worker_429_moves_to_the_next_runtime \
  test_worker_billing_moves_past_its_own_runtime \
  test_worker_stall_check_classes \
  test_worker_walks_the_order \
  test_worker_candidates_and_skips \
  test_captain_429_and_billing_start_a_successor \
  test_captain_hook_429_and_billing_start_a_successor \
  test_preflight_night_plan \
  test_watcher_moves_an_idle_refused_ship_in_one_poll \
  test_watcher_moves_an_idle_refused_secondmate_from_its_hook_record \
  test_watcher_moves_a_secondmate_on_a_bare_usage_limit_menu \
  test_watcher_moves_an_idle_refused_captain_in_one_poll \
  test_watcher_moves_a_refused_captain_in_a_poll_with_a_due_p0_alarm \
  test_watch_bounds_stay_inside_the_stale_grace \
  test_worker_account_identity_is_its_config_root \
  test_default_order_prefers_another_claude_account \
  test_default_order_tries_the_other_claude_account_in_any_list_order \
  test_worker_skips_a_move_off_claude_that_fm_control_would_refuse \
  test_secondmate_follows_the_same_order_on_its_pin \
  test_worker_relaunch_launch_screen_is_not_switched \
  test_watcher_preserves_complete_failover_result
