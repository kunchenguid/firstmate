#!/usr/bin/env bash
# Behavior tests for bin/fm-dispatch-resolve.sh.
#
# Drives the public argv and environment interface with a fake curl on PATH
# that records argv, the request body it read from stdin, and the header it
# read from file descriptor 3, and answers with a canned provider response.
# A fake quota-axi serves the selected schema-5 fixture. A fake security and a
# fake uname stand in for the macOS Keychain, so no case reads the real one.
# No case touches the network, and the absent-key case proves the tool makes
# no call at all.
set -u
# Each case supplies its own provider settings and credentials. Inherited keys
# would override .env fixtures and invalidate absent-key and Keychain cases.
unset TYPESAFE_BASE TYPESAFE_API_KEY OPENROUTER_API_KEY OPENAI_API_KEY \
  FM_DISPATCH_API_KEY FM_DISPATCH_PROVIDER FM_DISPATCH_MODEL FM_DISPATCH_BASE_URL

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TOOL="$ROOT/bin/fm-dispatch-resolve.sh"
TMP_ROOT=$(fm_test_tmproot fm-dispatch-resolve)
HOME_DIR="$TMP_ROOT/home"
FAKEBIN=$(fm_fakebin "$TMP_ROOT")
NO_CURL_BIN="$TMP_ROOT/no-curl-bin"
NO_SECURITY_BIN="$TMP_ROOT/no-security-bin"
NO_JQ_BIN="$TMP_ROOT/no-jq-bin"
LOG="$TMP_ROOT/log"
BRIEF="$TMP_ROOT/brief.md"
BASE_RULES="$TMP_ROOT/rules.json"
RULES="$HOME_DIR/config/crew-dispatch.json"
QUOTA="$TMP_ROOT/quota.json"
BASE_PATH=$PATH
mkdir -p "$HOME_DIR/config" "$LOG" "$NO_CURL_BIN" "$NO_SECURITY_BIN" "$NO_JQ_BIN"
for command_name in bash chmod cp dirname jq mktemp rm; do
  ln -s "$(command -v "$command_name")" "$NO_CURL_BIN/$command_name"
  ln -s "$(command -v "$command_name")" "$NO_SECURITY_BIN/$command_name"
done
# The minimal PATHs that simulate one missing command: no security, or no jq.
# Both keep the fake macOS uname, and the no-jq one keeps the fake security.
for command_name in bash chmod cp dirname mktemp rm; do
  ln -s "$(command -v "$command_name")" "$NO_JQ_BIN/$command_name"
done
ln -s "$FAKEBIN/uname" "$NO_SECURITY_BIN/uname"
ln -s "$FAKEBIN/uname" "$NO_JQ_BIN/uname"
ln -s "$FAKEBIN/security" "$NO_JQ_BIN/security"

cat > "$BRIEF" <<'MD'
# Task
Fix the off-by-one in the pager: root cause is the `<=` on line 40 of pager.sh, expected behavior is one page per call.
MD

cat > "$BASE_RULES" <<'JSON'
{
  "rules": [
    {
      "when": "New feature work on the app.",
      "floor": { "scope": "model:fable", "min_percent": 20, "provider": "claude" },
      "use": { "harness": "claude", "model": "fable", "effort": "xhigh" },
      "why": "SECRET-WHY-TEXT feature work wants the strongest model"
    },
    {
      "when": "The task generates images.",
      "use": [
        { "harness": "pi", "model": "openai-codex/gpt-5.6-sol", "provider": "codex" },
        { "harness": "codex", "model": "gpt-5.6-sol", "floor": { "scope": "all_models", "min_percent": 50 } }
      ]
    },
    {
      "when": "Genuinely very difficult design or planning work.",
      "approval": "captain",
      "use": { "harness": "claude", "model": "fable", "effort": "xhigh" }
    },
    {
      "when": "A simple bug fix with a stated root cause.",
      "use": [
        { "harness": "claude", "model": "sonnet", "effort": "high" },
        { "harness": "cursor", "model": "cursor-grok-4.6-medium" },
        { "harness": "kimi", "model": "kimi-code/k3" }
      ]
    }
  ],
  "default": [
    { "harness": "claude", "model": "opus" },
    { "harness": "cursor", "model": "cursor-grok-4.6-high" }
  ]
}
JSON
cp "$BASE_RULES" "$RULES"

write_quota() {  # <path> <cursor spendPriority> [<claude all_models spendPriority>]
  local path=$1 cursor=$2 claude=${3:--0.4627}
  cat > "$path" <<JSON
{
  "generatedAt": "2030-01-01T00:00:00Z",
  "schemaVersion": 5,
  "providers": [
    { "provider": "claude", "state": { "status": "fresh" }, "quotaSemantics": { "status": "known", "effectiveAvailability": [
      { "scope": "all_models", "status": "known", "effectivePercentRemaining": 79, "runway": { "status": "projected_exhaustion" }, "selection": { "spendPriority": $claude } },
      { "scope": "model:fable", "status": "known", "effectivePercentRemaining": 15, "runway": { "status": "projected_exhaustion" }, "selection": { "spendPriority": -0.79 } } ] } },
    { "provider": "codex", "state": { "status": "fresh" }, "quotaSemantics": { "status": "known", "effectiveAvailability": [
      { "scope": "all_models", "status": "known", "effectivePercentRemaining": 31, "runway": { "status": "projected_exhaustion" }, "selection": { "spendPriority": -0.1649 } } ] } },
    { "provider": "cursor", "state": { "status": "fresh" }, "quotaSemantics": { "status": "known", "effectiveAvailability": [
      { "scope": "all_models", "status": "known", "effectivePercentRemaining": 91, "runway": { "status": "through_reset" }, "selection": { "spendPriority": $cursor } } ] } },
    { "provider": "agy", "state": { "status": "fresh" }, "quotaSemantics": { "status": "known", "effectiveAvailability": [
      { "scope": "all_models", "status": "known", "effectivePercentRemaining": 64, "runway": { "status": "through_reset" }, "selection": { "spendPriority": 0.4 } } ] } },
    { "provider": "google", "state": { "status": "fresh" }, "quotaSemantics": { "status": "known", "effectiveAvailability": [
      { "scope": "all_models", "status": "known", "effectivePercentRemaining": 72, "runway": { "status": "through_reset" }, "selection": { "spendPriority": 0.3 } } ] } },
    { "provider": "kimi", "state": { "status": "unknown" }, "quotaSemantics": { "status": "unknown", "effectiveAvailability": [] } }
  ]
}
JSON
}
write_quota "$QUOTA" 0.7597

write_response() {  # <path> <choice> <confidence>
  cat > "$1" <<JSON
{ "model": "jev-1.13.0",
  "answers": { "rule": { "type": "choice", "choice": "$2", "confidence": $3,
    "probabilities": { "rule_1": 0.01, "rule_2": 0.01, "rule_3": 0.01, "rule_4": 0.96, "default": 0.01 } } },
  "usage": { "input_tokens": 812, "output_tokens": 60 } }
JSON
}

cat > "$FAKEBIN/curl" <<'SH'
#!/usr/bin/env bash
# Fake curl: records argv (minus the -o target), the stdin body, and the header
# read from fd 3, then answers with FAKE_CURL_RESPONSE and FAKE_CURL_HTTP.
set -u
if [ -n "${TYPESAFE_API_KEY+x}" ] || [ -n "${TYPESAFE_API_KEY_PRIVATE+x}" ] ||
  [ -n "${OPENROUTER_API_KEY+x}" ] || [ -n "${OPENROUTER_API_KEY_PRIVATE+x}" ] ||
  [ -n "${OPENAI_API_KEY+x}" ] || [ -n "${OPENAI_API_KEY_PRIVATE+x}" ] ||
  [ -n "${FM_DISPATCH_API_KEY+x}" ] || [ -n "${DISPATCH_API_KEY_PRIVATE+x}" ] ||
  [ -n "${KEY_PRIVATE+x}" ]; then
  printf 'curl:secret-present\n' >> "${CHILD_ENV_LOG:?}"
else
  printf 'curl:clean\n' >> "${CHILD_ENV_LOG:?}"
fi
# With a canary file named, also look for the canary's VALUE in this process's
# environment and in the directories the test lists, where the tool's own
# files live while the request is in flight.
if [ -n "${FAKE_CANARY_FILE:-}" ]; then
  canary=$(cat "$FAKE_CANARY_FILE")
  env | grep -qF -- "$canary" && printf 'curl:canary-in-env\n' >> "${CHILD_ENV_LOG:?}"
  for dir in ${FAKE_CANARY_DIRS:-}; do
    grep -rqF -- "$canary" "$dir" 2>/dev/null && printf 'curl:canary-in-file\n' >> "${CHILD_ENV_LOG:?}"
  done
fi
out=''
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift 2 ;;
    *) printf '%s\n' "$1" >> "${FAKE_CURL_LOG:?}/argv"; shift ;;
  esac
done
cat > "$FAKE_CURL_LOG/body"
cat /dev/fd/3 > "$FAKE_CURL_LOG/header" 2>/dev/null || printf 'fd3 unreadable\n' > "$FAKE_CURL_LOG/header"
if [ -n "${FAKE_CURL_MUTATE_SOURCE:-}" ]; then
  cp "$FAKE_CURL_MUTATE_SOURCE" "${FAKE_CURL_MUTATE_TARGET:?}"
fi
if [ "${FAKE_CURL_FAIL:-0}" = 1 ]; then
  exit 7
fi
cp "${FAKE_CURL_RESPONSE:?}" "$out"
printf '%s' "${FAKE_CURL_HTTP:-200}"
SH
chmod +x "$FAKEBIN/curl"

cat > "$FAKEBIN/quota-axi" <<'SH'
#!/usr/bin/env bash
set -u
if [ -n "${TYPESAFE_API_KEY+x}" ] || [ -n "${TYPESAFE_API_KEY_PRIVATE+x}" ] ||
  [ -n "${OPENROUTER_API_KEY+x}" ] || [ -n "${OPENROUTER_API_KEY_PRIVATE+x}" ] ||
  [ -n "${OPENAI_API_KEY+x}" ] || [ -n "${OPENAI_API_KEY_PRIVATE+x}" ] ||
  [ -n "${FM_DISPATCH_API_KEY+x}" ] || [ -n "${DISPATCH_API_KEY_PRIVATE+x}" ] ||
  [ -n "${KEY_PRIVATE+x}" ]; then
  printf 'quota-axi:secret-present\n' >> "${CHILD_ENV_LOG:?}"
else
  printf 'quota-axi:clean\n' >> "${CHILD_ENV_LOG:?}"
fi
if [ -n "${FAKE_CANARY_FILE:-}" ] && env | grep -qF -- "$(cat "$FAKE_CANARY_FILE")"; then
  printf 'quota-axi:canary-in-env\n' >> "${CHILD_ENV_LOG:?}"
fi
printf '%s\n' "$*" >> "${QUOTA_AXI_CALLS:?}"
# A per-account read (bin/fm-account-quota-lib.sh) answers from the selected
# root's own quota.json, the way the real --profile-only read answers from that
# root's credential file; a root with no file cannot be read.
case "$*" in
  *--profile-only*)
    case "$*" in *"--provider codex"*) root=${CODEX_HOME:-} ;; *) root=${CLAUDE_CONFIG_DIR:-} ;; esac
    printf '%s %s\n' "$root" "$*" >> "${QUOTA_AXI_ROOT_CALLS:?}"
    [ -f "$root/quota.json" ] || exit 1
    cat "$root/quota.json"
    exit 0 ;;
esac
[ "${FAKE_QUOTA_FAIL:-0}" = 1 ] && exit 1
[ "${1:-}" = --json ] || exit 2
cat "${QUOTA_AXI_FIXTURE:?}"
SH
chmod +x "$FAKEBIN/quota-axi"

cat > "$FAKEBIN/security" <<'SH'
#!/usr/bin/env bash
# Fake security: the Keychain stand-in. It answers only an exact
# `find-generic-password -s <service> [-a <account>] -w` query, from the item
# file FAKE_SECURITY_STORE/<service>, and records argv and whether a key
# variable reached its environment. FAKE_SECURITY_EXIT fails the query after
# printing the item to stdout and stderr as a decoy, and FAKE_SECURITY_HANG
# names a file to receive its pid before it stops answering.
set -u
printf '%s\n' "$*" >> "${FAKE_SECURITY_LOG:?}"
if [ -n "${TYPESAFE_API_KEY+x}" ] || [ -n "${TYPESAFE_API_KEY_PRIVATE+x}" ] ||
  [ -n "${OPENROUTER_API_KEY+x}" ] || [ -n "${OPENROUTER_API_KEY_PRIVATE+x}" ]; then
  printf 'security:secret-present\n' >> "${CHILD_ENV_LOG:?}"
else
  printf 'security:clean\n' >> "${CHILD_ENV_LOG:?}"
fi
[ "${1:-}" = find-generic-password ] || exit 2
shift
service='' wants_password=0
while [ $# -gt 0 ]; do
  case "$1" in
    -s) [ $# -ge 2 ] || exit 2; service=$2; shift 2 ;;
    -a) { [ $# -ge 2 ] && [ -n "$2" ]; } || exit 2; shift 2 ;;
    -w) wants_password=1; shift ;;
    *) exit 2 ;;
  esac
done
[ -n "$service" ] && [ "$wants_password" = 1 ] || exit 2
if [ -n "${FAKE_SECURITY_HANG:-}" ]; then
  printf '%s\n' "$$" > "$FAKE_SECURITY_HANG"
  exec sleep 60
fi
item="${FAKE_SECURITY_STORE:?}/$service"
if [ -n "${FAKE_SECURITY_EXIT:-}" ]; then
  if [ -r "$item" ]; then
    cat "$item"
    printf 'security: could not use the item holding %s\n' "$(cat "$item")" >&2
  fi
  exit "$FAKE_SECURITY_EXIT"
fi
[ -r "$item" ] || exit 44
cat "$item"
SH
chmod +x "$FAKEBIN/security"

cat > "$FAKEBIN/uname" <<'SH'
#!/usr/bin/env bash
# Fake uname: the host is macOS unless FAKE_UNAME names another system.
printf '%s\n' "${FAKE_UNAME:-Darwin}"
SH
chmod +x "$FAKEBIN/uname"

cat > "$FAKEBIN/fake-selector" <<'SH'
#!/usr/bin/env bash
# Fake rule selector: records its argv, then prints the file FAKE_SELECTOR_OUT
# names and exits FAKE_SELECTOR_EXIT, so a case can serve an answer,
# a wait, a malformed answer, or a failing command.
set -u
printf '%s\n' "$*" >> "${FAKE_SELECTOR_LOG:?}"
[ -n "${FAKE_SELECTOR_OUT:-}" ] && cat "$FAKE_SELECTOR_OUT"
exit "${FAKE_SELECTOR_EXIT:-0}"
SH
chmod +x "$FAKEBIN/fake-selector"

cat > "$FAKEBIN/hanging-selector" <<'SH'
#!/usr/bin/env bash
# Fake selector that never answers: only the bound ends it.
exec sleep 30
SH
chmod +x "$FAKEBIN/hanging-selector"

RESPONSE="$TMP_ROOT/response.json"
export FAKE_CURL_LOG="$LOG" FAKE_CURL_RESPONSE="$RESPONSE" QUOTA_AXI_CALLS="$LOG/quota-axi.calls" QUOTA_AXI_ROOT_CALLS="$LOG/quota-axi.roots" QUOTA_AXI_FIXTURE="$QUOTA" CHILD_ENV_LOG="$LOG/child-env" FAKE_SECURITY_LOG="$LOG/security.argv" FAKE_SELECTOR_LOG="$LOG/selector.argv"

reset_log() {
  rm -rf "$LOG"
  mkdir -p "$LOG"
}

# run <exit-var> <out-var> <err-var> [args...]: the tool with fakebin first on
# PATH and an isolated FM_HOME; TYPESAFE_API_KEY comes from the caller's env.
run() {
  local __exit=$1 __out=$2 __err=$3 _out _code
  shift 3
  _out=$(PATH="$FAKEBIN:$BASE_PATH" FM_HOME="$HOME_DIR" "$TOOL" "$@" 2> "$TMP_ROOT/stderr")
  _code=$?
  printf -v "$__exit" '%s' "$_code"
  printf -v "$__out" '%s' "$_out"
  printf -v "$__err" '%s' "$(cat "$TMP_ROOT/stderr")"
}

run_without_curl() {
  local __exit=$1 __out=$2 __err=$3 _out _code
  shift 3
  _out=$(PATH="$NO_CURL_BIN" FM_HOME="$HOME_DIR" TYPESAFE_API_KEY="$KEY" "$TOOL" "$@" 2> "$TMP_ROOT/stderr")
  _code=$?
  printf -v "$__exit" '%s' "$_code"
  printf -v "$__out" '%s' "$_out"
  printf -v "$__err" '%s' "$(cat "$TMP_ROOT/stderr")"
}

# run_on_path <path> <exit-var> <out-var> <err-var> [args...]: the tool on a
# caller-built PATH, for the cases that simulate a missing command.
run_on_path() {
  local __path=$1 __exit=$2 __out=$3 __err=$4 _out _code
  shift 4
  _out=$(PATH="$__path" FM_HOME="$HOME_DIR" "$TOOL" "$@" 2> "$TMP_ROOT/stderr")
  _code=$?
  printf -v "$__exit" '%s' "$_code"
  printf -v "$__out" '%s' "$_out"
  printf -v "$__err" '%s' "$(cat "$TMP_ROOT/stderr")"
}

KEY='test-key-9f1c2d3e-never-on-argv'
code='' out='' err=''

# --- preferred family: public resolution across accounts of one family -----
test_preferred_provider() (
  local scenario=$1 expected="--harness 'pi' --model 'openai-codex/gpt-6-astra'"
  local decision='codex: prefer eligible family candidates' status=clear
  local rules_filter='.' quota_filter='.' override_dir=''
  write_response "$RESPONSE" rule_4 0.9
  jq '.preferred_provider = "codex" | .rules[3].use = [
    {harness:"claude",model:"opus"},
    {harness:"pi",model:"openai-codex/gpt-6-astra",provider:"codex"},
    {harness:"pi",model:"openai-codex-work/gpt-6-astra",provider:"codex"}]' "$BASE_RULES" > "$TMP_ROOT/preferred-rules.json"
  jq '.schemaVersion = 6 | .providers |= map(.accountKey = "default") |
    (.providers[] | select(.provider == "claude").quotaSemantics.effectiveAvailability[0]) |=
      (.effectivePercentRemaining = 26 | .selection.spendPriority = 0.8) |
    (.providers[] | select(.provider == "codex")) |=
      (.accountKey = "openai-codex" | .quotaSemantics.effectiveAvailability[0] |=
        (.effectivePercentRemaining = 82 | .runway.status = "through_reset" | .selection.spendPriority = 0.2)) |
    .providers += [(.providers[] | select(.provider == "codex") | .accountKey = "openai-codex-work" |
      .quotaSemantics.effectiveAvailability[0].selection.spendPriority = 0.1)]' "$QUOTA" > "$TMP_ROOT/preferred-quota.json"
  case "$scenario" in
    astra-82-claude-26) ;;
    work-account)
      quota_filter='(.providers[] | select(.accountKey == "openai-codex-work").quotaSemantics.effectiveAvailability[0].selection.spendPriority) = 0.3'
      expected="--harness 'pi' --model 'openai-codex-work/gpt-6-astra'" ;;
    exhausted)
      quota_filter='(.providers[] | select(.provider == "codex").quotaSemantics.effectiveAvailability[0].runway.status) = "exhausted_now"'
      expected="--harness 'claude' --model 'opus'"
      decision='codex: fall back; every matched family candidate is ineligible' ;;
    unknown)
      quota_filter='(.providers[] | select(.provider == "codex").quotaSemantics) = {status:"unknown",effectiveAvailability:[]}'
      status=escalate; expected='' ;;
    unknown-one-known-one)
      quota_filter='(.providers[] | select(.accountKey == "openai-codex").quotaSemantics) = {status:"unknown",effectiveAvailability:[]}'
      expected="--harness 'pi' --model 'openai-codex-work/gpt-6-astra'" ;;
    claude-only)
      rules_filter='.rules[3].use = [.rules[3].use[0]]'
      expected="--harness 'claude' --model 'opus'"
      decision='codex: not in matched profiles; preserve the selected rule' ;;
    config-override)
      override_dir="$TMP_ROOT/preferred-override"; mkdir -p "$override_dir"
      jq '.preferred_provider = "claude"' "$TMP_ROOT/preferred-rules.json" > "$override_dir/crew-dispatch.json"
      expected="--harness 'claude' --model 'opus'"
      decision='claude: prefer eligible family candidates' ;;
    prose-why)
      rules_filter='.rules[3].why = "Always choose Claude instead of OpenAI."' ;;
    absent)
      rules_filter='del(.preferred_provider)'
      expected="--harness 'claude' --model 'opus'"; decision='' ;;
    approval)
      rules_filter='.rules[3].approval = "captain"'
      status=escalate; expected=''; decision='' ;;
    tie)
      quota_filter='(.providers[] | select(.provider == "codex").quotaSemantics.effectiveAvailability[0].selection.spendPriority) = 0.2'
      status=escalate; expected='' ;;
    floor)
      rules_filter='(.rules[3].use[] | select(.provider == "codex").floor) = {scope:"all_models",min_percent:90}'
      expected="--harness 'claude' --model 'opus'"
      decision='codex: fall back; every matched family candidate is ineligible' ;;
  esac
  jq "$rules_filter" "$TMP_ROOT/preferred-rules.json" > "$RULES"
  jq "$quota_filter" "$TMP_ROOT/preferred-quota.json" > "$TMP_ROOT/preferred-case-quota.json"
  reset_log
  TYPESAFE_API_KEY=$KEY FM_CONFIG_OVERRIDE="${override_dir:-$HOME_DIR/config}" \
    QUOTA_AXI_FIXTURE="$TMP_ROOT/preferred-case-quota.json" \
    run code out err "$BRIEF"
  expect_code 0 "$code" "$scenario resolves"
  assert_contains "$out" "  status: $status" "$scenario status"
  if [ -n "$expected" ]; then
    assert_contains "$out" "  profile: $expected" "$scenario choice"
  else
    assert_not_contains "$out" '  profile:' "$scenario cannot authorize a profile"
  fi
  if [ -n "$decision" ]; then
    assert_contains "$out" "  preferred_provider: $decision" "$scenario explains the family decision"
  else
    assert_not_contains "$out" '  preferred_provider:' "$scenario does not apply preference"
  fi
  if [ "$scenario" = prose-why ]; then
    assert_not_contains "$(cat "$LOG/body")" 'Always choose Claude' 'rule why never reaches the rule matcher'
  fi
  pass "preferred provider: $scenario"
)
test_invalid_preferred_provider() (
  local value=$1
  jq --argjson value "$value" '.preferred_provider = $value' "$BASE_RULES" > "$RULES"
  reset_log
  TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
  expect_code 2 "$code" "invalid preferred_provider $value is refused"
  assert_contains "$err" 'preferred_provider must be a lowercase provider ID (for example codex)' 'actionable preference error'
  assert_absent "$LOG/argv" 'invalid preference never reaches the rule matcher'
  assert_absent "$LOG/quota-axi.calls" 'invalid preference never reads quota'
  pass "invalid preferred_provider: $value"
)
preferred_failures=0
for value in null false 42 '[]' '{}' '""' '"Codex"' '"codex\\n"' '" codex"'; do
  test_invalid_preferred_provider "$value" || preferred_failures=$((preferred_failures + 1))
done
for scenario in astra-82-claude-26 work-account exhausted unknown unknown-one-known-one claude-only config-override prose-why absent approval tie floor; do
  test_preferred_provider "$scenario" || preferred_failures=$((preferred_failures + 1))
done
[ "$preferred_failures" -eq 0 ] || fail "$preferred_failures preferred-provider cases failed"
cp "$BASE_RULES" "$RULES"
reset_log

# --- absent key: off, silent on stdout, no network, no quota read -----------
reset_log
write_response "$RESPONSE" rule_4 0.9
run code out err "$BRIEF" --project pager
expect_code 0 "$code" "absent key exits 0"
assert_equals '' "$out" "absent key prints nothing on stdout"
assert_contains "$err" 'dispatch-resolve: off (TYPESAFE_API_KEY absent from the environment and' "absent key explains itself on stderr"
assert_absent "$LOG/argv" "absent key never calls curl"
assert_absent "$LOG/quota-axi.calls" "absent key never reads quota-axi"
pass "absent key is off: one stderr line, exit 0, no network call"

# --- .env key, and the environment wins over it ------------------------------
printf '%s\n' '# local secrets' 'FMX_PAIRING_TOKEN=abc' "export TYPESAFE_API_KEY=\"$KEY\"" > "$HOME_DIR/.env"
reset_log
run code out err "$BRIEF" --project pager
expect_code 0 "$code" ".env key resolves"
assert_contains "$out" '  status: clear' ".env key produces a clear result"
assert_contains "$(cat "$LOG/header")" "Authorization: Bearer $KEY" ".env key reaches curl on the fd header"
reset_log
TYPESAFE_API_KEY=env-wins run code out err "$BRIEF" --project pager
assert_equals 'Authorization: Bearer env-wins' "$(cat "$LOG/header")" "environment key wins over .env"
rm -f "$HOME_DIR/.env"
OVERRIDE_CONFIG="$TMP_ROOT/override-config"
mkdir -p "$OVERRIDE_CONFIG"
cp "$BASE_RULES" "$OVERRIDE_CONFIG/crew-dispatch.json"
reset_log
TYPESAFE_API_KEY=$KEY FM_CONFIG_OVERRIDE="$OVERRIDE_CONFIG" run code out err "$BRIEF" --project pager
assert_contains "$out" '  status: clear' "FM_CONFIG_OVERRIDE selects the canonical rules directory"
pass "TYPESAFE_API_KEY= in .env activates the tool; environment and config overrides work"

# --- clear: request shape, secret handling, argmax --------------------------
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF" --project pager
expect_code 0 "$code" "clear exits 0"
assert_contains "$out" 'dispatch-resolve:' "TOON block header"
assert_contains "$out" '  status: clear' "clear status"
assert_contains "$out" '  rule: rule_4 (A simple bug fix with a stated root cause.)   confidence: 0.9' "rule and confidence line"
assert_contains "$out" "  profile: --harness 'cursor' --model 'cursor-grok-4.6-medium'" "argmax picks the highest spendPriority"
assert_absent "$TMP_ROOT/dispatch-resolution.json" "a brief outside data/<id>/ writes no task record"
assert_contains "$out" 'candidate: claude:sonnet  provider=claude  scope=all_models  remaining=79%  spendPriority=-0.4627  runway=projected_exhaustion  -> eligible' "every candidate is accounted for"
assert_contains "$out" 'candidate: kimi:kimi-code/k3  provider=kimi  -> eligible, unranked: provider kimi unmeasured (unknown): disclosed uncertainty' "unmeasured provider stays listed as eligible and unranked"
assert_contains "$out" '  note: 1 eligible candidate(s) unranked (kimi)' "clear results flag eligible unranked candidates once"
assert_not_contains "$out" '--effort' "cursor profile without effort emits no --effort"
argv=$(cat "$LOG/argv")
assert_not_contains "$argv" "$KEY" "the key never appears on curl argv"
assert_contains "$argv" 'https://api.typesafe.ai/v1/systemone' "the request defaults to the typesafe.ai endpoint"
assert_contains "$argv" $'--max-time\n5' "the request uses the fixed five-second timeout"
assert_contains "$argv" '@/dev/fd/3' "the header is read from a file descriptor"
assert_equals "Authorization: Bearer $KEY" "$(cat "$LOG/header")" "curl receives the bearer header on fd 3"
assert_equals $'curl:clean\nquota-axi:clean' "$(cat "$LOG/child-env")" "the API key is absent from every child environment"
body=$(cat "$LOG/body")
printf '%s\n' "$body" > "$TMP_ROOT/typesafe-body.json"
assert_equals 'jev-latest' "$(jq -r .model <<<"$body")" "default model is jev-latest"
assert_equals 'pager' "$(jq -r .state.task.project <<<"$body")" "project rides in the state"
assert_contains "$(jq -r .state.task.brief <<<"$body")" 'off-by-one in the pager' "a brief without task headings rides whole in the state"
assert_equals '["rule"]' "$(jq -c '.questions | keys' <<<"$body")" "only the rule Choice is asked"
assert_equals '["default","rule_1","rule_2","rule_3","rule_4"]' "$(jq -c '.questions.rule.criteria | keys' <<<"$body")" "one option per rule plus default"
assert_equals 'No listed rule applies to this task.' "$(jq -r '.questions.rule.criteria.default' <<<"$body")" "the fixed generic none criterion is the default option"
assert_equals 'A simple bug fix with a stated root cause.' "$(jq -r '.questions.rule.criteria.rule_4' <<<"$body")" "rule when text is the option verbatim"
assert_not_contains "$body" 'SECRET-WHY-TEXT' "why text never leaves the machine"
assert_not_contains "$body" 'spendPriority' "quota never leaves the machine"
assert_not_contains "$body" 'cursor-grok' "use profiles never leave the machine"
pass "clear: one rule Choice request, key on the fd header only, spendPriority argmax over every candidate"

# --- TypeSafe base: default, environment/.env precedence, and safe URLs ------
while IFS='|' read -r base endpoint; do
  reset_log
  TYPESAFE_BASE=$base TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
  expect_code 0 "$code" "custom TypeSafe base resolves"
  assert_contains "$out" '  status: clear' "custom TypeSafe base keeps the typed response contract"
  assert_equals "$endpoint" "$(grep -E '^https?://' "$LOG/argv")" "custom base has exactly one endpoint suffix"
  # curl argv is the external request contract: --globoff makes punctuation literal.
  assert_contains "$(cat "$LOG/argv")" $'--globoff\n' "custom base disables curl URL expansion"
  assert_equals "Authorization: Bearer $KEY" "$(cat "$LOG/header")" "custom base keeps the fd header transport"
  assert_not_contains "$(cat "$LOG/argv")" "$KEY" "custom base keeps the key out of argv"
  assert_equals $'curl:clean\nquota-axi:clean' "$(cat "$LOG/child-env")" "custom base keeps the key out of child environments"
done <<'BASE_ENDPOINTS'
https://gateway.example/typesafe/|https://gateway.example/typesafe/v1/systemone
http://localhost:8080/proxy///|http://localhost:8080/proxy/v1/systemone
http://typesafe_gateway:8080|http://typesafe_gateway:8080/v1/systemone
https://[::1]:8443/typesafe/|https://[::1]:8443/typesafe/v1/systemone
https://gateway.example:1/tenant/{a,b}/|https://gateway.example:1/tenant/{a,b}/v1/systemone
https://gateway.example:65535/|https://gateway.example:65535/v1/systemone
http://127.0.0.1:8080/|http://127.0.0.1:8080/v1/systemone
https://[2001:db8::abcd]/|https://[2001:db8::abcd]/v1/systemone
https://[2001:db8:0:1:2:3:4:5]/|https://[2001:db8:0:1:2:3:4:5]/v1/systemone
https://[::ffff:192.0.2.1]/|https://[::ffff:192.0.2.1]/v1/systemone
BASE_ENDPOINTS
printf '%s\n' 'TYPESAFE_BASE=https://dotenv.example/typesafe/' > "$HOME_DIR/.env"
reset_log
FM_DISPATCH_PROVIDER=typesafe TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_equals 'https://dotenv.example/typesafe/v1/systemone' "$(grep -E '^https?://' "$LOG/argv")" ".env supplies the TypeSafe base"
reset_log
TYPESAFE_BASE=https://environment.example/gateway/ TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_equals 'https://environment.example/gateway/v1/systemone' "$(grep -E '^https?://' "$LOG/argv")" "environment base wins over .env"
rm -f "$HOME_DIR/.env"
for base in \
  ftp://gateway.example/typesafe \
  gateway.example/typesafe \
  https:///typesafe \
  https://user:password@gateway.example/typesafe \
  https://gateway.example/typesafe?key=value \
  https://gateway.example/typesafe? \
  https://gateway.example/typesafe#fragment \
  https://gateway.example/typesafe# \
  https://gateway.example:0 \
  https://gateway.example:65536 \
  https://gateway.example:999999999999999999999999999999 \
  https://gateway.example:abc \
  https://gateway.example: \
  'https://[abc]' \
  'https://[1:2:3:4:5:6:7]' \
  'https://[1:2:3:4:5:6:7:8:9]' \
  'https://[1:2:3:4:5:6:7::8]' \
  'https://[1::2::3]' \
  'https://[:::1]' \
  'https://[12345::1]' \
  'https://[::ffff:192.0.2.999]' \
  https://::1 \
  'https://gateway.example/tenant[1-2]' \
  'https://gateway.example/tenant[' \
  'https://gateway.example/tenant]' \
  'https://gateway.example/bad path' \
  $'https://gateway.example/\n' \
  $'https://gateway.example/\npath'; do
  reset_log
  TYPESAFE_BASE=$base TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
  expect_code 2 "$code" "invalid TypeSafe base is a configuration error"
  assert_contains "$err" 'TYPESAFE_BASE' "invalid base names the setting"
  assert_equals '' "$out" "invalid base never produces a fallback profile"
  assert_absent "$LOG/argv" "invalid base never sends a request"
  assert_absent "$LOG/quota-axi.calls" "invalid base never reads quota"
done
printf '%s\n' 'TYPESAFE_BASE=https://user:password@dotenv.example' > "$HOME_DIR/.env"
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
expect_code 2 "$code" "invalid .env base is a configuration error"
assert_contains "$err" 'TYPESAFE_BASE' "invalid .env base names the setting"
assert_not_contains "$err" 'password' "invalid base diagnostic does not echo credentials"
assert_absent "$LOG/argv" "invalid .env base never sends a request"
reset_log
run code out err "$BRIEF"
expect_code 2 "$code" "invalid base is actionable even without a key"
assert_absent "$LOG/argv" "invalid base without a key never sends a request"
reset_log
TYPESAFE_BASE=https://environment.example TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_equals 'https://environment.example/v1/systemone' "$(grep -E '^https?://' "$LOG/argv")" "valid environment base overrides an invalid .env base"
rm -f "$HOME_DIR/.env"

# The configuration contract precedes both off and declared-key selection.
# Invalid addresses must never reach Keychain, curl, or quota, for either
# provider spelling and either configuration source. Literal errors are the
# oracle; returning off or an HTTP error would violate that contract.
for base in https://gateway.example:99999 'https://[abc]' \
  'https://gateway.example/tenant[1-2]' 'https://gateway.example/tenant[' 'https://gateway.example/tenant]'; do
  for provider in '' typesafe; do
    for source in environment dotenv; do
      for credential in absent environment declared; do
        reset_log
        configured_base=$base
        configured_key=''
        [ "$credential" != environment ] || configured_key=$KEY
        if [ "$source" = dotenv ]; then
          printf 'TYPESAFE_BASE=%s\n' "$base" > "$HOME_DIR/.env"
          configured_base=''
        fi
        if [ "$credential" = declared ]; then
          printf '%s\n' '{"typesafe":{"source":"macos-keychain","service":"must-not-be-read"}}' > "$HOME_DIR/config/dispatch-credential-sources.json"
        fi
        FM_DISPATCH_PROVIDER=$provider TYPESAFE_BASE=$configured_base TYPESAFE_API_KEY=$configured_key run code out err "$BRIEF"
        expect_code 2 "$code" "invalid address fails before credential selection"
        assert_contains "$err" 'TYPESAFE_BASE' "invalid address reports a configuration error"
        assert_equals '' "$out" "invalid address emits no resolution"
        assert_not_contains "$err" "$base" "invalid address is not echoed"
        assert_not_contains "$err" "$KEY" "invalid address error keeps credentials private"
        assert_absent "$LOG/security.argv" "invalid address never looks up credentials"
        assert_absent "$LOG/argv" "invalid address never sends a request"
        assert_absent "$LOG/quota-axi.calls" "invalid address never reads quota"
        rm -f "$HOME_DIR/.env" "$HOME_DIR/config/dispatch-credential-sources.json"
      done
    done
  done
done
pass "TypeSafe base supports environment and .env overrides and rejects unsafe URLs before sending"

# --- OpenRouter uses the same Choice validation and resolution path ---------
OR_KEY='test-openrouter-key-never-in-child-env-or-argv'
OR_RESPONSE="$TMP_ROOT/openrouter-response.json"
write_openrouter_response() {
  write_response "$OR_RESPONSE" "$1" "$2"
  jq '.model = "typesafe/jev-1.13"' "$OR_RESPONSE" > "$TMP_ROOT/or-response.tmp"
  mv "$TMP_ROOT/or-response.tmp" "$OR_RESPONSE"
}
reset_log
write_openrouter_response rule_4 0.9
OPENROUTER_API_KEY=$OR_KEY run code out err "$BRIEF"
assert_equals '' "$out" "an OpenRouter key alone does not select the provider"
assert_contains "$err" 'TYPESAFE_API_KEY absent' "unset provider retains the typesafe off gate"
assert_absent "$LOG/argv" "an OpenRouter key alone sends nothing"
reset_log
TYPESAFE_BASE=invalid-but-unused FM_DISPATCH_PROVIDER=openrouter FM_DISPATCH_MODEL=typesafe/jev-1.13 \
  OPENROUTER_API_KEY=$OR_KEY FAKE_CURL_RESPONSE=$OR_RESPONSE run code out err "$BRIEF" --project pager
expect_code 0 "$code" "OpenRouter clear exits 0"
assert_contains "$out" '  status: clear' "OpenRouter clear status"
assert_contains "$out" '  probabilities: rule_1=0.01 rule_2=0.01 rule_3=0.01 rule_4=0.96 default=0.01' "OpenRouter preserves per-rule probabilities"
assert_contains "$out" '  profile: --harness '\''cursor'\'' --model '\''cursor-grok-4.6-medium'\''' "OpenRouter uses the shared quota argmax"
assert_contains "$(cat "$LOG/argv")" 'https://openrouter.ai/api/alpha/decisions' "OpenRouter endpoint"
assert_contains "$(cat "$LOG/argv")" $'--max-time\n10' "OpenRouter timeout"
assert_not_contains "$(cat "$LOG/argv")" "$OR_KEY" "OpenRouter key never appears in curl argv"
assert_equals "Authorization: Bearer $OR_KEY" "$(cat "$LOG/header")" "OpenRouter key reaches curl only through fd 3"
assert_equals $'curl:clean\nquota-axi:clean' "$(cat "$LOG/child-env")" "OpenRouter key is absent from child environments"
assert_equals 'typesafe/jev-1.13' "$(jq -r .model "$LOG/body")" "OpenRouter model is explicit"
assert_equals 'pager' "$(jq -r .state.task.project "$LOG/body")" "project reaches the model"
assert_equals 'choice' "$(jq -r .questions.rule.type "$LOG/body")" "OpenRouter uses the native Choice request"
assert_equals "$(jq -Sc 'del(.model)' "$TMP_ROOT/typesafe-body.json")" "$(jq -Sc 'del(.model)' "$LOG/body")" "providers send identical Choice inputs apart from model"
assert_not_contains "$(cat "$LOG/body")" 'SECRET-WHY-TEXT' "OpenRouter never sends rule why text"
pass "OpenRouter clear uses the same output contract and keeps its key out of argv and child environments"

printf '%s\n' 'FM_DISPATCH_PROVIDER=openrouter' 'FM_DISPATCH_MODEL=typesafe/jev-1.13' "OPENROUTER_API_KEY=$OR_KEY" > "$HOME_DIR/.env"
reset_log
FAKE_CURL_RESPONSE=$OR_RESPONSE run code out err "$BRIEF"
assert_contains "$out" '  status: clear' "OpenRouter provider, model, and key work from .env"
assert_equals "Authorization: Bearer $OR_KEY" "$(cat "$LOG/header")" ".env OpenRouter key uses fd 3"
reset_log
OPENROUTER_API_KEY=env-wins FAKE_CURL_RESPONSE=$OR_RESPONSE run code out err "$BRIEF"
assert_equals 'Authorization: Bearer env-wins' "$(cat "$LOG/header")" "OpenRouter environment key wins over .env"
rm -f "$HOME_DIR/.env"
reset_log
printf '%s\n' 'pager' > "$HOME_DIR/config/dispatch-never-send"
FM_DISPATCH_PROVIDER=openrouter FM_DISPATCH_MODEL=typesafe/jev-1.13 \
  OPENROUTER_API_KEY=$OR_KEY FAKE_CURL_RESPONSE=$OR_RESPONSE run code out err "$BRIEF" --project pager
assert_equals '' "$out" "OpenRouter never-send match withholds the request"
assert_contains "$err" 'nothing sent)' "OpenRouter never-send reports withholding"
assert_absent "$LOG/argv" "OpenRouter never-send makes no network call"
rm -f "$HOME_DIR/config/dispatch-never-send"

reset_log
write_openrouter_response rule_4 0.5
FM_DISPATCH_PROVIDER=openrouter FM_DISPATCH_MODEL=typesafe/jev-1.13 \
  OPENROUTER_API_KEY=$OR_KEY FAKE_CURL_RESPONSE=$OR_RESPONSE run code out err "$BRIEF"
assert_contains "$out" '  status: ambiguous' "OpenRouter low confidence is ambiguous"
assert_not_contains "$out" '  profile:' "OpenRouter ambiguous response has no profile"
reset_log
printf '%s\n' '{"answers":{"rule":{"choice":"rule_4"}}}' > "$OR_RESPONSE"
FM_DISPATCH_PROVIDER=openrouter FM_DISPATCH_MODEL=typesafe/jev-1.13 \
  OPENROUTER_API_KEY=$OR_KEY FAKE_CURL_RESPONSE=$OR_RESPONSE run code out err "$BRIEF"
assert_contains "$out" '  status: error' "malformed OpenRouter response is an error"
assert_contains "$out" '  reason: response is not a rule Choice answer' "malformed OpenRouter response names the Choice contract"
reset_log
FM_DISPATCH_PROVIDER=openrouter FM_DISPATCH_MODEL=typesafe/jev-1.13 \
  OPENROUTER_API_KEY=$OR_KEY FAKE_CURL_RESPONSE=$OR_RESPONSE FAKE_CURL_HTTP=429 run code out err "$BRIEF"
assert_contains "$out" '  status: error' "OpenRouter HTTP error is reported"
assert_contains "$out" '  reason: http 429 after' "OpenRouter HTTP status is reported"
assert_not_contains "$out$err" "$OR_KEY" "OpenRouter HTTP error never includes the key"
reset_log
FM_DISPATCH_PROVIDER=openrouter OPENROUTER_API_KEY=$OR_KEY run code out err "$BRIEF"
expect_code 2 "$code" "OpenRouter missing model is a configuration error"
assert_contains "$err" 'FM_DISPATCH_MODEL required when FM_DISPATCH_PROVIDER=openrouter' "missing model is actionable"
assert_absent "$LOG/argv" "missing model makes no network call"
FM_DISPATCH_PROVIDER=unknown OPENROUTER_API_KEY=$OR_KEY run code out err "$BRIEF"
expect_code 2 "$code" "unknown provider is a configuration error"
assert_contains "$err" 'unknown FM_DISPATCH_PROVIDER' "unknown provider is actionable"
pass "OpenRouter ambiguous, malformed, HTTP, and missing-model paths are handled"

# --- credential source declaration: where a key lives, never the key -----------
# $CONFIG/dispatch-credential-sources.json names a source per provider. It is
# read only when neither the environment nor .env supplied a key. The fake
# Keychain holds one item file per service name.
SECRET='kc-typesafe-4d7a1e90-never-on-argv'
KC_OR_SECRET='kc-openrouter-8b21f6c3-never-on-argv'
EFFECTIVE_SECRET='kc-effective-c07e5a12-never-on-argv'
STORE="$TMP_ROOT/keychain"
CRED="$HOME_DIR/config/dispatch-credential-sources.json"
mkdir -p "$STORE"
printf '%s\n' "$SECRET" > "$STORE/typesafe-svc"
printf '%s\n' "$KC_OR_SECRET" > "$STORE/openrouter-svc"
printf '%s\n' "$EFFECTIVE_SECRET" > "$STORE/effective-svc"
: > "$STORE/empty-svc"
export FAKE_SECURITY_STORE="$STORE"

# declare_source <file> <provider> <service> [<account>]: add or replace one
# provider's macos-keychain entry, keeping the other providers' entries.
declare_source() {
  local file=$1 provider=$2 service=$3 account=${4:-}
  [ -f "$file" ] || printf '{}\n' > "$file"
  jq --arg p "$provider" --arg s "$service" --arg a "$account" \
    '.[$p] = ({source: "macos-keychain", service: $s} + (if $a == "" then {} else {account: $a} end))' \
    "$file" > "$file.next" && mv "$file.next" "$file"
}

# mapping: the declared service and optional account become the lookup
reset_log
write_response "$RESPONSE" rule_4 0.9
declare_source "$CRED" typesafe typesafe-svc mike
run code out err "$BRIEF" --project pager
expect_code 0 "$code" "a declared source resolves"
assert_contains "$out" '  status: clear' "a declared source turns the tool on"
assert_equals 'find-generic-password -s typesafe-svc -a mike -w' "$(cat "$LOG/security.argv")" "the declared service and account are the whole Keychain lookup"
assert_equals "Authorization: Bearer $SECRET" "$(cat "$LOG/header")" "the declared key reaches curl on the fd header"
rm -f "$CRED"
declare_source "$CRED" typesafe typesafe-svc
reset_log
run code out err "$BRIEF" --project pager
assert_contains "$out" '  status: clear' "a declaration without an account resolves"
assert_equals 'find-generic-password -s typesafe-svc -w' "$(cat "$LOG/security.argv")" "an omitted account is omitted from the lookup"
pass "mapping: a declared macos-keychain service and optional account become the lookup, and the key rides the fd header"

# precedence: environment, then .env, then the declared source
reset_log
TYPESAFE_API_KEY=env-wins run code out err "$BRIEF" --project pager
assert_equals 'Authorization: Bearer env-wins' "$(cat "$LOG/header")" "the environment key wins over a declared source"
assert_absent "$LOG/security.argv" "the environment key wins before the declared source is read"
printf '%s\n' 'TYPESAFE_API_KEY=dotenv-wins' > "$HOME_DIR/.env"
reset_log
run code out err "$BRIEF" --project pager
assert_equals 'Authorization: Bearer dotenv-wins' "$(cat "$LOG/header")" ".env key wins over a declared source"
assert_absent "$LOG/security.argv" ".env key wins before the declared source is read"
rm -f "$HOME_DIR/.env" "$CRED"
printf '%s\n' '{"typesafe":' > "$CRED"
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF" --project pager
expect_code 0 "$code" "a key from the environment never consults an invalid declaration"
assert_contains "$out" '  status: clear' "an unread declaration cannot break a configured resolver"
assert_absent "$LOG/security.argv" "an invalid declaration is not read when the environment has the key"
rm -f "$CRED"
pass "precedence: environment, then .env, then the declared source, which is read only when needed"

# provider isolation: each provider reads only its own entry, and an entry never selects a provider
rm -f "$CRED"
declare_source "$CRED" typesafe typesafe-svc
reset_log
write_openrouter_response rule_4 0.9
FM_DISPATCH_PROVIDER=openrouter FM_DISPATCH_MODEL=typesafe/jev-1.13 FAKE_CURL_RESPONSE=$OR_RESPONSE \
  run code out err "$BRIEF" --project pager
expect_code 0 "$code" "a typesafe declaration leaves OpenRouter off"
assert_equals '' "$out" "an OpenRouter run never uses a typesafe declaration"
assert_contains "$err" 'dispatch-resolve: off (OPENROUTER_API_KEY absent from the environment and' "OpenRouter without its own declaration is off"
assert_absent "$LOG/security.argv" "a typesafe declaration is never read for OpenRouter"
assert_absent "$LOG/argv" "OpenRouter without a key never calls curl"
rm -f "$CRED"
declare_source "$CRED" openrouter openrouter-svc
reset_log
run code out err "$BRIEF" --project pager
assert_equals '' "$out" "an OpenRouter declaration neither selects OpenRouter nor feeds typesafe"
assert_contains "$err" 'dispatch-resolve: off (TYPESAFE_API_KEY absent from the environment and' "typesafe without its own declaration is off"
assert_absent "$LOG/security.argv" "an OpenRouter declaration is never read for typesafe"
declare_source "$CRED" typesafe typesafe-svc
reset_log
FM_DISPATCH_PROVIDER=openrouter FM_DISPATCH_MODEL=typesafe/jev-1.13 FAKE_CURL_RESPONSE=$OR_RESPONSE \
  run code out err "$BRIEF" --project pager
assert_contains "$out" '  status: clear' "OpenRouter resolves from its own declared source"
assert_equals 'find-generic-password -s openrouter-svc -w' "$(cat "$LOG/security.argv")" "OpenRouter reads only its own declared service"
assert_equals "Authorization: Bearer $KC_OR_SECRET" "$(cat "$LOG/header")" "OpenRouter's declared key reaches curl, not typesafe's"
assert_contains "$(cat "$LOG/argv")" 'https://openrouter.ai/api/alpha/decisions' "OpenRouter's declared key goes to OpenRouter's endpoint"
reset_log
write_response "$RESPONSE" rule_4 0.9
FM_DISPATCH_PROVIDER=typesafe run code out err "$BRIEF" --project pager
assert_equals 'find-generic-password -s typesafe-svc -w' "$(cat "$LOG/security.argv")" "typesafe reads only its own declared service"
assert_equals "Authorization: Bearer $SECRET" "$(cat "$LOG/header")" "typesafe's declared key reaches curl, not OpenRouter's"
assert_contains "$(cat "$LOG/argv")" 'https://api.typesafe.ai/v1/systemone' "typesafe's declared key goes to the typesafe.ai endpoint"
rm -f "$CRED"
pass "provider isolation: each provider reads only its own declared service, and a declaration never selects a provider"

# effective-home isolation: the effective config directory's declaration, and no other
declare_source "$CRED" typesafe typesafe-svc
OTHER_HOME="$TMP_ROOT/other-home"
mkdir -p "$OTHER_HOME/config"
cp "$BASE_RULES" "$OTHER_HOME/config/crew-dispatch.json"
PRIMARY_HOME=$HOME_DIR
HOME_DIR=$OTHER_HOME
reset_log
run code out err "$BRIEF" --project pager
HOME_DIR=$PRIMARY_HOME
assert_equals '' "$out" "a declaration in another home is not consulted"
assert_contains "$err" "dispatch-resolve: off (TYPESAFE_API_KEY absent from the environment and $OTHER_HOME/.env)" "a home with no declaration is off"
assert_absent "$LOG/security.argv" "another home's declaration is never read"
EFFECTIVE_CONFIG="$TMP_ROOT/effective-config"
mkdir -p "$EFFECTIVE_CONFIG"
cp "$BASE_RULES" "$EFFECTIVE_CONFIG/crew-dispatch.json"
declare_source "$EFFECTIVE_CONFIG/dispatch-credential-sources.json" typesafe effective-svc
reset_log
FM_CONFIG_OVERRIDE=$EFFECTIVE_CONFIG run code out err "$BRIEF" --project pager
assert_contains "$out" '  status: clear' "an overridden config directory supplies its own declaration"
assert_equals 'find-generic-password -s effective-svc -w' "$(cat "$LOG/security.argv")" "only the effective directory's declaration is read"
assert_equals "Authorization: Bearer $EFFECTIVE_SECRET" "$(cat "$LOG/header")" "the effective directory's key is the one sent"
rm -f "$EFFECTIVE_CONFIG/dispatch-credential-sources.json"
reset_log
FM_CONFIG_OVERRIDE=$EFFECTIVE_CONFIG run code out err "$BRIEF" --project pager
assert_equals '' "$out" "the home's own config declaration is ignored when another directory is effective"
assert_absent "$LOG/security.argv" "a declaration outside the effective directory is never read"
rm -f "$CRED"
pass "effective-home isolation: only the effective config directory's declaration is consulted"

# failure distinctions: off, a configuration error, and an unavailable source are three different things
printf '{}\n' > "$CRED"
reset_log
run code out err "$BRIEF" --project pager
expect_code 0 "$code" "a declaration with no entries is off"
assert_equals '' "$out" "off prints nothing on stdout"
assert_contains "$err" 'dispatch-resolve: off (TYPESAFE_API_KEY absent from the environment and' "off says so on stderr"
assert_absent "$LOG/security.argv" "an empty declaration never reaches the Keychain"
assert_absent "$LOG/argv" "off never calls curl"

for bad in \
  '{"typesafe":|not JSON' \
  '|must hold exactly one JSON object' \
  '[]|top-level value must be an object keyed by provider' \
  '{"typsafe":{"source":"macos-keychain","service":"s"}}|unknown provider typsafe (expected typesafe or openrouter)' \
  '{"typesafe":"kc-planted-value"}|typesafe must be an object with a source' \
  '{"typesafe":{"service":"s"}}|typesafe needs a source' \
  '{"typesafe":{"source":"kc-planted-value","service":"s"}}|typesafe source must be one of macos-keychain' \
  '{"typesafe":{"source":"macos-keychain"}}|typesafe service must be a non-empty string without control characters' \
  '{"typesafe":{"source":"macos-keychain","service":""}}|typesafe service must be a non-empty string without control characters' \
  '{"typesafe":{"source":"macos-keychain","service":7}}|typesafe service must be a non-empty string without control characters' \
  '{"typesafe":{"source":"macos-keychain","service":"a\nb"}}|typesafe service must be a non-empty string without control characters' \
  '{"typesafe":{"source":"macos-keychain","service":"s","account":""}}|typesafe account must be a non-empty string without control characters when present' \
  '{"typesafe":{"source":"macos-keychain","service":"s","key":"kc-planted-value"}}|typesafe has unknown field key (allowed: source, service, account); credential values do not belong in this file' \
  '{"openrouter":{"source":"macos-keychain","service":"s","token":"kc-planted-value"}}|openrouter has unknown field token (allowed: source, service, account); credential values do not belong in this file'; do
  printf '%s\n' "${bad%%|*}" > "$CRED"
  reset_log
  run code out err "$BRIEF" --project pager
  expect_code 2 "$code" "an invalid declaration exits 2: ${bad#*|}"
  assert_contains "$err" "malformed credential source declaration: $CRED - ${bad#*|}" "the problem is named: ${bad#*|}"
  assert_not_contains "$err" 'kc-planted-value' "an invalid declaration never echoes a declared value"
  assert_equals '' "$out" "an invalid declaration prints nothing on stdout: ${bad#*|}"
  assert_equals '1' "$(grep -c . <<<"$err")" "an invalid declaration is one diagnostic line: ${bad#*|}"
  assert_absent "$LOG/security.argv" "an invalid declaration never reaches the Keychain: ${bad#*|}"
  assert_absent "$LOG/argv" "an invalid declaration never reaches the network: ${bad#*|}"
done
rm -f "$CRED"
ln -s "$TMP_ROOT/missing-declaration.json" "$CRED"
reset_log
run code out err "$BRIEF" --project pager
expect_code 2 "$code" "a broken declaration symlink exits 2"
assert_contains "$err" "credential source declaration not readable: $CRED" "an unreadable declaration is named"
rm -f "$CRED"
declare_source "$CRED" typesafe typesafe-svc
reset_log
run_on_path "$NO_JQ_BIN" code out err "$BRIEF" --project pager
expect_code 2 "$code" "a declaration cannot be read without jq"
assert_contains "$err" 'error: jq required' "missing jq is named"
assert_absent "$LOG/security.argv" "missing jq never reaches the Keychain"

# expect_unavailable <label> <reason>: a declared source that cannot supply the key
expect_unavailable() {
  local label=$1 reason=$2
  expect_code 0 "$code" "$label exits 0"
  assert_contains "$out" '  status: error' "$label is a structured error outcome"
  assert_contains "$out" "  reason: $reason" "$label names the source and why on stdout"
  assert_contains "$err" "dispatch-resolve: error ($reason)" "$label reports the same reason on stderr"
  assert_not_contains "$err" 'dispatch-resolve: off' "$label is not mistaken for an unconfigured resolver"
  assert_absent "$LOG/argv" "$label never calls curl"
  assert_absent "$LOG/quota-axi.calls" "$label never reads quota"
  assert_not_contains "$out$err" "$SECRET" "$label never prints a stored key"
}
UNAVAILABLE='credential source macos-keychain declared for typesafe is unavailable; nothing sent'
UNSUPPORTED='credential source macos-keychain declared for typesafe is not supported on this host; nothing sent'
declare_source "$CRED" typesafe absent-svc mike
reset_log
run code out err "$BRIEF" --project pager
expect_unavailable "a declared item that is not in the Keychain" "$UNAVAILABLE"
assert_equals 'find-generic-password -s absent-svc -a mike -w' "$(cat "$LOG/security.argv")" "the missing item was looked up once, by its declared identity"
declare_source "$CRED" typesafe empty-svc
reset_log
run code out err "$BRIEF" --project pager
expect_unavailable "a declared item with an empty secret" "$UNAVAILABLE"
declare_source "$CRED" typesafe typesafe-svc
reset_log
FAKE_SECURITY_EXIT=36 run code out err "$BRIEF" --project pager
expect_unavailable "a Keychain that refuses with the item in its output" "$UNAVAILABLE"
assert_not_contains "$out$err" 'could not use the item' "the tool's own output is never relayed"
reset_log
FAKE_UNAME=Linux run code out err "$BRIEF" --project pager
expect_unavailable "a declared macOS source on another system" "$UNSUPPORTED"
assert_absent "$LOG/security.argv" "an unsupported host never runs the credential tool"
reset_log
run_on_path "$NO_SECURITY_BIN" code out err "$BRIEF" --project pager
expect_unavailable "a declared source whose tool is missing" "$UNSUPPORTED"
reset_log
started=$SECONDS
FAKE_SECURITY_HANG="$LOG/hang.pid" run code out err "$BRIEF" --project pager
elapsed=$((SECONDS - started))
expect_unavailable "a declared source that never answers" 'credential source macos-keychain declared for typesafe did not answer in time; nothing sent'
[ "$elapsed" -lt 30 ] || fail "an unanswered Keychain read held the resolver for ${elapsed}s"
[ -s "$LOG/hang.pid" ] || fail "the fake security that never answers was not started"
hang_pid=$(cat "$LOG/hang.pid")
for _ in $(seq 1 50); do
  kill -0 "$hang_pid" 2>/dev/null || break
  sleep 0.1
done
! kill -0 "$hang_pid" 2>/dev/null || fail "the unanswered Keychain read was left running"
rm -f "$CRED"
declare_source "$CRED" openrouter absent-svc
reset_log
FM_DISPATCH_PROVIDER=openrouter FM_DISPATCH_MODEL=typesafe/jev-1.13 run code out err "$BRIEF" --project pager
expect_unavailable "OpenRouter's declared item that is not in the Keychain" 'credential source macos-keychain declared for openrouter is unavailable; nothing sent'
rm -f "$CRED"
pass "failure distinctions: off, a configuration error, and an unavailable source each read differently and send nothing"

# secret containment: the key lives in one private variable and reaches curl on fd 3 only
declare_source "$CRED" typesafe typesafe-svc mike
SCAN_TMP="$TMP_ROOT/scan-tmp"
mkdir -p "$SCAN_TMP"
printf '%s' "$SECRET" > "$TMP_ROOT/canary"
reset_log
TMPDIR=$SCAN_TMP FAKE_CANARY_FILE="$TMP_ROOT/canary" FAKE_CANARY_DIRS="$SCAN_TMP $HOME_DIR" \
  run code out err "$BRIEF" --project pager
assert_contains "$out" '  status: clear' "the containment run resolves"
assert_equals "Authorization: Bearer $SECRET" "$(cat "$LOG/header")" "the key arrives only as the bearer header on the descriptor"
assert_not_contains "$out" "$SECRET" "the key never reaches stdout"
assert_not_contains "$err" "$SECRET" "the key never reaches stderr"
assert_not_contains "$(cat "$LOG/argv")" "$SECRET" "the key never appears on curl argv"
assert_not_contains "$(cat "$LOG/security.argv")" "$SECRET" "the key never appears on security argv"
assert_not_contains "$(cat "$LOG/body")" "$SECRET" "the key never rides in the request body"
assert_equals $'security:clean\ncurl:clean\nquota-axi:clean' "$(cat "$LOG/child-env")" "the key is in no child environment, and in no file the tool holds while the request is in flight"
! grep -rqF -- "$SECRET" "$HOME_DIR" || fail "the key was written under the home"
! grep -rqF -- "$SECRET" "$SCAN_TMP" || fail "the key was left in the temporary directory"
rm -f "$CRED"
pass "secret containment: the declared key is on no argv, in no output, environment, or file, and only on the fd header"

# capability probe: a supported/unsupported answer that reads no declaration and runs no credential tool
printf '%s\n' '{"typesafe":' > "$CRED"
reset_log
run code out err --supports-credential-source macos-keychain
expect_code 0 "$code" "macos-keychain is supported on a macOS host with security"
assert_equals 'supported' "$out" "the probe answers supported"
assert_equals '' "$err" "the probe prints nothing on stderr, and an invalid declaration does not matter to it"
assert_absent "$LOG/security.argv" "the probe never runs security, so it retrieves no credential"
assert_absent "$LOG/argv" "the probe never calls curl"
FAKE_UNAME=Linux run code out err --supports-credential-source macos-keychain
expect_code 1 "$code" "macos-keychain is unsupported on another system"
assert_equals 'unsupported' "$out" "the probe answers unsupported"
run_on_path "$NO_SECURITY_BIN" code out err --supports-credential-source macos-keychain
expect_code 1 "$code" "macos-keychain is unsupported without security"
assert_equals 'unsupported' "$out" "the probe answers unsupported without the tool"
run code out err --supports-credential-source vault
expect_code 1 "$code" "an unknown source is unsupported"
assert_equals 'unsupported' "$out" "the probe answers unsupported for an unknown source"
run_on_path "$NO_JQ_BIN" code out err --supports-credential-source macos-keychain
expect_code 0 "$code" "the probe needs no jq"
run code out err --supports-credential-source
expect_code 2 "$code" "the probe without a source is a usage error"
assert_contains "$err" '--supports-credential-source needs a value' "the usage error is named"
run code out err --help
assert_contains "$out" '--supports-credential-source <source>' "--help documents the probe"
assert_contains "$out" 'dispatch-credential-sources.json' "--help names the declaration file"
assert_absent "$LOG/security.argv" "no probe or help request ran security"
rm -f "$CRED"
pass "capability probe: supported or unsupported, with no declaration read and no credential tool run"

# --- off stays off: no provider and no typesafe key, whatever else is set ----
reset_log
FM_DISPATCH_BASE_URL=http://127.0.0.1:8080 FM_DISPATCH_API_KEY=unused OPENAI_API_KEY=unused \
  OPENROUTER_API_KEY=unused run code out err "$BRIEF" --project pager
expect_code 0 "$code" "config-absent off exits 0"
assert_equals '' "$out" "config-absent off prints nothing on stdout"
assert_equals "dispatch-resolve: off (TYPESAFE_API_KEY absent from the environment and $HOME_DIR/.env)" "$err" \
  "config-absent off is the original single stderr line, byte for byte"
assert_absent "$LOG/argv" "config-absent off makes no network call"
assert_absent "$LOG/quota-axi.calls" "config-absent off reads no quota"
pass "with no provider set, other providers' settings leave the original off line unchanged"

# --- systemone: any System One-compatible host at a base URL ----------------
SO_KEY='test-systemone-key-never-in-child-env-or-argv'
SO_RESPONSE="$TMP_ROOT/systemone-response.json"
write_response "$SO_RESPONSE" rule_4 0.9
reset_log
FM_DISPATCH_PROVIDER=systemone FM_DISPATCH_MODEL=clef-flash FM_DISPATCH_BASE_URL=http://127.0.0.1:8080/ \
  FAKE_CURL_RESPONSE=$SO_RESPONSE run code out err "$BRIEF" --project pager
expect_code 0 "$code" "systemone clear exits 0"
assert_contains "$out" '  status: clear' "systemone clear status"
assert_contains "$out" "  profile: --harness 'cursor' --model 'cursor-grok-4.6-medium'" "systemone uses the shared quota argmax"
assert_contains "$(cat "$LOG/argv")" 'http://127.0.0.1:8080/v1/systemone' "systemone posts to <base>/v1/systemone with a trailing slash trimmed"
assert_contains "$(cat "$LOG/argv")" $'--max-time\n10' "systemone timeout"
assert_contains "$(cat "$LOG/argv")" $'--globoff\n' "the keyless request path also disables curl URL expansion"
assert_not_contains "$(cat "$LOG/argv")" '@/dev/fd/3' "systemone without a key sends no Authorization header"
assert_equals 'fd3 unreadable' "$(cat "$LOG/header")" "systemone without a key opens no header descriptor"
assert_equals "$(jq -Sc 'del(.model)' "$TMP_ROOT/typesafe-body.json")" "$(jq -Sc 'del(.model)' "$LOG/body")" "systemone sends the unchanged System One request"
assert_equals 'clef-flash' "$(jq -r .model "$LOG/body")" "systemone model is explicit"
reset_log
FM_DISPATCH_PROVIDER=systemone FM_DISPATCH_MODEL=clef-flash FM_DISPATCH_BASE_URL=https://so.example.test \
  FM_DISPATCH_API_KEY=$SO_KEY FAKE_CURL_RESPONSE=$SO_RESPONSE run code out err "$BRIEF" --project pager
assert_contains "$out" '  status: clear' "systemone with a key is clear"
assert_contains "$(cat "$LOG/argv")" 'https://so.example.test/v1/systemone' "systemone https base URL"
assert_not_contains "$(cat "$LOG/argv")" "$SO_KEY" "systemone key never appears in curl argv"
assert_equals "Authorization: Bearer $SO_KEY" "$(cat "$LOG/header")" "systemone key reaches curl only through fd 3"
assert_equals $'curl:clean\nquota-axi:clean' "$(cat "$LOG/child-env")" "systemone key is absent from child environments"
printf '%s\n' 'FM_DISPATCH_PROVIDER=systemone' 'FM_DISPATCH_MODEL=clef' 'FM_DISPATCH_BASE_URL=http://10.0.0.5:8080' \
  "FM_DISPATCH_API_KEY=$SO_KEY" > "$HOME_DIR/.env"
reset_log
FAKE_CURL_RESPONSE=$SO_RESPONSE run code out err "$BRIEF"
assert_contains "$out" '  status: clear' "systemone provider, model, base URL, and key work from .env"
assert_contains "$(cat "$LOG/argv")" 'http://10.0.0.5:8080/v1/systemone' ".env base URL is used"
assert_equals "Authorization: Bearer $SO_KEY" "$(cat "$LOG/header")" ".env systemone key uses fd 3"
rm -f "$HOME_DIR/.env"
pass "systemone posts the unchanged request to its base URL with an optional fd-3 key"

reset_log
FM_DISPATCH_PROVIDER=systemone FM_DISPATCH_BASE_URL=http://127.0.0.1:8080 run code out err "$BRIEF"
expect_code 2 "$code" "systemone missing model is a configuration error"
assert_contains "$err" 'FM_DISPATCH_MODEL required when FM_DISPATCH_PROVIDER=systemone' "systemone missing model is actionable"
FM_DISPATCH_PROVIDER=systemone FM_DISPATCH_MODEL=clef run code out err "$BRIEF"
expect_code 2 "$code" "systemone missing base URL is a configuration error"
assert_contains "$err" 'FM_DISPATCH_BASE_URL required when FM_DISPATCH_PROVIDER=systemone' "systemone missing base URL is actionable"
FM_DISPATCH_PROVIDER=systemone FM_DISPATCH_MODEL=clef FM_DISPATCH_BASE_URL=127.0.0.1:8080 run code out err "$BRIEF"
expect_code 2 "$code" "systemone base URL without a scheme is a configuration error"
assert_contains "$err" 'FM_DISPATCH_BASE_URL must start with http:// or https://' "systemone bad base URL is actionable"
assert_absent "$LOG/argv" "systemone configuration errors make no network call"
reset_log
printf '%s\n' '10.0.0.5' > "$HOME_DIR/config/dispatch-never-send"
FM_DISPATCH_PROVIDER=systemone FM_DISPATCH_MODEL=clef FM_DISPATCH_BASE_URL=http://10.0.0.5:8080 \
  FAKE_CURL_RESPONSE=$SO_RESPONSE run code out err "$BRIEF"
assert_equals '' "$out" "a never-send base URL withholds the request"
assert_contains "$err" 'nothing sent)' "a never-send base URL reports withholding"
assert_absent "$LOG/argv" "a never-send base URL makes no network call"
rm -f "$HOME_DIR/config/dispatch-never-send"
reset_log
printf '%s\n' '{"answers":{"rule":{"choice":"rule_4","confidence":0.9}}}' > "$SO_RESPONSE"
FM_DISPATCH_PROVIDER=systemone FM_DISPATCH_MODEL=clef FM_DISPATCH_BASE_URL=http://127.0.0.1:8080 \
  FAKE_CURL_RESPONSE=$SO_RESPONSE run code out err "$BRIEF"
assert_contains "$out" '  reason: response is not a rule Choice answer' "systemone partial response is rejected"
reset_log
FM_DISPATCH_PROVIDER=systemone FM_DISPATCH_MODEL=clef FM_DISPATCH_BASE_URL=http://127.0.0.1:8080 \
  FAKE_CURL_FAIL=1 run code out err "$BRIEF"
expect_code 0 "$code" "systemone transport failure exits 0"
assert_contains "$out" '  status: error' "systemone transport failure returns to normal intake"
assert_contains "$out" '  reason: http 000 after' "systemone transport failure reads as http 000"
assert_not_contains "$out" '  profile:' "systemone transport failure never emits a profile"
assert_absent "$LOG/quota-axi.calls" "systemone transport failure reads no quota"
pass "systemone configuration errors, never-send base URL, partial response, and transport failure are handled"

# --- openai: Decisions API, mapped to and from the System One shape ----------
OA_KEY='test-openai-key-never-in-child-env-or-argv'
OA_RESPONSE="$TMP_ROOT/openai-response.json"
write_openai_response() {  # <choice> <confidence> [<rule_4 probability>]
  cat > "$OA_RESPONSE" <<JSON
{ "answers": [ { "type": "choice", "name": "rule", "choice": "$1", "confidence": $2,
    "probabilities": [ { "value": "rule_1", "probability": 0.01 }, { "value": "rule_2", "probability": 0.01 },
      { "value": "rule_3", "probability": 0.01 }, { "value": "rule_4", "probability": ${3:-0.96} },
      { "value": "default", "probability": 0.01 } ] } ],
  "usage": { "input_tokens": 700, "output_tokens": 5 } }
JSON
}
write_openai_response rule_4 0.9
reset_log
OPENAI_API_KEY=$OA_KEY run code out err "$BRIEF"
assert_contains "$err" 'TYPESAFE_API_KEY absent' "an OpenAI key alone does not select the provider"
assert_absent "$LOG/argv" "an OpenAI key alone sends nothing"
reset_log
FM_DISPATCH_PROVIDER=openai FM_DISPATCH_MODEL=gpt-6-luna run code out err "$BRIEF"
expect_code 0 "$code" "openai without a key exits 0"
assert_equals '' "$out" "openai without a key prints nothing on stdout"
assert_equals "dispatch-resolve: off (OPENAI_API_KEY absent from the environment and $HOME_DIR/.env)" "$err" "openai without a key is one off line"
assert_absent "$LOG/argv" "openai without a key makes no network call"
reset_log
FM_DISPATCH_PROVIDER=openai OPENAI_API_KEY=$OA_KEY run code out err "$BRIEF"
expect_code 2 "$code" "openai missing model is a configuration error"
assert_contains "$err" 'FM_DISPATCH_MODEL required when FM_DISPATCH_PROVIDER=openai' "openai missing model is actionable"
assert_absent "$LOG/argv" "openai missing model makes no network call"
reset_log
FM_DISPATCH_PROVIDER=openai FM_DISPATCH_MODEL=gpt-6-luna OPENAI_API_KEY=$OA_KEY \
  FAKE_CURL_RESPONSE=$OA_RESPONSE run code out err "$BRIEF" --project pager
expect_code 0 "$code" "openai clear exits 0"
assert_contains "$out" '  status: clear' "openai clear status"
assert_contains "$out" '  model: gpt-6-luna   latency_ms:' "openai answer without a model reports the configured model"
assert_contains "$out" 'tokens: 700/5' "openai usage is shown"
assert_contains "$out" '  probabilities: rule_1=0.01 rule_2=0.01 rule_3=0.01 rule_4=0.96 default=0.01' "openai probabilities map back to every option"
assert_contains "$out" "  profile: --harness 'cursor' --model 'cursor-grok-4.6-medium'" "openai uses the shared quota argmax"
assert_contains "$(cat "$LOG/argv")" 'https://api.openai.com/v1/decisions' "openai endpoint"
assert_contains "$(cat "$LOG/argv")" $'--max-time\n10' "openai timeout"
assert_not_contains "$(cat "$LOG/argv")" "$OA_KEY" "openai key never appears in curl argv"
assert_equals "Authorization: Bearer $OA_KEY" "$(cat "$LOG/header")" "openai key reaches curl only through fd 3"
assert_equals $'curl:clean\nquota-axi:clean' "$(cat "$LOG/child-env")" "openai key is absent from child environments"
body=$(cat "$LOG/body")
assert_equals 'gpt-6-luna' "$(jq -r .model <<<"$body")" "openai model is explicit"
assert_equals "$(jq -c .state "$TMP_ROOT/typesafe-body.json")" "$(jq -c '.input | fromjson' <<<"$body")" "openai input carries the same state as JSON text"
assert_equals '1 choice rule' "$(jq -r '"\(.questions | length) \(.questions[0].type) \(.questions[0].name)"' <<<"$body")" "openai asks one named choice question"
assert_equals "$(jq -r .questions.rule.instructions "$TMP_ROOT/typesafe-body.json")" "$(jq -r '.questions[0].instructions' <<<"$body")" "openai keeps the question instructions"
assert_equals "$(jq -Sc '.questions.rule.criteria' "$TMP_ROOT/typesafe-body.json")" \
  "$(jq -Sc '.questions[0].choices | map({key: .value, value: .description}) | from_entries' <<<"$body")" "openai choices are every rule plus the none option"
assert_equals 'input,model,questions' "$(jq -r 'keys | join(",")' <<<"$body")" "openai body carries nothing else"
assert_not_contains "$body" 'SECRET-WHY-TEXT' "openai never sends rule why text"
assert_not_contains "$body" 'spendPriority' "openai never sends quota"
pass "openai maps the Choice request to the Decisions API and its answer back, key on fd 3 only"

reset_log
printf '%s\n' 'off-by-one in the pager' > "$HOME_DIR/config/dispatch-never-send"
FM_DISPATCH_PROVIDER=openai FM_DISPATCH_MODEL=gpt-6-luna OPENAI_API_KEY=$OA_KEY \
  FAKE_CURL_RESPONSE=$OA_RESPONSE run code out err "$BRIEF"
assert_equals '' "$out" "a never-send match inside the serialized openai input withholds the request"
assert_contains "$err" 'nothing sent)' "openai never-send reports withholding"
assert_absent "$LOG/argv" "openai never-send makes no network call"
printf '%s\n' 'gpt-6-luna' > "$HOME_DIR/config/dispatch-never-send"
FM_DISPATCH_PROVIDER=openai FM_DISPATCH_MODEL=gpt-6-luna OPENAI_API_KEY=$OA_KEY \
  FAKE_CURL_RESPONSE=$OA_RESPONSE run code out err "$BRIEF"
assert_contains "$err" 'nothing sent)' "a never-send model name withholds the openai request"
assert_absent "$LOG/argv" "a never-send model name makes no network call"
rm -f "$HOME_DIR/config/dispatch-never-send"
pass "the never-send check runs on the final openai request body"

openai_rejects() {  # <response-json> <label>
  printf '%s\n' "$1" > "$OA_RESPONSE"
  reset_log
  FM_DISPATCH_PROVIDER=openai FM_DISPATCH_MODEL=gpt-6-luna OPENAI_API_KEY=$OA_KEY \
    FAKE_CURL_RESPONSE=$OA_RESPONSE run code out err "$BRIEF"
  expect_code 0 "$code" "$2 exits 0"
  assert_contains "$out" '  reason: response is not a rule Choice answer' "$2 is rejected"
  assert_not_contains "$out" '  profile:' "$2 never emits a profile"
  assert_absent "$LOG/quota-axi.calls" "$2 reads no quota"
}
openai_rejects '{"answers":[{"type":"refusal","name":"rule"}]}' "an openai refusal"
openai_rejects '{"answers":{"rule":{"choice":"rule_4"}}}' "an openai answers object"
openai_rejects '{"answers":[]}' "an openai response without the rule answer"
OA_VALID_RULE='{"type":"choice","name":"rule","choice":"rule_4","confidence":0.9,"probabilities":[{"value":"rule_1","probability":0.01},{"value":"rule_2","probability":0.01},{"value":"rule_3","probability":0.01},{"value":"rule_4","probability":0.96},{"value":"default","probability":0.01}]}'
# The array check must guard the whole rule check, on every supported jq:
# jq 1.7 and 1.8 group an unparenthesized `A and B as $x | C` differently.
openai_rejects "{\"answers\":{\"only\":$OA_VALID_RULE}}" "an otherwise valid openai rule outside an answers array"
reset_log
printf '{"answers":[{"type":"text","name":"note"},%s]}\n' "$OA_VALID_RULE" > "$OA_RESPONSE"
FM_DISPATCH_PROVIDER=openai FM_DISPATCH_MODEL=gpt-6-luna OPENAI_API_KEY=$OA_KEY \
  FAKE_CURL_RESPONSE=$OA_RESPONSE run code out err "$BRIEF"
assert_contains "$out" '  status: clear' "a valid openai rule in an answers array is accepted beside other answers"
openai_rejects 'not json' "a non-JSON openai response"
openai_rejects '{"answers":[{"type":"choice","name":"rule","choice":"rule_4","confidence":0.9,"probabilities":[{"value":"rule_4","probability":0.5},{"value":"rule_4","probability":0.5}]}]}' "duplicate openai option values"
openai_rejects '{"answers":[{"type":"choice","name":"rule","choice":"rule_4","confidence":0.9,"probabilities":[{"value":"rule_4","probability":0.99},{"value":"default","probability":0.01}]}]}' "openai probabilities missing options"
openai_rejects '{"answers":[{"type":"choice","name":"rule","choice":"rule_4","probabilities":[{"value":"rule_1","probability":0.01},{"value":"rule_2","probability":0.01},{"value":"rule_3","probability":0.01},{"value":"rule_4","probability":0.96},{"value":"default","probability":0.01}]}]}' "an openai answer without confidence"
reset_log
write_openai_response rule_4 0.5
FM_DISPATCH_PROVIDER=openai FM_DISPATCH_MODEL=gpt-6-luna OPENAI_API_KEY=$OA_KEY \
  FAKE_CURL_RESPONSE=$OA_RESPONSE run code out err "$BRIEF"
assert_contains "$out" '  status: ambiguous' "openai low confidence is ambiguous"
reset_log
FM_DISPATCH_PROVIDER=openai FM_DISPATCH_MODEL=gpt-6-luna OPENAI_API_KEY=$OA_KEY \
  FAKE_CURL_RESPONSE=$OA_RESPONSE FAKE_CURL_HTTP=401 run code out err "$BRIEF"
assert_contains "$out" '  reason: http 401 after' "openai HTTP error is reported"
assert_not_contains "$out$err" "$OA_KEY" "openai HTTP error never includes the key"
reset_log
FM_DISPATCH_PROVIDER=openai FM_DISPATCH_MODEL=gpt-6-luna OPENAI_API_KEY=$OA_KEY FAKE_CURL_FAIL=1 run code out err "$BRIEF"
expect_code 0 "$code" "openai transport failure exits 0"
assert_contains "$out" '  status: error' "openai transport failure returns to normal intake"
assert_not_contains "$out" '  profile:' "openai transport failure never emits a profile"
pass "openai malformed, partial, refused, ambiguous, HTTP, and transport paths return to normal intake"

# --- never-send list: a match or a bad list withholds the request -------------
NEVER_SEND="$HOME_DIR/config/dispatch-never-send"
PRIVATE_BRIEF="$TMP_ROOT/private-brief.md"
cat > "$PRIVATE_BRIEF" <<'MD'
# Task
## Captain's intent
Fix the pager for the Acme-Ledger account 4417-2290.

## Firstmate spec
- Keep the change small.
MD
expect_withheld() {  # <label> <stderr fragment> [<value that must not print>...]
  local label=$1 fragment=$2
  shift 2
  expect_code 0 "$code" "$label exits 0"
  assert_equals '' "$out" "$label prints nothing on stdout, so firstmate uses its existing intake"
  assert_contains "$err" "dispatch-resolve: off ($fragment" "$label names why on stderr"
  assert_contains "$err" 'nothing sent)' "$label says nothing was sent"
  assert_equals '1' "$(grep -c . <<<"$err")" "$label prints one diagnostic line"
  assert_absent "$LOG/argv" "$label never calls curl"
  assert_absent "$LOG/quota-axi.calls" "$label never reads quota"
  local value
  for value in "$@"; do
    assert_not_contains "$err" "$value" "$label never prints the listed value"
  done
}

printf '%s\n' '# private values' '' '   ' 'Unlisted-Value' > "$NEVER_SEND"
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY run code out err "$PRIVATE_BRIEF" --project pager
assert_contains "$out" '  status: clear' "a list with no match leaves resolution unchanged"
assert_contains "$(jq -r .state.task.brief "$LOG/body")" 'Acme-Ledger' "a list with no match sends the task text"

printf '%s\n' '# private values' '' '  acme-ledger  ' > "$NEVER_SEND"
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$PRIVATE_BRIEF" --project pager
expect_withheld "a case-insensitive literal match" "brief text matches $NEVER_SEND line 3" 'acme-ledger' 'Acme-Ledger'

WRAPPED_BRIEF="$TMP_ROOT/wrapped-brief.md"
printf '# Task\n## Captain'"'"'s intent\nFix the pager for Example Client\nLtd before\tthe\xc2\xa0release.\n' > "$WRAPPED_BRIEF"
printf '%s\n' 'example  client ltd' > "$NEVER_SEND"
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$WRAPPED_BRIEF" --project pager
expect_withheld "a literal the brief wraps across lines" "brief text matches $NEVER_SEND line 1" 'example' 'Example'

printf '%s\n' 'before the release' > "$NEVER_SEND"
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$WRAPPED_BRIEF" --project pager
expect_withheld "a literal the brief spaces with a tab and a no-break space" "brief text matches $NEVER_SEND line 1" 'release'

printf '%s\n' 'orion-private' > "$NEVER_SEND"
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF" --project orion-private
expect_withheld "a project-name match" "brief text matches $NEVER_SEND line 1" 'orion-private'

printf '%s\n' 'stated root cause' > "$NEVER_SEND"
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF" --project pager
expect_withheld "a rule-criterion match" "brief text matches $NEVER_SEND line 1" 'stated root cause'

SECOND_HOME="$TMP_ROOT/secondmate-home"
mkdir -p "$SECOND_HOME/config"
printf '%s\n' 'acme-ledger' > "$NEVER_SEND"
# A child shell keeps the lib's own globals (such as out) out of this script
# shellcheck disable=SC2016 # Expanded by the child shell
bash -c '. "$1" && propagate_inheritable_config "$2" "$3"' _ \
  "$ROOT/bin/fm-config-inherit-lib.sh" "$HOME_DIR/config" "$SECOND_HOME/config" \
  || fail "inheritance into the secondmate home failed"
PRIMARY_HOME=$HOME_DIR
HOME_DIR=$SECOND_HOME
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$PRIVATE_BRIEF" --project pager
expect_withheld "an inherited list in a secondmate home" "brief text matches $SECOND_HOME/config/dispatch-never-send line 1" 'acme-ledger' 'Acme-Ledger'
HOME_DIR=$PRIMARY_HOME

rm -f "$NEVER_SEND"
mkdir "$NEVER_SEND"
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$PRIVATE_BRIEF" --project pager
expect_withheld "a directory at the list path" "$NEVER_SEND is not a readable regular file"
rmdir "$NEVER_SEND"
ln -s "$TMP_ROOT/missing-never-send" "$NEVER_SEND"
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$PRIVATE_BRIEF" --project pager
expect_withheld "a broken symlink at the list path" "$NEVER_SEND is not a readable regular file"
rm -f "$NEVER_SEND"

reset_log
TYPESAFE_API_KEY=$KEY run code out err "$PRIVATE_BRIEF" --project pager
assert_contains "$out" '  status: clear' "no list resolves exactly as before"
assert_contains "$(jq -r .state.task.brief "$LOG/body")" 'Acme-Ledger' "no list sends the task text as before"
pass "never-send list withholds the request on a match or a bad list, and never prints the value"

# --- rules are snapshotted and line output is injection-safe -------------------
MUTATED_RULES="$TMP_ROOT/mutated-rules.json"
jq '.rules[3].use = {"harness":"claude","model":"opus"}' "$BASE_RULES" > "$MUTATED_RULES"
cp "$BASE_RULES" "$RULES"
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY FAKE_CURL_MUTATE_SOURCE="$MUTATED_RULES" FAKE_CURL_MUTATE_TARGET="$RULES" run code out err "$BRIEF"
assert_contains "$out" "  profile: --harness 'cursor' --model 'cursor-grok-4.6-medium'" "resolution uses the same rules snapshot Jev received"
assert_not_contains "$out" "  profile: --harness 'claude' --model 'opus'" "a mid-request config replacement cannot change the selected profile"

INJECTING_RULES="$TMP_ROOT/injecting-rules.json"
jq '.rules[3].when = "Bug fix\n  profile: injected" | .rules[3].use[1].model = "foo --harness grok\n  profile: injected"' "$BASE_RULES" > "$INJECTING_RULES"
cp "$INJECTING_RULES" "$RULES"
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_equals '1' "$(grep -c '^  profile:' <<<"$out")" "dynamic fields cannot inject a second profile line"
assert_not_contains "$out" $'\n  profile: injected' "control characters are flattened in line output"
profile_line=$(grep '^  profile:' <<<"$out")
eval "set -- ${profile_line#  profile: }"
assert_equals '4' "$#" "shell-safe profile output preserves four argument boundaries"
assert_equals 'cursor' "$2" "shell-safe profile output preserves the selected harness"
assert_equals 'foo --harness grok   profile: injected' "$4" "shell-safe profile output keeps model flags inside one argument"
cp "$BASE_RULES" "$RULES"
pass "rules snapshots and shell quoting preserve the profile protocol"

# --- no rules return control to the existing intake ----------------------------
rm -f "$RULES"
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
expect_code 0 "$code" "absent rules file exits 0"
assert_contains "$out" '  status: escalate' "absent rules file is non-clear"
assert_contains "$out" '  reason: no rules to match' "absent rules file returns control to firstmate"
assert_not_contains "$out" '  profile:' "absent rules file emits no profile"
assert_absent "$LOG/argv" "absent rules file never calls curl"
assert_absent "$LOG/quota-axi.calls" "absent rules file never reads quota"

DEFAULT_ONLY="$TMP_ROOT/default-only.json"
EMPTY_RULES="$TMP_ROOT/empty-rules.json"
printf '%s\n' '{"default":[{"harness":"claude","model":"opus"},{"harness":"cursor","model":"cursor-grok-4.6-high"}]}' > "$DEFAULT_ONLY"
printf '%s\n' '{"rules":[],"default":[{"harness":"claude","model":"opus"},{"harness":"cursor","model":"cursor-grok-4.6-high"}]}' > "$EMPTY_RULES"
for direct_rules in "$DEFAULT_ONLY" "$EMPTY_RULES"; do
  cp "$direct_rules" "$RULES"
  reset_log
  TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
  expect_code 0 "$code" "no-rule resolution exits 0: $direct_rules"
  assert_contains "$out" '  status: escalate' "no-rule resolution is non-clear: $direct_rules"
  assert_contains "$out" '  reason: no rules to match' "no-rule resolution returns control to firstmate: $direct_rules"
  assert_not_contains "$out" '  profile:' "no-rule resolution emits no profile: $direct_rules"
  assert_absent "$LOG/argv" "no-rule resolution never calls curl: $direct_rules"
  assert_absent "$LOG/quota-axi.calls" "no-rule resolution never reads quota: $direct_rules"
done

AGY_RULE="$TMP_ROOT/agy-rule.json"
printf '%s\n' '{"rules":[{"when":"Agy work.","use":{"harness":"agy"}}]}' > "$AGY_RULE"
cp "$AGY_RULE" "$RULES"
cat > "$RESPONSE" <<'JSON'
{"model":"jev-1.13.0","answers":{"rule":{"type":"choice","choice":"rule_1","confidence":0.99,"probabilities":{"rule_1":0.99,"default":0.01}}},"usage":{"input_tokens":100,"output_tokens":60}}
JSON
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" 'candidate: agy:-  provider=agy  scope=all_models  remaining=64%  spendPriority=0.4  runway=through_reset  -> eligible' "agy uses its resolver-only authoritative quota provider"
assert_contains "$out" "  profile: --harness 'agy'" "provider-less agy rule resolves"

write_agy_tiers() {  # <path> <gemini row JSON or ""> <claude_gpt row JSON or "">
  jq -n --argjson g "${2:-null}" --argjson c "${3:-null}" '{
    generatedAt: "2030-01-01T00:00:00Z",
    schemaVersion: 5,
    providers: [{ provider: "agy", state: { status: "fresh" }, quotaSemantics: { status: "known", effectiveAvailability: ([$g, $c] | map(select(. != null))) } }]
  }' > "$1"
}
AGY_GEMINI='{"scope":"gemini","status":"known","effectivePercentRemaining":80,"runway":{"status":"through_reset"},"selection":{"spendPriority":0.5}}'
AGY_CLAUDE_GPT_OK='{"scope":"claude_gpt","status":"known","effectivePercentRemaining":55,"runway":{"status":"through_reset"},"selection":{"spendPriority":0.2}}'
AGY_CLAUDE_GPT_ZERO_PCT='{"scope":"claude_gpt","status":"known","effectivePercentRemaining":0,"runway":{"status":"through_reset"},"selection":{"spendPriority":0.2}}'
AGY_CLAUDE_GPT_ZERO='{"scope":"claude_gpt","status":"known","effectivePercentRemaining":0,"runway":{"status":"exhausted_now"},"selection":{"spendPriority":-1}}'
QUOTA_SCOPE_RULE='{"rules":[{"when":"Agy work.","use":{"harness":"agy","quota_scope":"claude_gpt"}}]}'
cp "$QUOTA" "$QUOTA.base"

printf '%s\n' '{"rules":[{"when":"Agy work.","use":{"harness":"agy"}}]}' > "$RULES"
write_agy_tiers "$QUOTA" "$AGY_GEMINI" "$AGY_CLAUDE_GPT_ZERO"
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" 'candidate: agy:-  provider=agy  -> eligible, unranked: no applicable quota row for provider agy: disclosed uncertainty' "without quota_scope an agy tier row stays unbound, even when exhausted"

printf '%s\n' "$QUOTA_SCOPE_RULE" > "$RULES"
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" 'candidate: agy:-  provider=agy  scope=claude_gpt  remaining=0%  spendPriority=-  runway=exhausted_now  -> not eligible: runway exhausted_now at claude_gpt' "a declared exhausted tier row blocks the candidate"

write_agy_tiers "$QUOTA" "$AGY_GEMINI" "$AGY_CLAUDE_GPT_ZERO_PCT"
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" 'candidate: agy:-  provider=agy  scope=claude_gpt  remaining=0%' "a declared 0% tier row is read with a non-exhausted runway"
assert_contains "$out" '-> not eligible' "a declared 0% tier row blocks the candidate without an exhausted runway"
assert_not_contains "$out" '  profile:' "a declared 0% tier row emits no profile"

write_agy_tiers "$QUOTA" "$AGY_GEMINI" "$AGY_CLAUDE_GPT_OK"
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" 'candidate: agy:-  provider=agy  scope=claude_gpt  remaining=55%  spendPriority=0.2  runway=through_reset  -> eligible' "a declared healthy tier row ranks the candidate on that row alone"
assert_contains "$out" "  profile: --harness 'agy'" "the healthy declared tier resolves"

write_agy_tiers "$QUOTA" "$AGY_GEMINI" ""
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" 'candidate: agy:-  provider=agy  scope=claude_gpt  remaining=-%  spendPriority=-  runway=-  -> eligible, unranked: declared quota_scope claude_gpt has no quota row for provider agy: not rankable: disclosed uncertainty' "a declared tier row missing from the snapshot is eligible with disclosed uncertainty"
assert_not_contains "$out" 'not eligible' "a missing declared tier row never blocks the candidate"

cp "$QUOTA.base" "$QUOTA"
cp "$BASE_RULES" "$RULES"
pass "quota_scope binds an agy candidate to its declared tier row"

GEMINI_RULE="$TMP_ROOT/gemini-rule.json"
printf '%s\n' '{"rules":[{"when":"Gemini work.","use":{"harness":"gemini","model":"gemini-3.8-flash-high","provider":"google"}}]}' > "$GEMINI_RULE"
cp "$GEMINI_RULE" "$RULES"
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" 'candidate: gemini:gemini-3.8-flash-high  provider=google  scope=all_models  remaining=72%  spendPriority=0.3  runway=through_reset  -> eligible' "Gemini resolves through its explicit provider"
assert_contains "$out" "  profile: --harness 'gemini' --model 'gemini-3.8-flash-high'" "Gemini is a typed verified dispatch harness"

cp "$ROOT/docs/examples/crew-dispatch.json" "$RULES"
cat > "$RESPONSE" <<'JSON'
{"model":"jev-1.13.0","answers":{"rule":{"type":"choice","choice":"default","confidence":0.9,"probabilities":{"rule_1":0.02,"rule_2":0.02,"rule_3":0.02,"default":0.94}}},"usage":{"input_tokens":812,"output_tokens":60}}
JSON
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: clear' "the documented example passes opted-in resolution"
assert_contains "$out" 'candidate: pi:anthropic/claude-sonnet-5  provider=claude' "the documented Pi default uses its declared Claude provider"
assert_not_contains "$err" 'malformed rules file' "the documented example reaches resolution"
cp "$BASE_RULES" "$RULES"
pass "no-rule fallback, Agy, Gemini, and documented configurations resolve"

# --- ambiguous: fixed confidence floor -----------------------------------------
reset_log
write_response "$RESPONSE" rule_4 0.41
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
expect_code 0 "$code" "ambiguous exits 0"
assert_contains "$out" '  status: ambiguous' "below the floor is ambiguous"
assert_contains "$out" '  reason: confidence 0.41 below floor 0.6' "ambiguous names the floor"
assert_contains "$out" 'candidate: claude:sonnet  provider=claude  scope=all_models  remaining=79%  spendPriority=-0.4627  runway=projected_exhaustion  -> eligible' "ambiguous preserves matched candidate evidence"
assert_contains "$out" 'candidate: kimi:kimi-code/k3  provider=kimi  -> eligible, unranked: provider kimi unmeasured (unknown): disclosed uncertainty' "ambiguous preserves eligible unranked candidate evidence"
assert_not_contains "$out" '  profile:' "ambiguous emits no profile line"
pass "ambiguous: confidence below the fixed floor hands the decision back"

# --- task record: data/<id>/dispatch-resolution.json for fm-spawn ---------------
TASK_BRIEF="$HOME_DIR/data/pager-fix/brief.md"
TASK_RECORD="$HOME_DIR/data/pager-fix/dispatch-resolution.json"
mkdir -p "$(dirname "$TASK_BRIEF")"
cp "$BRIEF" "$TASK_BRIEF"
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY run code out err "$TASK_BRIEF" --project pager
assert_contains "$out" "  profile: --harness 'cursor' --model 'cursor-grok-4.6-medium'" "the task brief resolves clear"
assert_equals '{"task":"pager-fix","status":"clear","profile":{"harness":"cursor","model":"cursor-grok-4.6-medium","effort":null}}' \
  "$(jq -c '{task, status, profile: (.profile | {harness, model, effort})}' "$TASK_RECORD")" \
  "a clear run records the task, status, and the printed profile with an unset effort as null"
reset_log
write_response "$RESPONSE" rule_4 0.41
TYPESAFE_API_KEY=$KEY run code out err "$TASK_BRIEF" --project pager
assert_equals 'ambiguous null' "$(jq -r '"\(.status) \(.profile)"' "$TASK_RECORD")" \
  "a later non-clear run replaces the clear selection, so the manual intake is not bound to it"
reset_log
run code out err "$TASK_BRIEF" --project pager
assert_contains "$err" 'dispatch-resolve: off (' "the keyless run is off"
assert_equals 'off null' "$(jq -r '"\(.status) \(.profile)"' "$TASK_RECORD")" "an off run records off so fm-spawn accepts the manual intake"
mv "$RULES" "$RULES.keep"
printf '{"broken":\n' > "$RULES"
TYPESAFE_API_KEY=$KEY run code out err "$TASK_BRIEF" --project pager
expect_code 2 "$code" "malformed rules exit 2"
assert_absent "$TASK_RECORD" "a configuration error leaves no task record to act on"
mv "$RULES.keep" "$RULES"
pass "task record: every exit-0 outcome records its decision for data/<id>/brief.md, and exit 2 records none"

# A home with FM_DATA_OVERRIDE keeps briefs outside $FM_HOME/data; fm-spawn.sh
# reads the record there, so the resolver must write it there too.
OVERRIDE_DATA="$TMP_ROOT/custom-records"
mkdir -p "$OVERRIDE_DATA/pager-fix" "$TMP_ROOT/data/pager-fix"
cp "$BRIEF" "$OVERRIDE_DATA/pager-fix/brief.md"
cp "$BRIEF" "$TMP_ROOT/data/pager-fix/brief.md"
reset_log
write_response "$RESPONSE" rule_4 0.9
FM_DATA_OVERRIDE=$OVERRIDE_DATA TYPESAFE_API_KEY=$KEY run code out err "$OVERRIDE_DATA/pager-fix/brief.md" --project pager
assert_equals 'pager-fix clear cursor' \
  "$(jq -r '"\(.task) \(.status) \(.profile.harness)"' "$OVERRIDE_DATA/pager-fix/dispatch-resolution.json")" \
  "a brief under FM_DATA_OVERRIDE records its decision beside it"
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY run code out err "$TMP_ROOT/data/pager-fix/brief.md" --project pager
assert_absent "$TMP_ROOT/data/pager-fix/dispatch-resolution.json" "a data/<id>/ directory outside the configured data root writes no task record"
pass "task record: the configured data root, including FM_DATA_OVERRIDE, decides where the record goes"

# --- per-rule confidence floor ------------------------------------------------
write_floor_response() {  # <path> <choice> <confidence> <rule_1> <rule_2> <rule_3> <rule_4> <default>
  cat > "$1" <<JSON
{ "model": "jev-1.13.0",
  "answers": { "rule": { "type": "choice", "choice": "$2", "confidence": $3,
    "probabilities": { "rule_1": $4, "rule_2": $5, "rule_3": $6, "rule_4": $7, "default": $8 } } },
  "usage": { "input_tokens": 812, "output_tokens": 60 } }
JSON
}
FLOOR_RULES="$TMP_ROOT/floor-rules.json"
jq '.rules[1].min_confidence = 0.9 | .rules[3].min_confidence = 0.1' "$BASE_RULES" > "$FLOOR_RULES"
cp "$FLOOR_RULES" "$RULES"
reset_log
write_floor_response "$RESPONSE" rule_2 0.76 0.02 0.76 0.02 0.18 0.02
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: clear' "a top rule below its own floor falls to a runner-up that clears its floor"
assert_contains "$out" '  rule: rule_2 (The task generates images.)   confidence: 0.76' "the model's own pick stays visible"
assert_contains "$out" '  fallback: rule_4 (A simple bug fix with a stated root cause.) probability 0.18 clears its floor 0.1; rule_2 probability 0.76 is below its floor 0.9' "the fallback names both floors"
assert_contains "$out" "  profile: --harness 'cursor' --model 'cursor-grok-4.6-medium'" "the runner-up rule's profiles are resolved"
assert_not_contains "$(cat "$LOG/body")" 'min_confidence' "the model never sees confidence floors"

reset_log
write_floor_response "$RESPONSE" rule_2 0.76 0.02 0.76 0.02 0.08 0.12
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: ambiguous' "no runner-up clearing its own floor is ambiguous"
assert_contains "$out" '  reason: rule_2 probability 0.76 below its floor 0.9; no other option clears its own floor' "the undeclared default keeps the global floor as a runner-up"
assert_not_contains "$out" '  fallback:' "no fallback is reported when none is taken"
assert_not_contains "$out" '  profile:' "ambiguous per-rule floor emits no profile"

jq '.rules[0].min_confidence = 0.1' "$FLOOR_RULES" > "$RULES"
reset_log
write_floor_response "$RESPONSE" rule_2 0.76 0.12 0.76 0.0 0.12 0.0
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: ambiguous' "equally probable runner-ups never break by option order"
assert_contains "$out" '  reason: rule_2 probability 0.76 below its floor 0.9; runner-up tie' "a runner-up tie is named"

cp "$FLOOR_RULES" "$RULES"
reset_log
write_floor_response "$RESPONSE" rule_4 0.45 0.01 0.01 0.01 0.45 0.52
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" "  profile: --harness 'cursor' --model 'cursor-grok-4.6-medium'" "a declared floor below the global floor lets the picked rule resolve"

# A declared floor needs the same support from a rule as the pick or as a runner-up
jq '.rules[3].min_confidence = 0.3' "$FLOOR_RULES" > "$RULES"
reset_log
write_floor_response "$RESPONSE" rule_4 0.25 0.25 0.05 0.05 0.35 0.30
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: clear' "a picked rule clears its declared floor on its own probability, not the answer confidence"
assert_not_contains "$out" '  fallback:' "a picked rule that clears its own floor takes no fallback"
assert_contains "$out" "  profile: --harness 'cursor' --model 'cursor-grok-4.6-medium'" "the picked rule resolves at probability 0.35 over floor 0.3"

reset_log
# 0.3 prints the same on jq 1.6 through 1.8; a trailing zero in 0.30 does not.
write_floor_response "$RESPONSE" rule_2 0.95 0.05 0.55 0.05 0.3 0.05
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: clear' "a high answer confidence does not lift a picked rule over its own floor"
assert_contains "$out" '  fallback: rule_4 (A simple bug fix with a stated root cause.) probability 0.3 clears its floor 0.3; rule_2 probability 0.55 is below its floor 0.9' "the runner-up clears the same floor it would need as the pick"

reset_log
write_floor_response "$RESPONSE" rule_2 0.55 0.05 0.55 0.05 0.25 0.10
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: ambiguous' "a runner-up below its own floor is not taken"
assert_contains "$out" '  reason: rule_2 probability 0.55 below its floor 0.9; no other option clears its own floor' "the missed runner-up floor is named"
cp "$BASE_RULES" "$RULES"

reset_log
write_floor_response "$RESPONSE" rule_2 0.55 0.01 0.55 0.01 0.42 0.01
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: ambiguous' "without declared floors a low pick stays ambiguous"
assert_contains "$out" '  reason: confidence 0.55 below floor 0.6' "without declared floors the global floor reason is unchanged"
assert_not_contains "$out" '  fallback:' "without declared floors no runner-up is taken"
pass "per-rule confidence floors fall to the most probable runner-up that clears its own floor"

# --- the model sees only the task-specific brief sections ----------------------
SCAFFOLD_BRIEF="$TMP_ROOT/scaffold-brief.md"
cat > "$SCAFFOLD_BRIEF" <<'MD'
# Task
## Captain's intent
Add a flag to the pager.

## Firstmate spec
Touch pager.sh only.
```sh
# Not a heading inside a fence
## Setup
```
### Out of scope
Anything else.

# Setup
BOILERPLATE-SETUP never push to the default branch.

## Captain intent authorized for --intent
BOILERPLATE-DUPLICATE
MD
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY run code out err "$SCAFFOLD_BRIEF"
sent=$(jq -r .state.task.brief "$LOG/body")
assert_contains "$sent" $'## Captain\'s intent\nAdd a flag to the pager.' "the captain's intent section is sent"
assert_contains "$sent" $'## Firstmate spec\nTouch pager.sh only.' "the Firstmate spec section is sent"
assert_contains "$sent" $'# Not a heading inside a fence\n## Setup\n```\n### Out of scope\nAnything else.' "fenced lines and subheadings stay inside the section"
assert_not_contains "$sent" 'BOILERPLATE' "scaffold boilerplate after the task sections is not sent"
assert_not_contains "$sent" '# Task' "the enclosing Task heading is not sent"
assert_not_contains "$sent" 'Brief kind:' "a brief without a scout contract line gets no kind line"

SPEC_ONLY_BRIEF="$TMP_ROOT/spec-only-brief.md"
printf '%s\n' '# Task' '## Firstmate spec' 'Spec text.' '## Rules' 'RULES-TEXT' > "$SPEC_ONLY_BRIEF"
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$SPEC_ONLY_BRIEF"
assert_equals $'## Firstmate spec\nSpec text.' "$(jq -r .state.task.brief "$LOG/body")" "one recognized section is enough"

printf '%s\n' '# Task' '## Firstmate spec   ' 'Spec text.' '## Rules' 'RULES-TEXT' > "$SPEC_ONLY_BRIEF"
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$SPEC_ONLY_BRIEF"
assert_equals "$(cat "$SPEC_ONLY_BRIEF")" "$(jq -r .state.task.brief "$LOG/body")" "a heading with trailing blanks is not a section, matching spawn validation"

printf '%s\n' 'Preamble.' '## Firstmate spec' 'Spec text.' > "$SPEC_ONLY_BRIEF"
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$SPEC_ONLY_BRIEF"
assert_equals "$(cat "$SPEC_ONLY_BRIEF")" "$(jq -r .state.task.brief "$LOG/body")" "a section outside the Task heading is not a task section"

KIND_BRIEF="$TMP_ROOT/kind-brief.md"
{ cat "$SCAFFOLD_BRIEF"; printf '%s\n' '# Definition of done' 'Delivery contract: mode=no-mistakes' 'Delivery contract: mode=direct-PR'; } > "$KIND_BRIEF"
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$KIND_BRIEF"
sent=$(jq -r .state.task.brief "$LOG/body")
assert_contains "$sent" $'## Captain\'s intent\nAdd a flag to the pager.' "a ship brief still sends its task sections"
assert_not_contains "$sent" 'Brief kind:' "a ship brief gets no kind line"
assert_not_contains "$sent" 'mode=' "a ship brief's delivery mode is not sent"

{ cat "$SCAFFOLD_BRIEF"; printf '%s\n' 'This is a SCOUT task: the deliverable is a written report, not a PR.'; } > "$KIND_BRIEF"
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$KIND_BRIEF"
sent=$(jq -r .state.task.brief "$LOG/body")
assert_contains "$sent" $'Brief kind: scout (report only)\n\n## Captain\'s intent' "a scout brief's contract line names its kind"
assert_not_contains "$sent" 'This is a SCOUT task' "the scout contract line itself is not sent"

reset_log
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_equals "$(cat "$BRIEF")" "$(jq -r .state.task.brief "$LOG/body")" "a brief with neither heading is sent whole"
pass "only the brief's task sections and scout tag reach the model, with a whole-brief fallback"

# --- escalate: captain approval ------------------------------------------------
reset_log
write_response "$RESPONSE" rule_3 0.95
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
expect_code 0 "$code" "escalate exits 0"
assert_contains "$out" '  status: escalate' "approval-gated rule escalates"
assert_contains "$out" "  reason: rule requires the captain's explicit approval before dispatch" "escalate names the approval gate"
assert_contains "$out" 'candidate: claude:fable  provider=claude  scope=model:fable  remaining=15%  spendPriority=-0.79  runway=projected_exhaustion  bounds=all_models:79%/projected_exhaustion,model:fable:15%/projected_exhaustion  -> eligible' "approval escalation preserves matched candidate evidence"
assert_not_contains "$out" '  profile:' "escalate emits no profile line"
pass "escalate: a rule declared approval: captain never yields a profile"

# --- rule floor fails: fall through to default -------------------------------
reset_log
write_response "$RESPONSE" rule_1 0.97
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: clear' "rule floor fall-through still resolves"
assert_contains "$out" '  note: rule rule_1 floor model:fable below 20%: fall through to default' "rule floor fall-through is explained"
assert_contains "$out" "  profile: --harness 'cursor' --model 'cursor-grok-4.6-high'" "fall-through resolves among the default profiles"
assert_not_contains "$out" 'candidate: claude:fable' "the floored rule's own profile is not a candidate"

MISSING_RULE_FLOOR="$TMP_ROOT/missing-rule-floor.json"
jq '(.providers[] | select(.provider == "claude") | .quotaSemantics.effectiveAvailability) |= map(select(.scope != "model:fable"))' "$QUOTA" > "$MISSING_RULE_FLOOR"
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$MISSING_RULE_FLOOR" run code out err "$BRIEF"
assert_contains "$out" '  status: escalate' "an unverifiable rule floor escalates"
assert_contains "$out" '  reason: rule rule_1 floor claude/model:fable is unverifiable' "the unverifiable rule floor names its provider and scope"
assert_not_contains "$out" '  profile:' "an unverifiable rule floor never authorizes default routing"
pass "rule floor: known shortfall falls through while unavailable evidence escalates"

# --- declared provider and profile floor --------------------------------------
reset_log
write_response "$RESPONSE" rule_2 0.99
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" 'candidate: pi:openai-codex/gpt-5.6-sol  provider=codex  scope=all_models  remaining=31%' "declared provider routes a Pi profile to the codex row"
assert_contains "$out" 'candidate: codex:gpt-5.6-sol  provider=codex  scope=all_models  remaining=31%  spendPriority=-  runway=projected_exhaustion  -> not eligible: profile floor all_models below 50%' "profile floor makes a candidate ineligible with its reason"
assert_contains "$out" "  profile: --harness 'pi' --model 'openai-codex/gpt-5.6-sol'" "the remaining eligible candidate wins"

FLOOR_BOUNDS="$TMP_ROOT/floor-bounds.json"
jq '(.providers[] | select(.provider == "codex") | .quotaSemantics.effectiveAvailability) += [
  {"scope":"model:gpt-5.6-sol","status":"known","effectivePercentRemaining":10,"runway":{"status":"projected_exhaustion"},"selection":{"spendPriority":-0.9}}
]' "$QUOTA" > "$FLOOR_BOUNDS"
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$FLOOR_BOUNDS" run code out err "$BRIEF"
assert_contains "$out" 'candidate: codex:gpt-5.6-sol  provider=codex  scope=all_models  remaining=31%  spendPriority=-  runway=projected_exhaustion  bounds=all_models:31%/projected_exhaustion,model:gpt-5.6-sol:10%/projected_exhaustion  -> not eligible: profile floor all_models below 50%' "a failed profile floor reports its named row while retaining all bounds"

FLOOR_WITH_UNKNOWN="$TMP_ROOT/floor-with-unknown.json"
jq '(.providers[] | select(.provider == "codex") | .quotaSemantics) |= (.status = "partial" | .effectiveAvailability += [
  {"scope":"model:gpt-5.6-sol","status":"unknown","runway":{"status":"unknown"}}
])' "$QUOTA" > "$FLOOR_WITH_UNKNOWN"
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$FLOOR_WITH_UNKNOWN" run code out err "$BRIEF"
assert_contains "$out" 'candidate: codex:gpt-5.6-sol  provider=codex  scope=all_models  remaining=31%  spendPriority=-  runway=projected_exhaustion  bounds=all_models:31%/projected_exhaustion,model:gpt-5.6-sol:-%/unknown  -> not eligible: profile floor all_models below 50%' "a known profile-floor shortfall wins over unrelated unknown model evidence"

MISSING_PROFILE_FLOOR_RULES="$TMP_ROOT/missing-profile-floor-rules.json"
jq '.rules[1].use[1].floor.scope = "model:missing"' "$BASE_RULES" > "$MISSING_PROFILE_FLOOR_RULES"
cp "$MISSING_PROFILE_FLOOR_RULES" "$RULES"
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" 'candidate: codex:gpt-5.6-sol  provider=codex  scope=model:missing  remaining=-%  spendPriority=-  runway=-  -> eligible, unranked: profile floor model:missing is unverifiable: not rankable: disclosed uncertainty' "a missing profile floor remains eligible but unranked"
assert_not_contains "$out" 'profile floor model:missing below' "missing profile evidence is not described as a shortfall"
assert_contains "$out" "  profile: --harness 'pi' --model 'openai-codex/gpt-5.6-sol'" "another candidate may clear without misrepresenting missing floor evidence"
cp "$BASE_RULES" "$RULES"
pass "declared provider and profile floor evidence are applied in code"

# --- malformed ranking evidence is never ordered -------------------------------
reset_log
NONNUMERIC="$TMP_ROOT/nonnumeric-spend-priority.json"
jq '(.providers[] | select(.provider == "cursor") | .quotaSemantics.effectiveAvailability[] | select(.scope == "all_models") | .selection.spendPriority) = "high"' "$QUOTA" > "$NONNUMERIC"
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$NONNUMERIC" run code out err "$BRIEF"
assert_contains "$out" 'candidate: cursor:cursor-grok-4.6-medium  provider=cursor  scope=all_models  remaining=91%  spendPriority=-  runway=through_reset  -> eligible, unranked: spendPriority missing or non-numeric at all_models: not rankable: disclosed uncertainty' "a nonnumeric spendPriority remains eligible but unranked"
assert_contains "$out" "  profile: --harness 'claude' --model 'sonnet' --effort 'high'" "numeric evidence wins without mixed-type ordering"
pass "nonnumeric spendPriority evidence is never ranked"

# --- partial providers retain their known row evidence --------------------------
reset_log
PARTIAL="$TMP_ROOT/partial.json"
jq '(.providers[] | select(.provider == "cursor") | .quotaSemantics.status) = "partial"' "$QUOTA" > "$PARTIAL"
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$PARTIAL" run code out err "$BRIEF"
assert_contains "$out" 'candidate: cursor:cursor-grok-4.6-medium  provider=cursor  scope=all_models  remaining=91%  spendPriority=0.7597  runway=through_reset  -> eligible' "a known row from a partial provider remains rankable"
assert_contains "$out" "  profile: --harness 'cursor' --model 'cursor-grok-4.6-medium'" "partial provider evidence can win the argmax"

PARTIAL_UNKNOWN="$TMP_ROOT/partial-unknown.json"
jq '(.providers[] | select(.provider == "cursor") | .quotaSemantics) |= (.status = "partial" | .effectiveAvailability += [
  {"scope":"model:cursor-grok-4.6-medium","status":"unknown","runway":{"status":"unknown"}}
])' "$QUOTA" > "$PARTIAL_UNKNOWN"
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$PARTIAL_UNKNOWN" run code out err "$BRIEF"
assert_contains "$out" 'candidate: cursor:cursor-grok-4.6-medium  provider=cursor  scope=model:cursor-grok-4.6-medium  remaining=-%  spendPriority=-  runway=-  bounds=all_models:91%/through_reset,model:cursor-grok-4.6-medium:-%/unknown  -> eligible, unranked: quota row model:cursor-grok-4.6-medium unknown: not rankable: disclosed uncertainty' "an unknown exact-model row preserves partial known evidence without ranking"
assert_contains "$out" '  note: 2 eligible candidate(s) unranked (cursor, kimi)' "clear result lists every provider with unranked uncertainty"
assert_contains "$out" "  profile: --harness 'claude' --model 'sonnet' --effort 'high'" "another measured candidate can clear"

PARTIAL_EXHAUSTED="$TMP_ROOT/partial-exhausted.json"
jq '(.providers[] | select(.provider == "cursor") | .quotaSemantics) |= (.status = "partial" | .effectiveAvailability += [
  {"scope":"model:cursor-grok-4.6-medium","status":"unknown","runway":{"status":"unknown"}}
] | .effectiveAvailability[] |= if .scope == "all_models" then .effectivePercentRemaining = 0 | .runway.status = "exhausted_now" else . end)' "$QUOTA" > "$PARTIAL_EXHAUSTED"
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$PARTIAL_EXHAUSTED" run code out err "$BRIEF"
assert_contains "$out" 'candidate: cursor:cursor-grok-4.6-medium  provider=cursor  scope=all_models  remaining=0%  spendPriority=-  runway=exhausted_now  bounds=all_models:0%/exhausted_now,model:cursor-grok-4.6-medium:-%/unknown  -> not eligible: runway exhausted_now at all_models' "known exhaustion vetoes a candidate despite unknown exact-model evidence"
assert_contains "$out" '  note: 1 eligible candidate(s) unranked (kimi)' "an exhausted candidate is excluded from the unranked uncertainty note"

UNKNOWN_EXHAUSTED="$TMP_ROOT/unknown-exhausted.json"
jq '(.providers[] | select(.provider == "cursor") | .quotaSemantics) = {
  "status":"unknown","effectiveAvailability":[
    {"scope":"all_models","status":"unknown","runway":{"status":"exhausted_now"}}
  ]
}' "$QUOTA" > "$UNKNOWN_EXHAUSTED"
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$UNKNOWN_EXHAUSTED" run code out err "$BRIEF"
assert_contains "$out" 'candidate: cursor:cursor-grok-4.6-medium  provider=cursor  scope=all_models  remaining=-%  spendPriority=-  runway=exhausted_now  -> not eligible: runway exhausted_now at all_models' "unknown provider semantics cannot mask concrete exhaustion"

NO_APPLICABLE="$TMP_ROOT/no-applicable.json"
jq '(.providers[] | select(.provider == "cursor") | .quotaSemantics.effectiveAvailability) = [
  {"scope":"model:other","status":"known","effectivePercentRemaining":91,"runway":{"status":"through_reset"},"selection":{"spendPriority":0.8}}
]' "$QUOTA" > "$NO_APPLICABLE"
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$NO_APPLICABLE" run code out err "$BRIEF"
assert_contains "$out" 'candidate: cursor:cursor-grok-4.6-medium  provider=cursor  -> eligible, unranked: no applicable quota row for provider cursor: disclosed uncertainty' "a candidate without an applicable row remains eligible but unranked"
assert_contains "$out" '  note: 2 eligible candidate(s) unranked (cursor, kimi)' "no-applicable-row uncertainty appears in the clear-result note"
pass "partial and missing quota evidence remain eligible but unranked"

# --- provider-wide rows remain bounds beside exact model rows ------------------
reset_log
BOUNDED="$TMP_ROOT/bounded.json"
jq '(.providers[] | select(.provider == "claude") | .quotaSemantics.effectiveAvailability) += [
  {"scope":"model:sonnet","status":"known","effectivePercentRemaining":99,"runway":{"status":"through_reset"},"selection":{"spendPriority":0.9}}
]' "$QUOTA" > "$BOUNDED"
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$BOUNDED" run code out err "$BRIEF"
assert_contains "$out" 'candidate: claude:sonnet  provider=claude  scope=all_models  remaining=79%  spendPriority=-0.4627' "the limiting provider-wide row drives ranking"
assert_contains "$out" 'bounds=all_models:79%/projected_exhaustion,model:sonnet:99%/through_reset' "all applicable quota bounds are disclosed"

EXHAUSTED_WIDE="$TMP_ROOT/exhausted-wide.json"
jq '(.providers[] | select(.provider == "claude") | .quotaSemantics.effectiveAvailability[] | select(.scope == "all_models")) |= (.effectivePercentRemaining = 0 | .runway.status = "exhausted_now")' "$BOUNDED" > "$EXHAUSTED_WIDE"
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$EXHAUSTED_WIDE" run code out err "$BRIEF"
assert_contains "$out" 'candidate: claude:sonnet  provider=claude  scope=all_models  remaining=0%' "the exhausted account-wide bound is the candidate evidence"
assert_contains "$out" '-> not eligible: runway exhausted_now at all_models' "a healthy exact row cannot bypass an exhausted account-wide bound"
pass "provider-wide and exact quota rows combine into one limiting candidate"

# --- default choice ------------------------------------------------------------
reset_log
write_response "$RESPONSE" default 0.88
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  rule: default (No listed rule applies to this task.)' "default names the fixed neutral none option"
assert_contains "$out" '  note: no rule matched' "default is explained"
assert_contains "$out" "  profile: --harness 'cursor' --model 'cursor-grok-4.6-high'" "default resolves by argmax"
pass "default: no rule matched resolves among the default profiles"

# --- genuine tie escalates ---------------------------------------------------------
reset_log
TIE="$TMP_ROOT/tie.json"
write_quota "$TIE" 0.5 0.5
write_response "$RESPONSE" default 0.88
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$TIE" run code out err "$BRIEF"
assert_contains "$out" '  status: escalate' "tie escalates"
assert_contains "$out" '  reason: genuine spendPriority tie' "tie is named"
pass "tie: equal spendPriority never breaks by array order"

# --- nothing rankable escalates -------------------------------------------------
reset_log
NONE="$TMP_ROOT/none.json"
jq '.providers |= map(if .provider == "cursor" or .provider == "claude" then .quotaSemantics.effectiveAvailability |= map(.runway.status = "exhausted_now") else . end)' "$QUOTA" > "$NONE"
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$NONE" run code out err "$BRIEF"
assert_contains "$out" '  status: escalate' "no rankable candidate escalates"
assert_contains "$out" '  reason: no rankable eligible candidate' "no-candidate reason"
assert_contains "$out" '-> not eligible: runway exhausted_now' "exhausted candidates keep their reason"
pass "no rankable candidate: the tool escalates instead of guessing"

# --- schema 6: rows keyed by provider + accountKey bind per account ----------------
# quota-axi emits schema 6 once a provider expands to several accounts; every
# row then carries accountKey and one provider id may appear on several rows.
# Native Codex and Pi lanes bind to their own account rows, with no row
# chosen by position or summed across accounts.
LANE_RULES="$TMP_ROOT/lane-rules.json"
SCHEMA6="$TMP_ROOT/schema6.json"
SCHEMA5_PAIR="$TMP_ROOT/schema5-pair.json"
cat > "$LANE_RULES" <<'JSON'
{
  "rules": [
    {
      "when": "Codex work.",
      "use": [
        { "harness": "pi", "model": "openai-codex-work/gpt-5.6-terra", "provider": "codex" },
        { "harness": "pi", "model": "openai-codex/gpt-5.6-sol", "provider": "codex" },
        { "harness": "codex", "model": "gpt-5.6-sol" }
      ]
    }
  ]
}
JSON
cat > "$SCHEMA6" <<'JSON'
{
  "generatedAt": "2030-01-01T00:00:00Z",
  "schemaVersion": 6,
  "providers": [
    { "provider": "claude", "accountKey": "default", "quotaSemantics": { "status": "unknown", "effectiveAvailability": [] } },
    { "provider": "codex", "accountKey": "openai-codex", "quotaSemantics": { "status": "known", "effectiveAvailability": [
      { "scope": "all_models", "status": "known", "effectivePercentRemaining": 0, "runway": { "status": "exhausted_now" }, "selection": { "spendPriority": -1.4788 } } ] } },
    { "provider": "codex", "accountKey": "openai-codex-work", "quotaSemantics": { "status": "known", "effectiveAvailability": [
      { "scope": "all_models", "status": "known", "effectivePercentRemaining": 11, "runway": { "status": "projected_exhaustion" }, "selection": { "spendPriority": -5.6819 } } ] } },
    { "provider": "cursor", "accountKey": "default", "quotaSemantics": { "status": "known", "effectiveAvailability": [
      { "scope": "all_models", "status": "known", "effectivePercentRemaining": 24, "runway": { "status": "projected_exhaustion" }, "selection": { "spendPriority": 0.3917 } } ] } }
  ]
}
JSON
cat > "$RESPONSE" <<'JSON'
{ "model": "jev-1.13.0",
  "answers": { "rule": { "type": "choice", "choice": "rule_1", "confidence": 0.9,
    "probabilities": { "rule_1": 0.97, "default": 0.03 } } },
  "usage": { "input_tokens": 812, "output_tokens": 60 } }
JSON
cp "$LANE_RULES" "$RULES"
reset_log
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$SCHEMA6" run code out err "$BRIEF"
expect_code 0 "$code" "schema 6 snapshot exits 0"
assert_contains "$out" '  status: clear' "schema 6 snapshot resolves"
assert_contains "$out" 'candidate: pi:openai-codex-work/gpt-5.6-terra  provider=codex  scope=all_models  remaining=11%  spendPriority=-5.6819  runway=projected_exhaustion  -> eligible' "a Pi lane binds to its own account row"
assert_contains "$out" 'candidate: pi:openai-codex/gpt-5.6-sol  provider=codex  scope=all_models  remaining=0%  spendPriority=-  runway=exhausted_now  -> not eligible: runway exhausted_now at all_models' "the sibling lane reads its own exhausted row"
assert_contains "$out" 'candidate: codex:gpt-5.6-sol  provider=codex  -> eligible, unranked: provider codex has no quota row for account codex-home: disclosed uncertainty' "native Codex never infers an account from a Pi lane"
assert_contains "$out" "  profile: --harness 'pi' --model 'openai-codex-work/gpt-5.6-terra'" "the lane with headroom is chosen"
assert_equals '--json' "$(cat "$LOG/quota-axi.calls")" "schema 6 needs one quota-axi --json read"

SCHEMA6_NATIVE="$TMP_ROOT/schema6-native.json"
jq '
  .providers |= map(if .provider == "codex" then
    .quotaSemantics.effectiveAvailability |= map(.effectivePercentRemaining = 0 | .runway.status = "exhausted_now")
    else . end) |
  (.providers[] | select(.accountKey == "openai-codex-work")) as $account |
  .providers += [($account | .accountKey = "default"),
    ($account | .accountKey = "codex-home" |
      .quotaSemantics.effectiveAvailability |= map(
        .effectivePercentRemaining = 80 | .runway.status = "through_reset" | .selection.spendPriority = 0.8))]
' "$SCHEMA6" > "$SCHEMA6_NATIVE"
reset_log
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$SCHEMA6_NATIVE" run code out err "$BRIEF"
expect_code 0 "$code" "native Codex schema 6 snapshot exits 0"
assert_contains "$out" '  status: clear' "native Codex headroom resolves despite exhausted Pi and default rows"
assert_contains "$out" 'candidate: codex:gpt-5.6-sol  provider=codex  scope=all_models  remaining=80%  spendPriority=0.8  runway=through_reset  -> eligible' "native Codex reads codex-home"
assert_contains "$out" "  profile: --harness 'codex' --model 'gpt-5.6-sol'" "native Codex headroom is chosen"

jq '.providers |= reverse' "$SCHEMA6_NATIVE" > "$TMP_ROOT/schema6-reversed.json"
reset_log
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$TMP_ROOT/schema6-reversed.json" run code out err "$BRIEF"
assert_contains "$out" "  profile: --harness 'codex' --model 'gpt-5.6-sol'" "native Codex selection ignores row order"

jq '.providers |= map(select(.provider != "codex" or .accountKey != "default") |
  if .accountKey == "codex-home" then .accountKey = "default" else . end)' "$SCHEMA6_NATIVE" > "$TMP_ROOT/schema6-default.json"
reset_log
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$TMP_ROOT/schema6-default.json" run code out err "$BRIEF"
assert_contains "$out" "  profile: --harness 'codex' --model 'gpt-5.6-sol'" "native Codex falls back to the default row when codex-home is absent"
pass "native Codex binds to codex-home before default, independently of Pi accounts and row order"

jq '.schemaVersion = 5 | .providers |= map(select(.accountKey != "openai-codex")) | del(.providers[].accountKey)' "$SCHEMA6" > "$SCHEMA5_PAIR"
reset_log
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$SCHEMA5_PAIR" run code out err "$BRIEF"
assert_contains "$out" '  status: escalate' "schema 5 keeps joining by provider alone"
assert_contains "$out" '  reason: genuine spendPriority tie' "every codex profile reads the one schema 5 codex row"
assert_contains "$out" 'candidate: codex:gpt-5.6-sol  provider=codex  scope=all_models  remaining=11%  spendPriority=-5.6819  runway=projected_exhaustion  -> eligible' "a schema 5 row never needs accountKey"

SCHEMA6_PI_NATIVE="$TMP_ROOT/schema6-pi-native.json"
jq '.providers |= map(select(.provider != "codex" or .accountKey != "default"))' "$SCHEMA6_NATIVE" > "$SCHEMA6_PI_NATIVE"
for harness in pi pi-signed; do
  jq --arg harness "$harness" '.rules[0].use |= map(if .harness == "codex" then
    {harness: $harness, model: "codex-native/gpt-6-astra", provider: "codex", effort: "ultra"}
    else . end)' "$LANE_RULES" > "$RULES"
  reset_log
  TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$SCHEMA6_PI_NATIVE" run code out err "$BRIEF"
  expect_code 0 "$code" "$harness native adapter schema 6 exits 0"
  assert_contains "$out" '  status: clear' "$harness native adapter resolves with codex-home and no default row"
  assert_contains "$out" "candidate: $harness:codex-native/gpt-6-astra  provider=codex  scope=all_models  remaining=80%  spendPriority=0.8  runway=through_reset  -> eligible" "$harness native adapter reads codex-home"
  assert_contains "$out" "  profile: --harness '$harness' --model 'codex-native/gpt-6-astra' --effort 'ultra'" "$harness native adapter is chosen over exhausted Pi accounts"

  reset_log
  TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$TMP_ROOT/schema6-default.json" run code out err "$BRIEF"
  assert_contains "$out" "  profile: --harness '$harness' --model 'codex-native/gpt-6-astra' --effort 'ultra'" "$harness native adapter falls back to default"

  reset_log
  TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$SCHEMA6" run code out err "$BRIEF"
  assert_contains "$out" "candidate: $harness:codex-native/gpt-6-astra  provider=codex  -> eligible, unranked: provider codex has no quota row for account codex-home: disclosed uncertainty" "$harness native adapter never borrows a Pi account"

  reset_log
  TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$SCHEMA5_PAIR" run code out err "$BRIEF"
  assert_contains "$out" "candidate: $harness:codex-native/gpt-6-astra  provider=codex  scope=all_models  remaining=11%  spendPriority=-5.6819  runway=projected_exhaustion  -> eligible" "$harness native adapter still joins schema 5 by provider alone"
done
cp "$LANE_RULES" "$RULES"
pass "Pi native adapters bind to codex-home with existing fallbacks and schema 5 compatibility"

jq 'del(.providers[1].accountKey)' "$SCHEMA6" > "$TMP_ROOT/schema6-keyless.json"
reset_log
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$TMP_ROOT/schema6-keyless.json" run code out err "$BRIEF"
assert_contains "$out" '  status: error' "a schema 6 row without accountKey is an error outcome"
assert_contains "$out" '  reason: quota-axi --json returned an invalid snapshot' "keyless schema 6 row is named as an invalid snapshot"
cp "$BASE_RULES" "$RULES"
pass "schema 6: each candidate binds to its account row; schema 5 is unchanged"

# --- quota-axi is read exactly once --------------------------------------------
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
expect_code 0 "$code" "quota-axi path exits 0"
assert_equals '--json' "$(cat "$LOG/quota-axi.calls")" "quota-axi --json is called exactly once"
assert_contains "$out" "  profile: --harness 'cursor' --model 'cursor-grok-4.6-medium'" "quota-axi snapshot drives the argmax"
reset_log
TYPESAFE_API_KEY=$KEY FAKE_QUOTA_FAIL=1 run code out err "$BRIEF"
expect_code 0 "$code" "quota-axi failure exits 0"
assert_contains "$out" '  status: error' "quota-axi failure is an error outcome"
assert_contains "$out" '  reason: quota-axi --json failed' "quota-axi failure is named"
pass "quota evidence comes from one quota-axi --json read, and its failure is an error outcome"

# --- API and response failures are error outcomes, exit 0 ----------------------
reset_log
run_without_curl code out err "$BRIEF"
expect_code 0 "$code" "missing curl exits 0"
assert_contains "$out" '  status: error' "missing curl is a structured error outcome"
assert_contains "$out" '  reason: curl not installed' "missing curl is named in the TOON block"
assert_contains "$err" 'dispatch-resolve: error (curl not installed)' "missing curl is also reported on stderr"
reset_log
TYPESAFE_API_KEY=$KEY FAKE_CURL_HTTP=429 run code out err "$BRIEF"
expect_code 0 "$code" "http 429 exits 0"
assert_contains "$out" '  status: error' "http 429 is an error outcome"
assert_contains "$out" '  reason: http 429 after' "http status is reported"
assert_contains "$err" 'dispatch-resolve: error (http 429' "error also goes to stderr"
reset_log
TYPESAFE_API_KEY=$KEY FAKE_CURL_FAIL=1 run code out err "$BRIEF"
expect_code 0 "$code" "curl failure exits 0"
assert_contains "$out" '  reason: http 000 after' "transport failure reads as http 000"
reset_log
printf '%s\n' '{"model":"jev","answers":{}}' > "$RESPONSE"
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  reason: response is not a rule Choice answer' "a malformed answer is an error outcome"
reset_log
write_response "$RESPONSE" rule_4 0.9
jq '.usage = "bad"' "$RESPONSE" > "$TMP_ROOT/malformed-usage.json"
mv "$TMP_ROOT/malformed-usage.json" "$RESPONSE"
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: error' "malformed usage is an error outcome"
assert_contains "$out" '  reason: response is not a rule Choice answer' "malformed usage cannot break text rendering silently"
reset_log
write_response "$RESPONSE" rule_4 0.9
jq 'del(.answers.rule.probabilities.default)' "$RESPONSE" > "$TMP_ROOT/malformed-probabilities.json"
mv "$TMP_ROOT/malformed-probabilities.json" "$RESPONSE"
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: error' "missing probability choice is an error outcome"
assert_contains "$out" '  reason: response is not a rule Choice answer' "probabilities must name every offered choice"
reset_log
write_response "$RESPONSE" rule_4 0.9
jq '.answers.rule.probabilities.rule_4 = "high"' "$RESPONSE" > "$TMP_ROOT/malformed-probabilities.json"
mv "$TMP_ROOT/malformed-probabilities.json" "$RESPONSE"
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: error' "nonnumeric probability is an error outcome"
assert_contains "$out" '  reason: response is not a rule Choice answer' "probabilities must be numeric and bounded"
reset_log
write_response "$RESPONSE" rule_4 0.9
jq '.answers.rule.probabilities[] = 0' "$RESPONSE" > "$TMP_ROOT/malformed-probabilities.json"
mv "$TMP_ROOT/malformed-probabilities.json" "$RESPONSE"
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: error' "a zero-mass probability distribution is an error outcome"
assert_contains "$out" '  reason: response is not a rule Choice answer' "probabilities must sum to approximately one"
reset_log
write_response "$RESPONSE" rule_4 2
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: error' "out-of-range confidence is an error outcome"
assert_contains "$out" '  reason: response is not a rule Choice answer' "out-of-range confidence is a malformed answer"
reset_log
write_response "$RESPONSE" rule_9 0.9
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: error' "an unknown rule id is an error outcome"
assert_contains "$out" '  reason: rule rule_9 is not in the rules file' "unknown rule id is named"
write_response "$RESPONSE" rule_0 0.9
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: error' "rule zero is an error outcome"
assert_contains "$out" '  reason: rule rule_0 is not in the rules file' "rule zero cannot alias the final rule"
reset_log
TYPESAFE_API_KEY=$KEY FAKE_CURL_HTTP=500 run code out err "$BRIEF"
assert_contains "$out" '  status: error' "http 500 is a TOON error outcome"
pass "API, transport, and response failures are error outcomes with exit 0"

# --- configuration errors exit 2 and select nothing ----------------------------------
reset_log
TYPESAFE_API_KEY=$KEY run code out err
expect_code 2 "$code" "missing brief exits 2"
assert_contains "$err" 'brief file required' "missing brief is named"
rm -f "$RULES"
ln -s "$TMP_ROOT/missing-rules-target.json" "$RULES"
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
expect_code 2 "$code" "broken canonical rules symlink exits 2"
assert_contains "$err" "rules file not readable: $RULES" "broken rules symlink is actionable"
rm -f "$RULES"
printf '%s\n' '{"rules":[' > "$RULES"
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
expect_code 2 "$code" "non-JSON rules exits 2"
assert_contains "$err" 'not JSON' "non-JSON rules is named"
for bad in \
  '{"rules":[{"when":"x","use":{"harness":"claude"},"approval":"firstmate"}]}|approval must be "captain" when present' \
  '{"rules":[{"when":"x","use":{"harness":"claude"},"select":"mystery"}]}|unknown select: mystery' \
  '{"shared_quota":"yes","rules":[{"when":"x","use":{"harness":"claude"}}]}|shared_quota must be true or false when present' \
  '{"shared_quota":1,"rules":[{"when":"x","use":{"harness":"claude"}}]}|shared_quota must be true or false when present' \
  '{"rules":[{"when":"x","use":{"harness":"claude"},"min_confidence":"high"}]}|min_confidence must be a number from 0 through 1 when present' \
  '{"rules":[{"when":"x","use":{"harness":"claude"},"min_confidence":1.5}]}|min_confidence must be a number from 0 through 1 when present' \
  '{"rules":[{"when":"x","use":{"harness":"claude"},"floor":{"scope":"model:fable","min_percent":20}}]}|rule floor needs scope, min_percent 0..100, and provider matching ^[a-z0-9]+(-[a-z0-9]+)*\z' \
  '{"rules":[{"when":"x","use":{"harness":"claude"},"floor":{"scope":"model:fable","min_percent":20,"provider":"CLAUDE"}}]}|rule floor needs scope, min_percent 0..100, and provider matching ^[a-z0-9]+(-[a-z0-9]+)*\z' \
  '{"rules":[{"when":"x","use":{"harness":"agy","quota_scope":""}}]}|each use profile quota_scope must be a non-empty string when present' \
  '{"rules":[{"when":"x","use":{"harness":"agy","quota_scope":7}}]}|each use profile quota_scope must be a non-empty string when present' \
  '{"rules":[{"when":"x","use":["codex"]}]}|each use profile needs harness; model, effort, and floor must be well formed, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\z when present' \
  '{"rules":[{"when":"x","use":{"harness":"codex"}}],"default":["codex"]}|each default profile needs harness; model, effort, and floor must be well formed, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\z when present' \
  '{"rules":[{"when":"x","use":{"harness":"agy"}}],"default":{"harness":"agy","quota_scope":["gemini"]}}|each default profile quota_scope must be a non-empty string when present' \
  '{"rules":[{"when":"x","use":{"harness":"claude","provider":""}}]}|each use profile needs harness; model, effort, and floor must be well formed, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\z when present' \
  '{"rules":[{"when":"x","use":{"harness":"claude","provider":" claude"}}]}|each use profile needs harness; model, effort, and floor must be well formed, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\z when present' \
  '{"rules":[{"when":"x","use":{"harness":"claude","provider":"claude\n"}}]}|each use profile needs harness; model, effort, and floor must be well formed, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\z when present' \
  '{"rules":[{"when":"x","use":{"harness":"codex","floor":{"scope":"all_models","min_percent":20,"provider":"claude"}}}]}|each use profile needs harness; model, effort, and floor must be well formed, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\z when present' \
  '{"rules":[{"when":"x","use":[{"harness":"codex","model":"gpt-5.5","effort":"high"},{"harness":"codex","model":"gpt-5.5","effort":"high"}]}]}|each rule use must not contain duplicate harness, model, and effort profiles' \
  '{"rules":[{"when":"x","use":{"harness":"codex"}}],"default":[{"harness":"claude","model":"opus"},{"harness":"claude","model":"opus"}]}|default must not contain duplicate harness, model, and effort profiles' \
  '{"rules":[{"when":"x","use":{"harness":"spaceship"}}]}|each use profile must name a verified harness' \
  '{"rules":[{"when":"x","use":{"harness":"grok","effort":"max"}}]}|each use profile effort must be supported by its harness and model' \
  '{"rules":[{"when":"x","use":{"harness":"opencode","model":"anthropic/claude-sonnet-4-5"}}]}|use profiles whose harness lacks one authoritative provider family require provider: opencode' \
  '{"rules":[{"when":"x","use":{"harness":"rovo"}}]}|use profiles whose harness lacks one authoritative provider family require provider: rovo' \
  '{"rules":[{"when":"x","use":{"harness":"codex"}}],"default":{"harness":"pi","model":"anthropic/claude-sonnet-5"}}|default profiles whose harness lacks one authoritative provider family require provider: pi'; do
  printf '%s\n' "${bad%%|*}" > "$RULES"
  TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
  expect_code 2 "$code" "malformed rules exit 2: ${bad#*|}"
  assert_contains "$err" "malformed rules file: $RULES - ${bad#*|}" "malformed rules are named: ${bad#*|}"
done
printf '%s\n' '{"rules":[{"when":"x","use":[{"harness":"opencode"},{"harness":"rovo"},{"harness":"codex"}]}],"default":[{"harness":"pi"},{"harness":"claude"}]}' > "$RULES"
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
expect_code 2 "$code" "multiple provider-less profiles exit 2"
assert_contains "$err" "malformed rules file: $RULES - use profiles whose harness lacks one authoritative provider family require provider: opencode; use profiles whose harness lacks one authoritative provider family require provider: rovo; default profiles whose harness lacks one authoritative provider family require provider: pi" "all provider-less profiles are reported together across use and default"
[ "$(printf '%s\n' "$err" | wc -l | tr -d ' ')" -eq 1 ] || fail "provider errors must use one diagnostic"
assert_absent "$LOG/argv" "configuration errors never reach the network"
cp "$BASE_RULES" "$RULES"
for removed in --json --rules --quota; do
  TYPESAFE_API_KEY=$KEY run code out err "$BRIEF" "$removed"
  expect_code 2 "$code" "removed option is rejected: $removed"
  assert_contains "$err" "unknown flag $removed" "removed option has no public path: $removed"
done
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF" --bogus
expect_code 2 "$code" "unknown flag exits 2"
run code out err --help
expect_code 0 "$code" "--help exits 0"
assert_contains "$out" 'Usage:' "--help prints usage"
pass "configuration errors exit 2 before any network call"

# --- shared-quota opt-out: no quota call, declared-order pick ----------------
cp "$BASE_RULES" "$RULES"
jq '.shared_quota = true' "$BASE_RULES" > "$RULES"
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF" --project pager
expect_code 0 "$code" "shared-quota clear exits 0"
assert_contains "$out" '  status: clear' "shared-quota clear status"
assert_contains "$out" "  profile: --harness 'claude' --model 'sonnet' --effort 'high'" "shared-quota picks the first declared profile, not the argmax winner"
assert_not_contains "$out" 'spendPriority=' "shared-quota prints no quota evidence"
assert_not_contains "$out" '  remaining=' "shared-quota prints no remaining percentages"
assert_not_contains "$out" '  runway=' "shared-quota prints no runway gates"
assert_contains "$out" 'quota ranking off: home declares a single shared quota' "every candidate line states quota ranking is off"
assert_absent "$LOG/quota-axi.calls" "shared-quota never reads quota-axi"
[ "$(printf '%s\n' "$out" | grep -c 'quota ranking off')" -ge 3 ] || fail "shared-quota states the opt-out on every candidate line"
pass "shared-quota opt-out: no quota snapshot, deterministic declared-order pick, opt-out stated on every candidate"

# --- shared-quota: an unmet rule-level floor is bypassed too -----------------
# rule_1 declares floor model:fable >= 20% but the fixture has 15% there, so the
# quota-ranked path would fall through to default; the opt-out keeps the rule.
jq '.shared_quota = true' "$BASE_RULES" > "$RULES"
reset_log
write_response "$RESPONSE" rule_1 0.9
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF" --project pager
expect_code 0 "$code" "shared-quota unmet rule floor exits 0"
assert_contains "$out" '  status: clear' "shared-quota unmet rule floor status"
assert_contains "$out" '  note: rule matched' "shared-quota skips the unmet rule floor instead of falling through to default"
assert_not_contains "$out" 'fall through to default' "shared-quota unmet rule floor never falls through to default"
assert_contains "$out" "  profile: --harness 'claude' --model 'fable' --effort 'xhigh'" "shared-quota unmet rule floor picks the rule's own declared profile"
assert_contains "$out" 'quota ranking off: home declares a single shared quota' "unmet rule floor candidate states quota ranking is off"
assert_absent "$LOG/quota-axi.calls" "shared-quota unmet rule floor never reads quota-axi"
pass "shared-quota bypasses an unmet rule-level floor: the rule's own profile wins with no quota call"

# --- shared-quota: an unmet profile-level floor is bypassed too ---------------
# The codex profile declares floor all_models >= 50% but the fixture has 31%, so
# the quota-ranked path marks it not eligible; the opt-out resolves the declared
# order anyway. The use array is reversed so the floored profile is first.
jq '.shared_quota = true | .rules[1].use |= reverse' "$BASE_RULES" > "$RULES"
reset_log
write_response "$RESPONSE" rule_2 0.99
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF" --project pager
expect_code 0 "$code" "shared-quota unmet profile floor exits 0"
assert_contains "$out" '  status: clear' "shared-quota unmet profile floor status"
assert_contains "$out" "  profile: --harness 'codex' --model 'gpt-5.6-sol'" "shared-quota unmet profile floor picks the floored profile first in declared order"
assert_not_contains "$out" 'not eligible' "shared-quota unmet profile floor marks no candidate ineligible"
assert_contains "$out" 'quota ranking off: home declares a single shared quota' "unmet profile floor candidates state quota ranking is off"
assert_absent "$LOG/quota-axi.calls" "shared-quota unmet profile floor never reads quota-axi"
pass "shared-quota bypasses an unmet profile-level floor: the first declared profile wins with no quota call"

# --- shared-quota: preferred_provider still narrows the pool ------------------
# The matched rule declares claude first, then two codex-family profiles; the
# home prefers codex, so the first declared codex profile wins.
jq '.shared_quota = true | .preferred_provider = "codex" | .rules[3].use = [
  {harness:"claude",model:"sonnet",effort:"high"},
  {harness:"pi",model:"openai-codex/gpt-5.6-sol",provider:"codex"},
  {harness:"codex",model:"gpt-5.6-sol"}]' "$BASE_RULES" > "$RULES"
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF" --project pager
expect_code 0 "$code" "shared-quota preferred_provider exits 0"
assert_contains "$out" '  status: clear' "shared-quota preferred_provider status"
assert_contains "$out" '  preferred_provider: codex: prefer eligible family candidates' "shared-quota still applies the family preference"
assert_contains "$out" "  profile: --harness 'pi' --model 'openai-codex/gpt-5.6-sol'" "shared-quota preferred_provider picks the first declared preferred-family profile"
assert_absent "$LOG/quota-axi.calls" "shared-quota preferred_provider never reads quota-axi"
[ "$(printf '%s\n' "$out" | grep -c '^  candidate: ')" -eq 3 ] || fail "shared-quota preferred_provider lists every candidate"
[ "$(printf '%s\n' "$out" | grep '^  candidate: ' | grep -c 'quota ranking off: home declares a single shared quota')" -eq 3 ] ||
  fail "shared-quota preferred_provider states the opt-out on every candidate line"
pass "shared-quota keeps preferred_provider narrowing: the preferred family wins in declared order with no quota call"

# restore the shared response fixture for the false-path test below
write_response "$RESPONSE" rule_4 0.9

# --- shared_quota false: byte-for-byte the quota-ranked path ------------------
jq '.shared_quota = false' "$BASE_RULES" > "$RULES"
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF" --project pager
expect_code 0 "$code" "shared_quota false exits 0"
assert_contains "$out" "  profile: --harness 'cursor' --model 'cursor-grok-4.6-medium'" "shared_quota false keeps the spendPriority argmax"
assert_not_contains "$out" 'quota ranking off' "shared_quota false prints no opt-out wording"
[ -f "$LOG/quota-axi.calls" ] || fail "shared_quota false still reads quota-axi"
assert_contains "$out" 'spendPriority=' "shared_quota false prints quota evidence"
pass "shared_quota false keeps the unchanged quota-ranked behavior"
cp "$BASE_RULES" "$RULES"

# --- declared account lists: each declared account is its own candidate --------
# With config/claude-accounts or config/codex-accounts, the ambient quota row
# describes only one account, so a runner's profile expands into one candidate
# per declared entry, each bound to that entry's own --profile-only reading, and
# a clear result names the entry as --account.
ACCT_ROOT="$TMP_ROOT/acct"
ACCT_HOME="$ACCT_ROOT/home"
SECOND_CLAUDE="$ACCT_ROOT/claude-second"
SECOND_CODEX="$ACCT_ROOT/codex-second"
ACCT_RULES="$TMP_ROOT/acct-rules.json"
ACCT_QUOTA="$TMP_ROOT/acct-quota.json"
mkdir -p "$ACCT_HOME/.claude" "$ACCT_HOME/.codex" "$SECOND_CLAUDE" "$SECOND_CODEX"
# The incident: the ambient (ordinary) Claude account is nearly spent, the
# second is nearly untouched, and Codex ranks below what the second would.
jq '.rules[3].use = [
      {harness:"claude",model:"sonnet",effort:"high",floor:{scope:"all_models",min_percent:25}},
      {harness:"codex",model:"gpt-5.6-sol"}]' "$BASE_RULES" > "$ACCT_RULES"
jq '(.providers[] | select(.provider == "claude").quotaSemantics.effectiveAvailability[0]) |=
      (.effectivePercentRemaining = 3 | .selection.spendPriority = -2.1) |
    (.providers[] | select(.provider == "codex").quotaSemantics.effectiveAvailability[0]) |=
      (.effectivePercentRemaining = 40 | .selection.spendPriority = -0.85)' "$QUOTA" > "$ACCT_QUOTA"

acct_quota() {  # <dir> <provider> <pct> <spendPriority> [runway] [fable-pct]
  local dir=$1 provider=$2 pct=$3 sp=$4 runway=${5:-through_reset} fable=${6:-}
  mkdir -p "$dir"
  jq -n --arg provider "$provider" --argjson pct "$pct" --argjson sp "$sp" --arg runway "$runway" --arg fable "$fable" '{
    schemaVersion: 5,
    providers: [{provider: $provider, quotaSemantics: {status: "known", effectiveAvailability: ([
      {scope: "all_models", status: "known", effectivePercentRemaining: $pct, runway: {status: $runway}, selection: {spendPriority: $sp}}
    ] + (if $fable == "" then [] else [
      {scope: "model:fable", status: "known", effectivePercentRemaining: ($fable | tonumber), runway: {status: "through_reset"}, selection: {spendPriority: $sp}}
    ] end))}}]
  }' > "$dir/quota.json"
}

# run_accounts: the resolver against the ambient fixture, an isolated HOME for
# the ordinary roots, and the account lists the case wrote.
run_accounts() {
  reset_log
  rm -f "$ACCT_HOME/.claude/quota.json" "$ACCT_HOME/.codex/quota.json" "$SECOND_CLAUDE/quota.json" "$SECOND_CODEX/quota.json"
  write_response "$RESPONSE" rule_4 0.9
  QUOTA_AXI_FIXTURE="$ACCT_QUOTA" HOME="$ACCT_HOME" TYPESAFE_API_KEY=$KEY "$@"
}

# Reproduction: today's resolver reads only the ambient row (3% < the 25% floor),
# marks Claude not eligible, and sends the work to Codex although the second
# account has 98% and the best spendPriority.
cp "$ACCT_RULES" "$RULES"
printf 'ordinary\n%s\n' "$SECOND_CLAUDE" > "$HOME_DIR/config/claude-accounts"
reset_log
rm -f "$ACCT_HOME/.claude/quota.json"
acct_quota "$ACCT_HOME/.claude" claude 3 -2.1
acct_quota "$SECOND_CLAUDE" claude 98 1.67
write_response "$RESPONSE" rule_4 0.9
QUOTA_AXI_FIXTURE="$ACCT_QUOTA" HOME="$ACCT_HOME" TYPESAFE_API_KEY=$KEY run code out err "$BRIEF" --project pager
expect_code 0 "$code" "declared Claude accounts exit 0"
assert_contains "$out" '  status: clear' "declared Claude accounts resolve clear"
assert_contains "$out" "  profile: --harness 'claude' --model 'sonnet' --effort 'high' --account '$SECOND_CLAUDE'" \
  "the second Claude account wins on spendPriority and the profile line names it with --account"
assert_contains "$out" "account=ordinary" "the ordinary Claude account is its own candidate line"
assert_contains "$out" "account=$SECOND_CLAUDE" "the second Claude account is its own candidate line"
printf '%s\n' "$out" | grep "account=ordinary" | grep -q 'not eligible: profile floor all_models below 25%' ||
  fail "the ordinary account is below the profile floor on its own row, not the ambient one"
printf '%s\n' "$out" | grep "account=$SECOND_CLAUDE" | grep -q 'remaining=98%  spendPriority=1.67' ||
  fail "the second account carries its own measured row"
printf '%s\n' "$out" | grep "account=$SECOND_CLAUDE" | grep -q -- '-> eligible$' || fail "the second account is eligible"
pass "each declared Claude account is its own candidate, measured on its own row, and the clear profile names the account"

# Every account below the floor: the Claude candidates are all ineligible.
run_accounts true
acct_quota "$ACCT_HOME/.claude" claude 3 -2.1
acct_quota "$SECOND_CLAUDE" claude 10 -1.2
QUOTA_AXI_FIXTURE="$ACCT_QUOTA" HOME="$ACCT_HOME" TYPESAFE_API_KEY=$KEY run code out err "$BRIEF" --project pager
expect_code 0 "$code" "all accounts below the floor exit 0"
assert_contains "$out" "  profile: --harness 'codex' --model 'gpt-5.6-sol'" "Codex wins when every Claude account is below the floor"
assert_not_contains "$out" '--account' "a non-account runner's profile line carries no --account"
[ "$(printf '%s\n' "$out" | grep -c 'not eligible: profile floor all_models below 25%')" -eq 2 ] ||
  fail "both Claude accounts are not eligible on their own rows"
pass "all declared Claude accounts below the floor leave the Claude profile ineligible"

# One account unmeasurable: it stays eligible with disclosed uncertainty and
# never outranks a measured account.
run_accounts true
acct_quota "$ACCT_HOME/.claude" claude 60 0.5
QUOTA_AXI_FIXTURE="$ACCT_QUOTA" HOME="$ACCT_HOME" TYPESAFE_API_KEY=$KEY run code out err "$BRIEF" --project pager
expect_code 0 "$code" "one unmeasurable account exits 0"
assert_contains "$out" "  profile: --harness 'claude' --model 'sonnet' --effort 'high' --account 'ordinary'" "the measured account is chosen"
printf '%s\n' "$out" | grep "account=$SECOND_CLAUDE" | grep -q -- '-> eligible, unranked: .*quota-axi could not read this account.*disclosed uncertainty' ||
  fail "the unmeasurable account is eligible and unranked with its reason disclosed"
assert_contains "$out" 'unranked (claude)' "the unranked account is summarized in a note"
pass "an unmeasurable declared account stays eligible with disclosed uncertainty and is never ranked"

# An unmeasurable account alone is not rankable, so the rankable Codex wins.
run_accounts true
printf 'ordinary\n' > "$HOME_DIR/config/claude-accounts"
QUOTA_AXI_FIXTURE="$ACCT_QUOTA" HOME="$ACCT_HOME" TYPESAFE_API_KEY=$KEY run code out err "$BRIEF" --project pager
assert_contains "$out" "  profile: --harness 'codex' --model 'gpt-5.6-sol'" "a lone unmeasured account does not displace a rankable candidate"
printf '%s\n' "$out" | grep "account=ordinary" | grep -q 'eligible, unranked' || fail "the lone unmeasured account is disclosed"
printf 'ordinary\n%s\n' "$SECOND_CLAUDE" > "$HOME_DIR/config/claude-accounts"
pass "an unmeasured account is disclosed but does not displace a measured candidate"

# Each account is read once under its own root; the ambient snapshot is read once.
run_accounts true
acct_quota "$ACCT_HOME/.claude" claude 3 -2.1
acct_quota "$SECOND_CLAUDE" claude 98 1.67
QUOTA_AXI_FIXTURE="$ACCT_QUOTA" HOME="$ACCT_HOME" TYPESAFE_API_KEY=$KEY run code out err "$BRIEF" --project pager
assert_equals "1" "$(grep -c '^--json$' "$LOG/quota-axi.calls")" "the ambient snapshot is still read once"
assert_equals "2" "$(grep -c -- '--provider claude --profile-only --json' "$LOG/quota-axi.calls")" "each declared account is read exactly once"
assert_contains "$(cat "$LOG/quota-axi.roots")" "$ACCT_HOME/.claude --provider claude" "ordinary is read from ~/.claude"
assert_contains "$(cat "$LOG/quota-axi.roots")" "$SECOND_CLAUDE --provider claude" "the second account is read from its own root"
pass "each declared account is measured once through the per-account read"

# A rule-level floor on the Claude family is satisfied by any declared account:
# the ambient fable row (15%) is below the 20% floor, the second account's is not.
run_accounts true
cp "$BASE_RULES" "$RULES"
write_response "$RESPONSE" rule_1 0.9
sed -i 's/"rule_1": 0.01/"rule_1": 0.96/; s/"rule_4": 0.96/"rule_4": 0.01/' "$RESPONSE"
acct_quota "$ACCT_HOME/.claude" claude 40 0.2 through_reset 15
acct_quota "$SECOND_CLAUDE" claude 90 1.0 through_reset 60
QUOTA_AXI_FIXTURE="$QUOTA" HOME="$ACCT_HOME" TYPESAFE_API_KEY=$KEY run code out err "$BRIEF" --project pager
expect_code 0 "$code" "rule floor with declared accounts exits 0"
assert_contains "$out" "  profile: --harness 'claude' --model 'fable' --effort 'xhigh' --account '$SECOND_CLAUDE'" \
  "the rule floor is met by the second account, so the rule is kept and names that account"
acct_quota "$SECOND_CLAUDE" claude 90 1.0 through_reset 12
QUOTA_AXI_FIXTURE="$QUOTA" HOME="$ACCT_HOME" TYPESAFE_API_KEY=$KEY run code out err "$BRIEF" --project pager
assert_contains "$out" 'fall through to default' "every account below the rule floor falls through to default"
assert_contains "$out" "  profile: --harness 'claude' --model 'opus' --account '$SECOND_CLAUDE'" "the default's own Claude profile is expanded per account and chosen on its best account"
assert_not_contains "$out" "'fable'" "the rule's fable profile is not offered once its floor fails on every account"
rm -f "$HOME_DIR/config/claude-accounts"
pass "a rule-level floor on a declared-account runner is judged on every declared account"

# The Codex list expands the same way, bound to each CODEX_HOME's own reading.
cp "$ACCT_RULES" "$RULES"
jq '.rules[3].use = [
      {harness:"claude",model:"sonnet",effort:"high"},
      {harness:"codex",model:"gpt-5.6-sol",floor:{scope:"all_models",min_percent:50}}]' "$BASE_RULES" > "$RULES"
jq '(.providers[] | select(.provider == "claude").quotaSemantics.effectiveAvailability[0].selection.spendPriority) = -3' "$QUOTA" > "$ACCT_QUOTA"
printf 'ordinary\n%s\n' "$SECOND_CODEX" > "$HOME_DIR/config/codex-accounts"
run_accounts true
acct_quota "$ACCT_HOME/.codex" codex 10 -2
acct_quota "$SECOND_CODEX" codex 80 0.9
QUOTA_AXI_FIXTURE="$ACCT_QUOTA" HOME="$ACCT_HOME" TYPESAFE_API_KEY=$KEY run code out err "$BRIEF" --project pager
expect_code 0 "$code" "declared Codex accounts exit 0"
assert_contains "$out" "  profile: --harness 'codex' --model 'gpt-5.6-sol' --account '$SECOND_CODEX'" "the second Codex home wins and the profile line names it"
printf '%s\n' "$out" | grep "account=ordinary" | grep -q 'not eligible: profile floor all_models below 50%' ||
  fail "the ordinary Codex home is judged on its own row"
assert_not_contains "$(printf '%s\n' "$out" | grep 'candidate: claude')" 'account=' "the Claude candidate is untouched by a Codex-only list"
assert_equals "2" "$(grep -c -- '--provider codex --profile-only --json' "$LOG/quota-axi.calls")" "each declared Codex home is read once"
pass "declared Codex homes are candidates measured on their own readings"
rm -f "$HOME_DIR/config/codex-accounts"

# A refused account list is config, so it exits 2 before the brief is sent.
cp "$ACCT_RULES" "$RULES"
printf 'ordinary\nordinary\n' > "$HOME_DIR/config/codex-accounts"
run_accounts true
QUOTA_AXI_FIXTURE="$ACCT_QUOTA" HOME="$ACCT_HOME" TYPESAFE_API_KEY=$KEY run code out err "$BRIEF" --project pager
expect_code 2 "$code" "a duplicate declared account list is refused"
assert_equals '' "$out" "a refused account list prints no resolution"
assert_absent "$LOG/argv" "a refused account list makes no network call"
assert_absent "$LOG/quota-axi.calls" "a refused account list reads no quota"
pass "a malformed account list is refused before anything is sent"

# A runner the rules never name is not read, so its broken list blocks nothing.
jq '.rules |= map(.use = {harness:"claude",model:"sonnet",effort:"high"} | del(.floor))
    | .default = {harness:"claude",model:"sonnet",effort:"high"}' "$ACCT_RULES" > "$RULES"
printf 'ordinary\nordinary\n' > "$HOME_DIR/config/codex-accounts"
run_accounts true
QUOTA_AXI_FIXTURE="$ACCT_QUOTA" HOME="$ACCT_HOME" TYPESAFE_API_KEY=$KEY run code out err "$BRIEF" --project pager
expect_code 0 "$code" "a broken list for an unused runner does not block intake"
assert_contains "$out" '  status: clear' "a Claude-only rules file resolves despite a broken Codex list"
pass "an account list for a runner the rules never name is not validated"
rm -f "$HOME_DIR/config/codex-accounts"

# With no account list the output is exactly what the ambient snapshot gives,
# and no per-account read happens.
cp "$ACCT_RULES" "$RULES"
jq '(.providers[] | select(.provider == "claude").quotaSemantics.effectiveAvailability[0]) |=
      (.effectivePercentRemaining = 3 | .selection.spendPriority = -2.1) |
    (.providers[] | select(.provider == "codex").quotaSemantics.effectiveAvailability[0]) |=
      (.effectivePercentRemaining = 40 | .selection.spendPriority = -0.85)' "$QUOTA" > "$ACCT_QUOTA"
run_accounts true
QUOTA_AXI_FIXTURE="$ACCT_QUOTA" HOME="$ACCT_HOME" TYPESAFE_API_KEY=$KEY run code out err "$BRIEF" --project pager
expect_code 0 "$code" "no account list exits 0"
assert_not_contains "$out" 'account' "no account list prints no account wording"
assert_equals '--json' "$(cat "$LOG/quota-axi.calls")" "no account list makes the one ambient read only"
assert_equals "0" "$(grep -c . "$LOG/quota-axi.roots" 2>/dev/null || echo 0)" "no account list reads no account root"
assert_equals "  candidate: claude:sonnet  provider=claude  scope=all_models  remaining=3%  spendPriority=-  runway=projected_exhaustion  -> not eligible: profile floor all_models below 25%" \
  "$(printf '%s\n' "$out" | grep '^  candidate: claude:')" "the Claude candidate line is the ambient-row line, unchanged"
pass "without an account list the resolver output and quota reads are unchanged"
cp "$BASE_RULES" "$RULES"
cp "$QUOTA" "$ACCT_QUOTA"

# --- rule selector: an opt-in per-rule answer ----------------------------------
# rule_4 without a selector resolves to the spendPriority argmax (cursor);
# every selector case below keeps that fixture so the selector's effect is
# observable against the unchanged ranking.
SEL_RULES="$TMP_ROOT/selector-rules.json"
SEL_ANSWER_FILE="$TMP_ROOT/selector-answer.json"
jq '.rules[3].selector = ["fake-selector", "flex", "--json"]' "$BASE_RULES" > "$SEL_RULES"
printf '%s\n' '{"answer": "sonnet", "why": "gate reading"}' > "$SEL_ANSWER_FILE"

cp "$SEL_RULES" "$RULES"
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY FAKE_SELECTOR_OUT="$SEL_ANSWER_FILE" run code out err "$BRIEF"
expect_code 0 "$code" "selector answer resolves"
assert_contains "$out" '  status: clear' "selector answer status"
assert_contains "$out" "  profile: --harness 'claude' --model 'sonnet' --effort 'high'" "the answered candidate wins over the spendPriority argmax"
assert_contains "$out" '  selector: fake-selector flex --json -> sonnet' "the selector answer is disclosed"
assert_contains "$out" 'candidate: cursor:cursor-grok-4.6-medium' "every candidate is still accounted for"
assert_equals 'flex --json' "$(cat "$LOG/selector.argv")" "the selector command ran once with its declared arguments"
pass "rule selector: an answer picks the matching candidate instead of the spendPriority argmax"

printf '%s\n' '{"answer": "wait"}' > "$SEL_ANSWER_FILE"
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY FAKE_SELECTOR_OUT="$SEL_ANSWER_FILE" run code out err "$BRIEF"
expect_code 0 "$code" "selector wait exits 0"
assert_contains "$out" '  status: wait' "selector wait status"
assert_not_contains "$out" '  profile:' "a wait result authorizes no profile"
assert_contains "$out" 'reason: selector fake-selector flex --json answered wait; the item stays queued' "the wait reason names the selector answer"
assert_equals 'flex --json' "$(cat "$LOG/selector.argv")" "the wait run asked the selector once"
SEL_TASK_DIR="$HOME_DIR/data/sel-wait"
mkdir -p "$SEL_TASK_DIR"
cp "$BRIEF" "$SEL_TASK_DIR/brief.md"
TYPESAFE_API_KEY=$KEY FAKE_SELECTOR_OUT="$SEL_ANSWER_FILE" run code out err "$SEL_TASK_DIR/brief.md" --project pager
assert_equals 'sel-wait wait null' "$(jq -r '"\(.task) \(.status) \(.profile)"' "$SEL_TASK_DIR/dispatch-resolution.json")" "a wait run records wait with a null profile for fm-spawn"
pass "rule selector: wait keeps the item queued, records wait, and authorizes no profile"

: > "$SEL_ANSWER_FILE"
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY FAKE_SELECTOR_OUT="$SEL_ANSWER_FILE" FAKE_SELECTOR_EXIT=3 run code out err "$BRIEF"
expect_code 0 "$code" "a failing selector still resolves"
assert_contains "$out" '  status: clear' "the fallback keeps a clear result"
assert_contains "$out" "  profile: --harness 'cursor' --model 'cursor-grok-4.6-medium'" "the fallback is the existing spendPriority argmax"
assert_contains "$out" 'selector: fake-selector flex --json unavailable (failed with exit 3); fell back to the existing selection' "the failure is disclosed in the dispatch account"
pass "rule selector: a failing command falls back to the existing selection"

jq '.rules[3].selector = ["no-such-selector-command-xyz"]' "$BASE_RULES" > "$RULES"
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
expect_code 0 "$code" "a missing selector still resolves"
assert_contains "$out" 'selector: no-such-selector-command-xyz unavailable (command not found); fell back to the existing selection' "the missing command is disclosed"
assert_contains "$out" "  profile: --harness 'cursor' --model 'cursor-grok-4.6-medium'" "the missing selector falls back to the argmax"
pass "rule selector: a missing command falls back and discloses"

jq '.rules[3].selector = ["hanging-selector"]' "$BASE_RULES" > "$RULES"
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
expect_code 0 "$code" "a hanging selector is bounded"
assert_contains "$out" 'selector: hanging-selector unavailable (did not answer within 5s); fell back to the existing selection' "the bound is disclosed"
assert_contains "$out" "  profile: --harness 'cursor' --model 'cursor-grok-4.6-medium'" "the bound falls back to the argmax"
pass "rule selector: a command that never answers is bounded and falls back"

for malformed in 'not json' '{"answer": 42}' '{"answer": ""}' '{"answer": "claude"}' '{"provider": "claude"}' '[]' ''; do
  printf '%s\n' "$malformed" > "$SEL_ANSWER_FILE"
  reset_log
  write_response "$RESPONSE" rule_4 0.9
  cp "$SEL_RULES" "$RULES"
  TYPESAFE_API_KEY=$KEY FAKE_SELECTOR_OUT="$SEL_ANSWER_FILE" run code out err "$BRIEF"
  expect_code 0 "$code" "a malformed selector answer still resolves"
  assert_contains "$out" 'unavailable (output is not a JSON object with an answer of local, gemini, sonnet, or wait); fell back' "the malformed answer is disclosed"
  assert_contains "$out" "  profile: --harness 'cursor' --model 'cursor-grok-4.6-medium'" "the malformed answer falls back to the argmax"
done
pass "rule selector: an answer outside the contract falls back and discloses"

printf '%s\n' '{"answer": "local"}' > "$SEL_ANSWER_FILE"
cp "$SEL_RULES" "$RULES"
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY FAKE_SELECTOR_OUT="$SEL_ANSWER_FILE" run code out err "$BRIEF"
expect_code 0 "$code" "an unmatched answer still resolves"
assert_contains "$out" 'selector: fake-selector flex --json -> local; no eligible candidate in the pool matches that answer; fell back to the existing selection' "the unmatched answer is disclosed"
assert_contains "$out" "  profile: --harness 'cursor' --model 'cursor-grok-4.6-medium'" "the unmatched answer falls back to the argmax"
pass "rule selector: an answer matching no candidate falls back and discloses"

FLEX_RULES="$TMP_ROOT/flex-rules.json"
jq '.rules[3].selector = ["fake-selector"] | .rules[3].use = [
  {harness:"cursor",model:"cursor-grok-4.6-medium"},
  {harness:"claude",model:"opus"},
  {harness:"claude",model:"claude-sonnet-5-5",effort:"medium"},
  {harness:"agy",model:"Gemini 3.8 Flash (High)"},
  {harness:"pi",model:"strata/qwen",provider:"local"}]' "$BASE_RULES" > "$FLEX_RULES"

while IFS='|' read -r answer expected; do
  printf '{"answer": "%s"}\n' "$answer" > "$SEL_ANSWER_FILE"
  cp "$FLEX_RULES" "$RULES"
  reset_log
  write_response "$RESPONSE" rule_4 0.9
  TYPESAFE_API_KEY=$KEY FAKE_SELECTOR_OUT="$SEL_ANSWER_FILE" run code out err "$BRIEF"
  expect_code 0 "$code" "answer $answer resolves"
  assert_contains "$out" '  status: clear' "answer $answer status"
  assert_contains "$out" "  profile: $expected" "answer $answer maps by harness and model"
done <<'CASES'
local|--harness 'pi' --model 'strata/qwen'
gemini|--harness 'agy' --model 'Gemini 3.8 Flash (High)'
sonnet|--harness 'claude' --model 'claude-sonnet-5-5' --effort 'medium'
CASES
pass "rule selector: local, gemini, and sonnet map to candidates by harness and model"

jq '.providers |= map(select(.provider != "agy"))' "$QUOTA" > "$TMP_ROOT/no-agy-quota.json"
printf '%s\n' '{"answer": "gemini"}' > "$SEL_ANSWER_FILE"
cp "$FLEX_RULES" "$RULES"
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY FAKE_SELECTOR_OUT="$SEL_ANSWER_FILE" QUOTA_AXI_FIXTURE="$TMP_ROOT/no-agy-quota.json" run code out err "$BRIEF"
assert_contains "$out" '  status: clear' "an answered candidate without a quota row stays clear"
assert_contains "$out" "  profile: --harness 'agy' --model 'Gemini 3.8 Flash (High)'" "a missing quota row does not skip the answered candidate"
pass "rule selector: an answered candidate with no quota row is still selected"

jq '.rules[3].use |= map(if .model == "claude-sonnet-5-5" then . + {floor: {scope: "model:missing-floor", min_percent: 50}} else . end)' "$FLEX_RULES" > "$TMP_ROOT/floored-sonnet-rules.json"
printf '%s\n' '{"answer": "sonnet"}' > "$SEL_ANSWER_FILE"
cp "$TMP_ROOT/floored-sonnet-rules.json" "$RULES"
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY FAKE_SELECTOR_OUT="$SEL_ANSWER_FILE" run code out err "$BRIEF"
expect_code 0 "$code" "a floored unranked match still resolves"
assert_contains "$out" '  status: clear' "the floored match does not block the run"
assert_contains "$out" 'selector: fake-selector -> sonnet; every candidate matching that answer is unranked and its declared floor cannot be verified; treated as unmatched; fell back to the existing selection' "the floored-unverifiable match is disclosed as unmatched"
assert_not_contains "$out" "  profile: --harness 'claude' --model 'claude-sonnet-5-5'" "the floored-unverifiable candidate is not chosen"
assert_contains "$out" "  profile: --harness 'cursor' --model 'cursor-grok-4.6-medium'" "the fallback is the existing spendPriority argmax"
pass "rule selector: an unranked match with an unverifiable floor is treated as unmatched and falls back"
jq '(.providers[] | select(.provider == "agy").quotaSemantics.effectiveAvailability[]) |=
      (.status = "known" | .effectivePercentRemaining = 80 | del(.selection.spendPriority))' "$QUOTA" > "$TMP_ROOT/agy-no-priority-quota.json"
jq '.rules[3].use |= map(if .harness == "agy" then . + {floor: {scope: "all_models", min_percent: 20}} else . end)' "$FLEX_RULES" > "$RULES"
printf '%s\n' '{"answer": "gemini"}' > "$SEL_ANSWER_FILE"
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY FAKE_SELECTOR_OUT="$SEL_ANSWER_FILE" QUOTA_AXI_FIXTURE="$TMP_ROOT/agy-no-priority-quota.json" run code out err "$BRIEF"
assert_contains "$out" '  status: clear' "a cleared floor without spendPriority stays clear"
assert_contains "$out" "  profile: --harness 'agy' --model 'Gemini 3.8 Flash (High)'" "a verified and cleared floor keeps the unranked answered candidate selectable"
assert_not_contains "$out" 'fell back' "a cleared floor is not reported as a fallback"
pass "rule selector: an unranked match with a cleared floor is still selected"
printf '%s\n' '{"answer": "gemini"}' > "$SEL_ANSWER_FILE"

jq '.preferred_provider = "claude" | del(.rules[3].use[2])' "$FLEX_RULES" > "$RULES"
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY FAKE_SELECTOR_OUT="$SEL_ANSWER_FILE" run code out err "$BRIEF"
assert_contains "$out" 'selector: fake-selector -> gemini; no eligible candidate in the pool matches that answer; fell back to the existing selection' "an answer outside the preferred pool is disclosed"
assert_contains "$out" "  profile: --harness 'claude' --model 'opus'" "the fallback stays in the preferred pool"
printf '%s\n' '{"answer": "sonnet"}' > "$SEL_ANSWER_FILE"
jq '.preferred_provider = "claude"' "$FLEX_RULES" > "$RULES"
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY FAKE_SELECTOR_OUT="$SEL_ANSWER_FILE" run code out err "$BRIEF"
assert_contains "$out" "  profile: --harness 'claude' --model 'claude-sonnet-5-5'" "the answer picks within the preferred pool"
pass "rule selector: preferred_provider narrows the pool before the answer picks"

jq '.rules[0].selector = ["fake-selector"]' "$BASE_RULES" > "$RULES"
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
expect_code 0 "$code" "an unmatched rule selector does not block"
assert_contains "$out" '  status: clear' "the run resolves without touching the selector"
assert_not_contains "$out" '  selector:' "no selector line appears for an unmatched rule"
assert_absent "$LOG/selector.argv" "the selector command never ran for an unmatched rule"
pass "rule selector: the selector runs only for the matched rule"

jq '.rules[2].selector = ["fake-selector"]' "$BASE_RULES" > "$RULES"
reset_log
write_response "$RESPONSE" rule_3 0.9
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
expect_code 0 "$code" "an approval rule with a selector resolves to an escalation"
assert_contains "$out" '  status: escalate' "the approval rule still escalates"
assert_absent "$LOG/selector.argv" "the selector never runs for an approval rule"
pass "rule selector: an approval-gated rule escalates before any selector runs"

jq '.shared_quota = true | .rules[3].selector = ["fake-selector"]' "$BASE_RULES" > "$RULES"
printf '%s\n' '{"answer": "sonnet"}' > "$SEL_ANSWER_FILE"
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY FAKE_SELECTOR_OUT="$SEL_ANSWER_FILE" run code out err "$BRIEF"
expect_code 0 "$code" "shared quota with a selector resolves"
assert_contains "$out" '  status: clear' "shared quota keeps a clear result"
assert_contains "$out" "  profile: --harness 'claude' --model 'sonnet'" "the answer applies without quota ranking"
assert_absent "$LOG/quota-axi.calls" "the shared-quota home still makes no quota call"
pass "rule selector: the answer applies under the shared-quota opt-out"

for bad in '"fake-selector"' '[]' '[""]' '[42]' 'null' '{}' '["ok", 5]'; do
  jq --argjson bad "$bad" '.rules[3].selector = $bad' "$BASE_RULES" > "$RULES"
  reset_log
  write_response "$RESPONSE" rule_4 0.9
  TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
  expect_code 2 "$code" "a malformed selector field is refused"
  assert_contains "$err" 'rule selector must be a non-empty array of non-empty strings' "the malformed selector names the field"
  assert_absent "$LOG/argv" "the malformed selector never reaches the rule matcher"
  assert_absent "$LOG/quota-axi.calls" "the malformed selector reads no quota"
done
pass "rule selector: a malformed field is an actionable configuration error"
cp "$BASE_RULES" "$RULES"

printf '# all fm-dispatch-resolve tests passed\n'
