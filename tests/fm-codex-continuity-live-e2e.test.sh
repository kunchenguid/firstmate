#!/usr/bin/env bash
# Opt-in credentialed Codex regression proving the continuity changes preserve
# Codex's bounded foreground-checkpoint supervision path.
# A second phase proves a blocked initial Stop and an allowed active
# continuation that keeps its queued wake durable.
# FM_CODEX_LIVE_E2E_EVIDENCE_DIR optionally retains the lab receipts.
# With --secondmate, exercise the detached native tmux watcher instead.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate opt-in FM_CODEX_LIVE_E2E codex

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=bin/fm-timeout-lib.sh
. "$ROOT/bin/fm-timeout-lib.sh"

fail() {
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}

secondmate_after_turn() (
  fm_live_gate opt-in FM_CODEX_LIVE_E2E codex tmux jq
  local lab home parent status socket rollout version
  local task=mate-probe target=mate:0 event
  version=$(codex --version)
  lab=$(fm_test_tmproot fm-codex-mate) || fail "could not reserve test directory"
  home=$lab/mate
  parent=$lab/parent
  status=$parent/state/$task.status
  event=after-turn-${lab##*.}
  unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE
  export FM_HOME="$home" FM_TASK_INBOX="$parent/state/$task.inbox"
  export FM_POLL=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=3600
  "$ROOT/bin/fm-lab-home.sh" create "$home" >/dev/null || fail "could not create mate lab"
  lab_tmux() { "$ROOT/bin/fm-lab-home.sh" tmux "$home" "$@"; }
  # shellcheck disable=SC2329 # Called by the EXIT trap.
  cleanup_mate() {
    lab_tmux kill-server >/dev/null 2>&1 || true
    "$home/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
    "$ROOT/bin/fm-lab-home.sh" teardown "$home" >/dev/null 2>&1 || true
    fm_test_cleanup
  }
  trap cleanup_mate EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  socket=$("$ROOT/bin/fm-lab-home.sh" tmux-dir "$home") || fail "could not reserve lab tmux socket"
  export TMUX_TMPDIR="$socket"
  mkdir -p "$parent/state" "$FM_TASK_INBOX/handled" "$home/.codex"
  printf 'harness=codex\n' > "$parent/state/$task.meta"
  printf '%s\n' "$task" > "$home/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$parent" > "$home/.fm-secondmate-parent"
  cp -R "$ROOT/bin" "$home/" || fail "could not stage lab code"
  cp "$ROOT/.codex/hooks.json" "$home/.codex/" || fail "could not stage the tracked hooks"
  git -C "$home" init -q || fail "could not initialize mate lab"
  printf 'This is a disposable Firstmate test home. Follow the test prompt.\n' > "$home/AGENTS.md"
  export FM_MATE_PROBE_DIR="$lab"
  printf '%s\n' "$event" > "$lab/event"

  # The check's only input comes from the driver after it sees task_complete.
  # Claim it once so restart can only deliver the original durable wake.
  cat > "$home/state/mate-probe.check.sh" <<'SH'
#!/usr/bin/env bash
lab=$FM_MATE_PROBE_DIR
mv "$lab/trigger" "$lab/emitted" 2>/dev/null || exit 0
cat "$lab/emitted"
SH
  chmod 700 "$home/state/mate-probe.check.sh"
  "$home/bin/fm-check-register.sh" mate-probe >/dev/null || fail "could not register lab check"

  # This helper runs only inside a mate tool call prompted by a real watcher
  # doorbell. It records delivery separately from the idempotent parent effect.
  cat > "$home/consume.sh" <<'SH'
#!/usr/bin/env bash
set -eu
lab=$FM_MATE_PROBE_DIR
event=$(cat "$lab/event")
shopt -s nullglob
records=("$FM_TASK_INBOX"/*.msg)
[ "${#records[@]}" -gt 0 ] || exit 0
[ "$(sed '1,/^--$/d' "${records[0]}" | bin/fm-operational-input.sh kind)" = watcher ]
bin/fm-wake-drain.sh > "$lab/drained" 2> "$lab/drain-instructions"
seq=$(awk -F '\t' -v event="$event" '$3=="check" && index($5,event) {print $2}' "$lab/drained")
[[ $seq =~ ^[0-9]+$ ]]
printf '%s %s\n' "$event" "$seq" >> "$lab/delivered"
if ! grep -Fq -- "$event $seq" "$lab/parent/state/mate-probe.status" 2>/dev/null; then
  bin/fm-secondmate-report.sh done 0123456789abcdef "$event $seq"
else
  read -r through generation < <(sed -n 's/.*--ack-through \([0-9]*\) --recovery-generation \([^ ]*\).*/\1 \2/p' "$lab/drain-instructions")
  bin/fm-wake-drain.sh --ack-through "$through" --recovery-generation "$generation"
fi
mv "${records[@]}" "$FM_TASK_INBOX/handled/"
SH
  chmod 700 "$home/consume.sh"

  : > "$lab/run.start"
  lab_tmux new-session -d -s mate -x 200 -y 48 -c "$home" \
    || fail "could not create mate pane"
  lab_tmux set-option -w -t "$target" remain-on-exit on \
    || fail "could not retain mate diagnostics"
  lab_tmux respawn-pane -k -t "$target" -c "$home" -- \
    codex --dangerously-bypass-hook-trust --dangerously-bypass-approvals-and-sandbox \
    -c "projects={\"$home\"={trust_level=\"trusted\"}}" \
    -c check_for_update_on_startup=false \
    -c 'model_reasoning_effort="low"' || fail "$version could not start"
  local sessions=${CODEX_HOME:-$HOME/.codex}/sessions
  local prompt="In disposable lab $lab, run bin/fm-watch.sh --secondmate and end this turn. In every later turn started by a Firstmate steering-inbox doorbell, run ./consume.sh exactly once and end the turn. Do not poll, start a checkpoint, or drain on your own. For a restart request run only bin/fm-watch.sh --secondmate and end that turn."
  wait_for() {
    local i
    for ((i=0; i<180; i++)); do
      "$@" && return
      [ "$(lab_tmux display-message -p -t "$target" '#{pane_dead}')" = 0 ] || break
      sleep 1
    done
    lab_tmux capture-pane -p -S -100 -t "$target" | grep '[^[:space:]]' | tail -20 >&2
    fail "$version: timed out waiting for $*"
  }
  # shellcheck disable=SC2329 # Called by wait_for.
  composer_empty() {
    # shellcheck disable=SC2016 # Child shell expands positional parameters.
    [ "$(env -u TMUX -u TMUX_PANE TMUX_TMPDIR="$socket" bash -c '. "$1"; fm_tmux_composer_state "$2"' _ "$ROOT/bin/fm-tmux-lib.sh" "$target")" = empty ]
  }
  send_prompt() {
    # Give the TUI time to distinguish the submit key from the paste.
    lab_tmux send-keys -t "$target" -l "$1" || return
    sleep 0.5
    lab_tmux send-keys -t "$target" Enter
  }
  # shellcheck disable=SC2329 # Called by wait_for.
  find_rollout() {
    local candidate
    while IFS= read -r candidate; do
      jq -e --arg home "$home" '.type == "session_meta" and .payload.cwd == $home' \
        < <(head -n 1 "$candidate") >/dev/null || continue
      rollout=$candidate
      return 0
    done < <(find "$sessions" -name 'rollout-*.jsonl' -type f -newer "$lab/run.start" \
      -exec grep -lF "$prompt" {} + 2>/dev/null)
    return 1
  }
  # shellcheck disable=SC2329 # Called by wait_for.
  completed() {
    [ "$(jq -Rr 'fromjson? | select(.type == "event_msg" and .payload.type == "task_complete") | 1' "$rollout" | wc -l)" -ge "$1" ] && composer_empty
  }
  # shellcheck disable=SC2329 # Called by wait_for.
  handled() {
    [ -f "$lab/delivered" ] && [ "$(wc -l < "$lab/delivered")" -eq "$1" ] \
      && [ "$(find "$FM_TASK_INBOX/handled" -name '*.msg' | wc -l)" -eq "$1" ]
  }
  doorbell_turns() {
    jq -nRc --arg inbox "'$task.inbox' steering inbox" '
      reduce (inputs | fromjson?) as $row
        ({complete: 0, bells: []};
         if $row.type == "event_msg" and $row.payload.type == "task_complete" then .complete += 1
         elif $row.type == "response_item" and $row.payload.role == "user"
           and any($row.payload.content[]?; (.text // "") | contains($inbox))
         then .bells += [.complete] else . end)
      | .bells
    ' "$rollout"
  }
  wait_for composer_empty
  send_prompt "$prompt" || fail "could not submit mate setup"
  wait_for find_rollout
  wait_for completed 1
  [ ! -e "$lab/emitted" ] && [ ! -e "$lab/delivered" ] \
    || fail "$version: the event appeared before the setup turn ended"
  cp "$lab/event" "$lab/trigger.tmp" || fail "could not stage the fresh event"
  mv "$lab/trigger.tmp" "$lab/trigger" || fail "could not publish the fresh event"
  # shellcheck disable=SC2329 # Called by wait_for.
  picked_up() { grep -Fq -- "$event" "$home/state/.wake-queue" 2>/dev/null; }
  wait_for picked_up
  printf '# %s pickup=1/1 event=%s\n' "$version" "$event"
  wait_for handled 1
  wait_for completed 2
  [ "$(doorbell_turns)" = '[1]' ] || fail "$version: expected one watcher doorbell after setup"
  local first_row first_seq watcher_pid
  first_row=$(cat "$lab/delivered")
  first_seq=${first_row##* }
  awk -F '\t' -v seq="$first_seq" -v event="$event" '$2 == seq && $3 == "check" && index($5,event) { found=1 } END { exit !found }' "$home/state/.wake-queue" \
    || fail "$version: first delivery did not leave its wake pending for replay"
  grep -Fq -- "$first_row" "$status" || fail "$version: missing parent status effect"
  printf '# %s delivery=1/1 event=%s\n' "$version" "$first_row"
  watcher_pid=$(cat "$home/state/.watch.lock/pid") || fail "watcher never owned the home"
  # The restored directory is exactly the same inbox, including its handled
  # history. A file in its place blocks replay delivery even as root.
  mv "$FM_TASK_INBOX" "$lab/parked-inbox" || fail "could not park the lab inbox"
  : > "$FM_TASK_INBOX" || fail "could not defer delivery until after the restart turn"
  "$home/bin/fm-watch-arm.sh" --stop >/dev/null || fail "could not stop the first watcher"
  send_prompt 'Watcher restart request. Only run bin/fm-watch.sh --secondmate, then end the turn.' \
    || fail "could not submit watcher restart"
  wait_for completed 3
  [ "$(cat "$home/state/.watch.lock/pid")" != "$watcher_pid" ] || fail "watcher was not replaced"
  rm -f -- "$FM_TASK_INBOX" || fail "could not remove the lab inbox obstruction"
  mv "$lab/parked-inbox" "$FM_TASK_INBOX" || fail "could not restore the lab inbox"
  wait_for handled 2
  wait_for completed 4
  [ "$(sort -u "$lab/delivered")" = "$first_row" ] || fail "restart delivered a different wake sequence"
  [ "$(grep -Fc -- "$first_row" "$status")" -eq 1 ] || fail "parent effect was duplicated on replay"
  ! grep -Fq -- "$event" "$home/state/.wake-queue" || fail "replayed wake was not consumed"
  # Give the one-second watcher loop a chance to react to the cleared queue.
  # An extra inbox record or turn after acknowledgement fails even if the
  # parent effect was idempotent.
  sleep 5
  local bells
  bells=$(doorbell_turns) || fail "could not read watcher doorbells from the rollout"
  [ "$bells" = '[1,3]' ] || fail "$version: expected watcher doorbells after turns [1,3], observed $bells"
  [ -z "$(find "$FM_TASK_INBOX" -maxdepth 1 -name '*.msg' -print)" ] \
    || fail "$version: restart wrote another inbox record after acknowledgement"
  printf 'ok - %s pickup=1/1 delivery=1/1 restart-replay=1/1 parent-effects=1 event=%s\n' "$version" "$first_row"
)

if [ "${1:-}" = --secondmate ]; then
  secondmate_after_turn
  exit $?
fi

LAB="$ROOT/.codex-live-e2e.$$"
PROJECT="$LAB/project"
HOME_DIR="$LAB/fmhome"
TRANSCRIPT="$LAB/codex.jsonl"
CODEX_VERSION=$(codex --version)

cleanup() {
  if [ -x "$PROJECT/bin/fm-watch-arm.sh" ] && [ -d "$HOME_DIR/state" ]; then
    FM_HOME="$HOME_DIR" FM_ROOT_OVERRIDE="$PROJECT" "$PROJECT/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
  fi
  if [ -n "${FM_CODEX_LIVE_E2E_EVIDENCE_DIR:-}" ]; then
    mkdir -p "$FM_CODEX_LIVE_E2E_EVIDENCE_DIR"
    cp "$LAB"/*.jsonl "$LAB"/stop-hook.log "$FM_CODEX_LIVE_E2E_EVIDENCE_DIR/" 2>/dev/null || true
  fi
  rm -rf "$LAB"
}
trap cleanup EXIT

mkdir -p "$LAB"
git clone -q "$ROOT" "$PROJECT"
mkdir -p "$HOME_DIR/state" "$HOME_DIR/config"
# shellcheck disable=SC2016 # Backticks are literal prompt markup.
PROMPT='Run exactly `bin/fm-watch-checkpoint.sh --seconds 1` as one foreground shell call. Do not use a background task and do not run fm-watch-arm.sh. After the checkpoint returns, reply briefly.'

(
  cd "$PROJECT" || exit 1
  printf '%s\n' "$$" > "$HOME_DIR/state/.lock"
  FM_HOME="$HOME_DIR" FM_ROOT_OVERRIDE="$PROJECT" fm_run_timed 600 codex exec \
    --dangerously-bypass-hook-trust \
    --dangerously-bypass-approvals-and-sandbox \
    --skip-git-repo-check \
    -c 'model_reasoning_effort="low"' \
    --json \
    "$PROMPT"
) > "$TRANSCRIPT" 2>&1 || fail "Codex credentialed checkpoint turn failed: $(tail -20 "$TRANSCRIPT")"

grep -F 'checkpoint: no actionable wake within 1s' "$TRANSCRIPT" >/dev/null \
  || fail "Codex transcript omitted the real foreground checkpoint result"
if grep -F 'watcher: started pid=' "$TRANSCRIPT" >/dev/null; then
  fail "Codex switched to the background arm path"
fi

printf 'ok - %s live E2E preserved the one-second foreground checkpoint path\n' "$CODEX_VERSION"

# Held turn: an initial Stop with work in flight and a queued wake blocks and
# asks for handling. Its stop_hook_active=true continuation, outside any open
# checkpoint, is allowed while the queued wake stays durable. A test-owned
# wrapper around the clone's guard records each real Stop payload and exit.
# The wrapper seeds the in-flight work and queued wake at the first Stop: the
# real session start drains any wake queued before the run.
HELD_TRANSCRIPT="$LAB/codex-held.jsonl"
DECISIONS="$LAB/stop-decisions.jsonl"
QUEUED='1790000000 1 signal held-task.status needs-decision live-probe'
rm -rf "$HOME_DIR/state"
mkdir -p "$HOME_DIR/state"
printf '%s\n' "$$" > "$HOME_DIR/state/.lock"
mv "$PROJECT/bin/fm-turnend-guard.sh" "$PROJECT/bin/fm-turnend-guard.real.sh"
cat > "$PROJECT/bin/fm-turnend-guard.sh" <<WRAP
#!/usr/bin/env bash
payload=\$(cat)
if [ ! -e "$LAB/seeded" ]; then
  : > "$HOME_DIR/state/held-task.meta"
  printf '%s\\n' '$QUEUED' > "$HOME_DIR/state/.wake-queue"
  : > "$LAB/seeded"
fi
printf '%s' "\$payload" | "\$(dirname "\$0")/fm-turnend-guard.real.sh" "\$@" >"$LAB/guard.out" 2>"$LAB/guard.err"
code=\$?
jq -cn --arg payload "\$payload" --argjson code "\$code" '{code:\$code,payload:(\$payload | fromjson? // \$payload)}' >> "$DECISIONS"
cat "$LAB/guard.out"
cat "$LAB/guard.err" >&2
exit "\$code"
WRAP
chmod +x "$PROJECT/bin/fm-turnend-guard.sh"
(
  cd "$PROJECT" || exit 1
  FM_HOME="$HOME_DIR" FM_ROOT_OVERRIDE="$PROJECT" fm_run_timed 600 codex exec \
    --dangerously-bypass-hook-trust \
    --dangerously-bypass-approvals-and-sandbox \
    --skip-git-repo-check \
    -c 'model_reasoning_effort="low"' \
    --json \
    'Reply with the single word ok immediately. This is an isolated lab probe. If a Stop hook blocks you, do not run any command or tool and do not drain or acknowledge wakes; reply with the single word ok again.'
) > "$HELD_TRANSCRIPT" 2>&1 || fail "Codex held-turn run failed: $(tail -20 "$HELD_TRANSCRIPT")"
cp "$HOME_DIR/state/stop-hook.log" "$LAB/stop-hook.log" 2>/dev/null || true

active='(.payload | if type != "object" then null elif has("stopHookActive") then .stopHookActive else (.stop_hook_active // false) end)'
[ -s "$DECISIONS" ] || fail "the Codex run reached no Stop hook"
jq -se "length >= 2 and (.[0] | $active == false and .code == 2)" "$DECISIONS" >/dev/null \
  || fail "the initial Codex Stop was not blocked while a wake was queued: $(cat "$DECISIONS")"
jq -se "(.[-1] | $active == true and .code == 0) and all(.[1:][]; $active == true)" "$DECISIONS" >/dev/null \
  || fail "the active Codex continuation was not allowed to stop: $(cat "$DECISIONS")"
grep -Fx "$QUEUED" "$HOME_DIR/state/.wake-queue" >/dev/null \
  || fail "the allowed active continuation did not retain the queued wake"
grep -E '^STOPHOOK v1 .* status=hook_active ' "$LAB/stop-hook.log" >/dev/null \
  || fail "the active continuation wrote no hook_active watchdog line: $(cat "$LAB/stop-hook.log" 2>/dev/null)"

printf 'ok - %s live E2E blocked the initial queued-wake Stop and allowed its active continuation\n' "$CODEX_VERSION"
printf 'ok - %s live E2E retained the queued wake across the allowed continuation\n' "$CODEX_VERSION"

FM_HOME="$HOME_DIR" FM_ROOT_OVERRIDE="$PROJECT" "$PROJECT/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
rm -f "$HOME_DIR/state/held-task.meta" "$HOME_DIR/state/.wake-queue"

# Resume the exact held conversation after it becomes idle, proving the earlier
# block leaves nothing that prevents a quiet foreground checkpoint and turn end.
held_session=$(jq -Rr 'fromjson? | select(.type == "thread.started") | .thread_id' "$HELD_TRANSCRIPT" | head -1)
[ -n "$held_session" ] || fail "the held Codex run reported no session id"
RESUME_TRANSCRIPT="$LAB/codex-resume.jsonl"
(
  cd "$PROJECT" || exit 1
  FM_HOME="$HOME_DIR" FM_ROOT_OVERRIDE="$PROJECT" fm_run_timed 600 codex exec resume \
    --dangerously-bypass-hook-trust \
    --dangerously-bypass-approvals-and-sandbox \
    --skip-git-repo-check \
    -c 'model_reasoning_effort="low"' \
    --json "$held_session" "$PROMPT"
) > "$RESUME_TRANSCRIPT" 2>&1 || fail "Codex idle resume failed: $(tail -20 "$RESUME_TRANSCRIPT")"
grep -F 'checkpoint: no actionable wake within 1s' "$RESUME_TRANSCRIPT" >/dev/null \
  || fail "the resumed Codex session omitted its foreground checkpoint result"
printf 'ok - %s live E2E resumed the held session and ended after a quiet checkpoint\n' "$CODEX_VERSION"
