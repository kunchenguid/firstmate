#!/usr/bin/env bash
# Behavioral coverage for bin/fm-mcp-reap.sh. Every row of the fixture process
# table names a real sleep this suite started, so a case proves which
# processes were stopped and which were left running.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-mcp-reap)
REAP="$ROOT/bin/fm-mcp-reap.sh"
ME=$(id -u)
SLEEPS=''
cleanup() {
  local p
  for p in $SLEEPS; do kill "$p" 2>/dev/null || true; done
  fm_test_cleanup
}
trap cleanup EXIT

spawn() { sleep 300 & SLEEPS="$SLEEPS $!"; LAST=$!; }
alive() { kill -0 "$1" 2>/dev/null; }

OUT='' RC=0
reap() {  # [args...]
  RC=0
  OUT=$(FM_TEST_SEAM=1 FM_MCP_REAP_PS="$TMP_ROOT/ps" FM_MCP_REAP_PS_LIVE="${LIVE_PS:-}" FM_MCP_REAP_INIT_PID=4242 FM_MCP_REAP_MIN_AGE=600 "$REAP" "$@" 2>&1) || RC=$?
}

test_only_orphaned_mcp_servers_are_stopped() {
  local gitnexus bridge proxy suffix node_flags uv_from child agent_child live_parent no_mcp young other_uid agent node_agent directory_agent config_value_agent require_agent
  spawn; gitnexus=$LAST
  spawn; bridge=$LAST
  spawn; proxy=$LAST
  spawn; suffix=$LAST
  spawn; node_flags=$LAST
  spawn; uv_from=$LAST
  spawn; child=$LAST
  spawn; agent_child=$LAST
  spawn; live_parent=$LAST
  spawn; no_mcp=$LAST
  spawn; young=$LAST
  spawn; other_uid=$LAST
  spawn; agent=$LAST
  spawn; node_agent=$LAST
  spawn; directory_agent=$LAST
  spawn; config_value_agent=$LAST
  spawn; require_agent=$LAST
  cat > "$TMP_ROOT/ps" <<EOF
$gitnexus 4242 $ME 1-02:00:00 node /usr/bin/node /home/u/.npm/_npx/x/node_modules/.bin/gitnexus mcp
$bridge 4242 $ME 03:00:00 node /usr/bin/node /home/u/plugins/omc/bridge/mcp-server.cjs
$proxy 4242 $ME 10:00 uv /home/u/.local/bin/uv tool uvx mcp-proxy-for-aws@latest https://example.invalid/mcp
$suffix 4242 $ME 20:00 node node /home/u/tools/server-mcp
$node_flags 4242 $ME 20:00 node node --enable-source-maps /p/mcp-server.cjs
$uv_from 4242 $ME 20:00 uvx uvx --from package mcp-server
$child $proxy $ME 10:00 python3 python3 -m mcp_proxy
$agent_child $proxy $ME 10:00 claude claude --mcp-config /home/u/mcp/config.json
$live_parent 999 $ME 5-00:00:00 node /usr/bin/node /home/u/bin/gitnexus mcp
$no_mcp 4242 $ME 5-00:00:00 node node /home/u/agent-browser/dist/daemon.js
$young 4242 $ME 09:59 node /usr/bin/node /home/u/bin/gitnexus mcp
$other_uid 4242 $((ME + 1)) 5-00:00:00 node /usr/bin/node /home/u/bin/gitnexus mcp
$agent 4242 $ME 5-00:00:00 claude claude --mcp-config /home/u/mcp.json
$node_agent 4242 $ME 5-00:00:00 node node /home/u/agent.js --mcp-config /home/u/mcp/config.json
$directory_agent 4242 $ME 5-00:00:00 node node /home/u/mcp/agent.js
$config_value_agent 4242 $ME 5-00:00:00 node node /home/u/agent.js --config /home/u/mcp-server.cjs
$require_agent 4242 $ME 5-00:00:00 node node --require /home/u/mcp-server.cjs /home/u/agent.js
EOF
  reap --dry-run
  assert_equals 0 "$RC" "a dry run exits 0"
  assert_contains "$OUT" "mcp-reap: found=6 reaped=0 survived=0" "a dry run finds the six orphaned servers"
  alive "$gitnexus" || fail "a dry run signalled a process"
  reap
  assert_equals 0 "$RC" "the reap exits 0 when nothing survives: $OUT"
  assert_contains "$OUT" "mcp-reap: found=6 reaped=6 survived=0" "the six orphaned servers are reaped"
  sleep 0.5
  for p in "$gitnexus" "$bridge" "$proxy" "$suffix" "$node_flags" "$uv_from"; do
    alive "$p" && fail "orphaned server $p is still running"
  done
  alive "$child" || fail "an orphaned server's ordinary child was stopped"
  alive "$agent_child" || fail "an orphaned server's agent CLI child was stopped"
  alive "$live_parent" || fail "a server whose parent is alive was stopped"
  alive "$no_mcp" || fail "an orphan with no MCP argument was stopped"
  alive "$young" || fail "an orphan younger than 10 minutes was stopped"
  alive "$other_uid" || fail "another user's process was stopped"
  alive "$agent" || fail "an agent CLI was stopped"
  alive "$node_agent" || fail "a Node agent CLI with MCP configuration was stopped"
  alive "$directory_agent" || fail "an agent CLI under an MCP directory was stopped"
  alive "$config_value_agent" || fail "an agent CLI with an MCP-named option value was stopped"
  alive "$require_agent" || fail "an agent CLI with an MCP-named preload was stopped"
  pass "only this user's orphaned node or uv MCP servers past the age floor are stopped"
}

test_replaced_process_is_not_signalled() {
  local server
  spawn; server=$LAST
  printf '%s\n' "$server 4242 $ME 20:00 node node /home/u/mcp-server.cjs" > "$TMP_ROOT/ps"
  printf '%s\n' "$server 4242 $ME 20:00 node node /home/u/agent.js --mcp-config /home/u/mcp.json" > "$TMP_ROOT/live-ps"
  LIVE_PS="$TMP_ROOT/live-ps" reap
  assert_equals 0 "$RC" "a replaced process is skipped"
  alive "$server" || fail "a replacement agent process was stopped"
  pass "a process that changes identity after the snapshot is not signalled"
}

test_wide_process_table_keeps_long_server_arguments() {
  local shim out rc
  mkdir -p "$TMP_ROOT/shim"
  shim="$TMP_ROOT/shim/ps"
  cat > "$shim" <<'EOF'
#!/usr/bin/env bash
case " $* " in
  *' -ww '*) cat "$FM_MCP_REAP_PS_TABLE" ;;
  *) sed 's@/mcp-server.cjs@@' "$FM_MCP_REAP_PS_TABLE" ;;
esac
EOF
  chmod +x "$shim"
  printf '%s\n' "99999 4242 $ME 20:00 node node /home/u/$(printf 'x%.0s' {1..250})/mcp-server.cjs" > "$TMP_ROOT/wide-ps"
  rc=0
  out=$(PATH="$TMP_ROOT/shim:$PATH" FM_TEST_SEAM=1 FM_MCP_REAP_INIT_PID=4242 FM_MCP_REAP_PS_TABLE="$TMP_ROOT/wide-ps" "$REAP" --dry-run 2>&1) || rc=$?
  assert_equals 0 "$rc" "the wide process table is readable"
  assert_contains "$out" "mcp-reap: found=1 reaped=0 survived=0" "a long server command remains identifiable"
  pass "the live process snapshot requests wide arguments"
}

test_usage_and_unreadable_table() {
  RC=0
  "$REAP" --bogus >/dev/null 2>&1 || RC=$?
  assert_equals 2 "$RC" "an unknown argument is a usage error"
  : > "$TMP_ROOT/ps"
  reap
  assert_equals 1 "$RC" "an empty process table is refused"
  pass "a usage error exits 2 and an unreadable table exits 1"
}

if [ "$#" -gt 0 ]; then
  fm_test_run "$@"
  exit 0
fi

fm_test_run \
  test_only_orphaned_mcp_servers_are_stopped \
  test_replaced_process_is_not_signalled \
  test_wide_process_table_keeps_long_server_arguments \
  test_usage_and_unreadable_table
