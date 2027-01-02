#!/usr/bin/env bash
# Behavior tests for Antigravity CLI (agy) as a firstmate PRIMARY and SECONDMATE
# harness (.agents/hooks.json, bin/fm-sessionstart-agy.sh,
# bin/fm-turnend-guard-agy.sh, bin/fm-turnend-guard.sh --agy,
# PreToolUse --agy seatbelts, session-lock agy ancestry, and supervision model).
# shellcheck disable=SC2016 # single quotes are deliberate: $FM_HOME expands inside the fake harness child
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-agy-primary)
fm_git_identity fmtest fmtest@example.invalid

FAKEBIN=$(fm_fakebin "$TMP_ROOT")
CC_BIN=$(command -v cc 2>/dev/null || command -v gcc 2>/dev/null || true)
[ -n "$CC_BIN" ] || fail "a C compiler is required to build the fake agy process"
cat > "$TMP_ROOT/fake-agy.c" <<'C'
#include <errno.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

int main(int argc, char **argv) {
  int status;
  pid_t child;
  if (argc != 3 || strcmp(argv[1], "-c") != 0) return 64;
  child = fork();
  if (child < 0) return 70;
  if (child == 0) {
    execl("/bin/bash", "bash", "-c", argv[2], (char *)0);
    _exit(127);
  }
  while (waitpid(child, &status, 0) < 0) {
    if (errno != EINTR) return 71;
  }
  if (WIFEXITED(status)) return WEXITSTATUS(status);
  if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
  return 72;
}
C
"$CC_BIN" -o "$FAKEBIN/agy" "$TMP_ROOT/fake-agy.c" \
  || fail "could not build the fake agy process"
FAKE_AGY="$FAKEBIN/agy"

run_under_agy() {
  env -u CLAUDECODE -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID \
      -u CURSOR_AGENT -u CURSOR_INVOKED_AS \
      -u GEMINI_CLI -u ATLASSIAN_AGENT_TYPE -u ROVODEV_CLI \
      -u PI_CODING_AGENT -u FM_PI_HARNESS -u FM_OMP_HARNESS -u GROK_AGENT \
      "$@" "$FAKE_AGY" -c "$AGY_CHILD_CMD"
}

install_scripts() {
  local dir=$1 f
  mkdir -p "$dir/bin" "$dir/docs" "$dir/.agents"
  for f in fm-sessionstart-agy.sh fm-turnend-guard-agy.sh \
           fm-turnend-guard.sh fm-sessionstart-run.sh fm-sessionstart-nudge.sh \
           fm-arm-pretool-check.sh fm-cd-pretool-check.sh fm-subagent-pretool-check.sh \
           fm-claude-stop-autoarm.sh fm-hook-host-lib.sh \
           fm-primary-scope-lib.sh fm-supervision-lib.sh fm-wake-lib.sh fm-path-lib.sh \
           fm-session-lock-lib.sh fm-omp-process-lib.sh fm-agy-process-lib.sh fm-cursor-lib.sh fm-gemini-lib.sh fm-hermes-process-lib.sh fm-quarscope-process-lib.sh fm-operational-input.sh \
           fm-supervision-instructions.sh fm-harness.sh fm-lock.sh \
           fm-gate-refuse-lib.sh fm-afk-contract.sh fm-classify-lib.sh fm-timeout-lib.sh \
           fm-supervision-engine-lib.sh fm-lease-lib.sh; do
    if [ -f "$ROOT/bin/$f" ]; then
      cp "$ROOT/bin/$f" "$dir/bin/$f"
      chmod +x "$dir/bin/$f"
    fi
  done
  cp "$ROOT/bin/fm-arm-command-policy.mjs" "$dir/bin/fm-arm-command-policy.mjs"
  cp "$ROOT/bin/fm-cd-command-policy.mjs" "$dir/bin/fm-cd-command-policy.mjs"
  cp -R "$ROOT/docs/supervision-protocols" "$dir/docs/supervision-protocols"
  if [ -f "$ROOT/.agents/hooks.json" ]; then
    cp "$ROOT/.agents/hooks.json" "$dir/.agents/hooks.json"
  fi
}

make_primary_dir() {
  local dir=$1
  mkdir -p "$dir/state" "$dir/data" "$dir/config"
  git init -q -b main "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
  install_scripts "$dir"
  printf '%s\n' "$dir"
}

install_digest_fixture() {
  local dir=$1
  cat > "$dir/bin/fm-session-start.sh" <<'SH'
#!/usr/bin/env bash
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:-$(cd "$SCRIPT_DIR/.." && pwd)}"
printf '%s\n' "$*" >> "$FM_HOME/state/digest-args"
"$SCRIPT_DIR/fm-lock.sh" || true
"$SCRIPT_DIR/fm-supervision-instructions.sh"
SH
  chmod +x "$dir/bin/fm-session-start.sh"
}

# An arm fixture standing in for bin/fm-watch-arm.sh, speaking its real output
# contract: a "watcher: ..." status line, then the watcher's reason line on an
# actionable close, or a FAILED line and a nonzero exit.
write_arm_fixture() {  # <dir> <kind>
  local dir=$1 kind=$2
  case "$kind" in
    actionable)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" >> "$FM_HOME/state/arm-ran"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'signal: state/task1.status\n'
exit 0
SH
      ;;
    failed)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" >> "$FM_HOME/state/arm-ran"
printf 'watcher: FAILED - no live watcher with a fresh beacon\n'
exit 1
SH
      ;;
    slow-failed)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" >> "$FM_HOME/state/arm-ran"
sleep 1.5
printf 'watcher: FAILED - cycle ended without an actionable reason\n'
exit 1
SH
      ;;
    attached-close)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" >> "$FM_HOME/state/arm-ran"
printf 'watcher: attached pid=%s (beacon 1s)\n' "$$"
exit 0
SH
      ;;
    slow)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" >> "$FM_HOME/state/arm-ran"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
i=0
while [ ! -e "$FM_HOME/state/arm-release" ] && [ "$i" -lt 600 ]; do
  sleep 0.05
  i=$((i + 1))
done
printf 'signal: state/task1.status\n'
exit 0
SH
      ;;
  esac
  chmod +x "$dir/bin/fm-watch-arm.sh"
}

# A supervision host fixture standing in for bin/fm-supervision-host.sh: it
# records its primary pin and arguments, then closes the way <kind> says.
write_host_fixture() {  # <dir> <kind>
  local dir=$1 kind=$2
  {
    printf '#!/usr/bin/env bash\n'
    printf 'printf "%%s\\t%%s\\n" "${FM_SUPERVISION_HOST_PRIMARY:-}" "$*" >> "$FM_HOME/state/host-ran"\n'
    case "$kind" in
      handback)
        printf 'printf "watcher: started pid=%%s (beacon fresh)\\n" "$$"\n'
        printf 'printf "stale: fixture-win needs a look\\n"\n'
        printf 'printf "supervision-host: the away session could not take this wake: fixture; this wake is yours\\n"\n'
        ;;
      stood-down)
        printf 'printf "supervision-host stood down: this session no longer owns supervision\\n"\n'
        ;;
    esac
    printf 'exit 0\n'
  } > "$dir/bin/fm-supervision-host.sh"
  chmod +x "$dir/bin/fm-supervision-host.sh"
}

make_healthy_watcher() {
  local dir=$1 pid=${2:-$$} identity
  mkdir -p "$dir/state/.watch.lock"
  [ -f "$dir/bin/fm-watch.sh" ] || {
    printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/bin/fm-watch.sh"
    chmod +x "$dir/bin/fm-watch.sh"
  }
  identity=$(fm_test_pid_identity "$pid")
  printf '%s\n' "$pid" > "$dir/state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$dir/state/.watch.lock/fm-home"
  printf '%s\n' "$dir/bin/fm-watch.sh" > "$dir/state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$dir/state/.watch.lock/pid-identity"
  : > "$dir/state/.last-watcher-beat"
}

# --- 1. .agents/hooks.json registration & CWD contract -----------------------

test_agents_hooks_json_registration_and_cwd_contract() {
  local reg dir cmd out status
  reg="$ROOT/.agents/hooks.json"
  [ -f "$reg" ] || fail "firstmate must ship a tracked .agents/hooks.json"
  # agy 1.4.9 reads every top-level key as a named hook spec and silently drops
  # the whole file on any other shape: SessionStart and Stop are flat handler
  # lists, PreToolUse is grouped under matcher/hooks.
  jq -e '
    type == "object" and length > 0
    and all(.[]; type == "object")
    and ([.[] | .SessionStart // empty | .[] | (.command | type) == "string"] | length > 0 and all)
    and ([.[] | .Stop // empty | .[] | (.command | type) == "string"] | length > 0 and all)
    and ([.[] | .PreToolUse // empty | .[] | (.matcher | type) == "string" and ([.hooks[].command | type == "string"] | length > 0 and all)] | length > 0 and all)
  ' "$reg" >/dev/null 2>&1 \
    || fail ".agents/hooks.json must be agy named hook specs with flat SessionStart/Stop and grouped PreToolUse handlers"
  jq -e '[.[] | .Stop // empty | .[].timeout] | length > 0 and all(. == 28800)' "$reg" >/dev/null 2>&1 \
    || fail ".agents/hooks.json Stop must allow the park the 28800s hook budget Cursor and Claude use"

  dir=$(make_primary_dir "$TMP_ROOT/hooks-cwd")
  install_digest_fixture "$dir"

  cmd=$(jq -r '[.[] | .SessionStart // empty | .[].command][0] // empty' "$reg")
  [ -n "$cmd" ] || fail "SessionStart hook command missing from .agents/hooks.json"

  AGY_CHILD_CMD='cd "$FM_HOME/.agents" && eval "$HOOK_CMD"'
  out=$(printf '{"sessionId":"s-1","conversationId":"c-1","workspacePaths":["%s"],"source":"new"}' "$dir" \
    | run_under_agy FM_HOME="$dir" HOOK_CMD="$cmd" 2>/dev/null)
  status=$?
  expect_code 0 "$status" "SessionStart hook command must succeed from .agents/ CWD"
  printf '%s' "$out" | jq -e '.injectSteps[0].systemMessage.systemMessage | length > 0' >/dev/null 2>&1 \
    || fail "SessionStart hook command from .agents/ CWD did not emit injectSteps JSON: $out"

  rm -f "$dir/state/.lock"
  AGY_CHILD_CMD='cd "$FM_HOME" && eval "$HOOK_CMD"'
  out=$(printf '{"sessionId":"s-1","conversationId":"c-1","workspacePaths":["%s"],"source":"new"}' "$dir" \
    | run_under_agy FM_HOME="$dir" HOOK_CMD="$cmd" 2>/dev/null)
  status=$?
  expect_code 0 "$status" "SessionStart hook command must succeed from repo root CWD"
  printf '%s' "$out" | jq -e '.injectSteps[0].systemMessage.systemMessage | length > 0' >/dev/null 2>&1 \
    || fail "SessionStart hook command from repo root CWD did not emit injectSteps JSON: $out"

  pass ".agents/hooks.json: valid JSON and hook commands resolve from both .agents/ and repo root"
}

# --- 2. bin/fm-sessionstart-agy.sh -------------------------------------------

test_sessionstart_agy_primary_secondmate_and_worktree_scope() {
  local dir out msg base sm wt
  dir=$(make_primary_dir "$TMP_ROOT/session-primary")
  install_digest_fixture "$dir"
  [ -x "$dir/bin/fm-sessionstart-agy.sh" ] || fail "bin/fm-sessionstart-agy.sh is missing or not executable"

  AGY_CHILD_CMD='"$FM_HOME/bin/fm-sessionstart-agy.sh"'
  out=$(printf '{"sessionId":"s-1","conversationId":"c-1","workspacePaths":["%s"],"source":"new"}' "$dir" \
    | run_under_agy FM_HOME="$dir" 2>/dev/null)
  [ -f "$dir/state/.lock" ] || fail "fm-sessionstart-agy.sh must acquire state/.lock in primary checkout"
  msg=$(printf '%s' "$out" | jq -r '.injectSteps[0].systemMessage.systemMessage // empty' 2>/dev/null)
  assert_contains "$msg" "SUPERVISION OPERATING INSTRUCTIONS - primary harness: agy" \
    "primary SessionStart must inject agy supervision instructions"

  base=$(make_primary_dir "$TMP_ROOT/session-base")
  sm="$TMP_ROOT/session-sm"
  fm_git_worktree "$base" "$sm" fm/agy-sm-home
  mkdir -p "$sm/state" "$sm/data" "$sm/config"
  : > "$sm/AGENTS.md"
  printf 'sm-agy\n' > "$sm/.fm-secondmate-home"
  install_scripts "$sm"
  install_digest_fixture "$sm"

  AGY_CHILD_CMD='"$FM_HOME/bin/fm-sessionstart-agy.sh"'
  out=$(printf '{"sessionId":"s-2","conversationId":"c-2","workspacePaths":["%s"],"source":"new"}' "$sm" \
    | run_under_agy FM_HOME="$sm" FM_ROOT_OVERRIDE="$sm" 2>/dev/null)
  [ -f "$sm/state/.lock" ] || fail "fm-sessionstart-agy.sh must acquire state/.lock in seeded secondmate worktree"
  msg=$(printf '%s' "$out" | jq -r '.injectSteps[0].systemMessage.systemMessage // empty' 2>/dev/null)
  assert_contains "$msg" "SUPERVISION OPERATING INSTRUCTIONS - primary harness: agy" \
    "secondmate SessionStart must inject agy supervision instructions"

  wt="$TMP_ROOT/session-crew-wt"
  git -C "$base" worktree add --quiet -b fm/agy-crew-wt "$wt"
  mkdir -p "$wt/state"
  : > "$wt/AGENTS.md"
  install_scripts "$wt"
  install_digest_fixture "$wt"

  AGY_CHILD_CMD='"$FM_HOME/bin/fm-sessionstart-agy.sh"'
  out=$(printf '{"sessionId":"s-3","conversationId":"c-3","workspacePaths":["%s"],"source":"new"}' "$wt" \
    | run_under_agy FM_HOME="$wt" FM_ROOT_OVERRIDE="$wt" 2>/dev/null)
  assert_equals "{}" "$out" "crewmate worktree without .fm-secondmate-home must emit {}"
  [ ! -e "$wt/state/.lock" ] || fail "crewmate worktree must not create state/.lock"

  pass "fm-sessionstart-agy: runs in primary and seeded secondmate homes, stands down with {} in crewmate worktree"
}

# agy loads the first 24,000 bytes of a rule file, cut on a line boundary, so
# the hook must inject exactly the lines it drops: no repeat, no gap.
run_agy_sessionstart_steps() {
  local dir=$1
  AGY_CHILD_CMD='"$FM_HOME/bin/fm-sessionstart-agy.sh"'
  printf '{"source":"new"}' | run_under_agy FM_HOME="$dir" 2>/dev/null
}

# write_rule_lines <file> <count> <pad> [tail]: numbered lines of <pad> 2-byte
# "é" characters plus an optional ASCII tail, so a byte cut and a character cut
# disagree. A line is 7 + 2*<pad> + length(tail) bytes with its newline.
write_rule_lines() {
  local file=$1 count=$2 pad=$3 tail=${4:-} i p=
  for i in $(seq 1 "$pad"); do p="${p}é"; done
  for i in $(seq 1 "$count"); do
    printf 'L%04d %s%s\n' "$i" "$p" "$tail"
  done > "$file"
}

test_sessionstart_agy_injects_exact_agents_remainder() {
  local dir out rest first last n
  dir=$(make_primary_dir "$TMP_ROOT/session-long")
  install_digest_fixture "$dir"
  # Each line is 7 + 2*47 = 101 bytes; 237 lines is 23,937 bytes, so line
  # 238 is the first to end past 24,000 and the cut falls short of the limit.
  write_rule_lines "$dir/AGENTS.md" 300 47
  out=$(run_agy_sessionstart_steps "$dir")
  assert_equals 2 "$(printf '%s' "$out" | jq '.injectSteps | length')" \
    "a long AGENTS.md must add exactly one step beside the digest"
  rest=$(printf '%s' "$out" | jq -r '.injectSteps[0].systemMessage.systemMessage')
  assert_contains "$rest" "L0238 " "the continuation lost the first line agy dropped"
  assert_not_contains "$rest" "L0237 " "the continuation repeated a line agy already loads"
  assert_contains "$rest" "L0300 " "the continuation lost the end of AGENTS.md"
  n=$(printf '%s\n' "$rest" | grep -c '^L[0-9]')
  assert_equals 63 "$n" "the continuation must hold exactly lines 238 to 300 once each"
  assert_equals 1 "$(printf '%s\n' "$rest" | grep -c '^L0300 ')" "a line was injected twice"
  assert_contains "$(printf '%s' "$out" | jq -r '.injectSteps[1].systemMessage.systemMessage')" \
    "SUPERVISION OPERATING INSTRUCTIONS - primary harness: agy" "the digest must follow the continuation"

  # A line that ends exactly on the limit is still loaded by agy: 100-byte
  # lines put line 240 on it, so the continuation starts at line 241.
  write_rule_lines "$dir/AGENTS.md" 300 46 x
  out=$(run_agy_sessionstart_steps "$dir")
  rest=$(printf '%s' "$out" | jq -r '.injectSteps[0].systemMessage.systemMessage')
  first=$(printf '%s\n' "$rest" | grep -m1 '^L[0-9]' | cut -c1-5)
  last=$(printf '%s\n' "$rest" | grep '^L[0-9]' | tail -1 | cut -c1-5)
  assert_equals L0241 "$first" "the continuation must start at the first line ending past 24,000"
  assert_equals L0300 "$last" "the continuation lost the end of AGENTS.md"

  pass "fm-sessionstart-agy: injects exactly the part of AGENTS.md past agy's rule-file cap"
}

test_sessionstart_agy_injects_nothing_when_agents_fits() {
  local dir out
  dir=$(make_primary_dir "$TMP_ROOT/session-fits")
  install_digest_fixture "$dir"
  # 24,000 bytes exactly: agy loads all of it.
  write_rule_lines "$dir/AGENTS.md" 240 46 x
  [ "$(wc -c < "$dir/AGENTS.md")" -eq 24000 ] || fail "fixture is not exactly 24,000 bytes"
  out=$(run_agy_sessionstart_steps "$dir")
  assert_equals 1 "$(printf '%s' "$out" | jq '.injectSteps | length')" \
    "an AGENTS.md that fits must add no continuation"
  # The digest itself names the continuation message, so check that no step
  # opens as one rather than searching the whole payload for the phrase.
  assert_equals 0 "$(printf '%s' "$out" | jq '[.injectSteps[].systemMessage.systemMessage | select(startswith("AGENTS.md, continued"))] | length')" \
    "an AGENTS.md that fits was continued"

  pass "fm-sessionstart-agy: injects nothing when AGENTS.md fits agy's rule-file cap"
}

# --- 3. bin/fm-turnend-guard-agy.sh & bin/fm-turnend-guard.sh --agy ----------

run_agy_stop() {
  local dir=$1 payload=$2
  AGY_CHILD_CMD='
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    "$FM_HOME/bin/fm-turnend-guard-agy.sh"
  '
  printf '%s' "$payload" | run_under_agy FM_HOME="$dir" FM_AGY_PARK_POLL=1 2>/dev/null
}

test_turnend_guard_agy_actionable_wake_followup() {
  local dir payload out decision reason
  dir=$(make_primary_dir "$TMP_ROOT/stop-wake")
  [ -x "$dir/bin/fm-turnend-guard-agy.sh" ] || fail "bin/fm-turnend-guard-agy.sh is missing or not executable"
  : > "$dir/state/task1.meta"
  printf '2\n' > "$dir/state/.turnend-blocks"
  write_arm_fixture "$dir" actionable
  write_host_fixture "$dir" handback
  payload='{"sessionId":"s-1","conversationId":"c-1","executionNum":1,"terminationReason":"NO_TOOL_CALL"}'
  out=$(run_agy_stop "$dir" "$payload")
  decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_equals "continue" "$decision" "actionable wake must return decision=continue"
  assert_contains "$reason" "signal: state/task1.status" "reason must include the wake line"
  assert_contains "$reason" "bin/fm-wake-drain.sh" "reason must carry the drain instruction"
  [ -e "$dir/state/arm-ran" ] || fail "a home without config/supervision-host must park on bin/fm-watch-arm.sh"
  [ ! -e "$dir/state/host-ran" ] || fail "a home without config/supervision-host ran the supervision host"
  [ ! -e "$dir/state/.turnend-blocks" ] || fail "actionable wake must reset state/.turnend-blocks"
  pass "fm-turnend-guard-agy: actionable arm close returns continue decision and resets turnend-blocks"
}

test_turnend_guard_agy_supervision_host_park() {
  local dir payload out reason
  payload='{"sessionId":"s-1","conversationId":"c-1","executionNum":1,"terminationReason":"NO_TOOL_CALL"}'
  dir=$(make_primary_dir "$TMP_ROOT/stop-host")
  : > "$dir/state/task1.meta"
  : > "$dir/config/supervision-host"
  write_arm_fixture "$dir" actionable
  write_host_fixture "$dir" handback
  out=$(run_agy_stop "$dir" "$payload")
  [ ! -e "$dir/state/arm-ran" ] || fail "an opted-in home ran the plain arm"
  [ "$(cat "$dir/state/host-ran")" = "$(printf 'agy\tpark')" ] \
    || fail "the park must run the host as 'park' with the agy primary pin: $(cat "$dir/state/host-ran")"
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_contains "$reason" "supervision-host: the away session could not take this wake" \
    "a handed-back wake must carry the supervision-host line"
  assert_contains "$reason" "stale: fixture-win needs a look" "a handed-back wake must carry the wake line"

  dir=$(make_primary_dir "$TMP_ROOT/stop-host-down")
  : > "$dir/state/task1.meta"
  : > "$dir/config/supervision-host"
  write_host_fixture "$dir" stood-down
  out=$(run_agy_stop "$dir" "$payload")
  assert_equals "{}" "$out" "a host that stood down must end the park with {}"
  pass "fm-turnend-guard-agy: an opted-in home parks on the supervision host with the agy pin"
}

test_turnend_guard_agy_park_timeout_rearms() {
  local dir payload out decision reason
  dir=$(make_primary_dir "$TMP_ROOT/stop-timeout")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" slow
  payload='{"sessionId":"s-1","conversationId":"c-1","executionNum":1,"terminationReason":"NO_TOOL_CALL"}'
  out=$(FM_AGY_PARK_TIMEOUT=1 run_agy_stop "$dir" "$payload")
  decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_equals "continue" "$decision" "park timeout must return decision=continue"
  assert_contains "$reason" "[supervision-park]" "park timeout reason must include [supervision-park]"
  ! kill -0 "$(cat "$dir/state/arm-ran")" 2>/dev/null || fail "park timeout must stop the arm child"

  dir=$(make_primary_dir "$TMP_ROOT/stop-timeout-total")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" slow-failed
  out=$(FM_AGY_PARK_TIMEOUT=2 run_agy_stop "$dir" "$payload")
  [ "$(wc -l < "$dir/state/arm-ran")" -eq 1 ] \
    || fail "FM_AGY_PARK_TIMEOUT must bound the total park, not grant each arm attempt a fresh budget"
  pass "fm-turnend-guard-agy: park timeout stops the arm and returns continue with [supervision-park]"
}

test_turnend_guard_agy_fleet_empty_and_healthy_close() {
  local dir payload out status
  payload='{"sessionId":"s-1","conversationId":"c-1","executionNum":1,"terminationReason":"NO_TOOL_CALL"}'
  dir=$(make_primary_dir "$TMP_ROOT/stop-empty")
  write_arm_fixture "$dir" actionable
  out=$(run_agy_stop "$dir" "$payload")
  status=$?
  expect_code 0 "$status" "empty fleet must exit 0"
  assert_equals "{}" "$out" "empty fleet must return {}"
  [ ! -e "$dir/state/arm-ran" ] || fail "empty fleet must not park"

  dir=$(make_primary_dir "$TMP_ROOT/stop-healthy")
  : > "$dir/state/task1.meta"
  printf '2\n' > "$dir/state/.turnend-blocks"
  write_arm_fixture "$dir" attached-close
  make_healthy_watcher "$dir" "$$"
  out=$(run_agy_stop "$dir" "$payload")
  assert_equals "{}" "$out" "a non-actionable close beside a healthy watcher must return {}"
  [ ! -e "$dir/state/.turnend-blocks" ] || fail "a healthy close must reset state/.turnend-blocks"
  pass "fm-turnend-guard-agy: returns {} when the fleet is empty or a healthy watcher owns the home"
}

test_turnend_guard_agy_non_normal_termination_reasons() {
  local dir reason_code payload out status
  dir=$(make_primary_dir "$TMP_ROOT/stop-reasons")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  for reason_code in USER_CANCELED ERROR MAX_INVOCATIONS MAX_FORCED_INVOCATIONS MAX_TOKEN_BUDGET_EXCEEDED; do
    payload=$(printf '{"sessionId":"s-1","conversationId":"c-1","executionNum":1,"terminationReason":"%s"}' "$reason_code")
    out=$(run_agy_stop "$dir" "$payload")
    status=$?
    expect_code 0 "$status" "terminationReason=$reason_code must exit 0"
    assert_equals "{}" "$out" "terminationReason=$reason_code must return {}"
    [ ! -e "$dir/state/arm-ran" ] || fail "terminationReason=$reason_code must not park"
  done
  pass "fm-turnend-guard-agy: non-normal terminationReason values pass through with {}"
}

test_turnend_guard_agy_loop_ceiling() {
  local dir payload out decision reason
  dir=$(make_primary_dir "$TMP_ROOT/stop-ceiling")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  payload='{"sessionId":"s-1","conversationId":"c-1","executionNum":4,"terminationReason":"NO_TOOL_CALL"}'
  out=$(FM_AGY_TURNEND_LOOP_CEILING=4 run_agy_stop "$dir" "$payload")
  decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_equals "continue" "$decision" "reaching the ceiling with work in flight must notify once"
  assert_contains "$reason" "CEILING REACHED" "the ceiling notice must name the ceiling"
  [ ! -e "$dir/state/arm-ran" ] || fail "the ceiling must not park"

  payload='{"sessionId":"s-1","conversationId":"c-1","executionNum":5,"terminationReason":"NO_TOOL_CALL"}'
  out=$(FM_AGY_TURNEND_LOOP_CEILING=4 run_agy_stop "$dir" "$payload")
  assert_equals "{}" "$out" "past the ceiling must return {}"
  [ ! -e "$dir/state/arm-ran" ] || fail "past the ceiling must not park"

  rm -f "$dir/state/task1.meta"
  payload='{"sessionId":"s-1","conversationId":"c-1","executionNum":4,"terminationReason":"NO_TOOL_CALL"}'
  out=$(FM_AGY_TURNEND_LOOP_CEILING=4 run_agy_stop "$dir" "$payload")
  assert_equals "{}" "$out" "reaching the ceiling with nothing to supervise must return {}"
  pass "fm-turnend-guard-agy: the loop ceiling notifies once while supervision is needed, then passes through"
}

test_turnend_guard_agy_supersession() {
  local dir payload first_pid waited first_out
  dir=$(make_primary_dir "$TMP_ROOT/stop-supersede")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" slow
  payload='{"sessionId":"s-1","conversationId":"c-1","executionNum":1,"terminationReason":"NO_TOOL_CALL"}'
  ( run_agy_stop "$dir" "$payload" > "$dir/state/first-out" ) &
  first_pid=$!
  waited=0
  while [ ! -s "$dir/state/.agy-park-owner" ] || [ ! -e "$dir/state/arm-ran" ]; do
    sleep 0.05
    waited=$((waited + 1))
    [ "$waited" -lt 100 ] || fail "first park never wrote state/.agy-park-owner"
  done
  printf 'superseded-owner\n' > "$dir/state/.agy-park-owner"
  wait "$first_pid" 2>/dev/null || true
  first_out=$(cat "$dir/state/first-out" 2>/dev/null || true)
  assert_equals "{}" "$first_out" "superseded park must return {}"
  ! kill -0 "$(cat "$dir/state/arm-ran")" 2>/dev/null || fail "a superseded park must stop its arm child"
  pass "fm-turnend-guard-agy: superseded park owner returns {}"
}

# A detached-rewaker fixture pair: an arm that closes with a signal each time
# state/release-arm appears (consuming it), and an agentapi that records each
# send and, on the first, holds the send open until state/send-ack exists so a
# handling turn's Stop hook can run while the wake is still being delivered.
write_async_fixtures() {  # <dir>
  local dir=$1
  cp "$ROOT/bin/fm-agy-rewake.sh" "$dir/bin/fm-agy-rewake.sh"
  chmod +x "$dir/bin/fm-agy-rewake.sh"
  : > "$dir/config/agy-async"
  : > "$dir/state/task1.meta"
  cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
i=0
while [ ! -e "$FM_HOME/state/release-arm" ] && [ "$i" -lt 150 ]; do
  sleep 0.2
  i=$((i + 1))
done
rm -f "$FM_HOME/state/release-arm" 2>/dev/null || exit 1
printf 'signal: state/task1.status\n'
SH
  chmod +x "$dir/bin/fm-watch-arm.sh"
  cat > "$dir/fake-agentapi" <<SH
#!/usr/bin/env bash
[ "\$ANTIGRAVITY_LS_ADDRESS" = localhost:1 ] && [ "\$ANTIGRAVITY_CSRF_TOKEN" = tok ] || exit 1
first=0
[ -s "$dir/state/sent" ] || first=1
printf '%s\n' "\$*" >> "$dir/state/sent"
if [ "\$first" -eq 1 ]; then
  : > "$dir/state/sending"
  i=0
  while [ ! -e "$dir/state/send-ack" ] && [ "\$i" -lt 50 ]; do sleep 0.2; i=\$((i + 1)); done
fi
SH
  chmod +x "$dir/fake-agentapi"
}

# The primary session: register on the first turn end, end the second at once,
# then run the handling turn's Stop hook while the first wake is still sending
# and release a second watcher close.
ASYNC_CHILD_CMD='
  printf "%s\n" "$$" > "$FM_HOME/state/.lock"
  payload="{\"conversationId\":\"c-async\",\"executionNum\":0,\"terminationReason\":\"NO_TOOL_CALL\"}"
  printf "%s" "$payload" | "$FM_HOME/bin/fm-turnend-guard-agy.sh" > "$FM_HOME/state/out1"
  ANTIGRAVITY_CONVERSATION_ID=c-async ANTIGRAVITY_LS_ADDRESS=localhost:1 ANTIGRAVITY_CSRF_TOKEN=tok \
    ANTIGRAVITY_AGENTAPI_EXE="$FM_HOME/fake-agentapi" "$FM_HOME/bin/fm-agy-rewake.sh" register > /dev/null
  printf "%s" "$payload" | "$FM_HOME/bin/fm-turnend-guard-agy.sh" > "$FM_HOME/state/out2"
  [ ! -s "$FM_HOME/state/sent" ] || exit 1
  : > "$FM_HOME/state/release-arm"
  i=0
  while [ ! -e "$FM_HOME/state/sending" ] && [ "$i" -lt 100 ]; do sleep 0.2; i=$((i + 1)); done
  printf "%s" "$payload" | "$FM_HOME/bin/fm-turnend-guard-agy.sh" > "$FM_HOME/state/out3"
  : > "$FM_HOME/state/send-ack"
  : > "$FM_HOME/state/release-arm"
  i=0
  while [ "$(wc -l < "$FM_HOME/state/sent" 2>/dev/null || echo 0)" -lt 2 ] && [ "$i" -lt 100 ]; do sleep 0.2; i=$((i + 1)); done
  i=0
  while [ -e "$FM_HOME/state/.agy-rewake.pid" ] && [ "$i" -lt 50 ]; do sleep 0.2; i=$((i + 1)); done
'

assert_two_async_wakes() {  # <dir> <label>
  local dir=$1 label=$2 out1 out2 out3 sent mode
  out1=$(cat "$dir/state/out1" 2>/dev/null || true)
  out2=$(cat "$dir/state/out2" 2>/dev/null || true)
  out3=$(cat "$dir/state/out3" 2>/dev/null || true)
  assert_equals "continue" "$(printf '%s' "$out1" | jq -r '.decision // empty')" "$label: an unregistered conversation must continue once to register"
  assert_contains "$(printf '%s' "$out1" | jq -r '.reason // empty')" "bin/fm-agy-rewake.sh register" "$label: the registration turn must name the register command"
  case "$(uname -s)" in
    Darwin) mode=$(stat -f '%Lp' "$dir/state/.agy-rewake-channel" 2>/dev/null) ;;
    *) mode=$(stat -c '%a' "$dir/state/.agy-rewake-channel" 2>/dev/null) ;;
  esac
  assert_equals "600" "$mode" "$label: the wake channel must be private"
  assert_equals "{}" "$out2" "$label: a registered conversation must end the turn at once"
  assert_equals "{}" "$out3" "$label: the handling turn must end at once while the wake is delivered"
  sent=$(cat "$dir/state/sent" 2>/dev/null || true)
  assert_equals "2" "$(printf '%s\n' "$sent" | grep -c 'agentapi send-message .*c-async firstmate watcher wake')" \
    "$label: the handling turn's Stop must start a second cycle that delivers a second wake"
  assert_contains "$sent" "signal: state/task1.status" "$label: the delivered wake must carry the watcher reason"
  [ ! -e "$dir/state/.agy-rewake.pid" ] || fail "$label: the rewaker must exit after its delivered wake"
}

test_turnend_guard_agy_async_rewake() {
  local dir out1
  dir=$(make_primary_dir "$TMP_ROOT/stop-async")
  write_async_fixtures "$dir"
  AGY_CHILD_CMD=$ASYNC_CHILD_CMD
  run_under_agy FM_HOME="$dir" FM_AGY_REWAKE_POLL=1 2>/dev/null </dev/null || fail "the wake arrived before the Stop hook returned"
  assert_two_async_wakes "$dir" "plain arm"

  rm -f "$dir/state/sent" "$dir/state/out1" "$dir/state/release-arm" "$dir/config/agy-async"
  : > "$dir/state/release-arm"
  AGY_CHILD_CMD='
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    payload="{\"conversationId\":\"c-async\",\"executionNum\":0,\"terminationReason\":\"NO_TOOL_CALL\"}"
    printf "%s" "$payload" | "$FM_HOME/bin/fm-turnend-guard-agy.sh" > "$FM_HOME/state/out1"
  '
  run_under_agy FM_HOME="$dir" FM_AGY_PARK_POLL=1 2>/dev/null </dev/null
  out1=$(cat "$dir/state/out1" 2>/dev/null || true)
  assert_equals "continue" "$(printf '%s' "$out1" | jq -r '.decision // empty')" "without config/agy-async the default must keep the synchronous park"
  assert_contains "$(printf '%s' "$out1" | jq -r '.reason // empty')" "signal: state/task1.status" "the default park must deliver the wake as a follow-up turn"
  [ ! -s "$dir/state/sent" ] || fail "without config/agy-async the hook must not use the async channel"
  pass "fm-turnend-guard-agy: async rewake opts in via config/agy-async, registers once, ends turns at once, and defaults to synchronous park"
}

test_turnend_guard_agy_async_rewake_delivery_retry_and_exhaustion() {
  local dir sent attempts queue next_out decision reason

  # Subcase A: transient send failures recover via bounded retries without
  # losing the wake or invalidating the channel.
  dir=$(make_primary_dir "$TMP_ROOT/stop-async-retry")
  write_async_fixtures "$dir"
  cat > "$dir/fake-agentapi" <<SH
#!/usr/bin/env bash
count=\$(cat "$dir/state/send-attempts" 2>/dev/null || echo 0)
count=\$((count + 1))
printf '%s\n' "\$count" > "$dir/state/send-attempts"
if [ "\$count" -lt 3 ]; then
  exit 1
fi
printf '%s\n' "\$*" >> "$dir/state/sent"
SH
  chmod +x "$dir/fake-agentapi"
  printf '1700000000\t1\tsignal\tstate/task1.status\tdone: retry-fixture\n' > "$dir/state/.wake-queue"
  printf '1\n' > "$dir/state/.wake-queue.seq"
  AGY_CHILD_CMD='
    "$FM_HOME/bin/fm-lock.sh" > /dev/null
    payload="{\"conversationId\":\"c-retry\",\"executionNum\":0,\"terminationReason\":\"NO_TOOL_CALL\"}"
    ANTIGRAVITY_CONVERSATION_ID=c-retry ANTIGRAVITY_LS_ADDRESS=localhost:1 ANTIGRAVITY_CSRF_TOKEN=tok \
      ANTIGRAVITY_AGENTAPI_EXE="$FM_HOME/fake-agentapi" "$FM_HOME/bin/fm-agy-rewake.sh" register > /dev/null
    printf "%s" "$payload" | "$FM_HOME/bin/fm-turnend-guard-agy.sh" > "$FM_HOME/state/out1"
    : > "$FM_HOME/state/release-arm"
    i=0
    while [ ! -s "$FM_HOME/state/sent" ] && [ "$i" -lt 100 ]; do sleep 0.2; i=$((i + 1)); done
    i=0
    while [ -e "$FM_HOME/state/.agy-rewake.pid" ] && [ "$i" -lt 50 ]; do sleep 0.2; i=$((i + 1)); done
  '
  run_under_agy FM_HOME="$dir" FM_AGY_REWAKE_POLL=1 FM_AGY_REWAKE_SEND_RETRIES=3 FM_AGY_REWAKE_SEND_BACKOFF=0 2>/dev/null </dev/null
  attempts=$(cat "$dir/state/send-attempts" 2>/dev/null || echo 0)
  assert_equals "3" "$attempts" "transient failure recovery must retry until the 3rd attempt succeeds"
  sent=$(cat "$dir/state/sent" 2>/dev/null || true)
  assert_contains "$sent" "firstmate watcher wake" "retried send must still deliver the watcher wake"
  assert_contains "$sent" "signal: state/task1.status" "retried send must carry the original wake line"
  [ -f "$dir/state/.agy-rewake-channel" ] || fail "transient recovery must keep the registered wake channel"
  [ ! -e "$dir/state/.agy-rewake-delivery-failed" ] || fail "successful retry must not leave a delivery failure notice"
  queue=$(cat "$dir/state/.wake-queue" 2>/dev/null || true)
  assert_contains "$queue" "done: retry-fixture" "retried delivery must leave the durable wake queued for model drain/ack"

  # Subcase B: persistent send failure exhausts retries, keeps the wake durable,
  # appends a durable check wake, invalidates the channel, and surfaces the
  # failure notice plus re-register path on the next Stop.
  dir=$(make_primary_dir "$TMP_ROOT/stop-async-exhaust")
  write_async_fixtures "$dir"
  cat > "$dir/fake-agentapi" <<SH
#!/usr/bin/env bash
count=\$(cat "$dir/state/send-attempts" 2>/dev/null || echo 0)
count=\$((count + 1))
printf '%s\n' "\$count" > "$dir/state/send-attempts"
exit 1
SH
  chmod +x "$dir/fake-agentapi"
  printf '1700000000\t1\tsignal\tstate/task1.status\tdone: exhaust-fixture\n' > "$dir/state/.wake-queue"
  printf '1\n' > "$dir/state/.wake-queue.seq"
  AGY_CHILD_CMD='
    "$FM_HOME/bin/fm-lock.sh" > /dev/null
    payload="{\"conversationId\":\"c-exhaust\",\"executionNum\":0,\"terminationReason\":\"NO_TOOL_CALL\"}"
    ANTIGRAVITY_CONVERSATION_ID=c-exhaust ANTIGRAVITY_LS_ADDRESS=localhost:1 ANTIGRAVITY_CSRF_TOKEN=tok \
      ANTIGRAVITY_AGENTAPI_EXE="$FM_HOME/fake-agentapi" "$FM_HOME/bin/fm-agy-rewake.sh" register > /dev/null
    printf "%s" "$payload" | "$FM_HOME/bin/fm-turnend-guard-agy.sh" > "$FM_HOME/state/out1"
    : > "$FM_HOME/state/release-arm"
    i=0
    while [ ! -e "$FM_HOME/state/.agy-rewake-delivery-failed" ] && [ "$i" -lt 100 ]; do sleep 0.2; i=$((i + 1)); done
    i=0
    while [ -e "$FM_HOME/state/.agy-rewake.pid" ] && [ "$i" -lt 50 ]; do sleep 0.2; i=$((i + 1)); done
    [ ! -e "$FM_HOME/state/.agy-rewake-channel" ] || exit 21
    printf "%s" "$payload" | "$FM_HOME/bin/fm-turnend-guard-agy.sh" > "$FM_HOME/state/next-stop"
    ANTIGRAVITY_CONVERSATION_ID=c-exhaust ANTIGRAVITY_LS_ADDRESS=localhost:1 ANTIGRAVITY_CSRF_TOKEN=tok \
      ANTIGRAVITY_AGENTAPI_EXE="$FM_HOME/fake-agentapi" "$FM_HOME/bin/fm-agy-rewake.sh" register > /dev/null
  '
  run_under_agy FM_HOME="$dir" FM_AGY_REWAKE_POLL=1 FM_AGY_REWAKE_SEND_RETRIES=3 FM_AGY_REWAKE_SEND_BACKOFF=0 2>/dev/null </dev/null \
    || fail "exhausted delivery did not invalidate state/.agy-rewake-channel"
  attempts=$(cat "$dir/state/send-attempts" 2>/dev/null || echo 0)
  assert_equals "3" "$attempts" "exhausted delivery must attempt all bounded retries"
  [ ! -e "$dir/state/.agy-rewake.pid" ] || fail "exhausted rewaker must clean up its pidfile"
  queue=$(cat "$dir/state/.wake-queue" 2>/dev/null || true)
  assert_contains "$queue" "done: exhaust-fixture" "exhausted delivery must keep the original wake durable in state/.wake-queue"
  assert_contains "$queue" "agy-rewake-delivery" "exhausted delivery must append a durable check wake so drain/restart surfaces it"
  next_out=$(cat "$dir/state/next-stop" 2>/dev/null || true)
  decision=$(printf '%s' "$next_out" | jq -r '.decision // empty' 2>/dev/null)
  reason=$(printf '%s' "$next_out" | jq -r '.reason // empty' 2>/dev/null)
  assert_equals "continue" "$decision" "next Stop after exhausted delivery must continue to re-register and surface the failure"
  assert_contains "$reason" "[supervision-register]" "next Stop must request channel re-registration"
  assert_contains "$reason" "background wake delivery failed" "next Stop must surface the delivery failure notice visibly"
  assert_contains "$reason" "bin/fm-agy-rewake.sh register" "next Stop must name the re-register command"
  assert_contains "$reason" "bin/fm-wake-drain.sh" "next Stop must direct draining the undelivered wake"
  [ ! -e "$dir/state/.agy-rewake-delivery-failed" ] || fail "the one-shot delivery failure notice must clear once surfaced"
  [ -f "$dir/state/.agy-rewake-channel" ] || fail "re-registration after exhausted delivery must recreate the channel"

  pass "fm-turnend-guard-agy: async rewake retries transient send failures and surfaces exhausted failures with re-register recovery"
}

# The home's only supervision need is one process-event source. While the
# rewaker's watcher cycle runs, the source finishes the way bin/fm-procevent.sh
# does: its terminal result is queued as a check wake and its .source
# registration is removed. The watcher then surfaces that row a few rewaker
# polls later. The rewaker must keep the cycle and deliver the result instead
# of standing down because nothing is registered any more.
test_turnend_guard_agy_async_rewake_delivers_last_procevent_result() {
  local dir sent
  dir=$(make_primary_dir "$TMP_ROOT/stop-async-last-source")
  write_async_fixtures "$dir"
  rm -f "$dir/state/task1.meta"
  mkdir -p "$dir/state/procevent"
  : > "$dir/state/procevent/p1.source"
  cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE="$FM_HOME/state"
. "$SCRIPT_DIR/fm-wake-lib.sh"
i=0
while [ ! -e "$STATE/release-arm" ] && [ "$i" -lt 150 ]; do sleep 0.2; i=$((i + 1)); done
fm_wake_append check "procevent:p1:1" "check: p1 exited 0" || exit 1
rm -f "$STATE/procevent/p1.source"
sleep 3
printf 'check: process-event result captured: procevent:p1:1\n'
SH
  chmod +x "$dir/bin/fm-watch-arm.sh"
  cat > "$dir/fake-agentapi" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$dir/state/sent"
SH
  chmod +x "$dir/fake-agentapi"
  AGY_CHILD_CMD='
    "$FM_HOME/bin/fm-lock.sh" > /dev/null
    payload="{\"conversationId\":\"c-last\",\"executionNum\":0,\"terminationReason\":\"NO_TOOL_CALL\"}"
    ANTIGRAVITY_CONVERSATION_ID=c-last ANTIGRAVITY_LS_ADDRESS=localhost:1 ANTIGRAVITY_CSRF_TOKEN=tok \
      ANTIGRAVITY_AGENTAPI_EXE="$FM_HOME/fake-agentapi" "$FM_HOME/bin/fm-agy-rewake.sh" register > /dev/null
    printf "%s" "$payload" | "$FM_HOME/bin/fm-turnend-guard-agy.sh" > "$FM_HOME/state/out1"
    : > "$FM_HOME/state/release-arm"
    i=0
    while [ ! -s "$FM_HOME/state/sent" ] && [ "$i" -lt 75 ]; do sleep 0.2; i=$((i + 1)); done
    i=0
    while [ -e "$FM_HOME/state/.agy-rewake.pid" ] && [ "$i" -lt 75 ]; do sleep 0.2; i=$((i + 1)); done
  '
  run_under_agy FM_HOME="$dir" FM_AGY_REWAKE_POLL=1 2>/dev/null </dev/null
  assert_equals "{}" "$(cat "$dir/state/out1" 2>/dev/null)" "last source: a registered conversation must end the turn at once"
  [ ! -e "$dir/state/procevent/p1.source" ] || fail "last source: the fixture must have removed the source registration"
  sent=$(cat "$dir/state/sent" 2>/dev/null || true)
  assert_contains "$sent" "process-event result captured: procevent:p1:1" \
    "last source: the queued terminal result must still be delivered after the last source unregistered"
  [ ! -e "$dir/state/.agy-rewake.pid" ] || fail "last source: the rewaker must exit after delivering the result"
  pass "fm-turnend-guard-agy: async rewake delivers the last process-event source's queued result"
}

# Host mode: the detached rewaker runs the supervision host outside agy's
# process ancestry. At each close the fixture host makes the host's own
# ownership check, the real fm_session_lock_owned_by_self, and stands down
# exactly as the host does when it fails, so a lost owner identity leaves no
# wake at all.
test_turnend_guard_agy_async_rewake_host_mode() {
  local dir other identity out
  dir=$(make_primary_dir "$TMP_ROOT/stop-async-host")
  write_async_fixtures "$dir"
  : > "$dir/config/supervision-host"
  cat > "$dir/bin/fm-supervision-host.sh" <<'SH'
#!/usr/bin/env bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/fm-wake-lib.sh"
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
fm_session_lock_agy_delegate_adopt
[ "${FM_SUPERVISION_HOST_PRIMARY:-}" = agy ] || exit 1
close=$("$SCRIPT_DIR/fm-watch-arm.sh")
if ! fm_session_lock_owned_by_self "$FM_HOME/state"; then
  echo "supervision-host stood down: this session no longer owns supervision"
  exit 0
fi
printf '%s\n' "$$" >> "$FM_HOME/state/host-ran"
printf '%s\n' "$close"
SH
  chmod +x "$dir/bin/fm-supervision-host.sh"
  AGY_CHILD_CMD=$ASYNC_CHILD_CMD
  run_under_agy FM_HOME="$dir" FM_AGY_REWAKE_POLL=1 2>/dev/null </dev/null || fail "host mode: the wake arrived before the Stop hook returned"
  [ -s "$dir/state/host-ran" ] || fail "host mode: the detached host did not accept the verified agy session owner"
  assert_two_async_wakes "$dir" "host mode"

  rm -f "$dir/state/host-ran"
  sleep 30 &
  other=$!
  printf '%s\n' "$other" > "$dir/state/.lock"
  identity=$(bash -c '. "$1/bin/fm-wake-lib.sh"; fm_pid_identity "$2"' _ "$ROOT" "$other")
  : > "$dir/state/release-arm"
  out=$(FM_AGY_SESSION_OWNER_PID=$other FM_AGY_SESSION_OWNER_IDENTITY=$identity FM_HOME="$dir" \
    FM_SUPERVISION_HOST_PRIMARY=agy "$dir/bin/fm-supervision-host.sh" </dev/null)
  kill "$other" 2>/dev/null; wait "$other" 2>/dev/null
  assert_contains "$out" "stood down" "host mode: a live non-agy lock owner must not own supervision through the agy identity"
  [ ! -e "$dir/state/host-ran" ] || fail "host mode: a non-agy owner identity reached the watcher"
  pass "fm-turnend-guard-agy: host-mode async rewake keeps supervision with the verified agy owner"
}

# The host-mode delegate is reachable only in a config/agy-async home and only
# with the registration's delegate secret on fd 8. The lock owner below is a
# live process named agy whose pid and identity any local process can read, so
# the positive control proves those values alone are what the refusals withhold.
agy_delegate_owned() {  # <dir> <owner-pid> <identity> [env...]; fd 8 passes through
  local dir=$1 owner=$2 identity=$3
  shift 3
  env -u CLAUDECODE -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID -u CURSOR_AGENT -u CURSOR_INVOKED_AS \
    -u GEMINI_CLI -u ATLASSIAN_AGENT_TYPE -u ROVODEV_CLI -u PI_CODING_AGENT -u FM_PI_HARNESS \
    -u FM_OMP_HARNESS -u GROK_AGENT -u FM_CONFIG_OVERRIDE -u FM_STATE_OVERRIDE \
    FM_HOME="$dir" FM_AGY_SESSION_OWNER_PID="$owner" FM_AGY_SESSION_OWNER_IDENTITY="$identity" "$@" \
    bash -c '. "$1/bin/fm-wake-lib.sh"; . "$1/bin/fm-session-lock-lib.sh"
      fm_session_lock_agy_delegate_adopt
      fm_session_lock_owned_by_self "$1/state"' _ "$dir"
}

test_session_lock_agy_delegate_requires_secret_and_opt_in() {
  local dir owner identity secret=0123456789abcdef0123456789abcdef i
  dir=$(make_primary_dir "$TMP_ROOT/agy-delegate")
  "$FAKE_AGY" -c 'exec sleep 60' &
  owner=$!
  for i in $(seq 1 50); do
    bash -c '. "$1/bin/fm-wake-lib.sh"; . "$1/bin/fm-session-lock-lib.sh"; fm_harness_pid_alive "$2"' _ "$ROOT" "$owner" && break
    sleep 0.1
  done
  identity=$(bash -c '. "$1/bin/fm-wake-lib.sh"; fm_pid_identity "$2"' _ "$ROOT" "$owner")
  [ -n "$identity" ] || fail "agy delegate: could not read the fixture owner identity"
  printf '%s\n' "$owner" > "$dir/state/.lock"
  (umask 077; printf 'conversation=c-1\nlock_pid=%s\ndelegate_secret=%s\n' "$owner" "$secret" > "$dir/state/.agy-rewake-channel")
  : > "$dir/config/agy-async"

  agy_delegate_owned "$dir" "$owner" "$identity" 8<<<"$secret" \
    || fail "agy delegate: the registration secret on fd 8 must delegate ownership in a config/agy-async home"
  if agy_delegate_owned "$dir" "$owner" "$identity" </dev/null; then
    fail "agy delegate: the discoverable owner pid and identity without the secret must be refused"
  fi
  if agy_delegate_owned "$dir" "$owner" "$identity" 8<<<"not-the-secret"; then
    fail "agy delegate: a wrong secret must be refused"
  fi
  if agy_delegate_owned "$dir" "$owner" "$identity" FM_AGY_DELEGATE_SECRET="$secret" </dev/null; then
    fail "agy delegate: a secret preset in the environment must be ignored"
  fi
  rm -f "$dir/config/agy-async"
  if agy_delegate_owned "$dir" "$owner" "$identity" 8<<<"$secret"; then
    fail "agy delegate: without config/agy-async the delegation must not exist, even with the secret"
  fi
  kill "$owner" 2>/dev/null; wait "$owner" 2>/dev/null
  pass "session-lock: agy host delegate requires config/agy-async and the registration secret, never the discoverable owner pid and identity alone"
}

test_turnend_guard_agy_bounded_repair_nag() {
  local dir payload out decision i
  dir=$(make_primary_dir "$TMP_ROOT/stop-nag")
  : > "$dir/state/task1.meta"
  payload='{"sessionId":"s-1","conversationId":"c-1","executionNum":1,"terminationReason":"NO_TOOL_CALL"}'
  for i in 1 2 3; do
    out=$(printf '%s' "$payload" | FM_HOME="$dir" FM_TURNEND_MAX_BLOCKS=3 bash "$dir/bin/fm-turnend-guard.sh" --agy 2>/dev/null)
    decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
    assert_equals "continue" "$decision" "repair nag $i from fm-turnend-guard.sh --agy must return decision=continue"
  done
  out=$(printf '%s' "$payload" | FM_HOME="$dir" FM_TURNEND_MAX_BLOCKS=3 bash "$dir/bin/fm-turnend-guard.sh" --agy 2>/dev/null)
  assert_equals "{}" "$out" "4th block from fm-turnend-guard.sh --agy must fail open with {}"

  dir=$(make_primary_dir "$TMP_ROOT/stop-park-nag")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" failed
  for i in 1 2 3; do
    out=$(run_agy_stop "$dir" "$payload")
    decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
    assert_equals "continue" "$decision" "repair nag $i from fm-turnend-guard-agy.sh must return decision=continue"
  done
  [ "$(wc -l < "$dir/state/arm-ran")" -eq 6 ] || fail "each failed park must make two bounded arm attempts"
  out=$(run_agy_stop "$dir" "$payload")
  assert_equals "{}" "$out" "4th block from fm-turnend-guard-agy.sh must fail open with {}"
  pass "fm-turnend-guard --agy & fm-turnend-guard-agy: bounded repair nag blocks 3 times then fails open with {}"
}

# --- 4. PreToolUse seatbelts (--agy mode) ------------------------------------

test_arm_pretool_check_agy() {
  local dir payload out status decision reason cmd
  dir=$(make_primary_dir "$TMP_ROOT/pretool-arm")

  payload='{"toolCall":{"name":"run_command","args":{"CommandLine":"bin/fm-watch.sh"}}}'
  out=$(printf '%s' "$payload" | FM_HOME="$dir" bash "$dir/bin/fm-arm-pretool-check.sh" --agy 2>/dev/null)
  status=$?
  expect_code 0 "$status" "fm-arm-pretool-check.sh --agy deny must exit 0"
  decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_equals "deny" "$decision" "fm-arm-pretool-check.sh --agy must deny a direct foreground watcher"
  assert_contains "$reason" "[watcher-direct]" "direct watcher deny must carry the shared policy code"

  make_healthy_watcher "$dir" "$$"
  for cmd in "git status" "bin/fm-watch-arm.sh --stop" "cat bin/fm-watch-arm.sh"; do
    payload=$(jq -cn --arg c "$cmd" '{toolCall:{name:"run_command",args:{CommandLine:$c}}}')
    out=$(printf '%s' "$payload" | FM_HOME="$dir" bash "$dir/bin/fm-arm-pretool-check.sh" --agy 2>/dev/null)
    status=$?
    expect_code 0 "$status" "fm-arm-pretool-check.sh --agy allow must exit 0 for: $cmd"
    [ -z "$out" ] || fail "fm-arm-pretool-check.sh --agy must allow '$cmd', got: $out"
  done
  pass "fm-arm-pretool-check --agy: denies through the shared policy and allows ordinary commands"
}

test_cd_pretool_check_agy() {
  local dir wt payload out status decision reason
  dir=$(make_primary_dir "$TMP_ROOT/pretool-cd")

  payload='{"toolCall":{"name":"run_command","args":{"CommandLine":"cd projects/demo"}}}'
  out=$(printf '%s' "$payload" | FM_HOME="$dir" bash "$dir/bin/fm-cd-pretool-check.sh" --agy 2>/dev/null)
  status=$?
  expect_code 0 "$status" "fm-cd-pretool-check.sh --agy deny must exit 0"
  decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_equals "deny" "$decision" "fm-cd-pretool-check.sh --agy must deny bare cd in primary checkout"
  assert_contains "$reason" "[persistent-cd]" "cd deny reason must contain [persistent-cd]"

  payload='{"toolCall":{"name":"run_command","args":{"CommandLine":"(cd projects/demo && pwd)"}}}'
  out=$(printf '%s' "$payload" | FM_HOME="$dir" bash "$dir/bin/fm-cd-pretool-check.sh" --agy 2>/dev/null)
  status=$?
  expect_code 0 "$status" "subshell cd must exit 0"
  [ -z "$out" ] || fail "subshell cd must produce empty stdout, got: $out"

  wt="$TMP_ROOT/pretool-cd-wt"
  fm_git_worktree "$dir" "$wt" fm/agy-cd-wt
  mkdir -p "$wt/state"
  : > "$wt/AGENTS.md"
  install_scripts "$wt"
  payload='{"toolCall":{"name":"run_command","args":{"CommandLine":"cd projects/demo"}}}'
  out=$(printf '%s' "$payload" | FM_HOME="$wt" FM_ROOT_OVERRIDE="$wt" bash "$wt/bin/fm-cd-pretool-check.sh" --agy 2>/dev/null)
  status=$?
  expect_code 0 "$status" "linked crewmate worktree cd check must exit 0"
  [ -z "$out" ] || fail "linked crewmate worktree cd check must be inert, got: $out"
  pass "fm-cd-pretool-check --agy: denies persistent cd in primary, allows subshell cd, inert in worktree"
}

test_subagent_pretool_check_agy() {
  local dir wt payload out status decision reason tool_name
  dir=$(make_primary_dir "$TMP_ROOT/pretool-subagent")

  payload='{"toolCall":{"name":"invoke_subagent","args":{"TypeName":"research"}}}'
  out=$(printf '%s' "$payload" | FM_HOME="$dir" bash "$dir/bin/fm-subagent-pretool-check.sh" --agy 2>/dev/null)
  status=$?
  expect_code 0 "$status" "fm-subagent-pretool-check.sh --agy deny must exit 0"
  decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_equals "deny" "$decision" "fm-subagent-pretool-check.sh --agy must deny invoke_subagent in primary checkout"
  assert_contains "$reason" "[subagent-dispatch]" "subagent deny reason must contain [subagent-dispatch]"

  for tool_name in manage_subagents manage_task; do
    payload=$(printf '{"toolCall":{"name":"%s","args":{"Action":"list"}}}' "$tool_name")
    out=$(printf '%s' "$payload" | FM_HOME="$dir" bash "$dir/bin/fm-subagent-pretool-check.sh" --agy 2>/dev/null)
    status=$?
    expect_code 0 "$status" "$tool_name must exit 0"
    [ -z "$out" ] || fail "$tool_name must be allowed as observe-only, got: $out"
  done

  wt="$TMP_ROOT/pretool-subagent-wt"
  fm_git_worktree "$dir" "$wt" fm/agy-subagent-wt
  mkdir -p "$wt/state"
  : > "$wt/AGENTS.md"
  install_scripts "$wt"
  payload='{"toolCall":{"name":"invoke_subagent","args":{"TypeName":"research"}}}'
  out=$(printf '%s' "$payload" | FM_HOME="$wt" FM_ROOT_OVERRIDE="$wt" bash "$wt/bin/fm-subagent-pretool-check.sh" --agy 2>/dev/null)
  status=$?
  expect_code 0 "$status" "linked crewmate worktree subagent check must exit 0"
  [ -z "$out" ] || fail "linked crewmate worktree subagent check must be inert, got: $out"
  pass "fm-subagent-pretool-check --agy: denies invoke_subagent, allows observe-only tools, inert in worktree"
}

# --- 5. Session lock agy ancestry & Supervision model ------------------------

test_session_lock_agy_ancestry_and_supervision_model() {
  local dir out model block repair
  dir=$(make_primary_dir "$TMP_ROOT/lock-ancestry")

  AGY_CHILD_CMD='
    . "$FM_HOME/bin/fm-session-lock-lib.sh"
    anc=$(fm_harness_ancestry_pid) || exit 11
    [ "$anc" = "$PPID" ] || exit 12
    fm_harness_pid_alive "$anc" || exit 13
    printf "%s\n" "$anc" > "$FM_HOME/state/.lock"
    fm_session_lock_owned_by_self "$FM_HOME/state" || exit 14
    printf "owned:%s\n" "$anc"
  '
  out=$(run_under_agy FM_HOME="$dir" 2>/dev/null)
  assert_contains "$out" "owned:" "session-lock-lib must resolve agy ancestry, liveness, and ownership"

  AGY_CHILD_CMD='
    . "$FM_HOME/bin/fm-wake-lib.sh"
    fm_supervision_model
  '
  model=$(run_under_agy FM_HOME="$dir" 2>/dev/null)
  assert_equals "autoarm" "$model" "fm_supervision_model must return autoarm when fm-harness.sh detects agy"

  block=$("$ROOT/bin/fm-supervision-instructions.sh" --harness agy 2>/dev/null || true)
  assert_contains "$block" "SUPERVISION OPERATING INSTRUCTIONS - primary harness: agy" \
    "fm-supervision-instructions.sh --harness agy must emit the agy header"
  assert_contains "$block" "Mode: Antigravity Stop-hook-owned supervision." \
    "fm-supervision-instructions.sh --harness agy must emit the Antigravity mode line"
  assert_contains "$block" "bin/fm-turnend-guard-agy.sh" \
    "fm-supervision-instructions.sh --harness agy must reference bin/fm-turnend-guard-agy.sh"

  repair=$(FM_HOME="$dir" "$ROOT/bin/fm-supervision-instructions.sh" --harness agy --repair-line 2>/dev/null || true)
  assert_contains "$repair" "Stop-hook park" \
    "fm-supervision-instructions.sh --harness agy --repair-line must mention Stop-hook park by default"

  : > "$dir/config/agy-async"
  repair=$(FM_HOME="$dir" "$ROOT/bin/fm-supervision-instructions.sh" --harness agy --repair-line 2>/dev/null || true)
  assert_contains "$repair" "Stop hook" \
    "fm-supervision-instructions.sh --harness agy --repair-line must mention the Stop hook when config/agy-async is set"
  rm -f "$dir/config/agy-async"

  pass "session-lock & supervision model: agy ancestry, autoarm model, and supervision instructions verified"
}

fm_test_run \
  test_agents_hooks_json_registration_and_cwd_contract \
  test_sessionstart_agy_primary_secondmate_and_worktree_scope \
  test_sessionstart_agy_injects_exact_agents_remainder \
  test_sessionstart_agy_injects_nothing_when_agents_fits \
  test_turnend_guard_agy_actionable_wake_followup \
  test_turnend_guard_agy_supervision_host_park \
  test_turnend_guard_agy_park_timeout_rearms \
  test_turnend_guard_agy_fleet_empty_and_healthy_close \
  test_turnend_guard_agy_non_normal_termination_reasons \
  test_turnend_guard_agy_loop_ceiling \
  test_turnend_guard_agy_supersession \
  test_turnend_guard_agy_async_rewake \
  test_turnend_guard_agy_async_rewake_delivery_retry_and_exhaustion \
  test_turnend_guard_agy_async_rewake_delivers_last_procevent_result \
  test_turnend_guard_agy_async_rewake_host_mode \
  test_session_lock_agy_delegate_requires_secret_and_opt_in \
  test_turnend_guard_agy_bounded_repair_nag \
  test_arm_pretool_check_agy \
  test_cd_pretool_check_agy \
  test_subagent_pretool_check_agy \
  test_session_lock_agy_ancestry_and_supervision_model
