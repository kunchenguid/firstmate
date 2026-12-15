#!/usr/bin/env bash
# Opt-in credentialed Claude live regression for the Stop-owned auto-arm across
# an in-place `/restart` (bin/fm-claude-stop-autoarm.sh, docs/turnend-guard.md
# "Auto-arm generation claim"). It drives the real installed Claude Code TUI
# under a private tmux socket, with the real tracked hook registration:
#   1. A first turn ends, and its Stop hook claims a cycle that stays open.
#   2. `/restart` re-execs the session in place (same lock pid, conversation id
#      `resume` SessionStart), so that hook survives as an orphan whose exit 2
#      the new image never delivers.
#   3. The resume SessionStart supersedes the orphaned claim and arms.
#   4. The cycle closes actionable with the session idle; the session must get
#      the rewake as an unprompted turn, whose own Stop then arms again.
# Without the session-open mark, step 3 defers to the orphan and step 4 never
# reaches the session. The project and FM_HOME are isolated; Claude keeps its
# existing managed authentication. This opt-in guard grants Claude folder trust
# to its temporary folder in the selected Claude profile; the trust entry stays
# after cleanup. A few Haiku turns are submitted, and the model's tools are denied.
# shellcheck disable=SC2016 # the model, not this test shell, reads the prompt text
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate opt-in FM_CLAUDE_RESTART_LIVE_E2E claude tmux jq

CLAUDE_VERSION=$(claude --version 2>/dev/null || true)
[ -n "$CLAUDE_VERSION" ] || fail "claude is installed but reports no version"
LAB=$(fm_test_tmproot fm-claude-restart-live)
PROJECT="$LAB/project"
HOME_DIR="$LAB/fmhome"
SOCKET="fm-claude-restart-$$"
SESSION="fm-claude-restart-e2e"

cleanup() {
  tmux -L "$SOCKET" kill-server 2>/dev/null || true
  rm -rf "$LAB" 2>/dev/null || true
  fm_test_cleanup
}
trap cleanup EXIT

# A clone carries only committed state, so copy the working-tree surfaces under
# test (the same pattern as tests/fm-claude-stop-autoarm-live-e2e.test.sh).
git clone -q "$ROOT" "$PROJECT"
cp -R "$ROOT/bin/." "$PROJECT/bin/"
cp "$ROOT/.claude/settings.json" "$PROJECT/.claude/settings.json"
# The only local hook logs each SessionStart source, which is how the test
# knows the restarted image is up; it changes no lifecycle state. Tools are
# denied here rather than by launch flag, because /restart refuses a session
# started with a tool allowlist or --settings.
cat > "$PROJECT/.claude/settings.local.json" <<'JSON'
{
  "permissions": { "deny": ["Bash", "Read", "Edit", "Write", "Glob", "Grep", "WebFetch", "WebSearch", "Agent", "Task"] },
  "hooks": {
    "SessionStart": [
      { "hooks": [ { "type": "command", "command": "\"$CLAUDE_PROJECT_DIR\"/bin/session-logger.sh" } ] }
    ]
  }
}
JSON
cat > "$PROJECT/bin/session-logger.sh" <<'SH'
#!/usr/bin/env bash
P=$(cat 2>/dev/null || true)
SOURCE=$(printf '%s\n' "$P" | jq -r '.source // "unknown"')
if [ "$SOURCE" = resume ]; then
  . "$CLAUDE_PROJECT_DIR/bin/fm-wake-lib.sh"
  LOCK_PID=$(sed -n 1p "$FM_HOME/state/.lock")
  fm_pid_descends_from "$$" "$LOCK_PID" || exit 1
  printf '%s\n' "$LOCK_PID" > "$FM_HOME/state/resumed-session-pid"
  printf '%s\n' "$P" | jq -r '.transcript_path // empty' > "$FM_HOME/state/resumed-transcript"
fi
printf '%s\n' "$SOURCE" >> "$FM_HOME/state/session-starts.log"
exit 0
SH

mkdir -p "$HOME_DIR/state" "$HOME_DIR/config" "$HOME_DIR/data"
printf 'project=fixture\nwindow=fixture\nbackend=tmux\n' > "$HOME_DIR/state/task.meta"
# The plain arm path keeps the fixture below in charge of every cycle; the
# claim predicate under test is the same in supervision-host mode.
: > "$HOME_DIR/config/supervision-host-off"

# Arm fixture. Foreground cycles 1 and 2 stay open until the test releases
# them, then close actionable together, as two arms attached to one watcher
# do. Cycle 3 is the Stop after the delivered rewake: it ends the need and
# closes clean, so the session cannot loop. A handling successor confirms a
# started watcher and exits.
cat > "$PROJECT/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
if [ -n "${FM_WATCH_PREDECESSOR_ARM_PID:-}" ]; then
  printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
  exit 0
fi
echo "$$" >> "$FM_HOME/state/arm-ran"
N=$(wc -l < "$FM_HOME/state/arm-ran" | tr -d ' ')
touch "$FM_HOME/state/.last-watcher-beat"
if [ "$N" -ge 3 ]; then
  rm -f "$FM_HOME/state/task.meta"
  printf 'watcher: attached pid=%s (beacon 2s)\n' "$$"
  exit 0
fi
while [ ! -e "$FM_HOME/state/arm-release" ]; do
  touch "$FM_HOME/state/.last-watcher-beat"
  sleep 0.2
done
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'stale: fixture-restart actionable\n'
exit 0
SH
chmod +x "$PROJECT/bin/fm-watch-arm.sh" "$PROJECT/bin/session-logger.sh"

# Claude Code refuses to nest inside another Claude session, and a task
# worker's FM_TASK_ID makes every tracked primary hook inert, so both are
# dropped from the lab's environment.
unset_inherited() {
  local name
  while IFS= read -r name; do
    printf -- '-u %s ' "$name"
  done < <(env | grep -E '^(CLAUDECODE|CLAUDE_CODE_SESSION_ID|CLAUDE_PID|FM_[A-Z_]+)=' | cut -d= -f1 | sort -u)
}

tmux -L "$SOCKET" new-session -d -s "$SESSION" -x 160 -y 44 -c "$PROJECT" \
  "env $(unset_inherited) FM_HOME='$HOME_DIR' FM_GATE_REFUSE_BYPASS=1 DISABLE_AUTOUPDATER=1 CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false CLAUDE_CODE_SEND_FEEDBACK=0 claude --model haiku; printf '\nCLAUDE_EXIT=%s\n' \"\$?\"; sleep 30"

screen() { tmux -L "$SOCKET" capture-pane -p -t "$SESSION" 2>/dev/null || true; }
send_line() {
  tmux -L "$SOCKET" send-keys -t "$SESSION" -l "$1"
  sleep 0.5
  tmux -L "$SOCKET" send-keys -t "$SESSION" Enter
}
count() { if [ -f "$1" ]; then wc -l < "$1" | tr -d ' '; else echo 0; fi; }

# The folder-trust dialog opens with its cursor on "No, exit", so Enter alone
# would end the session: move the cursor onto the trusting option first.
answer_trust_dialog() {
  local shot=$1 selected
  case "$shot" in
    *'Yes, I trust this folder'*) : ;;
    *) return 0 ;;
  esac
  selected=$(printf '%s\n' "$shot" | grep -F '❯' | head -1)
  case "$selected" in
    *'Yes, I trust this folder'*) tmux -L "$SOCKET" send-keys -t "$SESSION" Enter ;;
    *) tmux -L "$SOCKET" send-keys -t "$SESSION" Down ;;
  esac
}

# Wait, answering the trust dialog on the way, until <file> has at least <n>
# lines (and, with <needle>, a line equal to it). Iteration-counted so it
# stretches under load.
wait_lines() {  # <file> <n> <what> [iterations] [needle]
  local file=$1 n=$2 what=$3 limit=${4:-600} needle=${5:-} i=0 shot
  while [ "$i" -lt "$limit" ]; do
    shot=$(screen)
    case "$shot" in
      *'CLAUDE_EXIT='*) printf '%s\n' "$shot" >&2; fail "Claude Code $CLAUDE_VERSION exited while waiting for $what" ;;
    esac
    answer_trust_dialog "$shot"
    if [ "$(count "$file")" -ge "$n" ] && { [ -z "$needle" ] || grep -qx "$needle" "$file" 2>/dev/null; }; then
      return 0
    fi
    sleep 0.25
    i=$((i + 1))
  done
  printf '%s\n' "$(screen)" >&2
  fail "Claude Code $CLAUDE_VERSION: timed out waiting for $what"
}

wait_lines "$HOME_DIR/state/session-starts.log" 1 "the startup SessionStart" 600 startup
sleep 3
send_line 'Reply with exactly the word ONE and nothing else.'
wait_lines "$HOME_DIR/state/arm-ran" 1 "the first turn's Stop-owned arm"
LOCK_PID=$(sed -n 1p "$HOME_DIR/state/.lock")
ORPHAN_PID=$(sed -n 's/^.*owner_pid=\([0-9][0-9]*\).*$/\1/p' "$HOME_DIR/state/.claude-autoarm-epoch")
[ -n "$ORPHAN_PID" ] || fail "the first turn's Stop hook claimed no generation: $(cat "$HOME_DIR/state/.claude-autoarm-epoch" 2>/dev/null)"

sleep 2
send_line '/restart'
wait_lines "$HOME_DIR/state/session-starts.log" 2 "the restarted image's SessionStart" 600 resume
[ "$(sed -n 1p "$HOME_DIR/state/.lock")" = "$LOCK_PID" ] \
  || fail "Claude Code $CLAUDE_VERSION /restart changed the session-lock pid, so it no longer re-execs in place: $LOCK_PID -> $(sed -n 1p "$HOME_DIR/state/.lock")"
[ "$(cat "$HOME_DIR/state/resumed-session-pid")" = "$LOCK_PID" ] \
  || fail "the resume logger did not descend from the original session process"
wait_lines "$HOME_DIR/state/arm-ran" 2 "the restarted image's resume SessionStart to supersede the orphan and arm without another prompt" 400
REPLACEMENT_PID=$(sed -n 's/^.*owner_pid=\([0-9][0-9]*\).*$/\1/p' "$HOME_DIR/state/.claude-autoarm-epoch")
[ -n "$REPLACEMENT_PID" ] && [ "$REPLACEMENT_PID" != "$ORPHAN_PID" ] \
  || fail "the resume SessionStart did not take a new claim"
. "$ROOT/bin/fm-wake-lib.sh"
for pid in "$ORPHAN_PID" "$REPLACEMENT_PID"; do
  case "$(ps -o stat= -p "$pid" 2>/dev/null | tr -d ' ')" in
    ''|*Z*) fail "hook $pid is not a live non-zombie claimant before the actionable close" ;;
  esac
  fm_pid_identity "$pid" >/dev/null || fail "hook $pid has no live process identity"
  fm_pid_descends_from "$pid" "$LOCK_PID" || fail "hook $pid does not descend from the original session process"
done

# Close both open cycles with the session idle. Only a delivered rewake starts
# a turn, and only that turn's Stop runs cycle 3.
sleep 2
printf 'pending:downtime:fixture-restart\n' > "$HOME_DIR/state/.watcher-down"
: > "$HOME_DIR/state/arm-release"
wait_lines "$HOME_DIR/state/arm-ran" 3 "the idle restarted session to receive the actionable close as a rewake turn" 600

screen | grep -q 'Stop hook feedback' || fail "the rewake turn left no Stop hook feedback on screen: $(screen)"
TRANSCRIPT=$(cat "$HOME_DIR/state/resumed-transcript")
[ -n "$TRANSCRIPT" ] && [ -f "$TRANSCRIPT" ] || fail "the resumed session named no readable transcript"
grep -Fq 'stale: fixture-restart actionable' "$TRANSCRIPT" \
  || fail "the delivered feedback omitted the fixture's exact actionable reason"
# The new image never reaps the orphan, so a finished one lingers as a zombie.
case "$(ps -o stat= -p "$ORPHAN_PID" 2>/dev/null | tr -d ' ')" in
  ''|Z*) : ;;
  *) fail "the superseded pre-restart hook is still running after its cycle closed" ;;
esac

printf 'ok - Claude %s live E2E: after an in-place /restart resume SessionStart superseded the orphan and delivered the idle wake without another prompt\n' "$CLAUDE_VERSION"
