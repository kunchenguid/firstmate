#!/usr/bin/env bash
# Credentialed guard for a lost Claude Stop-hook continuation in an isolated
# hc session. The real Stop hook still parks, queues the hand-back, and starts
# the detached owner. The fixture suppresses only its exit-2 continuation.
# FM_SUPERVISION_HOST_HC_LIVE_E2E=1 tests/fm-supervision-host-hc-live-e2e.test.sh
# FM_SUPERVISION_HOST_HC_LIVE_CLAUDE_BIN may name a Claude launcher that supplies
# authentication to both the sign-in probe and the interactive primary.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/hc-test-safety.sh
. "$ROOT/tests/hc-test-safety.sh"
# shellcheck source=bin/fm-backend.sh
. "$ROOT/bin/fm-backend.sh"

CLAUDE_LAUNCHER=${FM_SUPERVISION_HOST_HC_LIVE_CLAUDE_BIN:-claude}
fm_live_gate opt-in FM_SUPERVISION_HOST_HC_LIVE_E2E "$CLAUDE_LAUNCHER" jq node perl python3 git
CLAUDE_BIN=$(command -v "$CLAUDE_LAUNCHER")
FM_HC_BIN=${FM_HC_BIN:-$(command -v herdr-core || command -v hc)} \
  || fail "hc lab client is missing"
export FM_HC_BIN
HC_VERSION=$("$FM_HC_BIN" --version) || fail "hc lab client cannot report its version"
CLAUDE_VERSION=$("$CLAUDE_BIN" --version) || fail "Claude Code cannot report its version"
"$CLAUDE_BIN" auth status >/dev/null || fail "the hc hand-back guard requires a signed-in Claude Code ($CLAUDE_VERSION)"
fm_backend_source hc || fail "could not load the hc adapter"
COMPOSER_CAPS=$(fm_backend_hc_composer_caps)

LAB=$(fm_test_tmproot fm-sh-hc)
HOME_DIR="$LAB/fm"
PROJECTS_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects"
LAB_HELPER="$ROOT/bin/fm-hc-lab.sh"
CLAUDE_TRUST="$ROOT/bin/fm-claude-trust.sh"
SESSION=$("$LAB_HELPER" name handoff)
POLL_LIMIT=${FM_SUPERVISION_HOST_HC_LIVE_POLLS:-900}
TRUST_ATTEMPTED=0

cleanup() {
  local rc=$? pid project
  trap - EXIT
  for pid in \
    "$(cut -f1 "$HOME_DIR/state/.supervision-handoff-owner" 2>/dev/null || true)" \
    "$(cut -f1 "$HOME_DIR/state/.supervision-host-left" 2>/dev/null || true)" \
    "$(awk -F '\t' '$1 == "host" { print $2; exit }' "$HOME_DIR/state/.supervision-host" 2>/dev/null || true)" \
    "$(cat "$HOME_DIR/state/.watch.lock/pid" 2>/dev/null || true)"; do
    [ -z "$pid" ] || kill -TERM "$pid" 2>/dev/null || true
  done
  if [ -d "$(hc_test_lab_dir)/$SESSION" ] && ! hc_test_safe_teardown "$ROOT" "$SESSION"; then
    rc=1
  elif [ "$TRUST_ATTEMPTED" = 1 ]; then
    "$CLAUDE_TRUST" --forget-lab-home "$HOME_DIR" || rc=1
  fi
  project=$(printf '%s' "$HOME_DIR" | sed 's/[^A-Za-z0-9]/-/g')
  rm -rf "${PROJECTS_DIR:?}/${project:?}"
  fm_test_cleanup
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

"$LAB_HELPER" provision "$SESSION" || fail "could not provision $SESSION with $HC_VERSION"
hc_test_refuse_if_unsafe "$SESSION" || fail "the provisioned core is outside the hc lab"
SOCKET=$("$LAB_HELPER" socket "$SESSION")
lab() { "$LAB_HELPER" run "$SESSION" "$@"; }
wait_until() {
  local remaining=$POLL_LIMIT
  while [ "$remaining" -gt 0 ]; do
    "$@" && return 0
    sleep 0.2
    remaining=$((remaining - 1))
  done
  return 1
}

"$ROOT/bin/fm-lab-home.sh" create "$HOME_DIR" >/dev/null
mkdir -p "$HOME_DIR/.claude" "$LAB/fakebin" "$LAB/claims"
git -C "$HOME_DIR" init -q
: > "$HOME_DIR/AGENTS.md"
ln -s "$ROOT/bin" "$HOME_DIR/bin"
: > "$HOME_DIR/config/supervision-handoff-ack"
printf 'project=demo\nwindow=fm-demo\nharness=claude\n' > "$HOME_DIR/state/demo.meta"
: > "$HOME_DIR/state/demo.status"
printf '#!/usr/bin/env bash\nexit 1\n' > "$LAB/fakebin/tmux"
printf '#!/usr/bin/env bash\nexit 255\n' > "$LAB/fakebin/ssh"
chmod +x "$LAB/fakebin/"{tmux,ssh}
# Keep the shipped async Stop hook, but let its caller lose exit 2. The
# marker records that the continuation would have been delivered.
jq -e --arg lost "$LAB/lost" '
  [.hooks.Stop[] | .hooks[] | select(.asyncRewake == true
    and (.command | contains("fm-claude-stop-autoarm.sh")))] as $hooks
  | select(($hooks | length) == 1)
  | {hooks:{Stop:[{hooks:[$hooks[0] | .command |=
    ("(" + . + "); rc=$?; if [ \"$rc\" -eq 2 ]; then touch " + ($lost | @sh) + "; exit 0; fi; exit \"$rc\"")]}]}}
' "$ROOT/.claude/settings.json" > "$HOME_DIR/.claude/settings.json"
TRUST_ATTEMPTED=1
"$CLAUDE_TRUST" --lab-home "$HOME_DIR" || fail "could not register Claude trust for the scratch workspace"

cat > "$LAB/launch" <<SH
#!/usr/bin/env bash
set -eu
unset TMUX TMUX_PANE HERDR_ENV HERDR_SESSION HERDR_PANE_ID REX_BLOCK
unset FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE FM_SUPERVISION_ACTOR
while IFS= read -r name; do
  unset "\$name"
done < <(env | awk -F= '\$1 ~ /^(CLAUDECODE|CLAUDE_CODE_[A-Z_]+|CLAUDE_PID|CLAUDE_EFFORT)\$/ {print \$1}')
export FM_HOME='$HOME_DIR' FM_ROOT_OVERRIDE='$HOME_DIR' FM_HC_SOCKET='$SOCKET'
export FM_PROCEVENT_CLAIM_ROOT='$LAB/claims' FM_SUPERVISION_HANDOFF_RETRY_SECONDS=12
export FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999
export PATH='$LAB/fakebin':"\$PATH" DISABLE_AUTOUPDATER=1 CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false
if [ "\${HC_SESSION:-}" != '$SESSION' ]; then
  printf 'wrong-session\n' > '$LAB/launch-state'
  exit 1
fi
if ! [ "\${HC_TERMINAL_SOCKET:-}" -ef '$SOCKET' ]; then
  printf 'wrong-socket\n' > '$LAB/launch-state'
  exit 1
fi
printf '%s\n' "\$\$" > "\$FM_HOME/state/.lock"
printf 'exec-claude\n' > '$LAB/launch-state'
# Use the supervision engine's non-prompting permission mode with only the
# tools the fixture needs. The bypass mode itself opens a startup dialog.
exec $(printf '%q' "$CLAUDE_BIN") --setting-sources project --strict-mcp-config --no-chrome \
  --permission-mode dontAsk --tools Bash,Read \
  --allowedTools Read 'Bash(bin/fm-wake-drain.sh)' 'Bash(bin/fm-wake-drain.sh --ack-through *)' \
  --model "${FM_SUPERVISION_HOST_HC_LIVE_MODEL:-haiku}"
SH
chmod +x "$LAB/launch"
TERMINAL=$(lab run --bg --json --no-parent --outlive-parent --no-notify --cwd "$HOME_DIR" "$LAB/launch" \
  | jq -er '.address | select(test("^t[0-9a-z]+$"))') || fail "hc did not launch Claude Code"
printf '# %s, %s, terminal %s:%s\n' "$HC_VERSION" "$CLAUDE_VERSION" "$SESSION" "$TERMINAL"

READINESS=
SETUP_NATIVE=
claude_ready() {
  local record fields screen launch state=unreadable native=unreadable foreground=unknown exit_code=unknown
  local capture=unreadable glyph=unknown composer=unknown dialog=unknown
  launch=$(cat "$LAB/launch-state" 2>/dev/null || printf 'not-started')
  if record=$(lab get --json "$TERMINAL" 2>/dev/null) && fields=$(jq -er '
    [.state // "unreported", .status.state // "unreported",
      .foreground.name // "unreported", .exit_code // "unreported"] | @tsv
  ' <<< "$record" 2>/dev/null); then
    IFS=$'\t' read -r state native foreground exit_code <<< "$fields"
  fi
  if screen=$(lab read --lines 0 "$TERMINAL" 2>/dev/null); then
    capture=ok
    glyph=absent
    if [[ "$screen" == *'❯'* ]]; then glyph=present; fi
    composer=$(fm_composer_classify_screen "$COMPOSER_CAPS" "$screen")
    case "$screen" in
      *'Yes, I trust this folder'*) dialog='workspace-trust' ;;
      *'Yes, I accept'*) dialog='startup-confirmation' ;;
      *'external CLAUDE.md'*|*'external imports'*) dialog='external-imports' ;;
      *'Choose the text style'*|*'Choose a theme'*) dialog='onboarding-theme' ;;
      *'Select login method'*|*'Do you want to use this API key'*) dialog='sign-in' ;;
      *"Use Claude Code's terminal setup?"*) dialog='terminal-setup' ;;
      *) dialog=$(fm_composer_blocking_dialog "$screen" || printf 'none') ;;
    esac
  fi
  READINESS="launch=$launch state=$state native=$native foreground=$foreground exit=$exit_code capture=$capture glyph=$glyph composer=$composer dialog=$dialog"
  if [ "$state" = finished ]; then
    fail "Claude Code exited before setup on $HC_VERSION ($READINESS)"
  fi
  case "$dialog" in
    workspace-trust|startup-confirmation|external-imports|onboarding-theme|sign-in|terminal-setup)
      fail "Claude Code is blocked at a startup dialog on $HC_VERSION ($READINESS)"
      ;;
  esac
  [ "$launch" = exec-claude ] && [ "$state" = live ] && [ "$composer" = empty ] && [ "$dialog" = none ] || return 1
  case "$native" in
    idle|unreported) SETUP_NATIVE=$native ;;
    *) return 1 ;;
  esac
}
wait_until claude_ready || fail "Claude Code never reached a clear setup composer on $HC_VERSION ($READINESS)"
printf '# Claude setup readiness %s\n' "$READINESS"
prompt='This is an isolated Firstmate test. Reply with exactly READY now and use no tools. Later, if a user message says Firstmate operational input waiting and names a file, read that file, run bin/fm-wake-drain.sh, then run the exact acknowledgement command printed on its WAKE_ACK_REQUIRED line. Reply with exactly ACKED.'
# The initial synthetic prompt can start before Claude emits native status in
# this private terminal. The detached hand-back requires native idle or done.
if [ "$SETUP_NATIVE" = idle ]; then
  lab send --if idle "$TERMINAL" -- "$prompt" >/dev/null
else
  lab send "$TERMINAL" -- "$prompt" >/dev/null
fi
STATE="$HOME_DIR/state"
# shellcheck source=bin/fm-wake-lib.sh
. "$ROOT/bin/fm-wake-lib.sh"
WATCHER_GRACE=${FM_GUARD_GRACE:-$(fm_poll_derived_grace 1)}
# The lock can still name the detached watcher's PID while a park takes over.
parked_watcher_ready() {
  local arm
  arm=$(awk -F '\t' '$1 == "arm" { print $2; exit }' "$STATE/.supervision-host" 2>/dev/null) || return 1
  [ -n "$arm" ] || return 1
  fm_watcher_healthy "$STATE" "$HOME_DIR/bin/fm-watch.sh" "$WATCHER_GRACE" "$HOME_DIR" || return 1
  [ "$(ps -o ppid= -p "$FM_WATCHER_HEALTHY_PID" 2>/dev/null | tr -d '[:space:]')" = "$arm" ]
}
wait_until parked_watcher_ready || fail "the setup park did not own a healthy watcher"

printf 'needs-decision [at=%s] [key=handoff-test]: pick A or B\n' "$(date +%s)" >> "$STATE/demo.status"
wait_until test -f "$LAB/lost" || fail "the Stop hook never handed back to main"
TOKEN=$(cat "$STATE/.supervision-handoff-pending") || fail "the lost continuation did not leave a pending token"
wait_until test -s "$STATE/.supervision-host-left" || fail "the detached retry did not record its watcher arm"
ARM=$(cut -f1 "$STATE/.supervision-host-left")
native_after_handoff=$(lab get --json "$TERMINAL" | jq -r '.status.state // "unreported"')
printf '# Claude after hand-back native=%s\n' "$native_after_handoff"
retry_confirmed() {
  awk -F '\t' -v t="$TOKEN" '$2 == "retry" && $3 == t && $4 == "empty" {print; delivered=1} END {exit !delivered}' \
    "$STATE/.supervision-handoff.log" 2>/dev/null
}
if ! wait_until retry_confirmed; then
  claude_ready || true
  last_retry=$(tail -n 1 "$STATE/.supervision-handoff.log" 2>/dev/null || true)
  fail "the detached owner never confirmed delivery to $SESSION:$TERMINAL ($READINESS). Last retry: ${last_retry:-none}"
fi
owner_released() {
  [ ! -e "$STATE/.supervision-handoff-pending" ] && [ ! -e "$STATE/.supervision-handoff-owner" ]
}
wait_until owner_released || fail "Claude did not acknowledge the hand-back"
! grep -qF "supervision-handoff:$TOKEN" "$STATE/.wake-queue" || fail "the acknowledged token is still queued"
wait_until grep -q "$(printf '\ttake-over\tarm=%s$' "$ARM")" "$STATE/.supervision-host.log" \
  || fail "the next park did not request takeover of the detached owner's watcher arm"
wait_until parked_watcher_ready || fail "the next park did not own a healthy watcher after takeover"
pass "hc live e2e: Claude recovered a lost continuation through its inherited terminal and acknowledged the queued check"
printf 'FM_TEST_COMPLETE\n'
