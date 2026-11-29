#!/usr/bin/env bash
# Credential-free real-Pi regression for Firstmate's post-compaction context
# refresh. It drives the actual TUI against a local provider whose advertised
# and enforced context limits agree, and keeps every home, session, process,
# socket, and log inside one disposable lab.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v pi >/dev/null 2>&1 || {
  echo "skip: pi not found for real local-provider compaction regression"
  exit 0
}
command -v tmux >/dev/null 2>&1 || {
  echo "skip: tmux not found for real TUI compaction regression"
  exit 0
}
command -v python3 >/dev/null 2>&1 || {
  echo "skip: python3 not found for local compaction provider"
  exit 0
}

LAB=$(fm_test_tmproot fm-pi-compaction-context)
SOCKET="$LAB/tmux.sock"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
unset GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS
AGENT_DIR="$LAB/agent"
PORT_FILE="$LAB/provider.port"
REQUEST_LOG="$LAB/provider.requests.jsonl"
SERVER_PID=

cleanup() {
  tmux -f /dev/null -S "$SOCKET" kill-server >/dev/null 2>&1 || true
  if [ -n "$SERVER_PID" ]; then
    kill "$SERVER_PID" >/dev/null 2>&1 || true
    wait "$SERVER_PID" >/dev/null 2>&1 || true
  fi
  rm -rf "$LAB"
}
trap cleanup EXIT INT TERM

export FM_STATE_OVERRIDE="$LAB/simulated-live-state"
export FM_OPERATIONAL_INPUT_SCRIPT="$LAB/simulated-live-operational-input.sh"
mkdir -p "$FM_STATE_OVERRIDE"
LIVE_MARKER="$FM_STATE_OVERRIDE/.pi-turnend-extension-loaded"
printf '%s\n' 'simulated live marker' > "$LIVE_MARKER"
printf '%s\n' '#!/bin/sh' 'exit 99' > "$FM_OPERATIONAL_INPUT_SCRIPT"
chmod +x "$FM_OPERATIONAL_INPUT_SCRIPT"

cat > "$LAB/provider.py" <<'PY'
import json
import math
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

port_file, request_log = sys.argv[1:3]
context_tokens = 65536
lock = threading.Lock()


def message_text(message):
    content = message.get("content", "")
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "\n".join(
            part.get("text", "") for part in content
            if isinstance(part, dict) and part.get("type") == "text"
        )
    return ""


def is_summarization(messages, texts):
    # Pi wraps the conversation it summarizes in a <conversation> block, and Pi
    # 1.4.0 serializes a split turn's prefix under a "# Conversation" heading
    # instead; both run under the summarizer's own system prompt. Any one of
    # these independent signals marks a summary request, so a format change in
    # one cannot reclassify a summary as a model turn the refresh caused.
    roles = [message.get("role") for message in messages]
    system = "\n".join(text for role, text in zip(roles, texts) if role in ("system", "developer"))
    users = [text for role, text in zip(roles, texts) if role == "user"]
    return (
        any("<conversation>" in text for text in users)
        or any(text.startswith("# Conversation\n") for text in users)
        or "summarization assistant" in system
    )


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, _format, *_args):
        return

    def do_POST(self):
        length = int(self.headers.get("content-length", "0"))
        body = self.rfile.read(length)
        payload = json.loads(body)
        messages = payload.get("messages", [])
        texts = [message_text(message) for message in messages]
        joined = "\n".join(texts)
        envelope = "\u2063FIRSTMATE_OP: v1 session-start: "
        refreshes = [text[len(envelope):] for text in texts if text.startswith(envelope)]
        bounded_fixture = (
            "Fleet lock ownership verified for this session.\n\n"
            "CURRENT AGENTS.md - INSTRUCTION REFRESH\n"
            "Apply it as the current Firstmate instruction contract.\n\n"
            "AGENTS_MARKER=current\n\nFIRSTMATE_LARGE_DIGEST_PREFIX\n"
            + "D" * 50000 + "\nFIRSTMATE_LARGE_DIGEST_SUFFIX\n"
        )
        tools = payload.get("tools", [])
        serialized = json.dumps([messages, tools], ensure_ascii=False, separators=(",", ":"))
        chars = len(serialized)
        utf8_bytes = len(serialized.encode("utf-8"))
        byte_model = payload.get("model") == "diag-byte-model"
        compact = is_summarization(messages, texts)
        def raw_context_bytes(value):
            if isinstance(value, dict):
                return sum(len(key.encode("utf-8")) + raw_context_bytes(item) for key, item in value.items())
            if isinstance(value, list):
                return sum(map(raw_context_bytes, value))
            if value is None:
                return 0
            return len(str(value).encode("utf-8"))

        context_bytes = raw_context_bytes(messages) + raw_context_bytes(tools)
        hard_units = context_bytes if byte_model else math.ceil(chars / 4)
        requested_output = max(payload.get(field, 0) or 0 for field in
                               ("max_tokens", "max_completion_tokens", "max_output_tokens"))
        over = hard_units + requested_output > context_tokens
        record = {
            "path": self.path,
            "chars": chars,
            "utf8_bytes": utf8_bytes,
            "byte_model": byte_model,
            "compact": compact,
            "over": over,
            "requested_output": requested_output,
            "auto": "AUTO_TRIGGER" in joined,
            "overflow_turns": sum(text.startswith("OVERFLOW_RETRY ") for text in texts),
            "manual_next": "MANUAL_NEXT" in joined,
            "bounded_next": "BOUNDED_NEXT" in joined,
            "current_instructions": "AGENTS_MARKER=current" in joined,
            "refresh_count": len(refreshes),
            "expanded_tool": any(tool.get("function", {}).get("description") == "T" * 12000 for tool in tools),
            "chained_context": any(text == "C" * 6000 for text in texts),
            "forced_prompt": any(
                message["role"] in ("system", "developer") and text == "F" * 16000
                for message, text in zip(messages, texts)
            ),
            "complete_bounded_refresh": bounded_fixture in refreshes,
            "truncated_refresh": "PI POST-COMPACTION REFRESH TRUNCATED FOR CONTEXT SAFETY" in joined,
        }
        with lock:
            with open(request_log, "a", encoding="utf-8") as stream:
                stream.write(json.dumps(record, separators=(",", ":")) + "\n")
        if over:
            error = json.dumps({
                "error": {
                    "message": (
                        "This model's maximum context length is 65536 tokens. "
                        f"However, your messages resulted in approximately {hard_units} tokens."
                    ),
                    "type": "invalid_request_error",
                    "param": "messages",
                    "code": "context_length_exceeded",
                }
            }).encode()
            self.send_response(400)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(error)))
            self.send_header("connection", "close")
            self.end_headers()
            self.wfile.write(error)
            return

        if compact:
            text = "## Goal\nKeep the isolated compaction test running.\n\n## Progress\nCompaction summary complete."
        elif any(text.startswith("OVERFLOW_RETRY ") for text in texts):
            text = "OVERFLOW_RETRY_OK"
        elif "OVERFLOW_SEED" in joined:
            text = "R" * 5000 + "\nOVERFLOW_SEED_OK"
        elif "AUTO_NEXT" in joined:
            text = "AUTO_NEXT_OK"
        elif "AUTO_TRIGGER" in joined:
            text = "A" * 3000 + "\nAUTO_DONE"
        elif "MANUAL_NEXT" in joined:
            text = "MANUAL_NEXT_OK"
        elif "MANUAL_SEED" in joined:
            text = "M" * 3000 + "\nMANUAL_SEED_OK"
        elif "BOUNDED_NEXT2" in joined:
            text = "BOUNDED_NEXT2_OK"
        elif "BOUNDED_NEXT" in joined:
            text = "BOUNDED_NEXT_OK"
        elif "BOUNDED_SEED" in joined:
            text = "B" * 3000 + "\nBOUNDED_SEED_OK"
        else:
            text = "OK"

        prompt_tokens = hard_units
        if "AUTO_TRIGGER" in joined and not compact:
            prompt_tokens = 65500
        completion_tokens = max(1, math.ceil(len(text) / 4))
        created = int(time.time())
        chunks = [
            {
                "id": "fm-local",
                "object": "chat.completion.chunk",
                "created": created,
                "model": "diag-model",
                "choices": [{"index": 0, "delta": {"role": "assistant", "content": text}, "finish_reason": None}],
            },
            {
                "id": "fm-local",
                "object": "chat.completion.chunk",
                "created": created,
                "model": "diag-model",
                "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}],
                "usage": {
                    "prompt_tokens": prompt_tokens,
                    "completion_tokens": completion_tokens,
                    "total_tokens": prompt_tokens + completion_tokens,
                },
            },
        ]
        wire = "".join(f"data: {json.dumps(chunk, separators=(',', ':'))}\n\n" for chunk in chunks)
        wire += "data: [DONE]\n\n"
        encoded = wire.encode()
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.send_header("cache-control", "no-cache")
        self.send_header("content-length", str(len(encoded)))
        self.send_header("connection", "close")
        self.end_headers()
        self.wfile.write(encoded)


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(port_file, "w", encoding="utf-8") as stream:
    stream.write(str(server.server_port))
server.serve_forever()
PY

python3 "$LAB/provider.py" "$PORT_FILE" "$REQUEST_LOG" &
SERVER_PID=$!
i=0
while [ ! -s "$PORT_FILE" ] && [ "$i" -lt 100 ]; do
  kill -0 "$SERVER_PID" 2>/dev/null || fail "local compaction provider exited before publishing its port"
  sleep 0.05
  i=$((i + 1))
done
[ -s "$PORT_FILE" ] || fail "local compaction provider did not publish its port"
PORT=$(cat "$PORT_FILE")

mkdir -p "$AGENT_DIR"
cat > "$AGENT_DIR/models.json" <<EOF
{
  "providers": {
    "diag-mock": {
      "baseUrl": "http://127.0.0.1:$PORT/v1",
      "apiKey": "isolated-test-key",
      "api": "openai-completions",
      "models": [
        {
          "id": "diag-model",
          "name": "Isolated compaction model",
          "reasoning": false,
          "input": ["text"],
          "cost": {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0},
          "contextWindow": 65536,
          "maxTokens": 2048
        },
        {
          "id": "diag-byte-model",
          "name": "Adversarial UTF-8 byte compaction model",
          "reasoning": false,
          "input": ["text"],
          "cost": {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0},
          "contextWindow": 65536,
          "maxTokens": 8192
        }
      ]
    }
  }
}
EOF
cat > "$AGENT_DIR/settings.json" <<'EOF'
{
  "defaultProvider": "diag-mock",
  "defaultModel": "diag-model",
  "defaultProjectTrust": "always"
}
EOF

make_project() {  # <name> <digest-bytes> <auto:on|off>
  local name=$1 digest_bytes=$2 auto=$3 project home
  project="$LAB/$name/project"
  home="$LAB/$name/home"
  mkdir -p "$project/.pi/extensions/lib" "$project/bin" "$home/state" "$home/data" "$home/config"
  git init -q -b main "$project"
  git -C "$project" config user.email fmtest@example.invalid
  git -C "$project" config user.name fmtest
  printf '%s\n' 'AGENTS_MARKER=initial' > "$project/AGENTS.md"
  printf '%s\n' "$digest_bytes" > "$home/state/.test-digest-bytes"
  cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$project/.pi/extensions/"
  cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" \
    "$ROOT/.pi/extensions/lib/fm-sessionstart-supervisor.mjs" "$project/.pi/extensions/lib/"
  cp "$ROOT/bin/fm-operational-input.sh" "$ROOT"/bin/{fm-session-lock,fm-cursor,fm-omp-process}-lib.sh "$project/bin/"
  cat > "$project/bin/fm-sessionstart-run.sh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "\${FM_HOME:?}/state/.test-sessionstart-sources"
printf 'CURRENT AGENTS.md - INSTRUCTION REFRESH\nApply it as the current Firstmate instruction contract.\n\n'
node -e '
  const fs = require("node:fs");
  const bytes = fs.readFileSync(process.argv[1]);
  process.stdout.write(bytes);
  if (process.argv[2] === "compact") {
    fs.writeSync(4, "unavailable\\nagents sha256:" + require("node:crypto").createHash("sha256").update(bytes).digest("hex") + " block\\n");
  }
' '$project/AGENTS.md' "\${2:-}"
printf '\nFIRSTMATE_LARGE_DIGEST_PREFIX\n'
head -c "\$(cat "\${FM_HOME:?}/state/.test-digest-bytes")" /dev/zero | tr '\\0' D
printf '\nFIRSTMATE_LARGE_DIGEST_SUFFIX\n'
: > "\${FM_HOME:?}/state/.test-sessionstart-complete"
SH
  for script in fm-turnend-guard.sh fm-arm-pretool-check.sh fm-cd-pretool-check.sh; do
    cat > "$project/bin/$script" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  done
  chmod +x "$project/bin/"*.sh
  if [ "$auto" = on ]; then
    printf '%s\n' '{"compaction":{"enabled":true,"reserveTokens":1024,"keepRecentTokens":512}}' > "$project/.pi/settings.json"
  else
    printf '%s\n' '{"compaction":{"enabled":false,"reserveTokens":1024,"keepRecentTokens":512}}' > "$project/.pi/settings.json"
  fi
  git -C "$project" add -A
  git -C "$project" commit -q -m init
  printf '%s\n%s\n' "$project" "$home"
}

capture() { tmux -f /dev/null -S "$SOCKET" capture-pane -p -t "$1" -S -500 2>/dev/null || true; }

wait_for_text() {  # <session> <text> [attempts]
  local session=$1 expected=$2 attempts=${3:-240} i=0
  while [ "$i" -lt "$attempts" ]; do
    capture "$session" | grep -Fq "$expected" && return 0
    sleep 0.25
    i=$((i + 1))
  done
  capture "$session" >&2
  return 1
}

send_line() {  # <session> <text>
  tmux -f /dev/null -S "$SOCKET" send-keys -t "$1" -l "$2"
  tmux -f /dev/null -S "$SOCKET" send-keys -t "$1" Enter
}

start_pi() {  # <session> <project> <home> [model]
  local session=$1 project=$2 home=$3 model=${4:-diag-model} tools_flag=--no-tools
  if [ "$session" = byte ] || [ "$session" = overflow ]; then tools_flag=--no-builtin-tools; fi
  tmux -f /dev/null -S "$SOCKET" new-session -d -s "$session" -c "$project" -x 220 -y 55 \
    "printf '%s\\n' \"\$\$\" > '$home/state/.lock'; exec env PI_CODING_AGENT_DIR='$AGENT_DIR' PI_OFFLINE=1 FM_HOME='$home' FM_STATE_OVERRIDE='$home/state' FM_OPERATIONAL_INPUT_SCRIPT='$project/bin/fm-operational-input.sh' FM_ROOT_OVERRIDE='$project' FM_GATE_REFUSE_BYPASS=1 pi --approve --no-context-files $tools_flag -e '$project/.pi/extensions/fm-primary-turnend-guard.ts' --model diag-mock/$model" \
    || fail "$session: could not start isolated Pi TUI"
  i=0
  while { [ ! -s "$home/state/.pi-turnend-extension-loaded" ] || [ ! -e "$home/state/.test-sessionstart-complete" ]; } && [ "$i" -lt 240 ]; do
    sleep 0.25
    i=$((i + 1))
  done
  [ -s "$home/state/.pi-turnend-extension-loaded" ] || {
    capture "$session" >&2
    fail "$session: Firstmate extension did not load"
  }
  [ -e "$home/state/.test-sessionstart-complete" ] || {
    capture "$session" >&2
    fail "$session: Firstmate session-start digest did not finish"
  }
  [ "$(cat "$LIVE_MARKER")" = 'simulated live marker' ] || fail "$session: simulated live extension marker changed"
  sleep 0.5
}

normal_count() {
  python3 - "$REQUEST_LOG" <<'PY'
import json, sys
print(sum(1 for line in open(sys.argv[1], encoding="utf-8") if not json.loads(line)["compact"]))
PY
}

last_normal_field() {  # <field>
  python3 - "$REQUEST_LOG" "$1" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8")]
rows = [row for row in rows if not row["compact"]]
print(json.dumps(rows[-1][sys.argv[2]]) if rows else "null")
PY
}

# Automatic threshold compaction: the refresh may rebuild local state, but it
# must not become a queued model request. The next real prompt gets the current,
# model-budgeted refresh and succeeds below the provider's hard limit.
mapfile -t auto_paths < <(make_project auto 250000 on)
auto_project=${auto_paths[0]}
auto_home=${auto_paths[1]}
start_pi auto "$auto_project" "$auto_home"
printf '%s\n' 'AGENTS_MARKER=current' > "$auto_project/AGENTS.md"
send_line auto AUTO_TRIGGER
wait_for_text auto AUTO_DONE || fail "auto: initial provider turn did not finish"
wait_for_text auto 'Compacted from' || fail "auto: Pi did not complete threshold compaction"
sleep 1
[ "$(normal_count)" -eq 1 ] || fail "auto: post-compaction refresh caused a model request without a new prompt"
send_line auto AUTO_NEXT
wait_for_text auto AUTO_NEXT_OK || fail "auto: next normal prompt did not succeed"
[ "$(normal_count)" -eq 2 ] || fail "auto: unexpected number of normal provider requests after the next prompt"
auto_compactions=$(grep -Fc -- '--source compact --pi-prerequisite' "$auto_home/state/.test-sessionstart-sources" || true)
[ "$auto_compactions" -eq 1 ] || fail "auto: expected one compact event, observed $auto_compactions"
[ "$(last_normal_field current_instructions)" = true ] || fail "auto: next prompt did not receive current AGENTS.md instructions"
[ "$(last_normal_field truncated_refresh)" = true ] || fail "auto: large digest was not bounded with model-readable omission accounting"
[ "$(last_normal_field over)" = false ] || fail "auto: bounded refresh still exceeded the provider limit"
pass "real Pi automatic compaction settles once without a refresh-only request and the next prompt succeeds"
tmux -f /dev/null -S "$SOCKET" kill-session -t auto >/dev/null 2>&1 || true

: > "$REQUEST_LOG"
mapfile -t overflow_paths < <(make_project overflow 1000 on)
overflow_project=${overflow_paths[0]}
overflow_home=${overflow_paths[1]}
printf '%s\n' '{"compaction":{"enabled":true,"reserveTokens":1024,"keepRecentTokens":3000}}' > "$overflow_project/.pi/settings.json"
cat > "$overflow_project/.pi/extensions/report-settled.ts" <<'TS'
import { writeFileSync } from "node:fs";
export default function (pi) {
  pi.on("agent_settled", ({ aborted }, ctx) => {
    if (!aborted && ctx.isIdle() && ctx.sessionManager.getBranch().some(({ type, message }) => type === "message" &&
      message.role === "assistant" && message.content.some((block) =>
        block.type === "text" && block.text === "OVERFLOW_RETRY_OK"))) {
      writeFileSync(`${process.env.FM_HOME}/state/.test-overflow-settled`, "");
    }
  });
}
TS
start_pi overflow "$overflow_project" "$overflow_home" diag-byte-model
overflow_history=$(printf '%45000s' '' | tr ' ' X)
printf 'OVERFLOW_SEED %s' "$overflow_history" | tmux -f /dev/null -S "$SOCKET" load-buffer -b overflow-history - \
  || fail "overflow: could not load the history prompt"
tmux -f /dev/null -S "$SOCKET" paste-buffer -d -p -b overflow-history -t overflow \
  || fail "overflow: could not paste the history prompt"
tmux -f /dev/null -S "$SOCKET" send-keys -t overflow Enter
wait_for_text overflow OVERFLOW_SEED_OK || fail "overflow: seed turn did not finish"
printf '%s\n' 'AGENTS_MARKER=current' > "$overflow_project/AGENTS.md"
printf '%s\n' 250000 > "$overflow_home/state/.test-digest-bytes"
overflow_padding=$(printf '%9000s' '' | tr ' ' X)
send_line overflow "OVERFLOW_RETRY $overflow_padding"
wait_for_text overflow OVERFLOW_RETRY_OK || fail "overflow: Pi did not retry the rejected request"
for ((attempt = 0; attempt < 240; attempt++)); do
  [ ! -e "$overflow_home/state/.test-overflow-settled" ] || break
  sleep 0.25
done
[ -e "$overflow_home/state/.test-overflow-settled" ] || fail "overflow: retry did not settle"
send_line overflow /quit
for ((attempt = 0; attempt < 240; attempt++)); do
  tmux -f /dev/null -S "$SOCKET" has-session -t overflow 2>/dev/null || break
  sleep 0.25
done
if tmux -f /dev/null -S "$SOCKET" has-session -t overflow 2>/dev/null; then
  fail "overflow: settled session did not exit"
fi
python3 - "$REQUEST_LOG" "$AGENT_DIR/sessions" <<'PY' || fail "overflow: unexpected provider requests or persisted turns"
import json, sys
with open(sys.argv[1], encoding="utf-8") as log:
    rows = [json.loads(line) for line in log]
normal = [row for row in rows if not row["compact"]]
assert [row["over"] for row in normal] == [False, True, False], rows
assert rows[:2] == normal[:2] and rows[-1] == normal[-1], rows
assert len(rows) > 3 and all(row["compact"] and not row["over"] for row in rows[2:-1]), rows
assert normal[1]["overflow_turns"] == normal[-1]["overflow_turns"] == 1, rows
assert not rows[1]["current_instructions"] and not rows[1]["truncated_refresh"], rows
assert rows[-1]["refresh_count"] == 1 and rows[-1]["truncated_refresh"], rows
assert rows[-1]["current_instructions"], rows
from pathlib import Path

def text(message):
    content = message["content"]
    if isinstance(content, str):
        return content
    return "".join(part["text"] for part in content if part["type"] == "text")

sessions = []
for path in Path(sys.argv[2]).rglob("*.jsonl"):
    with path.open(encoding="utf-8") as stream:
        entries = [json.loads(line) for line in stream]
    if any(entry["type"] == "message" and entry["message"]["role"] == "user"
           and text(entry["message"]).startswith("OVERFLOW_SEED ") for entry in entries):
        sessions.append(entries)
assert len(sessions) == 1, len(sessions)
entries = sessions[0]
turns = [entry["message"] for entry in entries if entry["type"] == "message"
         and entry["message"]["role"] in ("user", "custom")]
assert [text(turn) for turn in turns if turn["role"] == "user"] == [
    "OVERFLOW_SEED " + "X" * 45000, "OVERFLOW_RETRY " + "X" * 9000
], [(turn["role"], text(turn)[:80]) for turn in turns]
custom_turns = [entry for entry in entries if entry["type"] == "custom_message" or
                (entry["type"] == "message" and entry["message"]["role"] == "custom")]
assert len(custom_turns) == 1, [entry["type"] for entry in custom_turns]
startup = custom_turns[0].get("message", custom_turns[0])
assert startup["customType"] == "firstmate-sessionstart-nudge", startup["customType"]
assert "AGENTS_MARKER=initial" in text(startup) and "AGENTS_MARKER=current" not in text(startup)
assert sum(entry["type"] == "custom" and entry.get("customType") == "firstmate-post-compact-refresh"
           for entry in entries) == 1

PY
[ "$(grep -Fc -- '--source compact --pi-prerequisite' "$overflow_home/state/.test-sessionstart-sources")" -eq 1 ] \
  || fail "overflow: expected one compact event"
pass "real Pi automatically retries an enforced overflow with one bounded refresh"
tmux -f /dev/null -S "$SOCKET" kill-session -t overflow >/dev/null 2>&1 || true

# Manual /compact is submitted once. Success must not hide a persistent refill:
# no provider request occurs until MANUAL_NEXT, which then succeeds with current
# instructions and the same bounded large-digest marker.
: > "$REQUEST_LOG"
mapfile -t manual_paths < <(make_project manual 250000 off)
manual_project=${manual_paths[0]}
manual_home=${manual_paths[1]}
start_pi manual "$manual_project" "$manual_home"
send_line manual MANUAL_SEED
wait_for_text manual MANUAL_SEED_OK || fail "manual: seed turn did not finish"
printf '%s\n' 'AGENTS_MARKER=current' > "$manual_project/AGENTS.md"
send_line manual /compact
wait_for_text manual 'Compacted from' || fail "manual: one /compact submission did not complete"
sleep 1
[ "$(normal_count)" -eq 1 ] || fail "manual: compact refresh triggered an unexpected model request"
send_line manual MANUAL_NEXT
wait_for_text manual MANUAL_NEXT_OK || fail "manual: next prompt failed after a reported successful compaction"
[ "$(normal_count)" -eq 2 ] || fail "manual: unexpected number of normal provider requests"
[ "$(last_normal_field current_instructions)" = true ] || fail "manual: next prompt retained stale instructions"
[ "$(last_normal_field truncated_refresh)" = true ] || fail "manual: oversized refresh lacked omission accounting"
[ "$(last_normal_field over)" = false ] || fail "manual: next prompt exceeded the hard provider limit"
pass "real Pi manual /compact submits once, leaves headroom, refreshes instructions, and permits the next prompt"
tmux -f /dev/null -S "$SOCKET" kill-session -t manual >/dev/null 2>&1 || true

# Bounded control: a small digest remains complete rather than taking the
# truncation path, and still survives a real manual compaction.
: > "$REQUEST_LOG"
mapfile -t bounded_paths < <(make_project bounded 50000 off)
bounded_project=${bounded_paths[0]}
bounded_home=${bounded_paths[1]}
start_pi bounded "$bounded_project" "$bounded_home"
send_line bounded BOUNDED_SEED
wait_for_text bounded BOUNDED_SEED_OK || fail "bounded: seed turn did not finish"
printf '%s\n' 'AGENTS_MARKER=current' > "$bounded_project/AGENTS.md"
send_line bounded /compact
wait_for_text bounded 'Compacted from' || fail "bounded: manual compaction did not complete"
send_line bounded BOUNDED_NEXT
wait_for_text bounded BOUNDED_NEXT_OK || fail "bounded: next prompt did not succeed"
[ "$(last_normal_field current_instructions)" = true ] || fail "bounded: current instruction refresh was absent"
[ "$(last_normal_field complete_bounded_refresh)" = true ] || fail "bounded: provider did not receive the complete current digest"
[ "$(last_normal_field truncated_refresh)" = false ] || fail "bounded: small digest was truncated unnecessarily"
[ "$(last_normal_field over)" = false ] || fail "bounded: provider rejected a small refresh"
pass "real Pi bounded refresh control remains complete and below the provider limit"
tmux -f /dev/null -S "$SOCKET" kill-session -t bounded >/dev/null 2>&1 || true

# Adversarial control: the existing model keeps the representative chars/4
# path, while this selected model reports and enforces one token per UTF-8 byte.
# Its initially bounded digest grows before compaction, so the next real prompt
# fits only when the compact refresh itself is byte-bounded.
: > "$REQUEST_LOG"
mapfile -t byte_paths < <(make_project byte 50000 off)
byte_project=${byte_paths[0]}
byte_home=${byte_paths[1]}
cat > "$byte_project/.pi/extensions/zz-force-prompt.ts" <<'TS'
export default function (pi) {
  let expand = false;
  pi.registerTool({
    name: "expanded_fixture", label: "Fixture", description: "small",
    parameters: { type: "object", properties: {} },
    prepareLoadout() { return expand ? { descriptions: { expanded_fixture: "T".repeat(12000) } } : undefined; },
    async execute() { return { content: [], details: {} }; },
  });
  pi.on("before_agent_start", (event) => {
    if (event.prompt !== "BOUNDED_NEXT2") return;
    expand = true;
    pi.setActiveTools(["expanded_fixture"]);
    return { systemPrompt: "F".repeat(16000) };
  });
  pi.on("context_with_system", (event) => {
    if (!event.messages.some((message) => message.role === "user" &&
      Array.isArray(message.content) && message.content.some((block) => block.text === "BOUNDED_NEXT2"))) return;
    return { messages: [...event.messages, { role: "user", content: [{ type: "text", text: "C".repeat(6000) }], timestamp: Date.now() }] };
  });
}
TS
start_pi byte "$byte_project" "$byte_home" diag-byte-model
send_line byte BOUNDED_SEED
wait_for_text byte BOUNDED_SEED_OK || fail "byte: seed turn did not finish"
printf '%s\n' 'AGENTS_MARKER=current' > "$byte_project/AGENTS.md"
printf '%s\n' 250000 > "$byte_home/state/.test-digest-bytes"
send_line byte /compact
wait_for_text byte 'Compacted from' || fail "byte: manual compaction did not complete"
send_line byte BOUNDED_NEXT
wait_for_text byte BOUNDED_NEXT_OK || fail "byte: next prompt failed against UTF-8 byte hard limit"
[ "$(last_normal_field requested_output)" = 8192 ] || fail "byte: expected an 8192-token output allowance"
[ "$(last_normal_field byte_model)" = true ] || fail "byte: adversarial model was not selected"
[ "$(last_normal_field current_instructions)" = true ] || fail "byte: current instruction refresh was absent"
[ "$(last_normal_field truncated_refresh)" = true ] || fail "byte: large refresh was not bounded"
[ "$(last_normal_field over)" = false ] || fail "byte: refresh exceeded the UTF-8 byte hard limit"
pass "real Pi next prompt survives a selected model enforcing one token per UTF-8 byte"

# A second post-compaction request is where accumulation would show. The base
# context estimate is the byte sum of the rebuilt event.messages, and the
# refresh is injected ephemerally and never persisted, so the first request's
# refresh must not reappear in the second request's base context. If it ever
# did, headroom would shrink turn over turn and the refresh would silently
# degrade - first losing its retained prefix, then being suppressed entirely.
# Asserting the refresh is STILL delivered and still bounded here is what
# guards that accumulation, now that no subtraction step exists to test.
send_line byte BOUNDED_NEXT2
wait_for_text byte BOUNDED_NEXT2_OK || fail "byte: second prompt failed against UTF-8 byte hard limit"
[ "$(last_normal_field expanded_tool)" = true ] || fail "byte: provider missed the effective expanded tool"
[ "$(last_normal_field chained_context)" = true ] || fail "byte: provider missed the chained context addition"
[ "$(last_normal_field forced_prompt)" = true ] || fail "byte: second prompt did not receive the forced system prompt"
[ "$(last_normal_field byte_model)" = true ] || fail "byte: second prompt lost the adversarial model selection"
[ "$(last_normal_field current_instructions)" = true ] || fail "byte: second prompt did not receive current instructions"
[ "$(last_normal_field refresh_count)" = 1 ] || fail "byte: second prompt did not receive exactly one refresh envelope"
[ "$(last_normal_field truncated_refresh)" = true ] || fail "byte: second prompt did not still deliver a bounded refresh"
[ "$(last_normal_field over)" = false ] || fail "byte: second prompt exceeded the UTF-8 byte hard limit"
pass "real Pi second post-compaction prompt keeps a bounded refresh without accumulating the prior one"
tmux -f /dev/null -S "$SOCKET" kill-session -t byte >/dev/null 2>&1 || true

# Over-hard-limit control: the same provider rejects an actually oversized
# startup request, proving the successful cases are not using a permissive mock.
: > "$REQUEST_LOG"
mapfile -t over_paths < <(make_project over 300000 off)
over_project=${over_paths[0]}
over_home=${over_paths[1]}
start_pi over "$over_project" "$over_home"
send_line over OVER_HARD_LIMIT
wait_for_text over "maximum context length is 65536 tokens" || fail "over-limit: provider did not surface its enforced context rejection"
[ "$(last_normal_field over)" = true ] || fail "over-limit: request log did not record hard-limit enforcement"
pass "local provider hard-limit control rejects an oversized real Pi request"

python3 - "$PORT" <<'PY' || fail "byte-limit provider did not charge the inline message schema"
import json
import sys
from urllib.error import HTTPError
from urllib.request import ProxyHandler, Request, build_opener

opener = build_opener(ProxyHandler({}))
url = f"http://127.0.0.1:{sys.argv[1]}/v1/chat/completions"
payload = {"model": "diag-byte-model", "messages": [{"role": "system", "content": "fixture"}]}

def send():
    request = Request(url, data=json.dumps(payload).encode(), headers={"Content-Type": "application/json"})
    return opener.open(request, timeout=5)

with send() as response:
    assert response.status == 200
payload["messages"][0]["tools"] = [{
    "type": "function",
    "function": {"name": "fixture", "parameters": {"properties": {"K" * 65536: {}}}},
}]
try:
    with send():
        raise AssertionError("inline schema exceeding the context limit was accepted")
except HTTPError as error:
    assert error.code == 400
    assert "maximum context length is 65536 tokens" in error.read().decode()
PY
pass "byte-limit provider rejects growth in an inline message schema"

echo "# fm-pi-compaction-context.test.sh: all assertions passed"
