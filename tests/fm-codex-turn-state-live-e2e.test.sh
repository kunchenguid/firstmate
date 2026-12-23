#!/usr/bin/env bash
# tests/fm-codex-turn-state-live-e2e.test.sh - live guard for the Codex rollout
# busy source (bin/fm-busy-lib.sh; live-harness-optin family).
#
# The verdict rests on records the vendor writes: the session_meta fields that
# bind a session to its pane and the event_msg records that bracket a turn. This
# guard runs the INSTALLED codex in a private tmux server and a scratch
# CODEX_HOME whose only model provider is a local stand-in server, so it holds,
# completes, and fails turns on demand and spends no model tokens. It checks a
# working, completed, interrupted, and failed turn, then a control-plane exit
# during a working turn, through the real fm-crew-state.sh, fm-control.sh, and
# the watcher's ring gate. The second launch reuses the directory, and attaches
# to Codex's shared background server where this version has one.
#
# FM_CODEX_TURN_STATE_LIVE=1 forces it and =0 disables it. Run it after every
# codex upgrade and refresh docs/verification/supervision.md from its output.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate default-on FM_CODEX_TURN_STATE_LIVE codex tmux python3 jq

REAL_TMUX=$(command -v tmux)
SOCKET="fm-codex-turn-$$"
LAB=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/fm-codex-turn.XXXXXX")" && pwd -P)
SERVER_PID=
VERSION=$(codex --version 2>/dev/null | head -1)

cleanup() {
  "$REAL_TMUX" -L "$SOCKET" kill-server >/dev/null 2>&1 || true
  # `codex app-server daemon stop` drains for a minute and leaves its updater
  # behind, so stop the processes this scratch CODEX_HOME started directly.
  local record pid
  for record in "$LAB"/codex/app-server-daemon/*.pid; do
    pid=$(jq -r '.pid // empty' "$record" 2>/dev/null) || continue
    [ -n "$pid" ] || continue
    case "$(ps -o args= -p "$pid" 2>/dev/null)" in "$LAB"/*) kill -KILL "$pid" 2>/dev/null || true ;; esac
  done
  [ -z "$SERVER_PID" ] || kill "$SERVER_PID" 2>/dev/null || true
  rm -rf "$LAB"
}
trap cleanup EXIT
die() { printf 'not ok - %s: %s\n' "$VERSION" "$1" >&2; exit 1; }

mkdir -p "$LAB/shim" "$LAB/codex" "$LAB/ws" "$LAB/state" "$LAB/data" "$LAB/config" "$LAB/srv"
git init -q "$LAB/ws"
cat > "$LAB/shim/tmux" <<SH
#!/usr/bin/env bash
exec "$REAL_TMUX" -L "$SOCKET" "\$@"
SH
chmod +x "$LAB/shim/tmux"
PATH="$LAB/shim:$PATH"
export PATH FM_HOME="$LAB"

# The stand-in provider: `hold` keeps a turn running, `go` completes it, and
# `error` refuses it the way a spent usage limit does.
cat > "$LAB/srv/provider.py" <<'PY'
import http.server, json, sys, time
mode_file, port_file = sys.argv[1], sys.argv[2]


def mode():
    with open(mode_file) as f:
        return f.read().strip()


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        self.send_error(404)

    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if mode() == "error":
            body = json.dumps({"error": {"type": "usage_limit_reached", "message": "limit"}}).encode()
            self.send_response(429)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        self.event("response.created", response={"id": "r"})
        while mode() == "hold":
            time.sleep(0.1)
        text = [{"type": "output_text", "text": "ok"}]
        self.event("response.output_item.done",
                   item={"type": "message", "role": "assistant", "id": "m", "content": text})
        usage = {"input_tokens": 1, "output_tokens": 1, "total_tokens": 2}
        self.event("response.completed", response={"id": "r", "usage": usage})

    def event(self, kind, **fields):
        self.wfile.write(f"event: {kind}\ndata: {json.dumps(dict(type=kind, **fields))}\n\n".encode())
        self.wfile.flush()


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
server.daemon_threads = True
with open(port_file, "w") as f:
    f.write(f"{server.server_port}\n")
server.serve_forever()
PY
printf 'hold\n' > "$LAB/mode"
python3 -I "$LAB/srv/provider.py" "$LAB/mode" "$LAB/port" >/dev/null 2>&1 &
SERVER_PID=$!
for _ in $(seq 50); do [ -s "$LAB/port" ] && break; sleep 0.1; done
[ -s "$LAB/port" ] || die "the stand-in provider did not start"

cat > "$LAB/codex/config.toml" <<TOML
model = "stand-in"
model_provider = "standin"
check_for_update_on_startup = false
[model_providers.standin]
name = "standin"
base_url = "http://127.0.0.1:$(cat "$LAB/port")/v1"
wire_api = "responses"
request_max_retries = 0
stream_max_retries = 0
[projects."$LAB/ws"]
trust_level = "trusted"
TOML

# shellcheck source=/dev/null
. "$ROOT/bin/fm-busy-lib.sh"
tmux -f /dev/null new-session -d -s lab -n control -x 160 -y 45 -c "$LAB/ws" || die "tmux did not start"

launch() {  # <id> <codex flags>
  fm_busy_codex_write_binding "$LAB/state" "$1" "$LAB/codex/sessions" "$LAB/ws" || die "no binding for $1"
  fm_write_meta "$LAB/state/$1.meta" "window=lab:fm-$1" "worktree=$LAB/ws" "project=$LAB/ws" \
    "kind=scout" "harness=codex" "backend=tmux"
  printf 'working: started\n' > "$LAB/state/$1.status"
  tmux new-window -d -t lab: -n "fm-$1" -c "$LAB/ws"
  tmux send-keys -t "lab:fm-$1" "CODEX_HOME='$LAB/codex' codex $2 --dangerously-bypass-approvals-and-sandbox 'first'" Enter
}
steer() {  # <id> <text>
  tmux send-keys -t "lab:fm-$1" -l "$2"
  sleep 0.5
  tmux send-keys -t "lab:fm-$1" Enter
}
await() {  # <id> <crew-state fragment> <what>
  local out='' i
  for i in $(seq 40); do
    out=$("$ROOT/bin/fm-crew-state.sh" "$1")
    case "$out" in *"$2"*) return 0 ;; esac
    sleep 0.25
  done
  tmux capture-pane -p -t "lab:fm-$1" | grep -v '^[[:space:]]*$' | tail -12 >&2
  die "$3: expected '$2', got '$out'"
}
verdict() (
  # shellcheck source=/dev/null
  . "$ROOT/bin/fm-backend.sh"
  fm_busy_classify_meta "$LAB/state/$1.meta" "$1" "$LAB/state"
)
rings() (
  # shellcheck source=/dev/null
  . "$ROOT/bin/fm-watch.sh" >/dev/null 2>&1
  secondmate_idle_ring_safe "lab:fm-$1"
)

exercise() {  # <id> <label>
  local id=$1 label=$2 out
  await "$id" 'harness busy (codex-rollout)' "$label: a working turn"
  ! rings "$id" || die "$label: the watcher would type into a working turn"
  printf 'go\n' > "$LAB/mode"
  await "$id" 'source: status-log · started' "$label: a completed turn"
  [ "$(verdict "$id")" = 'idle codex-rollout' ] || die "$label: a completed turn reads '$(verdict "$id")'"
  rings "$id" || die "$label: the watcher refuses to ring an idle agent"
  printf 'hold\n' > "$LAB/mode"
  steer "$id" second
  await "$id" 'harness busy (codex-rollout)' "$label: a second turn"
  "$ROOT/bin/fm-control.sh" "$id" interrupt >/dev/null || die "$label: interrupt failed"
  await "$id" 'source: status-log · started' "$label: an interrupted turn"
  printf 'error\n' > "$LAB/mode"
  steer "$id" third
  await "$id" 'last turn ended in an error (usage_limit_exceeded' "$label: a failed turn"
  printf 'hold\n' > "$LAB/mode"
  steer "$id" fourth
  await "$id" 'harness busy (codex-rollout)' "$label: a turn after the failure"
  out=$("$ROOT/bin/fm-control.sh" "$id" exit) || die "$label: exit during a working turn failed"
  assert_contains "$out" "stopped $id" "$label: exit must report the agent stopped"
  await "$id" 'agent exited, pane shell remains' "$label: an exited agent"
  LC_ALL=C grep -aE '"type":"(task_|turn_)(started|complete|aborted)"' "$(fm_busy_codex_rollout "$LAB/state" "$id")" \
    | tail -1 | grep -q '"turn_aborted"' || die "$label: exit left the working turn running"
  pass "$VERSION, $label: working, completed, interrupted, failed, and exited are told apart"
}

embedded=
codex --help 2>/dev/null | grep -q -- '--no-daemon' && embedded='--no-daemon'
launch t1 "$embedded"
exercise t1 'embedded'
printf 'hold\n' > "$LAB/mode"
sleep 1
launch t2 ''
exercise t2 'default launch in the same directory'
