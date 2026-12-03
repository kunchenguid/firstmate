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
# operator config.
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
             'fm-hook-host-lib.sh', 'fm-session-lock-lib.sh', 'fm-omp-process-lib.sh', 'fm-cursor-lib.sh',
             'fm-hermes-process-lib.sh', 'fm-timeout-lib.sh']:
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
test_installed_codex_accepts_the_stop_wrapper_and_rejects_invalid_output
test_installed_codex_sessionstart_hook_digest_detects_codex

echo "# all fm-codex-hook-layer-live-e2e tests passed"
