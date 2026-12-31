#!/usr/bin/env bash
# Token-free installed Claude Code guard for the `phase` control verb's model switch.
#
# The hermetic suite (tests/fm-control-relaunch.test.sh) pins the transaction against a
# fake session file; only the real binary can prove the two vendor surfaces the switch
# stands on:
#   1. A running interactive claude writes <config>/sessions/<pid>.json naming its cwd and
#      session id, so bin/fm-control-lib.sh's fm_control_claude_live_session can identify
#      the conversation without reading the pane.
#   2. `claude --resume <id> --model <m> --effort <e>` keeps that session id, sends the
#      earlier conversation to the new model, and saves no model setting, unlike an
#      in-session `/model`.
#
# Both launches run in a private tmux server against a capture-only local server
# (tests/fixtures/fm-claude-request-capture.py) that records each request and answers
# 529, with a private config directory and a synthetic API key, so no model is called
# and no tokens are spent. Enabled by default wherever claude, tmux, jq, and python3 are
# installed; FM_CLAUDE_PHASE_RESUME_LIVE=1 makes an absent tool or an unusable claude a
# failure, and =0 skips.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate default-on FM_CLAUDE_PHASE_RESUME_LIVE claude tmux jq python3

# shellcheck source=bin/fm-control-lib.sh
. "$ROOT/bin/fm-control-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-claude-phase-resume)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)
CLAUDE_VERSION=$(claude --version 2>/dev/null | head -n 1)
SOCKET="fm-phase-live-$$"
SESSION=5a6b7c8d-1111-4222-8333-944455556666
KEY=sk-ant-synthetic-capture-only
CAPTURE_PID=''
cleanup() {
  tmux -L "$SOCKET" kill-server 2>/dev/null || true
  [ -z "$CAPTURE_PID" ] || kill "$CAPTURE_PID" 2>/dev/null || true
  fm_test_cleanup
}
# lib.sh's own EXIT trap is fm_test_cleanup; this one replaces it, so it must run it too.
trap cleanup EXIT

unusable() {
  if [ "${FM_CLAUDE_PHASE_RESUME_LIVE:-}" = 1 ] || [ "${FM_LIVE:-}" = 1 ]; then
    fail "claude $CLAUDE_VERSION: $1"
  fi
  printf 'skip: live: claude %s: %s\n' "$CLAUDE_VERSION" "$1"
  exit 0
}

# wait_for <seconds> <command...>: poll until the command succeeds.
wait_for() {
  local deadline=$((SECONDS + $1))
  shift
  until "$@"; do
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 0.25
  done
}

CFG="$TMP_ROOT/claude-config"
WT="$TMP_ROOT/worktree"
mkdir -p "$CFG" "$WT" "$TMP_ROOT/home"
# Onboarding done, the synthetic key approved, and the worktree trusted, so the
# interactive launch reaches its composer with no dialog to answer.
jq -n --arg key "${KEY: -20}" --arg wt "$WT" \
  '{hasCompletedOnboarding: true, customApiKeyResponses: {approved: [$key], rejected: []}, projects: {($wt): {hasTrustDialogAccepted: true}}}' \
  > "$CFG/.claude.json"

python3 "$ROOT/tests/fixtures/fm-claude-request-capture.py" "$TMP_ROOT/port" "$TMP_ROOT/capture.jsonl" &
CAPTURE_PID=$!
wait_for 10 test -s "$TMP_ROOT/port" || fail "the capture server did not start"
PORT=$(cat "$TMP_ROOT/port")

launch() {  # <tmux-session> <claude args...>
  local name=$1 cmd
  shift
  printf -v cmd '%q ' env -i PATH="$PATH" HOME="$TMP_ROOT/home" TERM=xterm-256color \
    CLAUDE_CONFIG_DIR="$CFG" ANTHROPIC_API_KEY="$KEY" ANTHROPIC_BASE_URL="http://127.0.0.1:$PORT" \
    DISABLE_AUTOUPDATER=1 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 claude "$@"
  tmux -L "$SOCKET" new-session -d -s "$name" -x 200 -y 50 -c "$WT" "$cmd"
}

live_session_is() {  # <session-id>
  [ "$(fm_control_claude_live_session "$CFG" "$WT" 2>/dev/null)" = "$1" ]
}

submit() {  # <tmux-session> <text>
  tmux -L "$SOCKET" send-keys -t "$1" -l "$2"
  sleep 0.5
  tmux -L "$SOCKET" send-keys -t "$1" Enter
}

transcript_has() {  # <marker>
  grep -qs "$1" "$CFG"/projects/*/"$SESSION.jsonl"
}

captured_request() {  # <marker> -> the model of the last captured request carrying <marker>
  python3 -I - "$TMP_ROOT/capture.jsonl" "$1" <<'PY'
import json, sys
model = ""
for line in open(sys.argv[1]):
    try:
        body = json.loads(line)
    except ValueError:
        continue
    if sys.argv[2] in json.dumps(body.get("messages", [])):
        model = body.get("model", "")
print(model)
PY
}

captured_model_is() {  # <marker> <model-substring>
  case "$(captured_request "$1")" in
    *"$2"*) return 0 ;;
  esac
  return 1
}

captured_model_present() {  # <marker>
  [ -n "$(captured_request "$1")" ]
}

# 1. The launch profile: a session file names the worktree and the session.
launch launch --model sonnet --effort high --session-id "$SESSION"
wait_for 30 live_session_is "$SESSION" \
  || unusable "no live session file under $CFG/sessions named $WT and $SESSION: $(cat "$CFG"/sessions/*.json 2>/dev/null)"
submit launch 'phase marker alpha'
wait_for 30 transcript_has 'phase marker alpha' || unusable "the first prompt never reached the session transcript"
wait_for 30 captured_model_is 'phase marker alpha' sonnet \
  || unusable "the launch request did not reach the capture server on sonnet: '$(captured_request 'phase marker alpha')'"

# Stop it the way a crash would, so its session file may be left behind.
LAUNCH_PID=$(jq -r --arg s "$SESSION" 'select(.sessionId == $s) | input_filename' "$CFG"/sessions/*.json 2>/dev/null \
  | head -n 1 | sed 's#.*/##; s#\.json$##')
case "$LAUNCH_PID" in
  '' | *[!0-9]*) fail "claude $CLAUDE_VERSION: no session file under $CFG/sessions names its pid for $SESSION" ;;
esac
tmux -L "$SOCKET" kill-session -t launch
wait_for 15 sh -c "! kill -0 $LAUNCH_PID 2>/dev/null" \
  || fail "the launch-profile claude (pid $LAUNCH_PID) did not stop with its tmux session"

# 2. The landing profile: the same conversation reopened on another model.
launch landing --resume "$SESSION" --model haiku --effort low
wait_for 30 live_session_is "$SESSION" \
  || fail "claude $CLAUDE_VERSION: the resumed launch's session file does not name $SESSION in $WT, so a phase switch could not prove it kept the conversation"
submit landing 'phase marker beta'
wait_for 30 captured_model_present 'phase marker beta' \
  || fail "claude $CLAUDE_VERSION: the resumed session sent no request for its new prompt"
captured_model_is 'phase marker beta' haiku \
  || fail "claude $CLAUDE_VERSION: the resumed session asked model '$(captured_request 'phase marker beta')', not the --model it was relaunched with"
python3 -I - "$TMP_ROOT/capture.jsonl" <<'PY' || fail "claude $CLAUDE_VERSION: the resumed request did not carry the earlier conversation"
import json, sys
for line in open(sys.argv[1]):
    try:
        text = json.dumps(json.loads(line).get("messages", []))
    except ValueError:
        continue
    if "phase marker beta" in text and "phase marker alpha" in text:
        sys.exit(0)
sys.exit(1)
PY
if [ -f "$CFG/settings.json" ] && jq -e 'has("model")' "$CFG/settings.json" >/dev/null 2>&1; then
  fail "claude $CLAUDE_VERSION: relaunching with --model saved a model setting: $(cat "$CFG/settings.json")"
fi
pass "Claude Code $CLAUDE_VERSION: the session file names the live conversation, and --resume with --model keeps it on the new model without saving a setting"
