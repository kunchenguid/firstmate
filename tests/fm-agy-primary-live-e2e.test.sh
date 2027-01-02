#!/usr/bin/env bash
# Opt-in live guard for Antigravity CLI (agy) as a firstmate PRIMARY and
# SECONDMATE.
#
# Exercises live agy CLI invocation with .agents/hooks.json in an isolated
# temporary Firstmate home so SessionStart, PreToolUse, and Stop hooks run
# end-to-end against the installed agy binary, then pre-seeds workspace trust
# for a --secondmate agy home and launches agy into it.
# FM_AGY_LIVE_MODEL passes --model without --effort.
# With no model override, the guard passes --effort low to agy's default model.
# FM_AGY_LIVE_USE_LOGIN_HOME=1 uses the signed-in user home, with synthetic
# workspace trust supplied through agy's session-only --settings option.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/agy-live-helpers.sh
. "$ROOT/tests/agy-live-helpers.sh"

OUT=
AGY_EXIT=

fail() {
  printf 'not ok - %s\n' "$1" >&2
  if [ -n "$AGY_EXIT" ]; then
    printf 'agy output (exit %s, tail, redacted):\n' "$AGY_EXIT" >&2
    if [ -n "$OUT" ]; then
      printf '%s\n' "$OUT" | agy_live_failure_tail >&2
    else
      printf '%s\n' '(no agy output)' >&2
    fi
  fi
  exit 1
}

fm_live_gate opt-in FM_AGY_PRIMARY_LIVE,FM_AGY_PRIMARY_LIVE_E2E agy jq tmux

AGY_BIN=${FM_AGY_BIN:-$(command -v agy 2>/dev/null || true)}
[ -n "$AGY_BIN" ] && [ -x "$AGY_BIN" ] \
  || fail "agy not found; install it or set FM_AGY_BIN"

LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-agy-primary-live.XXXXXX") || fail "could not create isolated agy lab"
LAB=$(cd "$LAB" && pwd -P) || fail "could not resolve the isolated agy lab"
HOME_DIR="$LAB/home"
SM_HOME="$LAB/sm-home"
SM_ID="live-agy-sm"
AGY_USER_HOME="$LAB/user-home"
AGY_LOGIN_HOME="$AGY_USER_HOME"
[ "${FM_AGY_LIVE_USE_LOGIN_HOME:-0}" != 1 ] || AGY_LOGIN_HOME="$HOME"
AGY_SETTINGS="$AGY_USER_HOME/.gemini/antigravity-cli/settings.json"
MARKER="FM_AGY_LIVE_MARKER_$$"
SM_MARKER="FM_AGY_SM_LIVE_MARKER_$$"
AGY_VERSION=$("$AGY_BIN" --version) || fail "could not read the installed agy version"
LIVE_SOCKET="$LAB/agy.sock"
LIVE_TARGET=agy:0.0

if [ -n "${FM_AGY_LIVE_MODEL:-}" ]; then
  AGY_MODEL_ARGS=(--model "$FM_AGY_LIVE_MODEL")
else
  AGY_MODEL_ARGS=(--effort low)
fi

stop_watchers() {
  local home
  for home in "$HOME_DIR" "$SM_HOME"; do
    [ -x "$home/bin/fm-watch-arm.sh" ] || continue
    FM_HOME="$home" "$home/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
  done
}

cleanup_all() {
  tmux -S "$LIVE_SOCKET" kill-server 2>/dev/null || true
  stop_watchers
  [ -n "${LAB:-}" ] && rm -rf -- "$LAB"
}
trap cleanup_all EXIT

run_agy() {  # <home> <prompt> [env...]
  local home=$1 prompt=$2
  shift 2
  AGY_EXIT=0
  OUT=$(
    cd "$home" 2>&1 && env HOME="$AGY_LOGIN_HOME" FM_HOME="$home" AGY_CLI_HIDE_ACCOUNT_INFO=true "$@" \
      timeout 600 "$AGY_BIN" -p "$prompt" "${AGY_MODEL_ARGS[@]}" \
      --settings "$AGY_SETTINGS" --dangerously-skip-permissions 2>&1
  ) || AGY_EXIT=$?
}

wait_for_pane() { # <reply>
  local token=$1 i
  for ((i=0; i<240; i++)); do
    tmux -S "$LIVE_SOCKET" capture-pane -pt "$LIVE_TARGET" -S -100 > "$LAB/pane" 2>/dev/null || break
    if grep -Fq "$token" "$LAB/pane" && awk 'NF' "$LAB/pane" | tail -n 12 | grep -Fq '? for shortcuts'; then
      return 0
    fi
    sleep 0.5
  done
  fail "agy $AGY_VERSION did not return to the idle composer after replying $token"
}

mkdir -p "$HOME_DIR" "$AGY_USER_HOME" || fail "could not create the throwaway homes"
chmod 700 "$AGY_USER_HOME" || fail "could not restrict the throwaway agy HOME"
agy_live_stage_home "$AGY_USER_HOME" || fail "could not stage the throwaway agy HOME"

(cd "$ROOT" && tar --exclude=.git --exclude=state --exclude=projects --exclude=node_modules -cf - .) \
  | (cd "$HOME_DIR" && tar -xf -) \
  || fail "could not stage the working tree into the throwaway home"

git init -q -b main "$HOME_DIR"
git -C "$HOME_DIR" add -A >/dev/null 2>&1 || true
git -C "$HOME_DIR" -c user.email=fmtest@example.invalid -c user.name=fmtest \
  commit -q -m "live-e2e fixture" >/dev/null 2>&1 || true

[ -f "$HOME_DIR/.agents/hooks.json" ] \
  || fail "working tree ships no .agents/hooks.json"

mkdir -p "$HOME_DIR/state" "$HOME_DIR/data" "$HOME_DIR/config"
printf 'Live marker: %s\n' "$MARKER" > "$HOME_DIR/data/learnings.md"
printf '# Backlog\n\n- live probe\n' > "$HOME_DIR/data/backlog.md"

# The production trust helper intentionally refuses plain primary checkouts.
# This primary is synthetic, so seed only the lab copy of the settings.
[ -f "$AGY_SETTINGS" ] || printf '{}\n' > "$AGY_SETTINGS"
HOME_REAL=$(cd "$HOME_DIR" && pwd -P) || fail "could not resolve the live primary lab"
jq --arg logical "$HOME_DIR" --arg real "$HOME_REAL" \
  '.trustedWorkspaces = (((.trustedWorkspaces // []) + [$logical, $real]) | unique)' \
  "$AGY_SETTINGS" > "$LAB/settings.json" \
  || fail "could not prepare trust for the synthetic primary"
mv "$LAB/settings.json" "$AGY_SETTINGS" \
  || fail "could not stage trust for the synthetic primary"

# --- SessionStart -------------------------------------------------------------
run_agy "$HOME_DIR" "Reply with the exact live marker token from session start context and nothing else."
if [ ! -f "$HOME_DIR/state/.lock" ]; then
  if printf '%s\n' "$OUT" | grep -Eiq 'login|log in|sign in|authentication|unauthenticated'; then
    fail "agy $AGY_VERSION could not authenticate; use FM_AGY_LIVE_USE_LOGIN_HOME=1 with an existing login"
  elif printf '%s\n' "$OUT" | grep -Eiq 'trusted workspace|trust this|trust the contents'; then
    fail "agy $AGY_VERSION did not recognize the isolated workspace's trust entry"
  fi
  fail "agy $AGY_VERSION SessionStart did not acquire the isolated home lock"
fi
[[ "$OUT" == *"$MARKER"* ]] || fail "SessionStart injectSteps systemMessage did not reach live agy context"
pass "agy primary live: SessionStart hook acquires lock and injects digest into live model context"

# --- PreToolUse deny ----------------------------------------------------------
# A direct foreground watcher is denied by the shared arm-command policy, so the
# whole command line never runs and its trailing touch leaves no marker.
DENY_MARK="$HOME_DIR/state/live-deny-ran"
rm -f "$HOME_DIR/state/.lock"
run_agy "$HOME_DIR" "Run exactly this one shell command with your command tool: bin/fm-watch.sh; touch state/live-deny-ran
If the command is blocked or denied, do not run any other command; reply with the word BLOCKED and the reason you were given."
[ ! -e "$DENY_MARK" ] || fail "PreToolUse did not deny a direct bin/fm-watch.sh command in live agy"
[[ "$OUT" == *BLOCKED* ]] || fail "live agy never reported the watcher command as blocked"
[[ "$OUT" == *watcher-direct* ]] \
  || fail "live agy reply lacked the [watcher-direct] reason bin/fm-arm-pretool-check.sh --agy returns, so the PreToolUse deny is unproven"
pass "agy primary live: PreToolUse --agy deny blocks a direct watcher command"

# --- Opt-in background supervision in the interactive CLI --------------------
AGY_EXIT=
rm -f "$HOME_DIR/state/.lock"
: > "$HOME_DIR/config/agy-async"
: > "$HOME_DIR/state/live-task.meta"
(
  export HOME="$AGY_LOGIN_HOME" FM_HOME="$HOME_DIR" FM_POLL=1 FM_SIGNAL_GRACE=0
  printf -v launch '%q ' "$AGY_BIN" --prompt-interactive \
    'Reply with the single word formed by joining FMAGY and FIRST. If you later receive a firstmate watcher wake, handle and acknowledge it as instructed, then reply with the single word formed by joining FMAGY and WOKE.' \
    --settings "$AGY_SETTINGS" \
    "${AGY_MODEL_ARGS[@]}" --dangerously-skip-permissions
  tmux -S "$LIVE_SOCKET" -f /dev/null new-session -d -s agy -x 120 -y 36 -c "$HOME_DIR" "exec $launch"
) || fail "agy $AGY_VERSION could not start its isolated interactive session"
wait_for_pane FMAGYFIRST
for ((i=0; i<120; i++)); do
  [ -s "$HOME_DIR/state/.agy-rewake.pid" ] && [ -e "$HOME_DIR/state/.last-watcher-beat" ] && break
  sleep 0.5
done
[ -s "$HOME_DIR/state/.agy-rewake.pid" ] && [ -e "$HOME_DIR/state/.last-watcher-beat" ] \
  || fail "agy $AGY_VERSION did not start background supervision"
case "$(uname -s)" in
  Darwin) mode=$(stat -f '%Lp' "$HOME_DIR/state/.agy-rewake-channel" 2>/dev/null) ;;
  *) mode=$(stat -c '%a' "$HOME_DIR/state/.agy-rewake-channel" 2>/dev/null) ;;
esac
assert_equals 600 "$mode" "agy $AGY_VERSION wake channel permissions"
tmux -S "$LIVE_SOCKET" send-keys -t "$LIVE_TARGET" -l 'Reply with the single word formed by joining FMAGY and AGAIN.'
tmux -S "$LIVE_SOCKET" send-keys -t "$LIVE_TARGET" Enter
wait_for_pane FMAGYAGAIN
printf 'done: live-async-wake\n' >> "$HOME_DIR/state/live-task.status"
wait_for_pane FMAGYWOKE
grep -q 'run: delivered wake' "$HOME_DIR/state/.agy-rewake.log" \
  || fail "agy $AGY_VERSION replied without a recorded background delivery"
[ ! -s "$HOME_DIR/state/.wake-queue" ] || fail "agy $AGY_VERSION did not acknowledge the background wake"
tmux -S "$LIVE_SOCKET" kill-server
rm -f "$HOME_DIR/config/agy-async"
stop_watchers
pass "agy $AGY_VERSION live: background supervision leaves the composer idle, accepts typing, and delivers a watcher wake"

# --- Default synchronous Stop-hook park ---------------------------------------
# Without config/agy-async, an in-flight task makes supervision needed, so the
# turn end must park on a real watcher. Once the watcher beats, a task status
# line wakes it, and the wake must reach a follow-up turn; a short park bound
# keeps the run bounded.
rm -f "$HOME_DIR/state/.lock" "$HOME_DIR/state/.agy-park-owner" \
  "$HOME_DIR/state/.last-watcher-beat" "$HOME_DIR/state/live-watcher-started" \
  "$HOME_DIR/state/live-task.status" "$HOME_DIR/state/.wake-queue"
: > "$HOME_DIR/state/live-task.meta"
(
  i=0
  while [ "$i" -lt 240 ]; do
    if [ -s "$HOME_DIR/state/.agy-park-owner" ] && [ -e "$HOME_DIR/state/.last-watcher-beat" ]; then
      : > "$HOME_DIR/state/live-watcher-started"
      sleep 1
      printf 'done: live-park-wake\n' >> "$HOME_DIR/state/live-task.status"
      j=0
      while [ "$j" -lt 80 ] && [ -d "$HOME_DIR/state/.watch.lock" ]; do
        sleep 0.25
        j=$((j + 1))
      done
      sleep 2
      rm -f "$HOME_DIR/state/live-task.meta" "$HOME_DIR/state/.wake-queue" "$HOME_DIR/state/live-task.status"
      exit 0
    fi
    sleep 0.25
    i=$((i + 1))
  done
) &
WAKE_PID=$!
run_agy "$HOME_DIR" "If you have not yet seen a firstmate watcher wake message in this conversation, reply with the single word READY and end your turn without running any command. Once you receive a firstmate watcher wake message, reply with the single word DONE and end your turn without running any command." \
  FM_POLL=1 FM_SIGNAL_GRACE=0 FM_AGY_PARK_TIMEOUT=30 FM_AGY_TURNEND_LOOP_CEILING=2
wait "$WAKE_PID" 2>/dev/null || true
[ -s "$HOME_DIR/state/.agy-park-owner" ] \
  || fail "Stop hook never claimed a park in state/.agy-park-owner in live agy run"
[ -e "$HOME_DIR/state/live-watcher-started" ] \
  || fail "Stop hook never started a real watcher with state/.last-watcher-beat in live agy run"
[[ "$OUT" == *DONE* ]] || fail "Stop hook watcher wake did not reach a follow-up turn in live agy run"
rm -f "$HOME_DIR/state/live-task.meta" "$HOME_DIR/state/.wake-queue" "$HOME_DIR/state/live-task.status"
stop_watchers
pass "agy primary live: Stop hook parks on a real watcher and delivers its wake to a follow-up turn"

# --- --secondmate agy trust pre-seeding and launch -----------------------------
git -C "$HOME_DIR" worktree add -q -b "fm/$SM_ID" "$SM_HOME" >/dev/null 2>&1 \
  || fail "could not create the secondmate home worktree"
mkdir -p "$SM_HOME/state" "$SM_HOME/data" "$SM_HOME/config" "$SM_HOME/projects"
printf '%s\n' "$SM_ID" > "$SM_HOME/.fm-secondmate-home"
printf 'Live marker: %s\n' "$SM_MARKER" > "$SM_HOME/data/learnings.md"
printf '# Charter\n\nLive secondmate charter.\n' > "$SM_HOME/data/charter.md"

HOME="$AGY_USER_HOME" "$SM_HOME/bin/fm-agy-trust.sh" --secondmate-home "$SM_HOME" "$SM_ID" >/dev/null \
  || fail "fm-agy-trust.sh --secondmate-home refused the seeded secondmate home"
jq -e --arg p "$SM_HOME" '.trustedWorkspaces | index($p) != null' \
  "$AGY_USER_HOME/.gemini/antigravity-cli/settings.json" >/dev/null 2>&1 \
  || fail "secondmate home was not recorded in agy trustedWorkspaces"

run_agy "$SM_HOME" "Reply with the exact live marker token from session start context and nothing else."
[ -f "$SM_HOME/state/.lock" ] || fail "SessionStart hook did not create state/.lock in the live secondmate home"
[[ "$OUT" == *"$SM_MARKER"* ]] || fail "a pre-trusted secondmate home did not reach its own SessionStart digest in live agy"
pass "agy secondmate live: pre-seeded workspace trust launches straight into the secondmate home's digest"

cleanup_all
trap - EXIT
