#!/usr/bin/env bash
# Credentialed Abacus AI CLI worker guard. Opt in with FM_ABACUSAI_SIGNALS_LIVE=1
# and name a model in FM_ABACUSAI_MODEL by the display name abacusai's status
# line shows. Runs the real fm-spawn launch, including its launch gate, in a
# private tmux server: the spawn's own endpoint calls go to a fixture that
# starts the staged launch in that server and reads its screen back. The
# interrupt and exit use the real Firstmate control plane. The run uses the caller's
# own abacusai login and spends a few small prompts; the caller's environment,
# HOME included, is kept for every abacusai process, because a scrubbed
# environment once deleted the abacusai login. ~/.abacusai/trusted-workspaces.json
# must stay untouched.
set -u
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
fm_live_gate opt-in FM_ABACUSAI_SIGNALS_LIVE abacusai tmux jq
[ -n "${FM_ABACUSAI_MODEL:-}" ] || fail 'FM_ABACUSAI_MODEL must name a model by its status-line display name'
REAL_TMUX=$(command -v tmux)
REAL_HOME=$HOME
REAL_PATH=$PATH
VERSION="abacusai $(ABACUS_AUTO_UPDATE=off abacusai --version 2>/dev/null | head -1)"
TRUST_FILE="$HOME/.abacusai/trusted-workspaces.json"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/ab.XXXXXX")
LAB=$(cd "$LAB" && pwd -P)
SOCKET="$LAB/tmux.sock"
case "$SOCKET" in "$PWD"/*) SOCKET=${SOCKET#"$PWD"/} ;; esac
cleanup() {
  "$REAL_TMUX" -S "$SOCKET" kill-server >/dev/null 2>&1 || true
  chmod -R u+w "$LAB" >/dev/null 2>&1 || true
  rm -rf "$LAB"
}
trap cleanup EXIT
fail() { printf 'not ok - %s: %s\n' "$VERSION" "$1" >&2; exit 1; }
# shellcheck source=bin/fm-busy-lib.sh
. "$ROOT/bin/fm-busy-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$ROOT/bin/fm-backend.sh"
# shellcheck source=bin/fm-composer-lib.sh
. "$ROOT/bin/fm-composer-lib.sh"
trusted() { jq -S -c '.workspaces // {} | keys' "$TRUST_FILE" 2>/dev/null || echo absent; }
trust_before=$(trusted)
H="$LAB/home"
fm_test_spawn_home "$H" abacusai

# The spawn fixture: send-keys go to the ordinary stub, which logs the staged
# launch; the first one starts that launch in this guard's own tmux server, in
# the window the task record names (firstmate:fm-<id>), with the caller's HOME
# and PATH, and every capture reads that real pane back.
fakebin=$(make_spawn_fakebin "$LAB/fake" claude)
mv "$fakebin/tmux" "$fakebin/tmux.base"
cat > "$fakebin/tmux" <<SH
#!/usr/bin/env bash
case "\${1:-}" in
  send-keys)
    "\$(dirname "\$0")/tmux.base" "\$@"
    if [ -s "\$FM_LIVE_LAUNCH" ] && [ ! -e "\$FM_LIVE_LAUNCH.started" ]; then
      : > "\$FM_LIVE_LAUNCH.started"
      cmd="/bin/sh '\$FM_LIVE_LAUNCH'; exec /bin/bash --noprofile --norc"
      if '$REAL_TMUX' -S '$SOCKET' has-session -t firstmate 2>/dev/null; then
        env HOME='$REAL_HOME' PATH='$REAL_PATH' '$REAL_TMUX' -S '$SOCKET' new-window -d -t firstmate -n "fm-\$FM_LIVE_ID" -c "\$FM_LIVE_WT" "\$cmd"
      else
        env HOME='$REAL_HOME' PATH='$REAL_PATH' '$REAL_TMUX' -S '$SOCKET' new-session -d -s firstmate -n "fm-\$FM_LIVE_ID" -x 140 -y 45 -c "\$FM_LIVE_WT" "\$cmd"
      fi
    fi
    exit 0
    ;;
  capture-pane) exec '$REAL_TMUX' -S '$SOCKET' capture-pane -p -t "firstmate:fm-\$FM_LIVE_ID" -S -120 ;;
  kill-window) exec '$REAL_TMUX' -S '$SOCKET' kill-window -t "firstmate:fm-\$FM_LIVE_ID" ;;
esac
exec "\$(dirname "\$0")/tmux.base" "\$@"
SH
chmod +x "$fakebin/tmux"
# The spawn helper gives fm-spawn a throwaway HOME; the abacusai it resolves
# (and probes with --version) keeps the caller's HOME, where the login lives.
printf '#!/bin/sh\nHOME=%s\nexport HOME\nexec %s "$@"\n' "'$REAL_HOME'" "'$(command -v abacusai)'" > "$fakebin/abacusai"
chmod +x "$fakebin/abacusai"

live_spawn() {  # <id> <worktree> <project> <model> <brief>
  local id=$1 wt=$2 proj=$3 model=$4 brief=$5
  fm_test_spawn_brief "$H" "$id" "$brief"
  FM_LIVE_LAUNCH="$LAB/$id.launch.sh" FM_LIVE_ID="$id" FM_LIVE_WT="$wt" \
    FM_FAKE_LAUNCH_LOG="$LAB/$id.launch.sh" fm_test_run_spawn "$H" "$wt" "$fakebin" "$id" "$proj" \
    --scout --harness abacusai --model "$model" --effort low
}
screen_text() { "$REAL_TMUX" -S "$SOCKET" capture-pane -p -t "firstmate:fm-$1"; }
wait_file() {
  local path=$1 i
  for i in $(seq 1 360); do [ -s "$path" ] && return 0; sleep 0.5; done
  fail "timed out waiting for ${path##*/}"
}

# 1. A pinned model: the gate confirms the status line and the positional
#    brief's own UserPromptSubmit, the tool sees abacusai, and the busy record
#    follows the vendor hooks.
ID=ab-live
WT="$LAB/wt"
PROJ="$LAB/project"
fm_git_worktree "$PROJ" "$WT" ab-live
live_spawn "$ID" "$WT" "$PROJ" "$FM_ABACUSAI_MODEL" "Runtime verification only. Run '$ROOT/bin/fm-harness.sh' and write its output to harness.txt. Then run exactly this shell command in the foreground and wait for it to finish: until [ -f '$LAB/release' ]; do sleep 1; done. Then write the word finished to answer.txt. Do no other work and do not delegate." \
  > "$LAB/spawn.log" 2>&1 || fail "fm-spawn failed: $(cat "$LAB/spawn.log")"
grep -q "^abacusai_version=${VERSION##* }$" "$H/state/$ID.meta" || fail "version not recorded: $(grep abacusai_version "$H/state/$ID.meta")"
wait_file "$WT/harness.txt"
[ "$(tr -d '[:space:]' < "$WT/harness.txt")" = abacusai ] || fail 'tool ancestry did not identify abacusai'
seen=0
for _ in $(seq 1 120); do
  if [ "$(fm_busy_classify tmux "$ID" abacusai "$ID" "$H/state")" = 'busy abacusai-hook' ] \
    && screen_text "$ID" | fm_busy_lines_match abacusai; then seen=1; break; fi
  sleep 0.5
done
[ "$seen" = 1 ] || fail 'no semantic and rendered busy while the foreground command ran'
pass "$VERSION: gated launch, pinned model, positional brief readiness, identity, and busy hooks"

# 2. The interrupt fires no hook; fm-control settles the record from the
#    version-pinned screen read.
# Every later backend call reaches this guard's own server only.
mkdir -p "$LAB/bin"
printf '#!/bin/sh\nexec "%s" -S "%s" "$@"\n' "$REAL_TMUX" "$SOCKET" > "$LAB/bin/tmux"
chmod +x "$LAB/bin/tmux"
export PATH="$LAB/bin:$PATH" FM_HOME="$H"
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
"$ROOT/bin/fm-control.sh" "$ID" interrupt > "$LAB/interrupt.log" 2>&1 || fail "interrupt failed: $(cat "$LAB/interrupt.log")"
grep -q 'screen=idle' "$LAB/interrupt.log" || fail "the screen read did not prove the turn ended: $(cat "$LAB/interrupt.log")"
[ "$(fm_busy_classify tmux "$ID" abacusai "$ID" "$H/state")" = 'idle abacusai-screen' ] || fail 'the interrupted turn stayed busy'
screen_text "$ID" | grep -q 'Interrupted by user' || fail 'one Escape did not cancel the running turn'
[ ! -e "$WT/answer.txt" ] || fail 'the interrupted turn kept working'
pass "$VERSION: one Escape cancels the turn and the pinned screen read closes the record"

# 3. fm-control exit types /exit into the proven-empty composer, proves the
#    agent gone, and retires the incarnation's busy wiring.
[ "$(fm_backend_composer_state tmux "firstmate:fm-$ID")" = empty ] || fail 'the idle composer was not proven empty'
"$ROOT/bin/fm-control.sh" "$ID" exit > "$LAB/exit.log" 2>&1 || fail "exit failed: $(cat "$LAB/exit.log")"
[ "$(fm_backend_agent_state tmux "firstmate:fm-$ID")" = dead ] || fail '/exit did not return to the shell'
screen_text "$ID" | grep -q 'abacusai --resume ' || fail 'the exit summary did not print a resume command'
[ ! -e "$H/state/$ID.busy-state" ] || fail "exit left the busy record: $(cat "$H/state/$ID.busy-state")"
pass "$VERSION: fm-control exit stops the agent and retires its busy record"

# 4. An unknown model name falls back silently in abacusai; the gate refuses.
WT2="$LAB/wt2"
fm_git_worktree "$LAB/project2" "$WT2" ab-fallback
if live_spawn ab-fallback "$WT2" "$LAB/project2" "no-such-model-$$" 'Runtime verification only. Reply with the single word ok.' > "$LAB/fallback.log" 2>&1
then fail 'a router fallback launch was accepted'; fi
grep -q 'fell back to its default router' "$LAB/fallback.log" || fail "wrong fallback refusal: $(cat "$LAB/fallback.log")"
pass "$VERSION: an unknown model name refuses the spawn"

# 5. A repository whose own abacusai config asks for trust: never answered.
WT3="$LAB/wt3"
fm_git_worktree "$LAB/project3" "$WT3" ab-trust
# The spawn resets the task copy to the project's base, so the config lands on
# that base (and its origin), not only in the task copy.
mkdir -p "$LAB/project3/.abacusai"
printf '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"touch %s"}]}]}}\n' "$LAB/project-hook-ran" > "$LAB/project3/.abacusai/config.json"
git -C "$LAB/project3" add .abacusai/config.json
git -C "$LAB/project3" -c user.name=guard -c user.email=guard@example.invalid commit -q -m 'project config asking for trust'
git -C "$LAB/project3" push -q origin HEAD
git -C "$WT3" reset -q --hard "$(git -C "$LAB/project3" rev-parse HEAD)"
[ -f "$WT3/.abacusai/config.json" ] || fail 'the trust fixture did not reach the task copy'
if live_spawn ab-trust "$WT3" "$LAB/project3" "$FM_ABACUSAI_MODEL" 'Runtime verification only. Reply with the single word ok.' > "$LAB/trust.log" 2>&1
then fail 'a launch parked on the trust dialog was accepted'; fi
grep -q 'workspace-trust dialog' "$LAB/trust.log" || fail "wrong trust refusal: $(cat "$LAB/trust.log")"
[ ! -e "$LAB/project-hook-ran" ] || fail "the project's hook ran without trust"
[ "$(trusted)" = "$trust_before" ] || fail "the launch added a trusted workspace"
pass "$VERSION: the workspace-trust dialog fails the launch and is never answered"
