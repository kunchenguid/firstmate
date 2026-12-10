#!/usr/bin/env bash
# tests/fm-rex-omp-resume-live-e2e.test.sh - the live guard for an omp worker
# on Rex: it keeps its conversation across a Rex server restart, it knows its
# Rex pane, and its tab shows its state
# (live-harness-optin family; docs/rex-backend.md "Automatic restart" and
# "Agent integration").
#
# A real `fm-spawn.sh --scout --backend rex --harness omp` runs in a private
# Rex server, the server is stopped and started, and the guard requires:
#   - the task copy leased durably, with no treehouse process above the agent;
#   - the recorded omp_session_id on the live process;
#   - the worker names its own Rex block from its context, without a command;
#   - with config/rex-status-marks on, the task tab reads "fm-<id>: idle";
#   - on a server with Program Resume: Rex trusts the restart command omp
#     reports under the documented rule, starts the agent again by itself with
#     the task's own Firstmate environment, and a relaunch beside it refuses;
#     a plain omp in another tab (how Firstmate itself runs) restarts too;
#   - on an older server: `fm-control.sh relaunch` reopens the recorded session;
#   - the worker answers from its earlier conversation, and one omp session
#     file holds the turns from before and after the restart.
#
# Run explicitly with FM_REX_OMP_RESUME_LIVE=1. It spends a few model turns on
# FM_REX_OMP_RESUME_MODEL (default openai-codex/gpt-6-luna) and needs omp
# signed in for that model. REX_BIN_DIR selects the Rex build to test.
# Isolation is tests/rex-test-safety.sh's private server and state-changing
# call guard, plus a scratch worktree pool and project. It reads the restarted
# agent's environment from /proc, so a host without /proc skips.
# Refresh docs/verification/runtime-backends.md ("Rex") from this guard's
# output after an omp or Rex upgrade.
# shellcheck disable=SC2329 # the predicate functions run through wait_for
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fm_live_gate opt-in FM_REX_OMP_RESUME_LIVE jq
command -v omp >/dev/null 2>&1 || { echo "skip - omp is not installed"; exit 0; }
command -v treehouse >/dev/null 2>&1 || { echo "skip - treehouse is not installed"; exit 0; }
[ -r /proc/self/environ ] || { echo "skip - this guard reads a process environment from /proc"; exit 0; }
MODEL=${FM_REX_OMP_RESUME_MODEL:-openai-codex/gpt-6-luna}
ID=ompresume$$

finish() {
  # A task's git-hooks directory is read-only, and cleanup removes the tree.
  chmod -R u+w "${REX_TEST_WORK:-/nonexistent}" 2>/dev/null || true
  # The real spawn's per-task temp root and its launch directory, which
  # fm-spawn.sh names from the task id and the hash of this run's private home.
  local home_root='' home_hash=''
  [ -z "${FM_HOME:-}" ] || home_root=$(cd "$FM_HOME" 2>/dev/null && pwd -P) || home_root=
  [ -z "$home_root" ] || home_hash=$(printf '%s' "$home_root" | sha256sum | awk '{print $1}')
  rex_test_cleanup
  rm -rf "/tmp/fm-$ID" 2>/dev/null || true
  [ -z "$home_hash" ] || rm -rf "/tmp/fm-$ID+$home_hash" 2>/dev/null || true
}
fail() {
  printf 'not ok - %s\n' "$1" >&2
  # The server's own resume lines say why it ignored or refused a report.
  grep -i -E 'resum|7577' "${REX_TEST_WORK:-/nonexistent}/server.log" 2>/dev/null | tail -20 | sed 's/^/# server: /' >&2
  finish
  exit 1
}
pass() { printf 'ok - %s\n' "$1"; }
note() { printf '# %s\n' "$1"; }

# shellcheck source=tests/rex-test-safety.sh
. "$ROOT/tests/rex-test-safety.sh"
trap finish EXIT
# With no inherited Git config entries, the task's hooks entry is index 0,
# the one the trust rule below keeps.
unset GIT_CONFIG_COUNT
rex_test_prepare || { rc=$?; [ "$rc" = 1 ] && exit 0; exit "$rc"; }
# shellcheck source=bin/fm-classify-lib.sh
. "$ROOT/bin/fm-classify-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$ROOT/bin/fm-busy-lib.sh"
note "$(rex_test_cli version | head -1), $(omp --version), model $MODEL"

export TREEHOUSE_ROOT=$REX_TEST_WORK/pool
PROJECT=$REX_TEST_WORK/proj
mkdir -p "$TREEHOUSE_ROOT" "$FM_HOME/config" "$FM_HOME/data/$ID" "$FM_HOME/projects"
git init -q -b main "$PROJECT"
git -C "$PROJECT" -c user.email=test@example.com -c user.name=test commit -q --allow-empty -m init
printf 'on\n' >"$FM_HOME/config/rex-omp-resume"
printf 'on\n' >"$FM_HOME/config/rex-status-marks"
touch "$FM_HOME/state/.last-watcher-beat"

PAIR=$(rex_test_new_session ompresume) || fail "could not create the test's own fm-test- session"
read -r SID LAUNCHER <<<"$PAIR"

# --- the trust rule, in force before the worker starts
# A rule loaded after a program started trusts its command but does not keep
# its environment, so the rule goes in first. The bun package of omp reports
# "<bun> <package>/dist/cli.js --restore <file>", and the compiled binary
# "<omp> --restore <file>", both as resolved absolute paths.
PROGRAM_RESUME=0
if rex_test_cli block call -s "$SID" -b "$LAUNCHER" program_resume_records 2>/dev/null | jq -e '.records | type == "array"' >/dev/null 2>&1; then
  PROGRAM_RESUME=1
  OMP_FILE=$(readlink -f "$(command -v omp)")
  case "$OMP_FILE" in
    */node_modules/@oh-my-pi/pi-coding-agent/dist/cli.js)
      command -v bun >/dev/null 2>&1 || fail "omp is a bun package, and bun is not on the PATH"
      PACKAGE_ROOT=${OMP_FILE%%/node_modules/*}
      COMMAND="\"$(readlink -f "$(command -v bun)")\", rex.match.under(\"${PACKAGE_ROOT%/*}\")"
      ;;
    *) COMMAND="\"$OMP_FILE\"" ;;
  esac
  cat >"$REX_TEST_WORK/rex-config.lua" <<EOF
rex.set("resume.trust.omp", {
  command = { $COMMAND, "--restore", rex.match.under("$HOME/.omp") },
  flags = {
    ["--config"] = { "keep", values = 1 },
    ["--auto-approve"] = "keep",
    ["--cwd"] = { "keep", values = 1 },
    ["--model"] = { "keep", values = 1 },
    ["--thinking"] = { "keep", values = 1 },
    ["-e"] = { "keep", values = 1 },
    ["--profile"] = { "keep", values = 1 },
    ["--session-id"] = { "drop", values = 1 },
  },
  env = {
    FM_OMP_HARNESS = "keep", OMP_SKIP_SETUP = "keep", FM_HOME = "keep", FM_TASK_ID = "keep", FM_TASK_INBOX = "keep",
    COMPACT_ADVISER_DISABLE = "keep", LAVISH_AXI_HOST = "keep", DISABLE_AUTOUPDATER = "keep", TRACEPARENT = "keep",
    FM_PUBLIC_FOLLOWUP_PRIMARY_HOME = "keep", FM_TRACE_CONTEXT = "keep", FM_SUPERVISION_MODEL = "keep", GOTMPDIR = "keep",
    GIT_CONFIG_COUNT = "keep", GIT_CONFIG_KEY_0 = "keep", GIT_CONFIG_VALUE_0 = "keep",
    FM_JOB = "keep",
  },
})
EOF
  rex_test_cli config reload >/dev/null 2>&1 || fail "the private server refused the trust rule"
else
  note "this Rex server has no Program Resume; checking the session relaunch only"
fi

"$ROOT/bin/fm-brief.sh" "$ID" "$PROJECT" --scout >/dev/null 2>&1 || fail "the instructions scaffold failed"
TASK_TEXT='This is a connection test. First reply with exactly one word: the letters R-E-A-D-Y joined with no dashes. After that, each time a terminal line says a Firstmate instruction is waiting, read your steering inbox as these instructions describe, do exactly what the message says, and move the message into handled/.'
SPEC_TEXT='Do not write a report and do not append a status line. Use tools only to read and acknowledge inbox messages.'
BRIEF=$(cat "$FM_HOME/data/$ID/brief.md")
BRIEF=${BRIEF/'{TASK}'/$TASK_TEXT}
BRIEF=${BRIEF/'{FIRSTMATE_SPEC}'/$SPEC_TEXT}
printf '%s\n' "$BRIEF" >"$FM_HOME/data/$ID/brief.md"

meta() { sed -n "s/^$1=//p" "$FM_HOME/state/$ID.meta"; }
agent_state() { fm_backend_agent_state rex "$T" 2>/dev/null || true; }
agent_pid() { fm_backend_rex_block_call "$T" process 2>/dev/null | jq -r '.foreground.pid // empty'; }
resume_records() { rex_test_cli block call -s "$SID" -b "$(meta rex_block_id)" program_resume_records 2>/dev/null; }
wait_for() {  # <seconds> <command...>: retry a predicate every second.
  local limit=$1 n=0
  shift
  while [ "$n" -lt "$limit" ]; do
    "$@" && return 0
    n=$((n + 1))
    sleep 1
  done
  return 1
}
state_is() { [ "$(agent_state)" = "$1" ]; }
pane_shows() { fm_backend_capture rex "$T" 200 2>/dev/null | grep -q -- "$1"; }
worker_idle() { [ "$(fm_busy_classify rex "$T" omp "$ID" "$FM_HOME/state" 2>/dev/null | cut -d' ' -f1)" = idle ]; }
steer() { "$ROOT/bin/fm-send.sh" "$ID" "$1" >/dev/null 2>&1 || fail "the steer was not delivered"; }

# --- a real fresh spawn, from a launcher inside the test session
OUT=$(env TERM_PROGRAM=rex REX_BLOCK="$LAUNCHER" REX_SESSION="$SID" FM_SPAWN_NO_GUARD=1 \
  "$ROOT/bin/fm-spawn.sh" "$ID" "$PROJECT" --scout --backend rex --harness omp --model "$MODEL" 2>&1) \
  || fail "fm-spawn failed: $(printf '%s\n' "$OUT" | tail -15)"
T=$(meta window)
SESSION_ID=$(meta omp_session_id)
[ -n "$T" ] && [ -n "$SESSION_ID" ] || fail "the record names no endpoint or no omp session: $(cat "$FM_HOME/state/$ID.meta")"
wait_for 90 state_is alive || fail "the agent never read alive (state $(agent_state))"
PID_BEFORE=$(agent_pid)
ps -o args= -p "$PID_BEFORE" | grep -q -- "--session-id $SESSION_ID" \
  || fail "the live omp does not carry the recorded session id: $(ps -o args= -p "$PID_BEFORE")"
fm_backend_rex_block_call "$T" process | jq -e '[.ancestors[].name] | index("treehouse") | not' >/dev/null \
  || fail "a treehouse process sits above the agent, so Rex would never restart it"
(cd "$PROJECT" && treehouse status 2>&1) | grep -q "held by $ID" || fail "the task copy is not leased durably to the task"
pass "fresh spawn: durable lease, recorded omp session on the live process, agent directly below the shell"

wait_for 180 pane_shows READY || fail "the worker never gave its first reply"
steer 'The secret word is the letters K-U-M-Q-U-A-T joined with no dashes. Remember it. Reply with exactly one word: the letters N-O-T-E-D joined with no dashes.'
wait_for 180 pane_shows NOTED || fail "the worker never answered the steer"
wait_for 60 worker_idle || fail "the worker never came to rest"

# --- the worker knows its Rex pane from its context, as Claude Code does
steer 'Run no command or tool other than the ones that read this inbox message and move it into handled/. Then reply with exactly: BLOCK= followed by the value of REX_BLOCK that your system context gives, or BLOCK=none if it gives none.'
BLOCK_UUID=$(meta rex_block_id)
BLOCK_UUID=${BLOCK_UUID#block:}
wait_for 180 pane_shows "BLOCK=[a-z:]*$BLOCK_UUID" || fail "the worker did not name its Rex block $BLOCK_UUID from its context"
wait_for 60 worker_idle || fail "the worker never came to rest after naming its block"
pass "the worker names its own Rex block from the context its extension adds"

# --- the task tab shows the task and its state
tab_label() {
  rex_test_cli api call -s "$SID" session.view 2>/dev/null \
    | jq -r --arg w "$(meta rex_window_id)" '.windows[]? | select(.window_id == $w) | .label'
}
FM_HOME=$FM_HOME "$ROOT/bin/fm-rex-marks.sh" sync "$ID" || fail "the marks sync failed"
[ "$(tab_label)" = "fm-$ID: idle" ] || fail "the task tab reads '$(tab_label)', not 'fm-$ID: idle'"
pass "the task tab reads fm-$ID: idle"

# --- a plain omp, as Firstmate itself runs, in a tab of its own
if [ "$PROGRAM_RESUME" = 1 ]; then
  mkdir -p "$REX_TEST_WORK/mainhome"
  OUT=$(fm_backend_rex_cli window new -s "$SID" fm-test-main --focus=false --cwd "$REX_TEST_WORK/mainhome" --json) \
    || fail "could not open the plain omp tab"
  MAIN_BID=$(printf '%s' "$OUT" | jq -r '.block_ids[0]')
  MAIN_T=$(fm_backend_rex_target "$SID" "$MAIN_BID")
  fm_backend_rex_send_text_line "$MAIN_T" "OMP_SKIP_SETUP=1 omp --model '$MODEL' 'Reply with exactly one word: the letters P-O-N-G joined with no dashes.'" \
    || fail "could not start the plain omp"
  main_trusted() {
    rex_test_cli block call -s "$SID" -b "$MAIN_BID" program_resume_records 2>/dev/null \
      | jq -e '[.records[]? | select(.chosen == true and .trusted == true and .rule == "omp")] | length > 0' >/dev/null 2>&1
  }
  wait_for 240 main_trusted || fail "Rex does not trust the plain omp's restart command"
fi

# --- Rex trusts the restart command omp reported
if [ "$PROGRAM_RESUME" = 1 ]; then
  trusted() { resume_records | jq -e '[.records[]? | select(.chosen == true and .trusted == true and .rule == "omp")] | length > 0' >/dev/null 2>&1; }
  wait_for 30 trusted || fail "Rex does not trust the restart command under the documented rule: $(resume_records)"
  pass "Rex trusts the restart command omp reports under the documented rule"
fi

# --- the server stop and start
rex_test_stop_server
sleep 1
! kill -0 "$PID_BEFORE" 2>/dev/null || fail "the agent outlived the server stop, so the restart proves nothing"
rex_test_start_server || fail "the private server did not start again"

if [ "$PROGRAM_RESUME" = 1 ]; then
  wait_for 60 state_is alive || fail "Rex did not start the agent again within 60 seconds (state $(agent_state))"
  PID_AFTER=$(agent_pid)
  [ "$PID_AFTER" != "$PID_BEFORE" ] || fail "the agent pid did not change across the restart"
  ps -o args= -p "$PID_AFTER" | grep -q -- '--restore' || fail "the restarted process carries no --restore: $(ps -o args= -p "$PID_AFTER")"
  WANT=$(printf '%s\n' COMPACT_ADVISER_DISABLE=1 "FM_HOME=$FM_HOME" FM_OMP_HARNESS=omp "FM_TASK_ID=$ID" "FM_TASK_INBOX=$FM_HOME/state/$ID.inbox" "GOTMPDIR=/tmp/fm-$ID/gotmp" OMP_SKIP_SETUP=1)
  KEPT=$(tr '\0' '\n' <"/proc/$PID_AFTER/environ" | grep -E '^(COMPACT_ADVISER_DISABLE|FM_OMP_HARNESS|FM_TASK_ID|FM_TASK_INBOX|FM_HOME|GOTMPDIR|OMP_SKIP_SETUP)=' | sort)
  [ "$KEPT" = "$WANT" ] || fail "the restarted process does not hold the task's Firstmate environment: $(printf '%s' "$KEPT" | tr '\n' ' ')"
  tr '\0' '\n' <"/proc/$PID_AFTER/environ" | grep -qx 'GIT_CONFIG_KEY_0=core.hooksPath' \
    || fail "the restarted process lost the task's Git hooks (GIT_CONFIG_KEY_0=core.hooksPath)"
  [ "$(meta window)" = "$T" ] || fail "the record changed its endpoint"
  if OUT=$(FM_SPAWN_NO_GUARD=1 "$ROOT/bin/fm-spawn.sh" "$ID" --relaunch --harness omp 2>&1); then
    fail "a relaunch beside the agent Rex restarted was accepted"
  fi
  pass "Rex started the agent again by itself, with --restore and the task's own Firstmate environment, and a relaunch beside it refused"
  main_back() { ps -o args= -p "$(fm_backend_rex_block_call "$MAIN_T" process 2>/dev/null | jq -r '.foreground.pid // 0')" 2>/dev/null | grep -q -- '--restore'; }
  wait_for 60 main_back || fail "Rex did not start the plain omp again with --restore"
  pass "Rex started the plain omp in its own tab again too, as it would Firstmate itself"
else
  wait_for 20 state_is dead || fail "the block did not come back as a bare shell (state $(agent_state))"
  OUT=$(FM_SPAWN_NO_GUARD=1 "$ROOT/bin/fm-control.sh" "$ID" relaunch --note 'The terminal server restarted. Continue.' 2>&1) \
    || fail "fm-control relaunch failed: $(printf '%s\n' "$OUT" | tail -15)"
  T=$(meta window)
  [ "$(meta omp_session_id)" = "$SESSION_ID" ] || fail "the relaunch changed the session id to '$(meta omp_session_id)'"
  wait_for 90 state_is alive || fail "the relaunched agent never read alive"
  ps -o args= -p "$(agent_pid)" | grep -q -- "--session-id $SESSION_ID" || fail "the relaunched omp does not carry the recorded session id"
  pass "fm-control relaunch after the server restart reopened session $SESSION_ID"
fi

# --- the conversation is the same one
wait_for 120 worker_idle || fail "the worker never came to rest after the restart"
steer 'Which secret word did I ask you to remember earlier? Reply with exactly: WORD= followed by that word, with no space.'
wait_for 240 pane_shows 'WORD=KUMQUAT' || fail "the conversation did not come back: no WORD=KUMQUAT on the pane"
sleep 3
SESSION_FILE=$(find "$HOME/.omp/agent/sessions" -name "*_$SESSION_ID.jsonl" 2>/dev/null | head -1)
{ [ -n "$SESSION_FILE" ] && grep -q NOTED "$SESSION_FILE" && grep -q 'WORD=KUMQUAT' "$SESSION_FILE"; } \
  || fail "no single session file holds the turns from before and after the restart (file '${SESSION_FILE:-none}')"
pass "the worker answered from its earlier conversation, and one session file holds both turns"

rex_test_assert_isolated
exit 0
