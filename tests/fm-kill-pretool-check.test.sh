#!/usr/bin/env bash
# Behavior tests for bin/fm-kill-pretool-check.sh. Every case drives a command
# string through the public interface; the guard only reads the command, so no
# case runs or signals a process.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

HOOK="$ROOT/bin/fm-kill-pretool-check.sh"

RUN_OUT=
RUN_ERR=
RUN_STATUS=0

run_command() {  # <command>
  local errfile
  errfile=$(mktemp)
  RUN_STATUS=0
  RUN_OUT=$(bash "$HOOK" --command "$1" --claude 2>"$errfile") || RUN_STATUS=$?
  RUN_ERR=$(cat "$errfile")
  rm -f "$errfile"
}

expect_deny() {  # <command> <reason-fragment>
  run_command "$1"
  expect_code 2 "$RUN_STATUS" "must deny: $1"
  [ -z "$RUN_OUT" ] || fail "a deny must leave stdout empty for Claude: $1 -> $RUN_OUT"
  printf '%s' "$RUN_ERR" | jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null 2>&1 \
    || fail "a deny must print a Claude deny object on stderr: $1 -> $RUN_ERR"
  assert_contains "$RUN_ERR" "$2" "deny reason for: $1"
}

expect_allow() {  # <command>
  run_command "$1"
  expect_code 0 "$RUN_STATUS" "must allow: $1"
  [ -z "$RUN_OUT$RUN_ERR" ] || fail "an allow must print nothing: $1 -> $RUN_OUT$RUN_ERR"
}

test_pattern_kills_are_denied() {
  local kill_word=pkill
  expect_deny "pkill -f 'bo-preview/apps/backoffice.*server.js|node server.js' -U \$(id -u)" "pkill -f"
  expect_deny "pkill -f foo" "pkill -f"
  expect_deny "pkill -lf foo" "pkill -f"
  expect_deny "cd /tmp && pkill -9 -f 'a b'" "pkill -f"
  expect_deny "echo hi; sudo /usr/bin/pkill -f x" "pkill -f"
  # shellcheck disable=SC2016 # the command substitution is the literal input under test
  expect_deny 'r=$(pkill -f x)' "pkill -f"
  expect_deny "pkill node -U 501" "option -U after its pattern"
  expect_deny "killall node -u me" "option -u after its pattern"
  expect_deny "pkill --full x" "pkill -f"
  expect_deny "bash -c 'pkill -f x'" "pkill -f"
  expect_deny "xargs sh -c 'pkill -f x'" "pkill -f"
  expect_deny "eval 'pkill -f x'" "pkill -f"
  expect_deny "sudo -u root pkill -f x" "pkill -f"
  expect_deny "timeout 5 pkill node -U 1" "option -U after its pattern"
  # shellcheck disable=SC2016 # the backtick substitution is the literal input under test
  expect_deny 'r=`pkill -f x`' "pkill -f"
  # shellcheck disable=SC2016 # quoted substitutions are the literal input under test
  expect_deny 'r="$(pkill -f x)"' "pkill -f"
  # shellcheck disable=SC2016 # quoted substitutions are the literal input under test
  expect_deny 'echo "`pkill -f x`"' "pkill -f"
  expect_deny "sudo --user root pkill -f x" "pkill -f"
  expect_deny "env --unset FOO pkill -f x" "pkill -f"
  expect_deny "exec -a alias pkill -f x" "pkill -f"
  expect_deny "eval eval eval eval eval eval eval eval eval eval pkill -f x" "nested too deeply"
  expect_deny "env -S 'pkill -f x'" "pkill -f"
  expect_deny "echo \"\$(printf ')'; $kill_word -f x)\"" "pkill -f"
  expect_deny "env --split-string='pkill -f x'" "pkill -f"
  expect_deny "env -S pkill -f x" "pkill -f"
  expect_deny "env --split-string='pkill' -f x" "pkill -f"
  expect_deny "bash -c 'echo \$($kill_word -f x)'" "pkill -f"
  pass "kill guard: pkill -f and an option after the pattern are denied"
}

test_exact_and_well_formed_kills_are_allowed() {
  expect_allow "kill 1234"
  expect_allow "pkill -U 501 node"
  expect_allow "pkill -TERM -P 99"
  expect_allow "pkill -x codex"
  expect_allow "killall node"
  expect_allow "killall -u me node"
  expect_allow "pgrep -f x"
  expect_allow "ls | grep pkill"
  expect_allow "echo pkill -f x"
  expect_allow "grep pkill -f file"
  expect_allow "pkill -ufoo node"
  expect_allow "pkill -TERM node"
  expect_allow "command -V pkill -f x"
  expect_allow "command -p -v pkill -f x"
  expect_allow "echo 'pkill -f x; safe text'"
  local kill_word=pkill
  expect_allow "echo '\$($kill_word -f x)'"
  expect_allow "env -S 'ls -l'"
  # shellcheck disable=SC2016 # a quoted substitution that runs no kill
  expect_allow 'echo "$(date)"'
  pass "kill guard: exact pids and options before the pattern are allowed"
}

test_stdin_payload_is_read() {
  local err status=0
  err=$(printf '%s' '{"tool_input":{"command":"pkill -f x"}}' | bash "$HOOK" 2>&1 >/dev/null) || status=$?
  expect_code 2 "$status" "a Claude or Codex payload with pkill -f must be denied"
  assert_contains "$err" "pattern-kill" "stdin deny reason"
  status=0
  printf '%s' '{"tool_input":{"command":"ls"}}' | bash "$HOOK" >/dev/null 2>&1 || status=$?
  expect_code 0 "$status" "an ordinary payload must be allowed"
  status=0
  printf '' | bash "$HOOK" >/dev/null 2>&1 || status=$?
  expect_code 0 "$status" "an empty payload must be allowed"
  pass "kill guard: reads the PreToolUse payload on stdin"
}

test_hosts_register_the_guard() {
  jq -e 'any(.hooks.PreToolUse[]?.hooks[]?.command?; contains("fm-kill-pretool-check.sh --claude"))' \
    "$ROOT/.claude/settings.json" >/dev/null || fail "Claude settings do not register the kill guard"
  jq -e 'any(.hooks.PreToolUse[]?.hooks[]?.command?; contains("fm-kill-pretool-check.sh"))' \
    "$ROOT/.codex/hooks.json" >/dev/null || fail "Codex hooks do not register the kill guard"
  pass "kill guard: Claude and Codex register it as a PreToolUse hook"
}

test_supervisor_contract_forbids_pattern_kills() {
  grep -qF 'Never kill by pattern' "$ROOT/AGENTS.md" \
    || fail "AGENTS.md does not forbid pattern kills for primaries and secondmates"
  pass "kill guard: the supervisor contract forbids pattern kills"
}

test_pattern_kills_are_denied
test_exact_and_well_formed_kills_are_allowed
test_stdin_payload_is_read
test_hosts_register_the_guard
test_supervisor_contract_forbids_pattern_kills
