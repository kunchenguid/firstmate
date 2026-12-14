#!/usr/bin/env bash
# Opt-in live proof of a Droid secondmate on the Orca route: ordinary launch,
# generation-bound readiness, three distinct wakes (a worker turn end, a
# worker stop, and ordinary parent mail through fm-send) handled and
# acknowledged by the real mate, a further wake after acknowledgement, a
# deliberately broken delivery check, a pre-stop admission refusal, and an
# authorized cutover whose replacement never acknowledges its hooks.
#
# It owns everything it touches: a fresh lab directory, its own Orca runtime
# (isolated ORCA_USER_DATA_PATH and port), a clone of this checkout as the
# parent home, a worktree of that clone as the mate home, and a private tmux
# socket for fixture crew. It never reads or changes another Orca profile.
# Run it inside a sandbox whose HOME carries the signed-in Droid profile:
#   FM_DROID_SECONDMATE_ORCA=1 bash tests/fm-droid-secondmate-orca-live-e2e.test.sh
# Live mode spends exactly three short model turns on FM_DROID_LIVE_MODEL
# (default kimi-k3.1-pro): the launch turn, one turn for the three events,
# and one turn for the continuity event; every other phase uses the stand-in
# in tests/fixtures/droid/lab-stand-in.sh. FM_DROID_SECONDMATE_ORCA_STANDIN=1
# replaces Droid with that stand-in throughout for a zero-spend rehearsal.
# FM_DROID_SECONDMATE_ORCA_RECEIPTS names a directory that keeps the timeline,
# queue and ring history, and per-phase Droid usage after the run.
# FM_DROID_LIVE_CREDIT_CEILING (Factory credits, default 100000) stops the run,
# closing the Droid terminal, when this run's usage reaches it, and refuses to
# start the continuity turn when the costliest turn so far could cross it.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate opt-in FM_DROID_SECONDMATE_ORCA orca-ide droid tmux jq git python3

LAB=$(fm_test_tmproot fm-droid-secondmate-orca)
R=${FM_DROID_SECONDMATE_ORCA_RECEIPTS:-$LAB/receipts}
mkdir -p "$R" "$LAB/shim" "$LAB/standin" "$LAB/fixbin" "$LAB/orca-profile"
: > "$R/busy-history.log"
FM="$LAB/fm"
MATE="$LAB/mate"
MODEL=${FM_DROID_LIVE_MODEL:-kimi-k3.1-pro}
STANDIN=${FM_DROID_SECONDMATE_ORCA_STANDIN:-0}
CEILING=${FM_DROID_LIVE_CREDIT_CEILING:-100000}
STEP=start
SRV=
LAB_START=$(date +%s)
export ORCA_USER_DATA_PATH="$LAB/orca-profile" ORCA_INSTANCE_ID="fm-droid-secondmate-${LAB##*.}"
export FM_POLL=2 FM_STALE_ESCALATE_SECS=6 FM_CREW_RELAUNCH_MAX_ATTEMPTS=0
install -m 755 "$ROOT/tests/fixtures/droid/lab-stand-in.sh" "$LAB/standin/droid"
TMUX_SOCK="fm-droid-sm-$$"
REAL_TMUX=$(command -v tmux)
# Every tmux call, including the watcher's through PATH, reaches only this private socket.
printf '#!/bin/bash\nexec %q -L %q "$@"\n' "$REAL_TMUX" "$TMUX_SOCK" > "$LAB/shim/tmux"
chmod 755 "$LAB/shim/tmux"
lab_tmux() { "$REAL_TMUX" -L "$TMUX_SOCK" "$@"; }
ln -s "$(command -v orca-ide)" "$LAB/shim/orca"
if [ "$STANDIN" = 1 ]; then
  export PATH="$LAB/shim:$LAB/standin:$PATH" FAKE_DROID_LAUNCH_SLEEP=100
else
  export PATH="$LAB/shim:$PATH"
fi

log() { printf '%s %s\n' "$(date -u +%FT%T.%3NZ)" "$*" >> "$R/timeline.log"; }
die() { log "FAIL [$STEP] $*"; printf 'not ok - %s: %s\n' "$STEP" "$*" >&2; finish 1; }
ok() { log "PASS [$STEP] $*"; printf 'ok - %s: %s\n' "$STEP" "$*"; }
finish() {
  local rc=$1
  STEP=teardown
  touch "$R/stop"
  [ -z "${TERMINAL:-}" ] || orca terminal close --terminal "$TERMINAL" --json > "$R/terminal-close.json" 2>&1
  lab_tmux kill-server 2>/dev/null
  if [ -n "$SRV" ]; then kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null; fi
  jobs -p | xargs -r kill 2>/dev/null
  log "teardown rc=$rc"
  [ "$rc" -ne 0 ] || printf 'FM_TEST_COMPLETE\n'
  exit "$rc"
}
wait_for() {  # <seconds> <command...>
  local end=$(( $(date +%s) + $1 )); shift
  until "$@"; do
    [ "$(date +%s)" -lt "$end" ] || return 1
    [ "$(credits)" -lt "$CEILING" ] || die "credit ceiling $CEILING reached: $(usage)"
    sleep 1
  done
}
meta() { sed -n "s/^$1=//p" "$FM/state/mate.meta" 2>/dev/null; }
queue_rows() { if [ -s "$MATE/state/.wake-queue" ]; then wc -l < "$MATE/state/.wake-queue"; else echo 0; fi; }
busy() { sed -n '1p' "$FM/state/mate.busy-state" 2>/dev/null; }
prompts() { grep -c 'event=user-prompt-submit' "$R/busy-history.log" 2>/dev/null || echo 0; }
usage() {  # inclusive Droid usage of sessions created since this run started
  python3 -I -c '
import glob, json, os, sys
t = {}
for f in glob.glob(os.path.expanduser("~/.factory/sessions/*/*.settings.json")):
    if os.path.getmtime(f) < float(sys.argv[1]):
        continue
    try:
        u = json.load(open(f)).get("inclusiveTokenUsage") or {}
    except Exception:
        continue
    for k, v in u.items():
        if isinstance(v, (int, float)):
            t[k] = t.get(k, 0) + v
print(json.dumps(t, sort_keys=True))' "$LAB_START"
}
credits() { usage | jq -r '(.factoryCredits // 0) | floor'; }
agent_state() { bash -c '. "$1/bin/fm-backend.sh"; fm_backend_source tmux; fm_backend_tmux_agent_state "$2"' _ "$FM" "$1"; }
droid_process() {  # the single Droid process in the mate's Orca terminal
  bash -c '. "$1/bin/fm-droid-supervision.sh"; fm_droid_supervision_libs
    f=$(fm_backend_orca_terminal_facts "$2" incarnation) || exit 1
    IFS=$'"'"'\037'"'"' read -r _ _ _ _ pty _ _ _ <<<"$f"; fm_droid_process_identity "$pty"' _ "$FM" "$1"
}

STEP=runtime
orca-ide serve --bind 127.0.0.1 --port "$(( 27000 + RANDOM % 2000 ))" --no-pairing --refuse-public --json > "$R/orca-server.log" 2>&1 &
SRV=$!
# shellcheck disable=SC2329 # Polled through wait_for.
ready() { orca status --json > "$R/orca-status.json" 2>/dev/null && jq -e '.result.runtime.reachable == true and .result.runtime.state == "ready"' "$R/orca-status.json" >/dev/null; }
wait_for 40 ready || die "Orca runtime did not become ready"
ok "owned Orca runtime $(jq -r '.result.runtime.runtimeId' "$R/orca-status.json") ready"

STEP=homes
{ git clone -q "$ROOT" "$FM" && git -C "$FM" checkout -q -B main "$(git -C "$ROOT" rev-parse HEAD)"; } || die "could not clone the candidate head"
export FM_HOME=$FM
mkdir -p "$FM/state" "$FM/data" "$FM/config"
git -C "$FM" worktree add -q "$MATE" -b lab-mate || die "could not create the mate home worktree"
FM_SECONDMATE_CHARTER='Lab second mate for a Firstmate wake-delivery test. Never dispatch crew, edit files outside data/wake-log.md, or contact anyone. On launch, run the shell command sleep 100 exactly once and then end your turn. When a Firstmate wake ring arrives, run bin/fm-wake-drain.sh, append one short line per handled event to data/wake-log.md, move each handled parent steering record to the handled/ directory beside it, run the exact WAKE_ACK_REQUIRED command, and end your turn.' \
  FM_SECONDMATE_SCOPE='lab wake test' "$FM/bin/fm-home-seed.sh" mate "$MATE" --no-projects > "$R/seed.log" 2>&1 || die "home seed failed"
ok "parent home $(git -C "$FM" rev-parse --short HEAD) and seeded mate home"

STEP=watcher
# The test plays the parent primary: it drains and acknowledges the parent's own queue.
parent_drain() {
  local err ack
  err=$("$FM/bin/fm-wake-drain.sh" 2>&1 >>"$R/parent-drain.log") || true
  printf '%s\n' "$err" >> "$R/parent-drain.log"
  ack=$(printf '%s\n' "$err" | sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9]*\) --recovery-generation \([A-Za-z0-9._-]*\)$/\1 \2/p' | tail -1)
  [ -z "$ack" ] || "$FM/bin/fm-wake-drain.sh" --ack-through "${ack%% *}" --recovery-generation "${ack#* }" >> "$R/parent-drain.log" 2>&1
}
( while [ ! -e "$R/stop" ]; do "$FM/bin/fm-watch.sh" >> "$R/parent-watch.out" 2>> "$R/parent-watch.err"; parent_drain; sleep 1; done ) &
( last=; while [ ! -e "$R/stop" ]; do b=$(busy); [ "$b" = "$last" ] || { log "busy: $b"; printf '%s\n' "$b" >> "$R/busy-history.log"; last=$b; }; sleep 0.3; done ) &
ok "parent watcher running"

STEP=fixtures
# w1 keeps its pane changing: a live worker that finishes a turn. w2 runs an
# agent-named process under a shell, so its stop leaves a pane with no agent.
printf '#!/bin/bash\nwhile :; do sleep 1; done\n' > "$LAB/fixbin/claude"
chmod 755 "$LAB/fixbin/claude"
mkdir -p "$LAB/crew-w1" "$LAB/crew-w2"
lab_tmux new-session -d -s crew -n fm-w1 "while :; do date +%T; sleep 1; done" || die "could not start fixture worker w1"
lab_tmux new-window -d -t crew -n fm-w2 "bash -c 'while :; do date +%T; sleep 1; done & clock=\$!; $LAB/fixbin/claude; kill \$clock; exec bash --norc'" ||
  die "could not start fixture worker w2"
for w in w1 w2; do
  printf '%s\n' "window=crew:fm-$w" "endpoint_task_id=$w" "worktree=$LAB/crew-$w" "project=$LAB/crew-$w" \
    harness=claude kind=ship mode=no-mistakes yolo=off model=default effort=default > "$MATE/state/$w.meta"
done
wait_for 10 pgrep -f "^/bin/bash $LAB/fixbin/claude" >/dev/null || die "fixture worker w2 agent not found"
W2_PID=$(pgrep -f "^/bin/bash $LAB/fixbin/claude" | head -1)
[ "$(agent_state crew:fm-w2)" = alive ] || die "fixture worker w2 is not seen as a live agent"
ok "fixture workers w1 and w2 running in the mate home"
( last=; lastring=; while [ ! -e "$R/stop" ]; do
    q=$(cat "$MATE/state/.wake-queue" 2>/dev/null); [ "$q" = "$last" ] || { log "queue: $(printf '%s' "$q" | tr '\n' '|')"; printf '%s %s\n---\n' "$(date -u +%T)" "$q" >> "$R/queue-history.log"; last=$q; }
    r=$(cat "$FM/state/.droid-wake-ring-mate" 2>/dev/null); [ "$r" = "$lastring" ] || { log "ring: $r"; printf '%s %s\n' "$(date -u +%T)" "$r" >> "$R/ring-history.log"; lastring=$r; }
    sleep 0.3; done ) &

queued() { grep -q "$1" "$MATE/state/.wake-queue" 2>/dev/null; }
trigger_events() {  # while the launch turn is still busy
  log "event E2 origin=fixture-worker-w2 kind=stop pid=$W2_PID"
  kill "$W2_PID"
  wait_for 10 bash -c "[ \"\$(. '$FM/bin/fm-backend.sh'; fm_backend_source tmux; fm_backend_tmux_agent_state crew:fm-w2)\" = dead ]" ||
    log "E2 backend did not read crew:fm-w2 as dead"
  log "E2 backend verdict crew:fm-w2=$(agent_state crew:fm-w2) crew:fm-w1=$(agent_state crew:fm-w1)"
  wait_for 150 queued 'crew:fm-w2' || log "E2 not queued within 150s"
  log "event E1 origin=fixture-worker-w1 kind=turn-end (worker stays alive)"
  touch "$MATE/state/w1.turn-ended"
  log "event E3 origin=parent-fm-send kind=parent-mail"
  "$FM/bin/fm-send.sh" mate 'LAB-E3: parent mail for the wake test; record it in data/wake-log.md' > "$R/e3-send.out" 2>&1 || log "E3 send exit $?"
  wait_for 90 bash -c "grep -q w1.turn-ended '$MATE/state/.wake-queue' && grep -q parent-mail:001.msg '$MATE/state/.wake-queue'" ||
    log "E1/E3 not queued within 90s"
  log "events queued while the launch turn was $(busy | sed 's/.*state=\([a-z]*\).*event=\([a-z-]*\).*/\1 \2/')"
}

STEP=spawn
"$FM/bin/fm-spawn.sh" mate "$MATE" droid --secondmate --backend orca --model "$MODEL" > "$R/spawn.out" 2>&1 &
SPAWN=$!
wait_for 300 grep -q 'event=user-prompt-submit' "$R/busy-history.log" || die "launch prompt hook never fired"
trigger_events
wait "$SPAWN"; rc=$?
cp "$FM/state/mate.meta" "$R/mate-after-spawn.meta" 2>/dev/null
[ "$rc" -eq 0 ] || die "spawn exited $rc"
TERMINAL=$(meta terminal)
[ -n "$(meta orca_wake_incarnation)" ] && [ -n "$(meta orca_wake_process)" ] || die "spawn reported ready without delivery bindings"
[ "$(prompts)" -eq 1 ] || die "unexpected prompts before the first wake: $(prompts)"
log "usage after launch turn: $(usage)"
TURN_MAX=$(credits)
ok "ready after its own Stop: terminal $TERMINAL incarnation $(meta orca_wake_incarnation) busy_gen $(meta busy_gen)"

STEP=three-events
# shellcheck disable=SC2329 # Polled through wait_for.
three_handled() { [ ! -s "$MATE/state/.wake-queue" ] && [ -e "$FM/state/mate.inbox/handled/001.msg" ] &&
  grep -q 'w1.turn-ended' "$R/queue-history.log" && grep -q 'crew:fm-w2' "$R/queue-history.log" && grep -q 'parent-mail:001.msg' "$R/queue-history.log"; }
wait_for 420 three_handled || die "three events not all handled; queue rows=$(queue_rows) prompts=$(prompts)"
[ "$(prompts)" -eq 2 ] || die "the three events took $(( $(prompts) - 1 )) wake turns instead of one"
log "usage after three-event turn: $(usage)"
spent=$(credits)
[ $(( spent - TURN_MAX )) -le "$TURN_MAX" ] || TURN_MAX=$(( spent - TURN_MAX ))
ok "one wake turn handled E1 (w1 turn end), E2 (w2 stop) and E3 (parent mail 001.msg) and acknowledged them"
lab_tmux kill-window -t crew:fm-w1; lab_tmux kill-window -t crew:fm-w2
rm -f "$MATE/state/w1.meta" "$MATE/state/w2.meta"
log "fixture workers retired after acknowledgement"

STEP=continuity
[ $(( $(credits) + TURN_MAX )) -lt "$CEILING" ] ||
  die "the continuity turn could cross the credit ceiling $CEILING: $(usage)"
log "event E4 origin=parent-fm-send kind=parent-mail (after acknowledgement)"
"$FM/bin/fm-send.sh" mate 'LAB-E4: second parent mail after acknowledgement; record it in data/wake-log.md' > "$R/e4-send.out" 2>&1
# shellcheck disable=SC2329 # Polled through wait_for.
e4_handled() { [ ! -s "$MATE/state/.wake-queue" ] && [ -e "$FM/state/mate.inbox/handled/002.msg" ]; }
wait_for 300 e4_handled || die "E4 not handled; queue rows=$(queue_rows) prompts=$(prompts)"
[ "$(prompts)" -eq 3 ] || die "continuity took an unexpected number of turns: prompts=$(prompts)"
log "usage after continuity turn: $(usage)"
ok "the watcher stayed armed: E4 (parent mail 002.msg) delivered, handled and acknowledged"

STEP=negative-control
sed -i 's/^orca_wake_process=/orca_wake_process=broken-/' "$FM/state/mate.meta"
log "delivery check deliberately broken after readiness: recorded process identity"
"$FM/bin/fm-send.sh" mate 'LAB-E5: must stay pending while delivery is broken' > "$R/e5-send.out" 2>&1
ring_before=$(cat "$FM/state/.droid-wake-ring-mate" 2>/dev/null)
wait_for 90 queued 'parent-mail:003.msg' || die "broken delivery also stopped enqueueing"
sleep 30
if [ "$(cat "$FM/state/.droid-wake-ring-mate" 2>/dev/null)" != "$ring_before" ] || [ "$(prompts)" -ne 3 ]; then
  die "a broken process binding still delivered"
fi
log "assertion 'E5 delivered within 30s' failed as intended; E5 stays pending"
ok "a broken delivery check left E5 pending with no ring and no turn"

STEP=pre-stop-refusal
cp "$FM/state/mate.meta" "$R/meta-before-refusal.meta"
proc_before=$(droid_process "$TERMINAL")
mkdir -p "$MATE/.factory"
printf '{"hooksDisabled": true}\n' > "$MATE/.factory/settings.json"
"$FM/bin/fm-control.sh" mate relaunch --harness droid --model "$MODEL" > "$R/refusal.out" 2>&1; rrc=$?
rm -f "$MATE/.factory/settings.json"
[ "$rrc" -ne 0 ] || die "a relaunch with disabled hooks was admitted"
cmp -s "$R/meta-before-refusal.meta" "$FM/state/mate.meta" || die "the refused relaunch changed the mate record"
[ -n "$proc_before" ] && [ "$proc_before" = "$(droid_process "$TERMINAL")" ] || die "the refused relaunch changed the running mate process"
ok "pre-stop refusal (exit $rrc) left the mate record and Droid process unchanged"

STEP=failed-cutover
touch "$LAB/standin/no-stop"  # read by the replacement inside the Orca terminal
env PATH="$LAB/standin:$PATH" FM_DROID_WAKE_PUBLISH_TIMEOUT=25 \
  "$FM/bin/fm-control.sh" mate relaunch --harness droid --model "$MODEL" > "$R/cutover.out" 2>&1; crc=$?
cp "$FM/state/mate.meta" "$R/meta-after-cutover.meta" 2>/dev/null
[ "$crc" -ne 0 ] || die "a replacement without its own Stop acknowledgement was reported ready"
if grep -q '^orca_wake_' "$FM/state/mate.meta" 2>/dev/null; then die "the failed replacement carries a delivery binding"; fi
[ -f "$MATE/data/charter.md" ] || die "the failed cutover lost the mate home"
queued 'parent-mail:003.msg' || die "the failed cutover lost the pending E5 wake"
TERMINAL=$(meta terminal)
log "usage at end: $(usage)"
ok "authorized cutover with a failed handshake (exit $crc): replacement never deliverable; home and pending E5 wake preserved"
finish 0
