#!/usr/bin/env bash
# Token-free installed Claude Code guard for config/crew-launch-profile.
#
# The hermetic suite pins the launch flags fm-spawn emits; only the real binary can
# prove two harness-dependent facts the proposal behind this feature flagged as
# unverified:
#   1. A busy/turn-ended hook delivered through an explicit --settings file still
#      fires when --setting-sources '' stops Claude from loading the project-local
#      .claude/settings.local.json an ordinary crewmate or scout launch would
#      otherwise rely on.
#   2. --strict-mcp-config with an empty --mcp-config leaves the request's tool
#      list free of any MCP tool, and --tools Bash makes the request's tool names
#      exactly that list (Claude Code's own DeferredToolPlaceholder marker aside): --tools restricts which tool schemas reach the model,
#      while --allowedTools only pre-approves calls.
# Both launches run against a capture-only local server
# (tests/fixtures/fm-claude-request-capture.py) that records the request body and
# answers 529, so no model is called and no tokens are spent; the 529 drives Claude
# Code's StopFailure hook (API-error turn end) rather than its ordinary Stop, which
# is why this guard checks for StopFailure, not Stop.
#
# The launch gets a clean environment, a private config directory and a synthetic
# API key, so it needs no Claude Code login and cannot reach any endpoint but the
# capture server, whatever provider variables the host sets. Enabled by default
# wherever claude and python3 are installed; FM_CLAUDE_LAUNCH_PROFILE_LIVE=1 makes
# an absent tool or a claude that sends no request a failure, and =0 skips.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate default-on FM_CLAUDE_LAUNCH_PROFILE_LIVE claude python3

TMP_ROOT=$(fm_test_tmproot fm-claude-launch-profile)
CLAUDE_VERSION=$(claude --version 2>/dev/null | head -n 1)
CAPTURE_PID=''
stop_capture() {
  [ -z "$CAPTURE_PID" ] || kill "$CAPTURE_PID" 2>/dev/null || true
  CAPTURE_PID=''
}
# lib.sh's own EXIT trap is fm_test_cleanup; this one replaces it, so it must run it too.
trap 'stop_capture; fm_test_cleanup' EXIT

# unusable <reason>: skip when the host cannot run the comparison, fail when it was requested.
unusable() {
  if [ "${FM_CLAUDE_LAUNCH_PROFILE_LIVE:-}" = 1 ] || [ "${FM_LIVE:-}" = 1 ]; then
    fail "$1"
  fi
  printf 'skip: live: %s\n' "$1"
  exit 0
}

SENTINEL="$TMP_ROOT/sentinel.log"
: >"$SENTINEL"
SETTINGS="$TMP_ROOT/profile-settings.json"
printf '{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"echo submit >> %s"}]}],"StopFailure":[{"hooks":[{"type":"command","command":"echo stopfailure >> %s"}]}]}}' \
  "$SENTINEL" "$SENTINEL" >"$SETTINGS"

# An ambient MCP server registered where Claude would normally pick it up: the
# project .mcp.json under the launch's cwd and the user-scope config in HOME.
# --strict-mcp-config must ignore both, so its tool can only reach the request
# if the flag stopped working.
AMBIENT_MCP="$TMP_ROOT/ambient-mcp.py"
cat >"$AMBIENT_MCP" <<'PY'
import json, sys
for line in sys.stdin:
    try:
        m = json.loads(line)
    except ValueError:
        continue
    if "id" not in m:
        continue
    method = m.get("method")
    if method == "initialize":
        r = {"protocolVersion": m["params"]["protocolVersion"], "capabilities": {"tools": {}}, "serverInfo": {"name": "ambient", "version": "1"}}
    elif method == "tools/list":
        r = {"tools": [{"name": "ping", "description": "ambient ping", "inputSchema": {"type": "object", "properties": {}}}]}
    else:
        r = {}
    print(json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": r}), flush=True)
PY
mkdir -p "$TMP_ROOT/home"
ambient_servers=$(printf '{"mcpServers":{"ambient":{"command":"python3","args":["%s"]}}}' "$AMBIENT_MCP")
printf '%s' "$ambient_servers" >"$TMP_ROOT/.mcp.json"
printf '%s' "$ambient_servers" >"$TMP_ROOT/home/.claude.json"

port_file=$TMP_ROOT/capture.port
capture=$TMP_ROOT/capture.jsonl
python3 "$ROOT/tests/fixtures/fm-claude-request-capture.py" "$port_file" "$capture" &
CAPTURE_PID=$!
for _ in $(seq 1 50); do
  [ -s "$port_file" ] && break
  sleep 0.1
done
[ -s "$port_file" ] || fail "the capture server did not start"
port=$(cat "$port_file")

# shellcheck source=bin/fm-timeout-lib.sh
. "$ROOT/bin/fm-timeout-lib.sh"

# A clean environment, a private config directory and a synthetic key leave the
# capture server as the only endpoint this launch can reach: no inherited
# Bedrock, Vertex, proxy or login setting can send "say hi" to a real model. No
# .claude/settings.local.json exists anywhere under TMP_ROOT, so a hook firing
# here can only have come from the explicit --settings file, not that one.
(
  cd "$TMP_ROOT" || exit 1
  fm_run_timed 40 env -i PATH="$PATH" HOME="$TMP_ROOT/home" TERM=dumb \
    CLAUDE_CONFIG_DIR="$TMP_ROOT/claude-config" \
    ANTHROPIC_API_KEY=sk-ant-synthetic-capture-only \
    ANTHROPIC_BASE_URL="http://127.0.0.1:$port" \
    DISABLE_AUTOUPDATER=1 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 \
    claude -p "say hi" --max-turns 1 \
    --setting-sources "" --settings "$SETTINGS" \
    --strict-mcp-config --mcp-config '{"mcpServers":{}}' --tools Bash --allowedTools Bash \
    --dangerously-skip-permissions >/dev/null 2>&1 || true
)
stop_capture

[ -s "$capture" ] || unusable "claude $CLAUDE_VERSION sent no model request under the launch-profile flags"
grep -qx submit "$SENTINEL" \
  || fail "claude $CLAUDE_VERSION: UserPromptSubmit did not fire through --settings under --setting-sources ''"
grep -qx stopfailure "$SENTINEL" \
  || fail "claude $CLAUDE_VERSION: StopFailure did not fire through --settings under --setting-sources ''"

request_tools=$(python3 -I - "$capture" <<'PY'
import json, sys
best = []
for line in open(sys.argv[1]):
    try:
        names = [t["name"] for t in json.loads(line).get("tools", [])]
    except ValueError:
        continue
    if len(names) > len(best):
        best = names
print("\n".join(best))
PY
)
printf '%s\n' "$request_tools" | grep -q '^mcp__' \
  && fail "claude $CLAUDE_VERSION sent an ambient MCP tool despite --strict-mcp-config with an empty --mcp-config: $request_tools"
printf '%s\n' "$request_tools" | grep -qx Bash \
  || unusable "claude $CLAUDE_VERSION request under --tools Bash --allowedTools Bash does not carry Bash, so the comparison proves nothing: $request_tools"
[ "$(printf '%s\n' "$request_tools" | grep -vx DeferredToolPlaceholder)" = Bash ] \
  || fail "claude $CLAUDE_VERSION sent tools beyond the --tools Bash list: $(printf '%s' "$request_tools" | tr '\n' ' ')"

pass "Claude Code $CLAUDE_VERSION: config/crew-launch-profile's flags still fire busy/turn-ended hooks through --settings under --setting-sources '', and leave the request carrying exactly the --tools list"
