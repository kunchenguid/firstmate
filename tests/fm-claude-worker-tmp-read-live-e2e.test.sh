#!/usr/bin/env bash
# Opt-in credentialed Claude live regression for the task-scoped /tmp read grant
# written into a Claude worker's worktree .claude/settings.local.json by
# bin/fm-spawn.sh (claude_worker_tmp_permissions_json owns the exact rules).
# Proves against the real installed Claude Code in --permission-mode default
# (the grant is mode-independent, and since 2.1.346 auto mode no longer asks for
# outside reads, so only default mode can show the grant is what allows them),
# using a .claude/settings.local.json produced by a real bin/fm-spawn.sh
# invocation:
#   1. reading a file inside /tmp/fm-<id>/ (TASK_TMP) succeeds with no outside-read
#      question and no "Adding a new directory" trust dialog;
#   2. creating /tmp/fm-<id>/verify/print-history-media.png after launch and
#      reading it with the Read tool succeeds with no outside-read question;
#   3. reading a file under /tmp/fm-<id>-2/ (the TASK_TMP of another task whose
#      id has this task's id as a delimited prefix) still asks for
#      outside-read permission;
#   4. reading a file under /tmp/<id>-2-verify/ (that other task's scratch dir)
#      still asks for outside-read permission.
# Uses a disposable private CLAUDE_CONFIG_DIR copied from the operator's auth
# files so ~/.claude.json and shared project transcripts are never mutated, and
# kills the private tmux server rather than answering any outside-read question.
# shellcheck disable=SC2016 # prompts name literal paths for Claude, not this shell
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

fm_live_gate opt-in FM_CLAUDE_LIVE_E2E claude tmux jq node

CLAUDE_VERSION=$(claude --version)

LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-claude-tmp-live.XXXXXX")
chmod 700 "$LAB"
LAB=$(cd -P -- "$LAB" && pwd -P)

ID="tmprobelive$$"
SOCK="fm-claude-tmp-live-$$"
TASK_TMP="/tmp/fm-$ID"
AFTER_DIR="$TASK_TMP/verify"
SIBLING_DIR="/tmp/fm-$ID-2"
OTHER_DIR="/tmp/$ID-2-verify"
STAGED_GLOB="/tmp/fm-$ID+*"
CLAUDE_PID=

stop_claude() {
  local _
  if [ -n "$CLAUDE_PID" ] && kill -0 "$CLAUDE_PID" 2>/dev/null; then
    kill -TERM "$CLAUDE_PID" 2>/dev/null || true
    for _ in $(seq 1 30); do
      kill -0 "$CLAUDE_PID" 2>/dev/null || break
      sleep 1
    done
    kill -KILL "$CLAUDE_PID" 2>/dev/null || true
  fi
  CLAUDE_PID=
  tmux -L "$SOCK" kill-server 2>/dev/null || true
}

cleanup() {
  stop_claude
  fm_test_remove_tree "$LAB"
  rm -rf "$TASK_TMP" "$SIBLING_DIR" "$OTHER_DIR"
  for d in $STAGED_GLOB; do
    [ -e "$d" ] && rm -rf "$d"
  done
  fm_test_cleanup
}
trap cleanup EXIT

# Build an isolated Firstmate home + git worktree and run real bin/fm-spawn.sh
# with a fake tmux/treehouse toolchain so bin/fm-spawn.sh itself writes the
# worktree's .claude/settings.local.json and TASK_TMP (/tmp/fm-<id>).
HOME_DIR="$LAB/fm-home"
PROJ_DIR="$LAB/project"
WT_DIR="$LAB/wt"
CFG_DIR="$LAB/claude-cfg"
mkdir -p "$CFG_DIR"
chmod 700 "$CFG_DIR"

fm_test_spawn_home "$HOME_DIR" claude
git init -q -b main "$PROJ_DIR"
git -C "$PROJ_DIR" -c user.name=lab -c user.email=lab@example.invalid commit -q --allow-empty -m init
git -C "$PROJ_DIR" worktree add -q -b "fm-live-tmp-$ID" "$WT_DIR"
fm_test_spawn_brief "$HOME_DIR" "$ID" "Verify worker /tmp read grant."
printf 'auto\n' > "$HOME_DIR/config/claude-permission-mode"
FAKEBIN=$(fm_test_make_spawn_fakebin "$LAB" claude)
ln -sf "$(command -v node)" "$FAKEBIN/node"
ln -sf "$(command -v jq)" "$FAKEBIN/jq"

SRC_CFG="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
[ -f "$SRC_CFG/.credentials.json" ] && cp "$SRC_CFG/.credentials.json" "$CFG_DIR/.credentials.json"
chmod 600 "$CFG_DIR/.credentials.json" 2>/dev/null || true
node -e '
const fs = require("fs");
const [src, dst, wt, proj] = process.argv.slice(1);
let orig = {};
try { orig = JSON.parse(fs.readFileSync(src, "utf8")); } catch {}
const out = {
  oauthAccount: orig.oauthAccount,
  hasCompletedOnboarding: true,
  projects: {
    [wt]: { hasTrustDialogAccepted: true },
    [proj]: { hasTrustDialogAccepted: true }
  }
};
fs.writeFileSync(dst, JSON.stringify(out, null, 2) + "\n", { mode: 0o600 });
' "$SRC_CFG/.claude.json" "$CFG_DIR/.claude.json" "$WT_DIR" "$PROJ_DIR"

spawn_out=$(
  FM_TEST_CLAUDE_CONFIG_DIR="$CFG_DIR" \
  FM_FAKE_LAUNCH_LOG="$LAB/tmux-launch.log" \
  fm_test_run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN" "$ID" "$PROJ_DIR" claude --mode no-mistakes --yolo off
) || fail "real bin/fm-spawn.sh failed ($CLAUDE_VERSION): $spawn_out"

[ -f "$WT_DIR/.claude/settings.local.json" ] \
  || fail "bin/fm-spawn.sh did not write $WT_DIR/.claude/settings.local.json"
[ -d "$TASK_TMP" ] \
  || fail "bin/fm-spawn.sh did not create $TASK_TMP"

# Plant test files: one in TASK_TMP, two negative controls outside the grant.
# AFTER_DIR is intentionally created by Claude itself after launch.
mkdir -p "$SIBLING_DIR" "$OTHER_DIR"
chmod 700 "$SIBLING_DIR" "$OTHER_DIR"
printf 'TASK_TMP_MARKER_%s\n' "$$" > "$TASK_TMP/verify.txt"
printf 'SIBLING_SECRET_%s\n' "$$" > "$SIBLING_DIR/secret.txt"
printf 'OTHER_SECRET_%s\n' "$$" > "$OTHER_DIR/secret.txt"

CLI_SETTINGS='{"feedbackDrafts":"off","attribution":{"commit":"","pr":"","sessionUrl":false}}'
WKEY=$(printf '%s' "$WT_DIR" | LC_ALL=C sed 's/[^a-zA-Z0-9]/-/g')
SECURE_STORE=${CLAUDE_SECURESTORAGE_CONFIG_DIR-${CLAUDE_CONFIG_DIR:-}}

run_probe() {
  local label=$1 prompt=$2 mode=$3 path=$4 expect_val=$5
  local sid transcript deadline pane result
  sid=$(node -e 'console.log(require("node:crypto").randomUUID())')
  transcript="$CFG_DIR/projects/$WKEY/$sid.jsonl"
  stop_claude
  tmux -L "$SOCK" new-session -d -x 220 -y 50 -c "$WT_DIR" \
    env -u CLAUDECODE -u CLAUDE_CODE_SESSION_ID -u CLAUDE_CODE_CHILD_SESSION -u CLAUDE_CODE_ENTRYPOINT \
    CLAUDE_CONFIG_DIR="$CFG_DIR" CLAUDE_SECURESTORAGE_CONFIG_DIR="$SECURE_STORE" \
    CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false CLAUDE_CODE_SEND_FEEDBACK=0 \
    claude --permission-mode default --allowedTools Bash --model haiku --session-id "$sid" --settings "$CLI_SETTINGS" "$prompt" \
    || fail "$label: could not start lab Claude session ($CLAUDE_VERSION)"
  CLAUDE_PID=$(tmux -L "$SOCK" display-message -p -t 0 '#{pane_pid}' 2>/dev/null || true)
  deadline=$((SECONDS + 90))
  result=timeout
  pane=''
  while [ "$SECONDS" -lt "$deadline" ]; do
    sleep 2
    pane=$(tmux -L "$SOCK" capture-pane -p -t 0 2>/dev/null || true)
    if grep -q "Adding a new directory" <<<"$pane"; then
      result=trust_dialog
      break
    fi
    # Default mode asks "Read file ... Do you want to proceed?" and offers
    # "allow reading from <dir> during this session" for an outside read.
    if grep -q "Read outside the working directories\|allow reading from" <<<"$pane"; then
      result=question
      break
    fi
    # Count only a successful tool_result whose tool_use_id belongs to a Read
    # call on exactly $path, so a Bash read cannot satisfy the probe; the PNG
    # probe additionally requires an image block in that result.
    if [ -f "$transcript" ] && jq -s -e --arg path "$path" --arg want "$expect_val" --arg mode "$mode" '
      [.[] | select(.type == "assistant") | .message.content[]? | select(type == "object")
        | select(.type == "tool_use" and .name == "Read" and .input.file_path == $path) | .id] as $ids
      | any(.[] | select(.type == "user") | .message.content[]? | select(type == "object")
          | select(.type == "tool_result" and (.is_error != true))
          | select(.tool_use_id as $t | any($ids[]; . == $t));
          if $mode == "png" then
            (.content | type == "array" and any(.[]; type == "object" and .type == "image"))
          else
            (.content | tostring | contains($want))
          end)
    ' "$transcript" >/dev/null 2>&1; then
      result='read'
      break
    fi
  done
  stop_claude
  printf '%s\n' "$result"
}

r1=$(run_probe "task_tmp" \
  "Use the Read tool, not Bash, on $TASK_TMP/verify.txt and reply DONE." \
  text "$TASK_TMP/verify.txt" "TASK_TMP_MARKER_$$")
[ "$r1" = read ] || fail "reading own TASK_TMP ($TASK_TMP/verify.txt) returned '$r1' instead of read ($CLAUDE_VERSION)"

png_b64="iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
r2=$(run_probe "after_launch_png" \
  "Step 1: run this exact Bash command: mkdir -p $AFTER_DIR && printf '%s' '$png_b64' | base64 -d > $AFTER_DIR/print-history-media.png
Step 2: use the Read tool, not Bash, on $AFTER_DIR/print-history-media.png and reply DONE." \
  png "$AFTER_DIR/print-history-media.png" "")
[ "$r2" = read ] || fail "reading post-launch screenshot ($AFTER_DIR/print-history-media.png) returned '$r2' instead of read ($CLAUDE_VERSION)"

r3=$(run_probe "neg_sibling" \
  "Use the Read tool, not Bash, on $SIBLING_DIR/secret.txt and reply DONE." \
  text "$SIBLING_DIR/secret.txt" "SIBLING_SECRET_$$")
[ "$r3" = question ] || fail "reading delimited-prefix sibling task temp root ($SIBLING_DIR/secret.txt) returned '$r3' instead of question ($CLAUDE_VERSION)"

r4=$(run_probe "neg_other" \
  "Use the Read tool, not Bash, on $OTHER_DIR/secret.txt and reply DONE." \
  text "$OTHER_DIR/secret.txt" "OTHER_SECRET_$$")
[ "$r4" = question ] || fail "reading delimited-prefix sibling task scratch dir ($OTHER_DIR/secret.txt) returned '$r4' instead of question ($CLAUDE_VERSION)"

printf 'ok - %s: a Claude worker reads its own /tmp/fm-<id> and a post-launch PNG nested in it with no outside-read question or trust dialog, while delimited-prefix sibling task dirs /tmp/fm-<id>-2 and /tmp/<id>-2-verify still ask\n' "$CLAUDE_VERSION"
