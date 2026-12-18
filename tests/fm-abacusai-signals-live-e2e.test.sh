#!/usr/bin/env bash
# Credentialed Abacus AI CLI worker guard. Opt in with FM_ABACUSAI_SIGNALS_LIVE=1
# and name a model in FM_ABACUSAI_MODEL by the display name abacusai's status
# line shows. Runs the real fm-spawn launch, including its launch gate, and the
# real Firstmate control plane for the interrupt and exit.
#
# FM_ABACUSAI_BACKEND picks the backend: tmux (the default) or herdr.
# - tmux: a private tmux server. The spawn's own endpoint calls go to a fixture
#   that starts the staged launch in that server and reads its screen back.
# - herdr: a named fm-lab- Herdr session from bin/fm-herdr-lab.sh, selected the
#   documented way (config/backend plus HERDR_SESSION). Every Herdr call, the
#   spawn's included, runs through the helper's `run`, so nothing reaches
#   another session, and the helper's teardown removes the session on exit.
#   abacusai is not in Herdr's detection manifest, so this mode also proves the
#   adapter's self-registration: the pane reads as a live agent, then dead once
#   the agent exits.
#
# The run uses the caller's own abacusai login and spends a few small prompts;
# the caller's environment, HOME included, is kept for every abacusai process,
# because a scrubbed environment is not verified safe for the abacusai login.
# ~/.abacusai/trusted-workspaces.json must stay untouched.
set -u
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
BACKEND=${FM_ABACUSAI_BACKEND:-tmux}
case "$BACKEND" in
  tmux | herdr) ;;
  *) printf 'not ok - FM_ABACUSAI_BACKEND must be tmux or herdr, not %s\n' "$BACKEND" >&2; exit 1 ;;
esac
fm_live_gate opt-in FM_ABACUSAI_SIGNALS_LIVE abacusai "$BACKEND" jq
[ -n "${FM_ABACUSAI_MODEL:-}" ] || fail 'FM_ABACUSAI_MODEL must name a model by its status-line display name'
REAL_HOME=$HOME
REAL_PATH=$PATH
AB_VERSION=$(ABACUS_AUTO_UPDATE=off abacusai --version 2>/dev/null | sed -n 's/^Abacus\.AI CLI version //p' | head -n 1)
VERSION="abacusai ${AB_VERSION:-of unknown version} on $BACKEND"
TRUST_FILE="$HOME/.abacusai/trusted-workspaces.json"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/ab.XXXXXX")
LAB=$(cd "$LAB" && pwd -P)
LAB_SESSION=
LAB_PROVISIONED=0
REAL_TMUX=
SOCKET=
cleanup() {
  local status=$?
  trap - EXIT
  if [ -n "$SOCKET" ]; then
    "$REAL_TMUX" -S "$SOCKET" kill-server >/dev/null 2>&1 || true
  fi
  if [ "$LAB_PROVISIONED" = 1 ]; then
    env PATH="$REAL_PATH" HOME="$REAL_HOME" "$HERDR_LAB_HELPER" teardown "$LAB_SESSION" || {
      printf 'not ok - could not tear down the Herdr lab session %s\n' "$LAB_SESSION" >&2
      status=1
    }
  fi
  chmod -R u+w "$LAB" >/dev/null 2>&1 || true
  rm -rf "$LAB"
  exit "$status"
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
fakebin=$(make_spawn_fakebin "$LAB/fake" claude)
mkdir -p "$LAB/bin"

if [ "$BACKEND" = tmux ]; then
  REAL_TMUX=$(command -v tmux)
  SOCKET="$LAB/tmux.sock"
  case "$SOCKET" in "$PWD"/*) SOCKET=${SOCKET#"$PWD"/} ;; esac
  # The spawn fixture: send-keys go to the ordinary stub, which logs the staged
  # launch; the first one starts that launch in this guard's own tmux server,
  # in the window the task record names (firstmate:fm-<id>), with the caller's
  # HOME and PATH, and every capture reads that real pane back.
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
  # Every later backend call reaches this guard's own server only.
  printf '#!/bin/sh\nexec "%s" -S "%s" "$@"\n' "$REAL_TMUX" "$SOCKET" > "$LAB/bin/tmux"
  chmod +x "$LAB/bin/tmux"
else
  HERDR_LAB_HELPER=${HERDR_LAB_HELPER:-$ROOT/bin/fm-herdr-lab.sh}
  # A pane identity inherited from the caller's own Herdr would place the
  # worker beside it; the lab server's environment becomes every lab pane's,
  # so this guard's own Firstmate task identity stays out of it too.
  unset HERDR_ENV HERDR_PANE_ID HERDR_TAB_ID HERDR_WORKSPACE_ID HERDR_SOCKET_PATH HERDR_SESSION
  unset FM_HOME FM_TASK_ID FM_TASK_INBOX FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
  LAB_SESSION=$("$HERDR_LAB_HELPER" name abacusai-live) || fail 'could not name a Herdr lab session'
  LAB_PROVISIONED=1
  "$HERDR_LAB_HELPER" provision "$LAB_SESSION" > "$LAB/provision.log" 2>&1 \
    || fail "could not provision the Herdr lab session: $(cat "$LAB/provision.log")"
  # Every Herdr call, the spawn's own included, goes through the lab helper,
  # which supplies the lab session; a call naming any other session is
  # refused. The caller's HOME locates the lab server even under the spawn
  # helper's throwaway HOME.
  cat > "$LAB/bin/herdr" <<SH
#!/usr/bin/env bash
args=("\$@")
n=\${#args[@]}
if [ "\$n" -ge 2 ] && [ "\${args[n-2]}" = --session ]; then
  [ "\${args[n-1]}" = '$LAB_SESSION' ] || { echo "guard: refusing Herdr session \${args[n-1]}" >&2; exit 1; }
  unset 'args[n-1]' 'args[n-2]'
fi
if [ "\${args[0]:-}" = --version ]; then
  env HOME='$REAL_HOME' PATH='$REAL_PATH' '$HERDR_LAB_HELPER' run '$LAB_SESSION' status --json | jq -r '"herdr " + .client.version'
  exit
fi
exec env HOME='$REAL_HOME' PATH='$REAL_PATH' '$HERDR_LAB_HELPER' run '$LAB_SESSION' "\${args[@]}"
SH
  chmod +x "$LAB/bin/herdr"
  cp "$LAB/bin/herdr" "$fakebin/herdr"
  # A Herdr spawn leases its task copy from Treehouse; this stub hands out the
  # scratch worktree the guard built and never touches a real pool.
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" != --root ] || shift 2
case "${1:-}" in get) printf '%s\n' "$FM_LIVE_WT" ;; esac
exit 0
SH
  chmod +x "$fakebin/treehouse"
  printf 'herdr\n' > "$H/config/backend"
  export HERDR_SESSION="$LAB_SESSION"
  VERSION="$VERSION $("$LAB/bin/herdr" --version)"
fi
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
target_of() { sed -n 's/^window=//p' "$H/state/$1.meta" | head -n 1; }
screen_text() {  # <id>
  if [ "$BACKEND" = tmux ]; then
    "$REAL_TMUX" -S "$SOCKET" capture-pane -p -t "firstmate:fm-$1"
  else
    fm_backend_visible_capture herdr "$(target_of "$1")"
  fi
}
lab_panes() { "$LAB/bin/herdr" pane list | jq -r '.result.panes[]?.pane_id' | sort; }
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
grep -q "^abacusai_version=$AB_VERSION$" "$H/state/$ID.meta" || fail "version not recorded: $(grep abacusai_version "$H/state/$ID.meta")"
recorded_backend=$(sed -n 's/^backend=//p' "$H/state/$ID.meta" | head -n 1)
[ "${recorded_backend:-tmux}" = "$BACKEND" ] || fail "the task ran on ${recorded_backend:-tmux}, not $BACKEND"
T=$(target_of "$ID")
[ -n "$T" ] || fail 'the task record names no endpoint'
if [ "$BACKEND" = herdr ]; then
  # abacusai is not in Herdr's detection manifest and its SessionStart is lazy,
  # so Herdr sees no agent until the first hook; the gate waits for the brief's
  # own UserPromptSubmit, so the pane is registered by the time spawn returns.
  [ "$(fm_backend_agent_state herdr "$T")" = alive ] \
    || fail "the pane was not a registered live agent when spawn returned: $(fm_backend_agent_state herdr "$T")"
fi
wait_file "$WT/harness.txt"
[ "$(tr -d '[:space:]' < "$WT/harness.txt")" = abacusai ] || fail 'tool ancestry did not identify abacusai'
seen=0
for _ in $(seq 1 120); do
  if [ "$(fm_busy_classify "$BACKEND" "$T" abacusai "$ID" "$H/state")" = 'busy abacusai-hook' ] \
    && screen_text "$ID" | fm_busy_lines_match abacusai; then seen=1; break; fi
  sleep 0.5
done
[ "$seen" = 1 ] || fail 'no semantic and rendered busy while the foreground command ran'
if [ "$BACKEND" = herdr ]; then
  # Self-registration: the hooks report the pane as an abacusai agent.
  agent=$("$LAB/bin/herdr" agent get "${T#*:}" 2>/dev/null | jq -r '.result.agent.agent // .result.agent // empty' 2>/dev/null)
  [ "$agent" = abacusai ] || fail "Herdr did not register the pane as abacusai: $("$LAB/bin/herdr" agent get "${T#*:}" 2>&1)"
  [ "$(fm_backend_agent_state herdr "$T")" = alive ] || fail "Herdr liveness did not read the running worker as alive: $(fm_backend_agent_state herdr "$T")"
fi
pass "$VERSION: gated launch, pinned model, positional brief readiness, identity, and busy hooks"

# 2. The interrupt fires no hook; fm-control settles the record from the
#    version-pinned screen read.
export PATH="$LAB/bin:$PATH" FM_HOME="$H"
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
"$ROOT/bin/fm-control.sh" "$ID" interrupt > "$LAB/interrupt.log" 2>&1 || fail "interrupt failed: $(cat "$LAB/interrupt.log")"
grep -q 'screen=idle' "$LAB/interrupt.log" || fail "the screen read did not prove the turn ended: $(cat "$LAB/interrupt.log")"
[ "$(fm_busy_classify "$BACKEND" "$T" abacusai "$ID" "$H/state")" = 'idle abacusai-screen' ] || fail 'the interrupted turn stayed busy'
screen_text "$ID" | grep -q 'Interrupted by user' || fail 'one Escape did not cancel the running turn'
[ ! -e "$WT/answer.txt" ] || fail 'the interrupted turn kept working'
pass "$VERSION: one Escape cancels the turn and the pinned screen read closes the record"

# 3. fm-control exit types /exit into the proven-empty composer, proves the
#    agent gone, and retires the incarnation's busy wiring.
#    The read names the recorded harness, as fm-control does, so the abacusai
#    titled top rule on Herdr is read as the composer's.
composer=$(FM_COMPOSER_HARNESS=abacusai fm_backend_composer_state "$BACKEND" "$T")
[ "$composer" = empty ] || fail "the idle composer was not proven empty: $composer"
"$ROOT/bin/fm-control.sh" "$ID" exit > "$LAB/exit.log" 2>&1 || fail "exit failed: $(cat "$LAB/exit.log")"
[ "$(fm_backend_agent_state "$BACKEND" "$T")" = dead ] || fail "/exit did not return to the shell: $(fm_backend_agent_state "$BACKEND" "$T")"
screen_text "$ID" | grep -q 'abacusai --resume ' || fail 'the exit summary did not print a resume command'
[ ! -e "$H/state/$ID.busy-state" ] || fail "exit left the busy record: $(cat "$H/state/$ID.busy-state")"
pass "$VERSION: fm-control exit stops the agent and retires its busy record"

# 3b. fm-control relaunch starts a replacement from the brief in the same
#     endpoint; it then finishes its turn with nobody watching, and the Stop
#     hook alone settles the record and raises the turn-ended notification.
rm -f "$WT/harness.txt" "$WT/answer.txt" "$H/state/$ID.turn-ended"
gen_before=$(sed -n 's/^busy_gen=//p' "$H/state/$ID.meta")
"$ROOT/bin/fm-control.sh" "$ID" relaunch --note 'The first run was stopped for verification; start the brief again from the top.' \
  > "$LAB/relaunch.log" 2>&1 || fail "relaunch failed: $(cat "$LAB/relaunch.log")"
[ "$(target_of "$ID")" = "$T" ] || fail "relaunch moved the endpoint: $(target_of "$ID")"
gen_after=$(sed -n 's/^busy_gen=//p' "$H/state/$ID.meta")
[ -n "$gen_after" ] && [ "$gen_after" != "$gen_before" ] || fail 'relaunch did not arm a fresh busy generation'
grep -q "^abacusai_version=$AB_VERSION$" "$H/state/$ID.meta" || fail 'relaunch lost the recorded version'
[ "$(fm_backend_agent_state "$BACKEND" "$T")" = alive ] || fail "the replacement is not alive: $(fm_backend_agent_state "$BACKEND" "$T")"
wait_file "$WT/harness.txt"
: > "$LAB/release"
wait_file "$WT/answer.txt"
for _ in $(seq 1 60); do [ -e "$H/state/$ID.turn-ended" ] && break; sleep 0.5; done
[ -e "$H/state/$ID.turn-ended" ] || fail 'the unobserved finish raised no turn-ended notification'
[ "$(fm_busy_classify "$BACKEND" "$T" abacusai "$ID" "$H/state")" = 'idle abacusai-hook' ] \
  || fail "the unobserved finish did not settle the record: $(fm_busy_classify "$BACKEND" "$T" abacusai "$ID" "$H/state")"
"$ROOT/bin/fm-control.sh" "$ID" exit > "$LAB/exit2.log" 2>&1 || fail "exit after relaunch failed: $(cat "$LAB/exit2.log")"
[ "$(fm_backend_agent_state "$BACKEND" "$T")" = dead ] || fail 'the replacement did not stop'
pass "$VERSION: fm-control relaunch restarts from the brief, and an unobserved finish settles idle"

# 4. An unknown model name falls back silently in abacusai; the gate refuses
#    and closes the endpoint it opened.
panes_before=$( [ "$BACKEND" = herdr ] && lab_panes)
WT2="$LAB/wt2"
fm_git_worktree "$LAB/project2" "$WT2" ab-fallback
if live_spawn ab-fallback "$WT2" "$LAB/project2" "no-such-model-$$" 'Runtime verification only. Reply with the single word ok.' > "$LAB/fallback.log" 2>&1
then fail 'a router fallback launch was accepted'; fi
grep -q 'fell back to its default router' "$LAB/fallback.log" || fail "wrong fallback refusal: $(cat "$LAB/fallback.log")"
if [ "$BACKEND" = herdr ]; then
  [ "$(lab_panes)" = "$panes_before" ] || fail "the refused launch left a Herdr pane: $(lab_panes | tr '\n' ' ')"
fi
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
if [ "$BACKEND" = herdr ]; then
  [ "$(lab_panes)" = "$panes_before" ] || fail "the refused launch left a Herdr pane: $(lab_panes | tr '\n' ' ')"
fi
pass "$VERSION: the workspace-trust dialog fails the launch and is never answered"
