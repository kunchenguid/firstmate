#!/usr/bin/env bash
# Opt-in real Claude Code scratch guard. Submits one Bash smoke-test prompt.
# Verifies the vendor's per-copy slug and relocated scratch path, not a stub.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$ROOT/bin/fm-timeout-lib.sh"
fm_live_gate opt-in FM_TASK_SCRATCH_LIVE claude strace
TMP_ROOT=$(fm_test_tmproot fm-task-scratch-live)
version=$(claude --version)
mkdir -m 700 "$TMP_ROOT/work_copy" "$TMP_ROOT/scratch"
work=$(cd "$TMP_ROOT/work_copy" && pwd -P)
scratch=$(cd "$TMP_ROOT/scratch" && pwd -P)
slug=$(printf '%s' "$work" | LC_ALL=C tr -c 'a-zA-Z0-9' '-')
(
  cd "$work"
  unset CLAUDECODE
  export TMPDIR="$scratch" TMP="$scratch" TEMP="$scratch"
  # shellcheck disable=SC2016 # The smoke prompt must contain the literal variable.
  fm_run_timed 60 strace -f -e trace=file,network -o "$TMP_ROOT/trace" \
    claude -p --tools Bash --allowedTools Bash --strict-mcp-config \
    --mcp-config '{"mcpServers":{}}' --setting-sources '' \
    --system-prompt 'Use Bash exactly once to run printf "%s\n" "$TMPDIR". Do not edit files or run other commands. Reply with the output.' \
    'Run the smoke test.' >"$TMP_ROOT/out" 2>&1
) || fail "claude $version: scratch smoke request failed: $(cat "$TMP_ROOT/out")"
grep -Fq "$scratch" "$TMP_ROOT/out" || fail "claude $version: Bash did not inherit TMPDIR"
grep -Fq "$scratch/claude-$(id -u)/$slug/" "$TMP_ROOT/trace" \
  || fail "claude $version: expected per-copy scratch slug not observed"
pass "claude $version: Bash inherits relocated scratch and the per-copy scratch slug matches teardown"
