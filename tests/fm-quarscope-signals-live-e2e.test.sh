#!/usr/bin/env bash
# QuarScope Harness TUI worker guard. Opt in with FM_QUARSCOPE_SIGNALS_LIVE=1
# and install QuarScope Harness with the Firstmate integration flags
# (quarscope-harness on PATH). Uses tmux and node only, starts a deterministic
# loopback OpenAI-compatible test backend, and exercises the real spawn gate,
# lifecycle hook, composer, steering, interrupt, exit, relaunch, and teardown.
set -u
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
fm_live_gate opt-in FM_QUARSCOPE_SIGNALS_LIVE quarscope-harness tmux node
# shellcheck source=bin/fm-busy-lib.sh
. "$ROOT/bin/fm-busy-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$ROOT/bin/fm-backend.sh"
REAL_PATH=$PATH
REAL_TMUX=$(command -v tmux)
QH_BIN=$(command -v quarscope-harness)
QH_VERSION=$("$QH_BIN" --version 2>/dev/null | head -n 1)
VERSION="quarscope ${QH_VERSION:-of unknown version} on tmux"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/qs.XXXXXX")
LAB=$(cd "$LAB" && pwd -P)
SOCKET="$LAB/tmux.sock"
MOCK_PID=
cleanup() {
  local status=$?
  trap - EXIT
  [ -z "$MOCK_PID" ] || kill "$MOCK_PID" >/dev/null 2>&1 || true
  "$REAL_TMUX" -S "$SOCKET" kill-server >/dev/null 2>&1 || true
  if [ "${FM_QUARSCOPE_LIVE_KEEP:-0}" = 1 ]; then
    printf 'QuarScope guard evidence: %s\n' "$LAB"
  else
    chmod -R u+w "$LAB" >/dev/null 2>&1 || true
    rm -rf "$LAB"
  fi
  exit "$status"
}
trap cleanup EXIT
fail() { printf 'not ok - %s: %s\n' "$VERSION" "$1" >&2; exit 1; }
pass() { printf 'ok - %s: %s\n' "$VERSION" "$1"; }

H="$LAB/home"
PROJ="$LAB/project"
WT="$LAB/wt"
ID=qs-live
fm_test_spawn_home "$H" quarscope
fm_git_worktree "$PROJ" "$WT" "$ID"
fm_test_spawn_brief "$H" "$ID" "Runtime verification only. Record fm-harness.sh output, append one task status line, and keep the worktree clean."

cat > "$LAB/mock-backend.js" <<'JS'
const fs = require('fs');
const http = require('http');
const path = require('path');
const STATE = process.env.MOCK_STATE;
const ID = process.env.MOCK_ID;
const FM_ROOT = process.env.MOCK_FM_ROOT;
const LOG = process.env.MOCK_LOG;
const INBOX = path.join(STATE, ID + '.inbox');
function log(o) { try { fs.appendFileSync(LOG, JSON.stringify(o) + '\n'); } catch (e) {} }
function shq(s) { return "'" + String(s).replace(/'/g, "'\\''") + "'"; }
function send(res, chunks) {
  res.writeHead(200, { 'Content-Type': 'text/event-stream', 'Cache-Control': 'no-cache' });
  for (const c of chunks) res.write('data: ' + JSON.stringify(c) + '\n\n');
  res.write('data: [DONE]\n\n');
  res.end();
}
function final(res, text) {
  send(res, [
    { id: 'mock', choices: [{ delta: { content: text } }] },
    { id: 'mock', choices: [{ delta: {}, finish_reason: 'stop' }], usage: { prompt_tokens: 1, completion_tokens: 1 } },
  ]);
}
function tool(res, command) {
  const call = { index: 0, id: 'call_' + Date.now(), type: 'function', function: { name: 'run_command', arguments: JSON.stringify({ command }) } };
  send(res, [
    { id: 'mock', choices: [{ delta: { tool_calls: [call] } }] },
    { id: 'mock', choices: [{ delta: {}, finish_reason: 'tool_calls' }], usage: { prompt_tokens: 1, completion_tokens: 1 } },
  ]);
}
function inboxFile() {
  let names = [];
  try { names = fs.readdirSync(INBOX).filter((n) => n.endsWith('.msg')).sort(); } catch (e) {}
  if (!names.length) return null;
  const file = path.join(INBOX, names[0]);
  let text = '';
  try { text = fs.readFileSync(file, 'utf8'); } catch (e) {}
  return { file, text };
}
const server = http.createServer((req, res) => {
  let body = '';
  req.on('data', (c) => { body += c; });
  req.on('end', () => {
    if (req.method === 'GET' && req.url.startsWith('/v1/models')) {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ data: [{ id: 'mock-model' }] }));
      return;
    }
    if (req.method !== 'POST' || !req.url.startsWith('/v1/chat/completions')) {
      res.writeHead(404); res.end(); return;
    }
    let parsed = {};
    try { parsed = JSON.parse(body || '{}'); } catch (e) {}
    const msgs = Array.isArray(parsed.messages) ? parsed.messages : [];
    const last = msgs[msgs.length - 1] || {};
    const lastUser = [...msgs].reverse().find((m) => m.role === 'user') || {};
    const userText = typeof lastUser.content === 'string' ? lastUser.content : '';
    log({ lastRole: last.role, model: parsed.model, user: userText.slice(0, 240) });
    if (last.role === 'tool') { final(res, 'mock done'); return; }
    if (userText.includes('Read the brief at')) {
      const cmd = "printf '80235\\n' > answer.txt; /bin/bash " + shq(path.join(FM_ROOT, 'bin/fm-harness.sh')) +
        " > harness.txt; printf 'done [at=%s]: mock worker completed\\n' \"$(date +%s)\" >> " + shq(path.join(STATE, ID + '.status'));
      tool(res, cmd);
      return;
    }
    const rec = inboxFile();
    log({ inbox: rec && rec.file, inboxText: rec && rec.text.slice(0, 200) });
    if (rec && /sleep|interrupt/i.test(rec.text)) {
      tool(res, "printf 'started\\n' > sleep-started.txt; sleep 30; printf 'finished\\n' > after-sleep.txt");
      return;
    }
    if (rec) {
      const handled = path.join(INBOX, 'handled');
      const cmd = 'mkdir -p ' + shq(handled) + ' && mv ' + shq(rec.file) + ' ' + shq(path.join(handled, '001.msg')) +
        " && printf 'steered\\n' > steer.txt";
      tool(res, cmd);
      return;
    }
    final(res, 'mock ack');
  });
});
server.listen(0, '127.0.0.1', () => {
  fs.writeFileSync(process.env.MOCK_PORT_FILE, String(server.address().port));
});
JS
MOCK_STATE="$H/state" MOCK_ID="$ID" MOCK_FM_ROOT="$ROOT" MOCK_LOG="$LAB/mock.log" MOCK_PORT_FILE="$LAB/mock.port" \
  node "$LAB/mock-backend.js" >"$LAB/mock.out" 2>&1 &
MOCK_PID=$!
for _ in $(seq 1 100); do [ -s "$LAB/mock.port" ] && break; sleep 0.1; done
[ -s "$LAB/mock.port" ] || fail 'deterministic test backend did not start'
PORT=$(cat "$LAB/mock.port")

fakebin="$LAB/fake"
make_spawn_fakebin "$fakebin" >/dev/null
rm -f "$fakebin/tmux"
cat > "$fakebin/tmux" <<SH
#!/usr/bin/env bash
exec '$REAL_TMUX' -S '$SOCKET' "\$@"
SH
cat > "$fakebin/treehouse" <<SH
#!/usr/bin/env bash
case "\${1:-}" in --root) shift 2 ;; esac
if [ "\${1:-}" = get ]; then
  if [ -t 1 ]; then cd '$WT' && exec /bin/bash --noprofile --norc; else printf '%s\\n' '$WT'; fi
fi
exit 0
SH
chmod +x "$fakebin/tmux" "$fakebin/treehouse"
mkdir -p "$LAB/user-home"
export PATH="$fakebin:$REAL_PATH"

spawn_one() {  # [extra fm-spawn args...]
  env -u TMUX -u TMUX_PANE \
    FM_ROOT_OVERRIDE='' FM_HOME="$H" HOME="$LAB/user-home" CLAUDE_CONFIG_DIR='' \
    FM_STATE_OVERRIDE="$H/state" FM_DATA_OVERRIDE="$H/data" FM_PROJECTS_OVERRIDE="$H/projects" FM_CONFIG_OVERRIDE="$H/config" \
    FM_SPAWN_NO_GUARD=1 PATH="$fakebin:$REAL_PATH" \
    BACKEND_TYPE=llamacpp BACKEND_URL="http://127.0.0.1:$PORT" \
    FM_QUARSCOPE_READY_POLLS=120 FM_QUARSCOPE_POLL_INTERVAL=0.5 \
    /bin/bash "$ROOT/bin/fm-spawn.sh" "$ID" "$PROJ" --scout --harness quarscope "$@"
}
wait_file() {
  local path=$1 i
  for i in $(seq 1 240); do [ -s "$path" ] && return 0; sleep 0.5; done
  fail "timed out waiting for ${path##*/}"
}
wait_idle() {
  local i
  for i in $(seq 1 240); do
    [ "$(fm_busy_classify tmux "$T" quarscope "$ID" "$H/state")" = 'idle quarscope-hook' ] && return 0
    sleep 0.5
  done
  fail "worker did not settle idle quarscope-hook: $(fm_busy_classify tmux "$T" quarscope "$ID" "$H/state")"
}
control_env() {
  env FM_HOME="$H" FM_STATE_OVERRIDE="$H/state" FM_DATA_OVERRIDE="$H/data" \
    FM_PROJECTS_OVERRIDE="$H/projects" FM_CONFIG_OVERRIDE="$H/config" PATH="$fakebin:$REAL_PATH" "$@"
}

spawn_one --model mock-model --effort high >"$LAB/spawn.log" 2>&1 \
  || fail "fm-spawn: $(cat "$LAB/spawn.log")"
T=$(sed -n 's/^window=//p' "$H/state/$ID.meta" | head -n 1)
[ -n "$T" ] || fail 'task record names no endpoint'
grep -q '^harness=quarscope$' "$H/state/$ID.meta" || fail 'harness was not recorded'
grep -q '^model=mock-model$' "$H/state/$ID.meta" || fail 'model was not recorded'
grep -q '^effort=high$' "$H/state/$ID.meta" || fail 'effort was not recorded'
grep -q 'notice: quarscope has no effort setting' "$LAB/spawn.log" || fail 'effort omission notice missing'
wait_file "$WT/answer.txt"
wait_file "$WT/harness.txt"
wait_idle
[ "$(tr -d '[:space:]' < "$WT/harness.txt")" = quarscope ] || fail 'tool subprocess did not detect quarscope'
[ -f "$H/state/$ID.turn-ended" ] || fail 'completed turn did not touch turn-ended'
[ "$(fm_backend_agent_state tmux "$T")" = alive ] || fail 'live worker did not classify alive'
[ "$(FM_COMPOSER_HARNESS=quarscope fm_backend_composer_state tmux "$T")" = empty ] || fail 'idle composer did not read empty'
"$REAL_TMUX" -S "$SOCKET" send-keys -t "$T" -l 'draft words'
for _ in $(seq 1 20); do [ "$(FM_COMPOSER_HARNESS=quarscope fm_backend_composer_state tmux "$T")" = pending ] && break; sleep 0.1; done
[ "$(FM_COMPOSER_HARNESS=quarscope fm_backend_composer_state tmux "$T")" = pending ] || fail 'typed draft did not read pending'
for _ in $(seq 1 11); do "$REAL_TMUX" -S "$SOCKET" send-keys -t "$T" BSpace; done
for _ in $(seq 1 20); do [ "$(FM_COMPOSER_HARNESS=quarscope fm_backend_composer_state tmux "$T")" = empty ] && break; sleep 0.1; done
[ "$(FM_COMPOSER_HARNESS=quarscope fm_backend_composer_state tmux "$T")" = empty ] || fail 'cleared composer did not read empty'
[ -d "$H/state/$ID.quarscope-data" ] || fail 'per-task QuarScope data directory missing'
[ ! -e "$WT/data" ] || fail 'QuarScope created a data directory in the worktree'
pass 'gated launch, model/effort metadata, harness identity, busy hooks, liveness, and clean worktree'

control_env "$ROOT/bin/fm-send.sh" "$ID" 'Runtime steering check: write 1147 into steer.txt. Read the message through the Firstmate inbox and acknowledge it by moving it into handled/.' >"$LAB/send.log" 2>&1 \
  || fail "steer: $(cat "$LAB/send.log")"
wait_file "$WT/steer.txt"
wait_file "$H/state/$ID.inbox/handled/001.msg"
wait_idle
[ "$(FM_COMPOSER_HARNESS=quarscope fm_backend_composer_state tmux "$T")" = empty ] || fail 'composer not empty after steering'
pass 'real steering inbox read and acknowledgement through the TUI composer'

control_env "$ROOT/bin/fm-control.sh" "$ID" interrupt >"$LAB/idle-interrupt.log" 2>&1 \
  || fail "idle interrupt: $(cat "$LAB/idle-interrupt.log")"
[ "$(fm_backend_agent_state tmux "$T")" = alive ] || fail 'idle interrupt exited the worker'
[ "$(fm_busy_classify tmux "$T" quarscope "$ID" "$H/state")" = 'idle quarscope-hook' ] || fail 'idle interrupt changed the record'
rm -f "$WT/sleep-started.txt" "$WT/after-sleep.txt"
control_env "$ROOT/bin/fm-send.sh" "$ID" 'Runtime interrupt check only: run sleep 30 in your terminal tool, wait for it to finish, then write finished into after-sleep.txt. Do no other work.' >"$LAB/send2.log" 2>&1 \
  || fail "interrupt probe steer: $(cat "$LAB/send2.log")"
for _ in $(seq 1 240); do
  [ "$(fm_busy_classify tmux "$T" quarscope "$ID" "$H/state")" = 'busy quarscope-hook' ] && break
  sleep 0.25
done
[ "$(fm_busy_classify tmux "$T" quarscope "$ID" "$H/state")" = 'busy quarscope-hook' ] || fail 'interrupt probe turn did not start busy'
wait_file "$WT/sleep-started.txt"
control_env "$ROOT/bin/fm-control.sh" "$ID" interrupt >"$LAB/interrupt.log" 2>&1 \
  || fail "interrupt: $(cat "$LAB/interrupt.log")"
interrupt_settled=
for _ in $(seq 1 40); do
  if [ "$(fm_busy_classify tmux "$T" quarscope "$ID" "$H/state")" = 'idle quarscope-hook' ]; then
    interrupt_settled=1
    break
  fi
  sleep 0.5
done
[ -n "$interrupt_settled" ] || fail 'interrupted turn did not settle idle promptly'
[ "$(fm_backend_agent_state tmux "$T")" = alive ] || fail 'interrupt exited the worker'
sleep 1
[ ! -e "$WT/after-sleep.txt" ] || fail 'interrupted turn kept working'
pass 'one Escape cancels a running turn promptly, preserves the worker, and settles idle'

control_env "$ROOT/bin/fm-control.sh" "$ID" exit >"$LAB/exit.log" 2>&1 \
  || fail "exit: $(cat "$LAB/exit.log")"
[ "$(fm_backend_agent_state tmux "$T")" = dead ] || fail '/exit did not return to the shell'
[ ! -e "$H/state/$ID.busy-state" ] || fail 'exit left the busy record'
rm -f "$WT/answer.txt" "$WT/harness.txt" "$H/state/$ID.turn-ended"
gen_before=$(sed -n 's/^busy_gen=//p' "$H/state/$ID.meta")
control_env "$ROOT/bin/fm-control.sh" "$ID" relaunch --note 'Repeat the original brief checks.' >"$LAB/relaunch.log" 2>&1 \
  || fail "relaunch: $(cat "$LAB/relaunch.log")"
T_AFTER=$(sed -n 's/^window=//p' "$H/state/$ID.meta" | head -n 1)
[ "$T_AFTER" = "$T" ] || fail "relaunch moved the endpoint: $T_AFTER"
gen_after=$(sed -n 's/^busy_gen=//p' "$H/state/$ID.meta")
[ -n "$gen_after" ] && [ "$gen_after" != "$gen_before" ] || fail 'relaunch did not arm a fresh busy generation'
wait_file "$WT/answer.txt"
wait_file "$WT/harness.txt"
wait_idle
[ "$(tr -d '[:space:]' < "$WT/harness.txt")" = quarscope ] || fail 'relaunched worker lost harness identity'
[ -f "$H/state/$ID.turn-ended" ] || fail 'relaunched completion did not touch turn-ended'
[ "$(fm_backend_agent_state tmux "$T")" = alive ] || fail 'replacement is not alive'
[ "$(FM_COMPOSER_HARNESS=quarscope fm_backend_composer_state tmux "$T")" = empty ] || fail 'replacement composer not empty'
control_env "$ROOT/bin/fm-control.sh" "$ID" exit >"$LAB/exit2.log" 2>&1 \
  || fail "replacement exit: $(cat "$LAB/exit2.log")"
[ "$(fm_backend_agent_state tmux "$T")" = dead ] || fail 'replacement did not exit'
pass '/exit and deterministic relaunch restart from the brief and settle idle'

control_env "$ROOT/bin/fm-teardown.sh" "$ID" --force >"$LAB/teardown.log" 2>&1 \
  || fail "teardown: $(cat "$LAB/teardown.log")"
[ ! -e "$H/state/$ID.quarscope-data" ] || fail 'teardown left the QuarScope data directory'
[ ! -e "$H/state/$ID.meta" ] || fail 'teardown left the task record'
pass 'teardown removes the task record, window, and isolated QuarScope data root'
