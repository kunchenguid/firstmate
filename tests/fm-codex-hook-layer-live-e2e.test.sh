#!/usr/bin/env bash
# Live guard for the codex crewmate launch's hook posture.
#
# The verdict here comes from the installed codex, not from a stub: a stub can
# only confirm the assumption already written into it, and what this guard
# protects is exactly a vendor-owned surface. Codex blocks a fresh crewmate
# launch on an unanswerable "Hooks need review" modal whenever the machine's
# ~/.codex/hooks.json or a project's .codex/hooks.json carries a hook it has no
# persisted trust for, so the crewmate launch requests hook disablement
# (bin/fm-spawn.sh's launch template owns the flag and policy limitation).
#
# The guard replays the REAL launch flags fm-spawn builds - captured from a
# spawn driven through a fake pane - against the installed codex and verifies
# that the requested hook disablement remains a recognized flag. Managed
# settings can re-enable hooks after launch, so this guard pins construction
# and capability rather than falsely treating the effective setting as a
# portable invariant.
#
# The Stop-output and SessionStart cases use the installed app-server and a
# loopback Responses fixture with fixed text and no tool calls. They trust only
# the fixture hook and preserve the wrapper's inherited PATH without loading
# operator config. The resumed Stop park case uses the same isolation, trusts
# the tracked SessionStart and Stop hooks, writes a worker decision while no
# watcher runs, and its loopback model calls only the shell commands the
# Firstmate protocol asks for.
# The instruction-limit case renders the prompt the installed Codex would send
# from the captured launch flags and from no flags, then asks the startup
# check's own reader for the limit Codex resolves.
# A private tmux pane also replays the installed Codex's hook-review picker
# and browser through the styled cursorless composer classifier.
# These checks spend no model tokens, so the guard runs by default wherever
# their tools are installed.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

fm_live_gate default-on FM_CODEX_HOOK_LAYER_LIVE codex python3 jq

CODEX_VERSION=$(codex --version 2>&1)
TMP_ROOT=$(fm_test_tmproot fm-codex-hook-layer-live)

# capture_codex_launch <name> <extra fm-spawn args...>: spawns a codex crewmate
# against a fake pane and echoes the literal launch command firstmate sent.
capture_codex_launch() {
  local name=$1
  shift
  local case_dir home proj wt fakebin launchlog id
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  launchlog="$case_dir/launch.log"
  id="codex-hook-layer-$name"
  fakebin=$(fm_test_make_spawn_fakebin "$case_dir/fake")
  fm_test_spawn_home "$home" codex
  printf 'approve-for-me\n' > "$home/config/codex-approval-mode"
  fm_test_spawn_brief "$home" "$id"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  : > "$launchlog"
  FM_FAKE_LAUNCH_LOG="$launchlog" \
    fm_test_run_spawn "$home" "$wt" "$fakebin" "$id" "$proj" "$@" >/dev/null 2>&1 ||
    fail "codex $CODEX_VERSION: fm-spawn could not build a crewmate launch"
  cat "$launchlog"
}

# codex_global_flags <launch command>: the flags between the codex executable
# and the positional brief, which is everything codex itself is configured by.
codex_global_flags() {
  local launch=$1 flags
  flags=${launch#*codex }
  flags=${flags%%\"\$(*}
  printf '%s' "$flags"
}

test_installed_codex_accepts_requested_hook_disablement_for_the_captured_crewmate_launch() {
  local launch flags listing
  launch=$(capture_codex_launch ship --mode no-mistakes --yolo off)
  flags=$(codex_global_flags "$launch")
  case " $flags " in
    *' --approve-for-me '*) ;;
    *) fail "codex $CODEX_VERSION captured launch omitted --approve-for-me" ;;
  esac
  case " $flags " in
    *' --dangerously-bypass-approvals-and-sandbox '*)
      fail "codex $CODEX_VERSION captured launch retained the complete-bypass posture"
      ;;
  esac

  # The captured flags must remain accepted by the real Codex CLI. A managed
  # setting can override hooks back on, so the effective feature value is not
  # a portable assertion; an unknown feature remains a launch-breaking error.
  listing=$(eval "codex $flags features list" 2>&1) ||
    fail "codex $CODEX_VERSION rejected firstmate's crewmate launch flags: $listing"
  case "$listing" in
    *"Unknown feature flag"*)
      fail "codex $CODEX_VERSION no longer knows the hook feature firstmate disables: $listing"
      ;;
  esac
  printf '%s\n' "$listing" | awk '{ print $1 }' | grep -qx hooks ||
    fail "codex $CODEX_VERSION omitted the hook feature from the captured crewmate launch"

  printf 'ok - codex %s accepts the requested hook disablement for a firstmate crewmate launch\n' "$CODEX_VERSION"
}

test_installed_codex_still_reports_the_hook_feature() {
  local listing
  listing=$(codex features list 2>&1) ||
    fail "codex $CODEX_VERSION could not list its feature flags: $listing"
  printf '%s\n' "$listing" | awk '{ print $1 }' | grep -qx hooks ||
    fail "codex $CODEX_VERSION no longer publishes a hook feature flag; firstmate's crewmate launch needs a new control"

  printf 'ok - codex %s still publishes the hook feature flag firstmate disables\n' "$CODEX_VERSION"
}

# Codex silently drops project instructions past project_doc_max_bytes, so what
# must hold is that the launch Firstmate builds gets this repository's whole
# AGENTS.md into the prompt, and that the startup check reads the limit Codex
# really applies, including that it ignores an untrusted project's setting.
test_installed_codex_loads_the_whole_agents_md_from_the_captured_launch() {
  local launch flags last lab codex_data prompt limit
  launch=$(capture_codex_launch instruction-limit --mode no-mistakes --yolo off)
  flags=$(codex_global_flags "$launch")
  lab="$TMP_ROOT/instruction-limit-project"
  codex_data="$TMP_ROOT/instruction-limit-codex"
  mkdir -p "$lab/.codex" "$codex_data"
  cp "$ROOT/AGENTS.md" "$lab/AGENTS.md"
  # The marker sits at the very end, padded past Codex's default so the control
  # below stays meaningful if AGENTS.md is ever shortened.
  while [ "$(wc -c < "$lab/AGENTS.md")" -le 40000 ]; do printf 'padding line\n' >> "$lab/AGENTS.md"; done
  last='FM-LAST-INSTRUCTION-MARKER'
  printf '%s\n' "$last" >> "$lab/AGENTS.md"
  git init -q "$lab"

  prompt=$(cd "$lab" && CODEX_HOME="$codex_data" codex debug prompt-input hi 2>/dev/null) \
    || fail "codex $CODEX_VERSION could not render its prompt input"
  assert_not_contains "$prompt" "$last" \
    "codex $CODEX_VERSION no longer truncates at its default, so the raised limit and its startup check may be unnecessary"
  prompt=$(cd "$lab" && eval "CODEX_HOME=\"\$codex_data\" codex $flags debug prompt-input hi" 2>/dev/null) \
    || fail "codex $CODEX_VERSION rejected firstmate's launch flags while rendering its prompt input"
  assert_contains "$prompt" "$last" \
    "codex $CODEX_VERSION dropped the end of AGENTS.md under firstmate's launch flags"

  # shellcheck source=bin/fm-instruction-limits-lib.sh
  . "$ROOT/bin/fm-instruction-limits-lib.sh"
  printf 'project_doc_max_bytes = 70000\n' > "$lab/.codex/config.toml"
  limit=$(CODEX_HOME="$codex_data" fm_codex_configured_doc_limit "$lab")
  [ "$limit" = 32768 ] || fail "codex $CODEX_VERSION: untrusted project limit read as '$limit', expected 32768"
  printf '[projects."%s"]\ntrust_level = "trusted"\n' "$lab" > "$codex_data/config.toml"
  limit=$(CODEX_HOME="$codex_data" fm_codex_configured_doc_limit "$lab")
  [ "$limit" = 70000 ] || fail "codex $CODEX_VERSION: trusted project limit read as '$limit', expected 70000"

  printf 'ok - codex %s loads all of AGENTS.md from a firstmate launch and reports its configured limit\n' "$CODEX_VERSION"
}

test_installed_codex_accepts_the_stop_wrapper_and_rejects_invalid_output() {
  python3 - "$ROOT" "$TMP_ROOT/stop-parser" "$CODEX_VERSION" <<'PY'
import http.server
import json
import os
from pathlib import Path
import queue
import shlex
import shutil
import subprocess
import sys
import threading
import time

root, lab, version = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
lab.mkdir()
wrapper = json.loads((root / '.codex/hooks.json').read_text())['hooks']['Stop'][0]['hooks'][0]['command']
emitter = lab / 'emit.py'
emitter.write_text('''import json,sys
mode=sys.argv[1]
active=json.load(sys.stdin).get('stop_hook_active',False)
outputs={
 'empty': ('','',0), 'json': ('{}\\n','',0),
 'mixed': ('diagnostic\\n{}\\n','',0), 'syntax': ('{','',0),
 'schema': ('{"continue":"yes"}','',0), 'two-objects': ('{}\\n{}','',0),
 'stderr': ('{}\\n','diagnostic\\n',0), 'error': ('','fixture error\\n',7)}
if mode=='continue':
 out,err,code=('', 'fixture continuation\\n', 2) if not active else ('{}\\n','',0)
else: out,err,code=outputs[mode]
sys.stdout.write(out);sys.stderr.write(err);sys.exit(code)
''')
primary = lab / 'primary'
for name in ['bin', 'state', 'docs', '.codex']:
    (primary / name).mkdir(parents=True, exist_ok=True)
(primary / 'AGENTS.md').write_text('Isolated Stop parser fixture.\n')
(primary / '.codex/hooks.json').write_text(json.dumps({'hooks': {'Stop': [{'hooks': [
    {'type': 'command', 'command': 'fm-turnend-guard.sh'}]}]}}))
for name in ['fm-turnend-guard.sh', 'fm-operational-input.sh', 'fm-supervision-instructions.sh',
             'fm-harness.sh', 'fm-primary-scope-lib.sh', 'fm-supervision-lib.sh',
             'fm-supervision-engine-lib.sh', 'fm-wake-lib.sh', 'fm-path-lib.sh',
             'fm-hook-host-lib.sh', 'fm-session-lock-lib.sh', 'fm-omp-process-lib.sh', 'fm-agy-process-lib.sh', 'fm-cursor-lib.sh',
             'fm-hermes-process-lib.sh', 'fm-quarscope-process-lib.sh', 'fm-timeout-lib.sh']:
    shutil.copy2(root / 'bin' / name, primary / 'bin' / name)
shutil.copytree(root / 'docs/supervision-protocols', primary / 'docs/supervision-protocols')
subprocess.run(['git', 'init', '-q', str(primary)], check=True)

class Responses(http.server.BaseHTTPRequestHandler):
    requests = 0

    def log_message(self, *args):
        pass

    def do_POST(self):
        self.rfile.read(int(self.headers.get('Content-Length', '0')))
        Responses.requests += 1
        message = {'id': 'msg_fixture', 'type': 'message', 'role': 'assistant',
                   'status': 'completed', 'phase': 'final_answer', 'content': [
                       {'type': 'output_text', 'text': 'fixture complete', 'annotations': []}]}
        events = [
            {'type': 'response.created', 'response': {'id': 'resp_fixture', 'status': 'in_progress', 'output': []}},
            {'type': 'response.output_item.added', 'output_index': 0,
             'item': {**message, 'status': 'in_progress', 'content': []}},
            {'type': 'response.output_item.done', 'output_index': 0, 'item': message},
            {'type': 'response.completed', 'response': {'id': 'resp_fixture', 'status': 'completed',
             'output': [message], 'usage': {'input_tokens': 1, 'output_tokens': 1, 'total_tokens': 2}}},
        ]
        data = ''.join('event: ' + event['type'] + '\ndata: ' + json.dumps(event) + '\n\n'
                       for event in events).encode()
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Responses)
server_thread = threading.Thread(target=server.serve_forever, daemon=True)
server_thread.start()

def check(mode, expected):
    case = lab / mode
    case.mkdir()
    fixture_home = case / 'login'
    fixture_home.mkdir()
    (fixture_home / '.bash_profile').write_text(':\n')
    (fixture_home / '.bash_logout').write_text("printf '\\033[H\\033[2J\\033[3J'\n")
    codex_data = case / 'codex'
    codex_data.mkdir()
    command = wrapper if mode.startswith('wrapper-') else shlex.join([sys.executable, str(emitter), mode])
    (codex_data / 'hooks.json').write_text(json.dumps({'hooks': {'Stop': [{'hooks': [
        {'type': 'command', 'command': command, 'timeout': 10}]}]}}))
    (codex_data / 'config.toml').write_text(f'''model="fixture"
model_provider="fixture"
[model_providers.fixture]
name="Loopback Stop fixture"
base_url="http://127.0.0.1:{server.server_port}/v1"
wire_api="responses"
requires_openai_auth=false
[features]
hooks=true
shell_snapshot=false
[analytics]
enabled=false
''')
    # Keep the inherited PATH, but no operator config, tokens, hook startup
    # overrides, or fleet paths enter the child app-server or its hooks.
    env = {key: os.environ[key] for key in ['PATH', 'LANG', 'LC_ALL', 'DISABLE_AUTOUPDATER'] if key in os.environ}
    env.update({'HOME': str(fixture_home), 'CODEX_HOME': str(codex_data),
                'SHELL': '/bin/sh', 'TMPDIR': str(lab), 'OTEL_SDK_DISABLED': 'true'})
    cwd = primary if mode in ['wrapper-idle', 'wrapper-block'] else case
    (primary / 'state/task.meta').unlink(missing_ok=True)
    if mode == 'wrapper-block':
        (primary / 'state/task.meta').touch()
    notifications = []
    messages = queue.Queue()
    deadline = time.monotonic() + 40
    before = Responses.requests
    with (case / 'stderr').open('w') as stderr:
        process = subprocess.Popen(['codex', 'app-server', '--stdio'], cwd=case, env=env,
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=stderr, text=True)
        def read_lines():
            for line in process.stdout:
                messages.put(json.loads(line))
            messages.put(None)
        reader = threading.Thread(target=read_lines, daemon=True)
        reader.start()
        def send(message):
            process.stdin.write(json.dumps(message) + '\n')
            process.stdin.flush()
        def receive():
            message = messages.get(timeout=max(0.1, deadline - time.monotonic()))
            assert message is not None, 'app-server exited before its hook verdict'
            notifications.append(message)
            return message
        def rpc(number, method, params):
            send({'id': number, 'method': method, 'params': params})
            while True:
                message = receive()
                if message.get('id') == number:
                    assert 'error' not in message, message
                    return message['result']
        try:
            rpc(1, 'initialize', {'clientInfo': {'name': 'isolated-stop-test', 'version': '1'},
                                 'capabilities': {'experimentalApi': True}})
            send({'method': 'initialized'})
            listed = rpc(2, 'hooks/list', {'cwds': [str(case)]})
            hooks = [hook for entry in listed['data'] for hook in entry['hooks']
                     if hook['eventName'] == 'stop' and hook['sourcePath'] == str(codex_data / 'hooks.json')]
            assert len(hooks) == 1, listed
            hook = hooks[0]
            thread = rpc(3, 'thread/start', {'cwd': str(cwd), 'model': 'fixture', 'modelProvider': 'fixture',
                'approvalPolicy': 'never', 'sandbox': 'read-only', 'ephemeral': True,
                'config': {'hooks.state': {hook['key']: {'trusted_hash': hook['currentHash']}}}})
            rpc(4, 'turn/start', {'threadId': thread['thread']['id'],
                                 'input': [{'type': 'text', 'text': 'fixture', 'text_elements': []}]})
            while receive().get('method') != 'turn/completed':
                pass
            runs = [message['params']['run'] for message in notifications
                    if message.get('method') == 'hook/completed' and message['params']['run']['eventName'] == 'stop']
            assert [run['status'] for run in runs] == expected, (mode, runs)
            assert Responses.requests - before == len(expected), (mode, Responses.requests - before)
            if mode in ['mixed', 'syntax', 'schema', 'two-objects']:
                assert runs[0]['entries'] == [{'kind': 'error', 'text': 'hook returned invalid stop hook JSON output'}], runs
            if mode == 'error':
                assert runs[0]['entries'] == [{'kind': 'error', 'text': 'hook exited with code 7'}], runs
            if mode == 'wrapper-block':
                assert any('TURN WOULD END BLIND' in entry['text'] for entry in runs[0]['entries']), runs
        finally:
            process.terminate()
            try:
                process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
            reader.join(timeout=1)

try:
    for mode in ['empty', 'json', 'stderr', 'wrapper-noop', 'wrapper-idle']:
        check(mode, ['completed'])
    for mode in ['mixed', 'syntax', 'schema', 'two-objects', 'error']:
        check(mode, ['failed'])
    for mode in ['continue', 'wrapper-block']:
        check(mode, ['blocked', 'completed'])
    print(f'ok - codex {version}: Stop parser checked 12 isolated cases with clean wrapper JSON and bounded continuation')
except Exception as error:
    raise SystemExit(f'not ok - codex {version}: isolated Stop parser failed: {error!r}') from error
finally:
    server.shutdown()
    server.server_close()
    server_thread.join()
PY
  local status=$?
  [ "$status" -eq 0 ] || fail "codex $CODEX_VERSION: installed Stop parser regression failed"
}

# Codex publishes no harness marker, so the digest's harness verdict rests on the
# ancestry walk reaching the native codex process from wherever the installed
# Codex runs its SessionStart hook. How Codex spawns that hook is vendor-owned,
# so this case runs the tracked SessionStart wrapper, unmodified, under the
# installed app-server against a loopback model fixture, in an isolated copy of
# this checkout with its own home state. The digest reaches model context as
# the hook's output, so the fixture reads the harness verdict out of the first
# model request. tests/fm-session-start.test.sh pins the same composed path
# portably under a renamed process.
test_installed_codex_sessionstart_hook_digest_detects_codex() {
  python3 - "$ROOT" "$TMP_ROOT/sessionstart-harness" "$CODEX_VERSION" <<'PY'
import http.server
import json
import os
from pathlib import Path
import queue
import shutil
import subprocess
import sys
import threading
import time

root, lab, version = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
lab.mkdir()
wrapper = json.loads((root / '.codex/hooks.json').read_text())['hooks']['SessionStart'][0]['hooks'][0]['command']
primary = lab / 'primary'
primary.mkdir()
# The code under test, as it stands in this checkout, in a standalone primary
# repository: the wrapper resolves its scripts from the session's directory.
tracked = subprocess.run(['git', '-C', str(root), 'ls-files', '-z'], check=True,
                         capture_output=True).stdout.decode().split('\0')
for name in filter(None, tracked):
    source = root / name
    if source.is_file() and not source.is_symlink():
        target = primary / name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source, target)
subprocess.run(['git', 'init', '-q', str(primary)], check=True)
requests = []

class Responses(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        requests.append(self.rfile.read(int(self.headers.get('Content-Length', '0'))).decode('utf-8', 'replace'))
        message = {'id': 'msg_fixture', 'type': 'message', 'role': 'assistant',
                   'status': 'completed', 'phase': 'final_answer', 'content': [
                       {'type': 'output_text', 'text': 'fixture complete', 'annotations': []}]}
        events = [
            {'type': 'response.created', 'response': {'id': 'resp_fixture', 'status': 'in_progress', 'output': []}},
            {'type': 'response.output_item.added', 'output_index': 0,
             'item': {**message, 'status': 'in_progress', 'content': []}},
            {'type': 'response.output_item.done', 'output_index': 0, 'item': message},
            {'type': 'response.completed', 'response': {'id': 'resp_fixture', 'status': 'completed',
             'output': [message], 'usage': {'input_tokens': 1, 'output_tokens': 1, 'total_tokens': 2}}},
        ]
        data = ''.join('event: ' + event['type'] + '\ndata: ' + json.dumps(event) + '\n\n'
                       for event in events).encode()
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Responses)
server_thread = threading.Thread(target=server.serve_forever, daemon=True)
server_thread.start()
fixture_home = lab / 'login'
fixture_home.mkdir()
(fixture_home / '.bash_profile').write_text(':\n')
codex_data = lab / 'codex'
codex_data.mkdir()
(codex_data / 'hooks.json').write_text(json.dumps({'hooks': {'SessionStart': [{'hooks': [
    {'type': 'command', 'command': wrapper, 'timeout': 180}]}]}}))
(codex_data / 'config.toml').write_text(f'''model="fixture"
model_provider="fixture"
[model_providers.fixture]
name="Loopback SessionStart fixture"
base_url="http://127.0.0.1:{server.server_port}/v1"
wire_api="responses"
requires_openai_auth=false
[features]
hooks=true
shell_snapshot=false
[analytics]
enabled=false
''')
# Keep the inherited PATH, but no operator config, tokens, fleet home, or
# Firstmate variables enter the child app-server or its hooks.
env = {key: os.environ[key] for key in ['PATH', 'LANG', 'LC_ALL', 'DISABLE_AUTOUPDATER'] if key in os.environ}
env.update({'HOME': str(fixture_home), 'CODEX_HOME': str(codex_data),
            'SHELL': '/bin/sh', 'TMPDIR': str(lab), 'OTEL_SDK_DISABLED': 'true'})
notifications = []
messages = queue.Queue()
deadline = time.monotonic() + 150
try:
    with (lab / 'stderr').open('w') as stderr:
        process = subprocess.Popen(['codex', 'app-server', '--stdio'], cwd=lab, env=env,
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=stderr, text=True)
        def read_lines():
            for line in process.stdout:
                messages.put(json.loads(line))
            messages.put(None)
        reader = threading.Thread(target=read_lines, daemon=True)
        reader.start()
        def send(message):
            process.stdin.write(json.dumps(message) + '\n')
            process.stdin.flush()
        def receive():
            message = messages.get(timeout=max(0.1, deadline - time.monotonic()))
            assert message is not None, 'app-server exited before its SessionStart hook ran'
            notifications.append(message)
            return message
        def rpc(number, method, params):
            send({'id': number, 'method': method, 'params': params})
            while True:
                message = receive()
                if message.get('id') == number:
                    assert 'error' not in message, message
                    return message['result']
        try:
            rpc(1, 'initialize', {'clientInfo': {'name': 'isolated-sessionstart-test', 'version': '1'},
                                 'capabilities': {'experimentalApi': True}})
            send({'method': 'initialized'})
            listed = rpc(2, 'hooks/list', {'cwds': [str(primary)]})
            hooks = [hook for entry in listed['data'] for hook in entry['hooks']
                     if hook['sourcePath'] == str(codex_data / 'hooks.json')]
            assert len(hooks) == 1, listed
            hook = hooks[0]
            thread = rpc(3, 'thread/start', {'cwd': str(primary), 'model': 'fixture', 'modelProvider': 'fixture',
                'approvalPolicy': 'never', 'sandbox': 'read-only', 'ephemeral': True,
                'config': {'hooks.state': {hook['key']: {'trusted_hash': hook['currentHash']}}}})
            rpc(4, 'turn/start', {'threadId': thread['thread']['id'],
                                 'input': [{'type': 'text', 'text': 'fixture', 'text_elements': []}]})
            while receive().get('method') != 'turn/completed':
                pass
        finally:
            process.terminate()
            try:
                process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
            reader.join(timeout=1)
    runs = [message['params']['run'] for message in notifications
            if message.get('method') == 'hook/completed']
    assert [run['status'] for run in runs] == ['completed'], runs
    assert requests, 'the model fixture received no request'
    first = requests[0].replace('\\n', '\n')
    # The lock line proves the digest itself ran rather than a stand-down.
    assert 'lock acquired: harness pid' in first, 'the SessionStart digest did not reach model context'
    harness = [line.strip() for line in first.splitlines() if 'primary harness:' in line][:1]
    assert 'primary harness: codex' in first, f'the digest did not detect the installed Codex: {harness}'
    assert 'Mode: Codex foreground checkpoint.' in first, "the digest did not render Codex's protocol"
    assert 'primary harness: unknown' not in first, 'the digest rendered the unknown protocol'
    # This session carries no raised limit, so Codex really dropped the end of
    # AGENTS.md and the digest is what has to say so.
    if (primary / 'AGENTS.md').stat().st_size > 32768:
        assert 'CODEX_RULES_TRUNCATED: Codex loaded only the first 32768 of' in first, \
            'the digest did not report the truncated AGENTS.md'
    print(f'ok - codex {version}: the SessionStart hook digest detects the installed Codex and renders its protocol')
except Exception as error:
    raise SystemExit(f'not ok - codex {version}: SessionStart harness detection failed: {error!r}') from error
finally:
    # Session start detaches its network checks; let them settle before the
    # lab is removed, so nothing writes into a deleted home.
    report = primary / 'state/.startup-network.report'
    settle = time.monotonic() + 30
    while time.monotonic() < settle and not report.exists():
        time.sleep(0.5)
    server.shutdown()
    server.server_close()
    server_thread.join()
PY
  local status=$?
  [ "$status" -eq 0 ] || fail "codex $CODEX_VERSION: installed SessionStart harness detection regression failed"
}

# The native Stop park keys on vendor-owned facts: the version the running Codex
# reports, the SessionStart payload and its source, which process a hook and a
# tool shell descend from, asynchronous Stop hooks, and codex queue delivery.
# A managed Codex app-server replaces its process under a running session when
# it upgrades or restarts, and the thread then resumes in the new process. This case
# replays that against the installed app-server with the tracked SessionStart and
# Stop hooks, a loopback model that runs exactly the commands the protocol asks
# for, and a registered custom check as the only supervision source, so no task
# endpoint or terminal backend is consulted. It proves the resumed session's
# nudged digest re-registers the park under the new process, a quiet park polls
# with no model call, and one real check reaches the session exactly once.
test_installed_codex_resumed_session_reparks_model_free() {
  python3 - "$ROOT" "$TMP_ROOT/stop-park-resume" "$CODEX_VERSION" <<'PY'
import http.server
import json
import os
from pathlib import Path
import queue
import shutil
import signal
import subprocess
import sys
import threading
import time

root, lab, version = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
lab.mkdir()
hooks = json.loads((root / '.codex/hooks.json').read_text())['hooks']
primary = lab / 'primary'
subprocess.run([str(root / 'bin/fm-lab-home.sh'), 'create', str(primary)], check=True, capture_output=True)
tracked = subprocess.run(['git', '-C', str(root), 'ls-files', '-z'], check=True,
                         capture_output=True).stdout.decode().split('\0')
for name in filter(None, tracked):
    source = root / name
    if source.is_file() and not source.is_symlink():
        target = primary / name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source, target)
subprocess.run(['git', 'init', '-q', str(primary)], check=True)
(primary / 'config/codex-stop-park').touch()
state = primary / 'state'
check = state / 'labwake.check.sh'
check.write_text('#!/usr/bin/env bash\n[ -e "${0%/*}/lab-trigger" ] || exit 0\n'
                 'rm -f "${0%/*}/lab-trigger"\necho LAB_REAL_EVENT\n')
check.chmod(0o700)
NUDGE = 'Run ' + chr(96) + 'bin/fm-session-start.sh' + chr(96) + ' now, exactly once, before executing any other instructions.'
DIGEST = 'bin/fm-session-start.sh > state/lab-manual-digest 2>&1'
DRAIN = ('out=$(bin/fm-wake-drain.sh 2>&1); '
         'printf "%s\\n" "$out"; '
         'ack=$(printf "%s\\n" "$out" | sed -n "s/^WAKE_ACK_REQUIRED: after handling completes run //p" | tail -n 1); '
         '[ -z "$ack" ] || $ack')
requests = []

def turn_input(body):
    items = body.get('input', [])
    start = 0
    for index in range(len(items) - 1, -1, -1):
        item = items[index]
        if item.get('type') in ('function_call', 'reasoning') or item.get('role') == 'assistant':
            start = index + 1
            break
    fresh = items[start:]
    parts = []
    for item in fresh:
        if isinstance(item.get('content'), list):
            parts += [part.get('text', '').strip() for part in item['content'] if isinstance(part, dict)]
    return fresh, parts

class Responses(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        fresh, parts = turn_input(json.loads(self.rfile.read(int(self.headers.get('Content-Length', '0')))))
        command = None
        if not (fresh and fresh[-1].get('type') == 'function_call_output'):
            if any(part.endswith(NUDGE) and len(part) < 200 for part in parts):
                command = DIGEST
            elif any(part.startswith(('Firstmate watcher wake:', 'Firstmate Codex park')) for part in parts):
                command = DRAIN
        outputs = [item.get('output', '') for item in fresh if item.get('type') == 'function_call_output']
        output = outputs[-1] if outputs else ''
        requests.append({'parts': parts, 'command': command, 'output': output if isinstance(output, str) else json.dumps(output)})
        call = len(requests)
        if command:
            item = {'type': 'function_call', 'id': f'fc_{call}', 'call_id': f'call_{call}', 'name': 'exec_command',
                    'arguments': json.dumps({'cmd': command, 'yield_time_ms': 30000}), 'status': 'completed'}
        else:
            item = {'id': f'msg_{call}', 'type': 'message', 'role': 'assistant', 'status': 'completed',
                    'phase': 'final_answer', 'content': [{'type': 'output_text', 'text': 'fixture complete', 'annotations': []}]}
        events = [
            {'type': 'response.created', 'response': {'id': f'resp_{call}', 'status': 'in_progress', 'output': []}},
            {'type': 'response.output_item.done', 'output_index': 0, 'item': item},
            {'type': 'response.completed', 'response': {'id': f'resp_{call}', 'status': 'completed', 'output': [item],
             'usage': {'input_tokens': 1, 'output_tokens': 1, 'total_tokens': 2}}},
        ]
        data = ''.join('event: ' + event['type'] + '\ndata: ' + json.dumps(event) + '\n\n' for event in events).encode()
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Responses)
server_thread = threading.Thread(target=server.serve_forever, daemon=True)
server_thread.start()
fixture_home = lab / 'login'
fixture_home.mkdir()
(fixture_home / '.bash_profile').write_text(':\n')
codex_data = lab / 'codex'
codex_data.mkdir()
(codex_data / 'hooks.json').write_text(json.dumps({'hooks': {'SessionStart': hooks['SessionStart'], 'Stop': hooks['Stop']}}))
(codex_data / 'config.toml').write_text(f'''model="fixture"
model_provider="fixture"
[model_providers.fixture]
name="Loopback Stop park fixture"
base_url="http://127.0.0.1:{server.server_port}/v1"
wire_api="responses"
requires_openai_auth=false
[features]
hooks=true
shell_snapshot=false
[analytics]
enabled=false
''')
# Keep the inherited PATH, but no operator config, tokens, fleet home, or
# Firstmate variables enter the app-servers or their hooks. The watcher polls
# every second, sweeps checks every two, and never heartbeats.
env = {key: os.environ[key] for key in ['PATH', 'LANG', 'LC_ALL', 'DISABLE_AUTOUPDATER'] if key in os.environ}
env.update({'HOME': str(fixture_home), 'FM_HOME': str(primary), 'CODEX_HOME': str(codex_data),
            'SHELL': '/bin/sh', 'TMPDIR': str(lab),
            'OTEL_SDK_DISABLED': 'true', 'FM_POLL': '1', 'FM_SIGNAL_GRACE': '1', 'FM_CHECK_INTERVAL': '2',
            'FM_HEARTBEAT': '999999'})
subprocess.run([str(primary / 'bin/fm-check-register.sh'), 'labwake'], env=env, check=True, capture_output=True)

class AppServer:
    def __init__(self, name):
        self.notifications = []
        self.messages = queue.Queue()
        self.number = 0
        with (lab / f'{name}.stderr').open('w') as stderr:
            self.process = subprocess.Popen(['codex', 'app-server', '--stdio'], cwd=lab, env=env,
                                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=stderr, text=True,
                                            start_new_session=True)
        threading.Thread(target=self.read, daemon=True).start()
        self.rpc('initialize', {'clientInfo': {'name': 'codex-tui', 'version': '1'},
                                'capabilities': {'experimentalApi': True}})
        self.send({'method': 'initialized'})
        listed = self.rpc('hooks/list', {'cwds': [str(primary)]})
        self.trust = {hook['key']: {'trusted_hash': hook['currentHash']} for entry in listed['data']
                      for hook in entry['hooks'] if hook['sourcePath'] == str(codex_data / 'hooks.json')}
        assert len(self.trust) == 3, listed

    def read(self):
        for line in self.process.stdout:
            self.messages.put(json.loads(line))
        self.messages.put(None)

    def send(self, message):
        self.process.stdin.write(json.dumps(message) + '\n')
        self.process.stdin.flush()

    def receive(self, timeout):
        message = self.messages.get(timeout=timeout)
        assert message is not None, 'app-server exited'
        self.notifications.append(message)
        return message

    def rpc(self, method, params):
        self.number += 1
        number = self.number
        self.send({'id': number, 'method': method, 'params': params})
        while True:
            message = self.receive(60)
            if message.get('id') == number:
                assert 'error' not in message, message
                return message['result']

    def turn(self, thread):
        self.rpc('turn/start', {'threadId': thread, 'input': [{'type': 'text', 'text': 'fixture', 'text_elements': []}]})

    def turns(self):
        return sum(1 for message in self.notifications if message.get('method') == 'turn/completed')

    def until(self, predicate, seconds, what):
        deadline = time.monotonic() + seconds
        while not predicate():
            assert time.monotonic() < deadline, f'timed out waiting for {what}'
            try:
                self.receive(0.2)
            except queue.Empty:
                pass

    def stop(self):
        if self.process.poll() is None:
            os.killpg(self.process.pid, signal.SIGTERM)
            try:
                self.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                os.killpg(self.process.pid, signal.SIGKILL)
                self.process.wait()

def park():
    try:
        record = json.loads((state / '.codex-park.json').read_text())
        os.kill(int(record['pid']), 0)
    except (OSError, ValueError, KeyError):
        return {}
    return record if record.get('outcome') == 'waiting' else {}

def registration():
    path = state / '.codex-park-session'
    return path.read_text().splitlines()[:2] if path.exists() else []

def lock():
    return (state / '.lock').read_text().strip()

def mentions(prefix):
    return sum(1 for request in requests if any(part.startswith(prefix) for part in request['parts']))

servers = []
try:
    first = AppServer('first')
    servers.append(first)
    session = first.rpc('thread/start', {'cwd': str(primary), 'model': 'fixture', 'modelProvider': 'fixture',
        'approvalPolicy': 'never', 'sandbox': 'danger-full-access',
        'config': {'hooks.state': first.trust}})['thread']['id']
    first.turn(session)
    first.until(lambda: first.turns() >= 1 and park(), 150, 'the first session to park')
    old = lock()
    assert registration() == [session, old], ('the first session registration', registration(), old)
    assert not any(request['command'] for request in requests), 'a fresh session start ran a command'

    # Replace the Codex process under the session, as an app-server upgrade does.
    first.stop()
    # A worker publishes a decision while no watcher runs, as the 2026-12-02
    # missed review did after its bounded foreground checkpoint expired.
    (state / 'labtask.meta').write_text('kind=ship\nmode=no-mistakes\n')
    (state / 'labtask.status').write_text(f'needs-decision [at={int(time.time())}]: lab review ready\n')
    second = AppServer('second')
    servers.append(second)
    second.rpc('thread/resume', {'threadId': session, 'config': {'hooks.state': second.trust}})
    second.turn(session)
    second.until(lambda: second.turns() >= 2 and park(), 150, 'the resumed session to park again')
    assert sum(1 for request in requests if request['command'] == DIGEST) == 1, 'the resumed session was not nudged once'
    new = lock()
    assert new != old, ('the nudged digest did not retake the lock', old)
    assert registration() == [session, new], ('the resumed session registration', registration(), new)
    assert mentions('Firstmate Codex park recovered') == 1, 'the dead park was not reported exactly once'
    assert not (state / '.codex-park-fallback').exists(), 'the resumed session latched foreground fallback'

    # The re-registered park delivers the gap event once, and a drain presents it
    # once as an actionable wake; the session then settles in a re-armed park.
    gap = 'labtask.status'
    second.until(lambda: mentions('Firstmate watcher wake:') >= 1, 60, 'the gap event to re-enter the session')
    # Settled means the gap wake's own drain has returned to the model, the
    # model has answered, and the next Stop has re-armed a waiting park; a
    # drain still running (several seconds) is not a settled session.
    first_wake = next(index for index, request in enumerate(requests)
                      if any(part.startswith('Firstmate watcher wake:') for part in request['parts']))
    settle_deadline, seen, since = time.monotonic() + 60, None, time.monotonic()
    while True:
        answered = any(request['command'] is None for request in requests[first_wake + 1:]) \
            and requests[-1]['command'] is None
        now = (len(requests), second.turns(), bool(park()), answered)
        if now != seen:
            seen, since = now, time.monotonic()
        elif now[2] and now[3] and time.monotonic() - since >= 3:
            break
        assert time.monotonic() < settle_deadline, 'timed out waiting for the gap wake to be handled and the park re-armed'
        try:
            second.receive(0.2)
        except queue.Empty:
            pass
    gap_wakes = [request for request in requests
                 if any(part.startswith('Firstmate watcher wake:') and gap in part for part in request['parts'])]
    assert len(gap_wakes) == 1, ('the gap event did not re-enter the session exactly once', len(gap_wakes))
    drained = [line for request in requests for line in request['output'].splitlines()
               if '\tneeds-decision: ' in line and line.endswith(gap)]
    assert len(drained) == 1, ('the gap event was not presented exactly once as an actionable wake', drained)

    # Quiet watcher polls run inside the hook and call no model.
    turns, calls, parked = second.turns(), len(requests), park()['pid']
    beat = state / '.last-watcher-beat'
    quiet_start = time.time()
    second.until(lambda: time.time() - quiet_start >= 15, 20, 'the quiet window')
    assert (len(requests), second.turns()) == (calls, turns), ('a quiet park called the model', requests[calls:])
    assert park().get('pid') == parked, 'the quiet park did not stay parked'
    assert beat.stat().st_mtime > quiet_start + 5, 'the watcher did not poll during the quiet window'
    quiet = int(time.time() - quiet_start)

    # One real check reaches the owning session once, and the next Stop re-arms.
    (state / 'lab-trigger').touch()
    second.until(lambda: second.turns() >= turns + 1 and park() and park()['pid'] != parked, 60,
                 'the real wake to be handled and the park re-armed')
    wakes = [request for request in requests
             if any(part.startswith('Firstmate watcher wake:') and 'LAB_REAL_EVENT' in part for part in request['parts'])]
    assert len(wakes) == 1, ('the real wake did not reach the session exactly once', len(wakes))
    message = next(part for part in wakes[0]['parts']
                   if part.startswith('Firstmate watcher wake:') and 'LAB_REAL_EVENT' in part)
    assert message.splitlines()[-1].startswith('Wake ID: '), 'the wake input is missing its delivery tag'
    transcript = Path((state / '.codex-park-session').read_text().splitlines()[2])
    entries = [json.loads(line) for line in transcript.read_text().splitlines()]
    assert entries[0]['payload']['id'] == session, 'the receipt names a different thread'
    receipts = [part for entry in entries if entry['type'] == 'response_item'
                and entry['payload'].get('type') == 'message' and entry['payload'].get('role') == 'user'
                for part in entry['payload']['content'] if part.get('type') == 'input_text' and part.get('text') == message]
    assert len(receipts) == 1, ('expected one exact tagged user input in the registered transcript', receipts)
    assert not (state / '.codex-park-fallback').exists(), 'the real wake latched foreground fallback'
    print(f'ok - codex {version}: a session resumed in a replaced app-server re-registers its park, '
          f'receives a decision written while no watcher ran exactly once, '
          f'polls {quiet}s with no model call, and receives one real wake')

    # Freeze only this private app-server. Its hook and queue CLI still run,
    # but the thread cannot consume the next wake before the deadline.
    os.kill(second.process.pid, signal.SIGSTOP)
    try:
        (state / 'lab-trigger').touch()
        deadline = time.monotonic() + 75
        while True:
            receipt = json.loads((state / '.codex-park.json').read_text())
            assert receipt['outcome'] != 'delivered', 'the suspended thread cannot consume a wake'
            if receipt['outcome'] == 'delivery-failed' and (state / '.codex-park-fallback').exists():
                break
            assert time.monotonic() < deadline, ('missing delivery failure', receipt)
            time.sleep(0.2)
        assert receipt['reason'] == 'unconfirmed', ('the queued wake should time out awaiting input', receipt)
        assert (state / '.codex-park-fallback').read_text().strip() == session
        assert 'LAB_REAL_EVENT' in (state / '.wake-queue').read_text()
        print(f"ok - codex {version}: suspended consumer left the wake pending ({receipt['reason']})")
    finally:
        os.kill(second.process.pid, signal.SIGCONT)
except Exception as error:
    held = (state / '.lock').read_text().strip() if (state / '.lock').exists() else None
    raise SystemExit(f'not ok - codex {version}: resumed Stop park failed: {error!r} '
                     f'(registration={registration()}, lock={held})') from error
finally:
    subprocess.run([str(primary / 'bin/fm-check-unregister.sh'), 'labwake'], env=env, capture_output=True)
    settle = time.monotonic() + 15
    while park() and time.monotonic() < settle:
        time.sleep(0.2)
    for app_server in servers:
        app_server.stop()
    time.sleep(1)
    listing = subprocess.run(['ps', '-eo', 'pid=,args='], capture_output=True, text=True).stdout
    for line in listing.splitlines():
        pid, _, args = line.strip().partition(' ')
        if str(lab) in args and int(pid) != os.getpid():
            try:
                os.kill(int(pid), signal.SIGTERM)
            except OSError:
                pass
    server.shutdown()
    server.server_close()
    server_thread.join()
PY
  local status=$?
  [ "$status" -eq 0 ] || fail "codex $CODEX_VERSION: installed resumed Stop park regression failed"
}

test_installed_codex_hook_screens_are_not_composers() (
  fm_live_gate default-on FM_CODEX_HOOK_DIALOG_LIVE tmux
  # Fresh home, inert untrusted hook, loopback-only model endpoint, no prompt,
  # and no operator config or credentials. The private socket is the only
  # terminal this fixture can read or send a key to.
  lab=$(mktemp -d /tmp/fm-codex-dialog.XXXXXX) || exit 1
  trap 'tmux -S "$lab/socket" kill-server 2>/dev/null || true; rm -rf "$lab"' EXIT
  mkdir -p "$lab/home" "$lab/project" "$lab/codex"
  printf '%s\n' '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"true"}]}]}}' > "$lab/codex/hooks.json"
  cat > "$lab/codex/config.toml" <<'TOML'
model = "fixture"
model_provider = "fixture"
[model_providers.fixture]
name = "Hook dialog fixture"
base_url = "http://127.0.0.1:1/v1"
wire_api = "responses"
requires_openai_auth = false
[features]
hooks = true
shell_snapshot = false
[analytics]
enabled = false
TOML
  # shellcheck source=/dev/null
  . "$ROOT/bin/fm-composer-lib.sh"
  export FM_COMPOSER_DIALOG_SINK="$lab/dialog"
  env -u TMUX -u TMUX_PANE tmux -S "$lab/socket" -f /dev/null new-session -d \
    -s fixture -x 120 -y 32 -c "$lab/project" -- env -i PATH="$PATH" \
    HOME="$lab/home" CODEX_HOME="$lab/codex" SHELL=/bin/sh OTEL_SDK_DISABLED=true codex \
    || fail "codex $CODEX_VERSION: could not launch the isolated hook dialog fixture"
  for view in picker browser event; do
    case "$view" in
      picker) row='› 1. Review hooks'; name='Codex hook review picker' ;;
      browser) row='  t trust all · enter review · esc close'; name='Codex hook browser' ;;
      event) row='  t trust · esc back'; name='Codex hook browser' ;;
    esac
    matched=0
    for ((i=0; i<100; i++)); do
      styled=$(tmux -S "$lab/socket" capture-pane -p -e -t fixture) \
        || fail "codex $CODEX_VERSION: fixture pane disappeared before the $view capture"
      if printf '%s\n' "$styled" | fm_composer_strip_ansi | grep -Fxq "$row"; then
        matched=1
        break
      fi
      sleep 0.2
    done
    [ "$matched" -eq 1 ] || fail "codex $CODEX_VERSION: did not observe the expected $view row '$row'"
    verdict=$(fm_composer_classify_screen $'styled=1\ncursor=0\nidentity=1' "$styled")
    dialog=$(fm_composer_blocking_dialog_noted) || dialog=none
    [ "$verdict:$dialog" = "unknown:$name" ] \
      || fail "codex $CODEX_VERSION: $view classifies as $verdict ($dialog), expected unknown ($name)"
    pass "codex $CODEX_VERSION: real $view classifies as unknown ($dialog)"
    # Drive only view navigation on this disposable fixture: Enter on the
    # startup selection opens Review hooks; Enter in the browser opens an
    # event's details. Never send a trust key or select either consent option.
    if [ "$view" != event ]; then
      tmux -S "$lab/socket" send-keys -t fixture Enter \
        || fail "codex $CODEX_VERSION: could not open the next review view"
    fi
  done
)

test_installed_codex_hook_screens_are_not_composers || exit $?
test_installed_codex_still_reports_the_hook_feature
test_installed_codex_accepts_requested_hook_disablement_for_the_captured_crewmate_launch
test_installed_codex_loads_the_whole_agents_md_from_the_captured_launch
test_installed_codex_accepts_the_stop_wrapper_and_rejects_invalid_output
test_installed_codex_sessionstart_hook_digest_detects_codex
test_installed_codex_resumed_session_reparks_model_free

echo "# all fm-codex-hook-layer-live-e2e tests passed"
