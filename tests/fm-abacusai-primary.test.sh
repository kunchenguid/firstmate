#!/usr/bin/env bash
# Behavior tests for the Abacus AI CLI (abacusai) primary seat:
# bin/fm-abacusai-primary.sh (launch argv, environment, version record,
# refusals), the per-run hook settings it writes (each hook run for real
# against a payload, under a process named abacusai), the rendered Abacus
# supervision protocol and repair line, and the session-lock ancestry.
# No real abacusai runs here; tests/fm-abacusai-primary-live-e2e.test.sh is the
# opt-in live guard and docs/verification/abacusai-primary.md the evidence.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-abacusai-primary)
fm_git_identity fmtest fmtest@example.invalid

CC_BIN=$(command -v cc 2>/dev/null || command -v gcc 2>/dev/null || true)
[ -n "$CC_BIN" ] || fail "a C compiler is required to build the fake abacusai process"
HOSTBIN="$TMP_ROOT/hostbin"
mkdir -p "$HOSTBIN"
cat > "$TMP_ROOT/fake-abacusai.c" <<'C'
#include <errno.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

int main(int argc, char **argv) {
  int status;
  pid_t child;
  if (argc != 3 || strcmp(argv[1], "-c") != 0) return 64;
  child = fork();
  if (child < 0) return 70;
  if (child == 0) {
    execl("/bin/bash", "bash", "-c", argv[2], (char *)0);
    _exit(127);
  }
  while (waitpid(child, &status, 0) < 0) {
    if (errno != EINTR) return 71;
  }
  if (WIFEXITED(status)) return WEXITSTATUS(status);
  if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
  return 72;
}
C
# A process whose name is exactly abacusai, so hook commands run under it see
# the same ancestry a real abacusai gives them.
"$CC_BIN" -o "$HOSTBIN/abacusai" "$TMP_ROOT/fake-abacusai.c" \
  || fail "could not build the fake abacusai process"
FAKE_HOST="$HOSTBIN/abacusai"

# A stand-in executable for the launcher: it answers --version and records its
# working directory, argv, and the environment names the launch boundary owns.
FAKE_EXE="$TMP_ROOT/exe/abacusai"
mkdir -p "$TMP_ROOT/exe"
cat > "$FAKE_EXE" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  [ -n "${FAKE_ABACUS_NOVERSION:-}" ] || printf 'Abacus.AI CLI version %s\n' "${FAKE_ABACUS_VERSION:-2.10.23}"
  exit 0
fi
{
  printf 'cwd=%s\n' "$PWD"
  for a in "$@"; do printf 'arg=%s\n' "$a"; done
  env | sed -n -E 's/^(CLAUDECODE|CLAUDE_CODE_[A-Z_]*|ABACUS_[A-Z_]*|FM_ABACUSAI_PRIMARY_SETTINGS)=/env:\1=/p' | sort
} > "$FAKE_ABACUS_LOG"
SH
chmod +x "$FAKE_EXE"

make_primary() {  # <dir>
  git init -q -b main "$1"
  git -C "$1" commit -q --allow-empty -m init
  : > "$1/AGENTS.md"
  cp -R "$ROOT/bin" "$1/bin"
  mkdir -p "$1/docs" "$1/projects/demo" "$1/data"
  cp -R "$ROOT/docs/supervision-protocols" "$1/docs/supervision-protocols"
}

PRIMARY="$TMP_ROOT/primary"
make_primary "$PRIMARY"
LAUNCHER="$PRIMARY/bin/fm-abacusai-primary.sh"
SETTINGS="$PRIMARY/state/.abacusai-primary-settings.json"
LOG="$TMP_ROOT/launch.log"
ERRF="$TMP_ROOT/launch.err"

# launch [env assignments...] -- [launcher args...]: run the launcher from an
# unrelated directory with Firstmate's task and home variables cleared; sets
# CODE and ERR, and the fake executable writes $LOG.
launch() {
  local envs=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  [ "${1:-}" = -- ] && shift
  rm -f "$LOG"
  (cd "$TMP_ROOT" && env -u FM_TASK_ID -u FM_TASK_INBOX -u FM_HOME -u FM_STATE_OVERRIDE \
    -u FM_ROOT_OVERRIDE -u FM_ABACUSAI_PRIMARY_SETTINGS FM_ABACUSAI_BIN="$FAKE_EXE" \
    FAKE_ABACUS_LOG="$LOG" ${envs[@]+"${envs[@]}"} "$LAUNCHER" "$@" 2>"$ERRF")
  CODE=$?
  ERR=$(cat "$ERRF")
}

args() { sed -n 's/^arg=//p' "$LOG"; }

test_launch_argv_environment_and_records() {
  local prompt last mode
  launch CLAUDECODE=1 CLAUDE_CODE_ENTRYPOINT=cli ABACUS_TRUST_WORKSPACE=1 ABACUS_ORCHESTRATOR_MODE=true \
    -- --permission-mode unsupervised
  [ "$CODE" -eq 0 ] || fail "launch failed ($CODE): $ERR"
  [ -z "$ERR" ] || fail "a verified version must launch without a warning: $ERR"
  assert_contains "$(cat "$LOG")" "cwd=$PRIMARY" 'abacusai must start at the checkout root, where AGENTS.md loads'
  [ "$(args | sed -n 1,4p | tr '\n' ' ')" = "--permission-mode unsupervised --settings $SETTINGS " ] \
    || fail "captain options must come first, then the per-run settings: $(args | tr '\n' ' ')"
  last=$(args | tail -n 1)
  prompt=$(printf '\342\201\243FIRSTMATE_OP: v1 session-start: ')
  case "$last" in
    "$prompt"*'bin/fm-session-start.sh'*'exactly once'*) ;;
    *) fail "the launch prompt must be the marked session-start instruction, got: $last" ;;
  esac
  assert_contains "$(cat "$LOG")" 'env:ABACUS_AUTO_UPDATE=off' 'auto-update must be off for the run'
  assert_contains "$(cat "$LOG")" 'env:ABACUS_ORCHESTRATOR_MODE=true' "the captain's orchestrator choice must pass through"
  assert_contains "$(cat "$LOG")" "env:FM_ABACUSAI_PRIMARY_SETTINGS=$SETTINGS" 'the settings proof variable must be exported'
  assert_not_contains "$(cat "$LOG")" 'env:CLAUDE' 'CLAUDECODE and CLAUDE_CODE_* must not reach abacusai'
  assert_not_contains "$(cat "$LOG")" 'env:ABACUS_TRUST_WORKSPACE' 'an inherited trust override must be unset'
  mode=$(stat -f %Lp "$SETTINGS" 2>/dev/null || stat -c %a "$SETTINGS")
  [ "$mode" = 600 ] || fail "the settings file must be private, got mode $mode"
  [ "$(sed -n 's/^abacusai_version=//p' "$PRIMARY/state/.abacusai-primary")" = 2.10.23 ] \
    || fail "the version record is missing: $(cat "$PRIMARY/state/.abacusai-primary")"
  pass 'the launcher passes captain options, the per-run settings, and the marked prompt, with the launch environment set'
}

test_resume_options_pass_through() {
  launch -- -c
  [ "$CODE" -eq 0 ] || fail "-c launch failed: $ERR"
  [ "$(args | sed -n 1,3p | tr '\n' ' ')" = "-c --settings $SETTINGS " ] || fail "-c must stay first: $(args | tr '\n' ' ')"
  assert_contains "$(args | tail -n 1)" 'FIRSTMATE_OP: v1 session-start' 'a continued session still gets the session-start instruction'
  launch -- --resume abc123
  [ "$(args | sed -n 1,2p | tr '\n' ' ')" = '--resume abc123 ' ] || fail "--resume <id> must pass through: $(args | tr '\n' ' ')"
  pass '-c and --resume <id> pass through ahead of the settings and the session-start instruction'
}

test_relative_executable_survives_the_root_cd() {
  # launch runs from $TMP_ROOT, so exe/abacusai names the fake only there.
  launch FM_ABACUSAI_BIN=exe/abacusai --
  [ "$CODE" -eq 0 ] || fail "a relative FM_ABACUSAI_BIN must launch from the checkout root: $ERR"
  assert_contains "$(cat "$LOG")" "cwd=$PRIMARY" 'the relative executable must run at the checkout root'
  [ "$(sed -n 's/^executable=//p' "$PRIMARY/state/.abacusai-primary")" = "$(cd "$TMP_ROOT/exe" && pwd -P)/abacusai" ] \
    || fail "the record must hold the absolute executable: $(cat "$PRIMARY/state/.abacusai-primary")"
  pass 'a relative FM_ABACUSAI_BIN is resolved against the caller before the launch changes to the checkout root'
}

test_live_guard_resolves_a_relative_executable() {
  # The opt-in live guard runs the launcher from its lab directory. With this
  # fake, the session ends at once, so the guard itself fails; what matters is
  # whether the launcher reached the executable at all.
  local live_log="$TMP_ROOT/live-launch.log" out
  rm -f "$live_log"
  out=$(cd "$TMP_ROOT" && env -u FM_TASK_ID -u FM_TASK_INBOX -u FM_HOME -u FM_LIVE \
    FM_ABACUSAI_PRIMARY_LIVE_E2E=1 FM_ABACUSAI_BIN=exe/abacusai FAKE_ABACUS_LOG="$live_log" \
    bash "$ROOT/tests/fm-abacusai-primary-live-e2e.test.sh" 2>&1)
  [ -s "$live_log" ] || fail "the live guard must launch a relative FM_ABACUSAI_BIN from its lab: $out"
  grep -Eq '^cwd=.*/fm-abacusai-primary-live\.[^/]+/home$' "$live_log" \
    || fail "the live guard must launch at its lab home: $(cat "$live_log")"
  pass 'the live guard resolves a relative FM_ABACUSAI_BIN before it changes to its lab'
}

test_version_mismatch_warns_and_is_recorded() {
  launch FAKE_ABACUS_VERSION=2.10.28 --
  [ "$CODE" -eq 0 ] || fail "an unverified version must still launch: $ERR"
  assert_contains "$ERR" 'abacusai 2.10.28 is not the verified primary version 2.10.23' 'version warning missing'
  [ "$(sed -n 's/^abacusai_version=//p' "$PRIMARY/state/.abacusai-primary")" = 2.10.28 ] || fail 'the record must hold the running version'
  launch FAKE_ABACUS_NOVERSION=1 --
  assert_contains "$ERR" 'abacusai (unreadable) is not the verified primary version' 'unreadable version warning missing'
  pass 'an unverified or unreadable version launches with a warning and is recorded'
}

test_refusals() {
  local wt="$TMP_ROOT/wt"
  rm -f "$PRIMARY/state/.abacusai-primary"
  launch FM_TASK_ID=task-1 --
  [ "$CODE" -eq 1 ] || fail "a task worker must be refused, got $CODE"
  assert_contains "$ERR" 'refusing inside a task worker' 'task-worker refusal message missing'
  [ ! -e "$LOG" ] && [ ! -e "$PRIMARY/state/.abacusai-primary" ] || fail 'a refused launch must not run or record anything'
  launch FM_ABACUSAI_BIN="$TMP_ROOT/missing/abacusai" --
  [ "$CODE" -eq 1 ] && [ ! -e "$LOG" ] || fail "a missing executable must be refused, got $CODE"
  assert_contains "$ERR" 'abacusai not found' 'missing-executable message missing'
  fm_git_worktree "$TMP_ROOT/wt-base" "$wt" fm/abacusai-primary-test
  : > "$wt/AGENTS.md"
  cp -R "$ROOT/bin" "$wt/bin"
  (cd "$TMP_ROOT" && env -u FM_TASK_ID -u FM_HOME FM_ABACUSAI_BIN="$FAKE_EXE" FAKE_ABACUS_LOG="$LOG" \
    "$wt/bin/fm-abacusai-primary.sh" >/dev/null 2>"$ERRF")
  CODE=$?
  [ "$CODE" -eq 1 ] || fail "a linked task worktree must be refused, got $CODE"
  assert_contains "$(cat "$ERRF")" 'is not a firstmate primary root' 'worktree refusal message missing'
  pass 'a task worker, a missing executable, and a linked task worktree are refused before launch'
}

# hook_cmds <event> [matcher]: the settings file's commands for one entry.
hook_cmds() {
  if [ -n "${2:-}" ]; then
    jq -r --arg e "$1" --arg m "$2" '.hooks[$e][] | select(.matcher == $m) | .hooks[].command' "$SETTINGS"
  else
    jq -r --arg e "$1" '.hooks[$e][] | .hooks[].command' "$SETTINGS"
  fi
}

# run_hook <command> <payload>: run one settings command the way abacusai
# does, under a process named abacusai; sets HOOK_CODE and HOOK_ERR.
run_hook() {
  printf '%s' "$2" | (cd "$PRIMARY" && env -u CLAUDECODE -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID \
    -u CURSOR_AGENT -u GEMINI_CLI -u PI_CODING_AGENT -u FM_PI_HARNESS -u FM_OMP_HARNESS -u GROK_AGENT \
    -u FM_TASK_ID -u FM_HOME "$FAKE_HOST" -c "$1") >/dev/null 2>"$TMP_ROOT/hook.err"
  HOOK_CODE=$?
  HOOK_ERR=$(cat "$TMP_ROOT/hook.err")
}

# run_event <event> <matcher> <payload>: run every command of one entry in
# order; sets EVENT_CODES to their exit codes and EVENT_ERR to their stderr.
run_event() {
  local cmd
  EVENT_CODES=
  EVENT_ERR=
  while IFS= read -r cmd; do
    run_hook "$cmd" "$3"
    EVENT_CODES="$EVENT_CODES$HOOK_CODE "
    EVENT_ERR="$EVENT_ERR$HOOK_ERR"
  done < <(hook_cmds "$1" "$2")
}

test_settings_stop_hook_guards_the_turn_end() {
  local stop
  launch --
  [ "$(jq -r '.hooks | keys | join(",")' "$SETTINGS")" = 'PreToolUse,Stop' ] || fail "unexpected hook events: $(jq -c '.hooks | keys' "$SETTINGS")"
  stop=$(jq -cn --arg cwd "$PRIMARY" '{hook_event_name: "Stop", cwd: $cwd, stop_hook_active: false, background_tasks: []}')
  run_event Stop '' "$stop"
  [ "$EVENT_CODES" = '0 ' ] || fail "an empty fleet must let the turn end, got $EVENT_CODES: $EVENT_ERR"
  printf 'window=fixture\n' > "$PRIMARY/state/t1.meta"
  run_event Stop '' "$stop"
  [ "$EVENT_CODES" = '2 ' ] || fail "in-flight work with no watcher must block the stop, got $EVENT_CODES"
  assert_contains "$EVENT_ERR" 'TURN WOULD END BLIND' 'the block must carry the guard banner'
  assert_contains "$EVENT_ERR" 'bin/fm-watch-arm.sh as its own abacusai background task (run_in_background), never shell &' \
    'the banner must carry the Abacus repair line'
  run_event Stop '' "$(printf '%s' "$stop" | jq -c '.stop_hook_active = true')"
  [ "$EVENT_CODES" = '0 ' ] || fail "the continuation's own stop must end the turn, got $EVENT_CODES"
  rm -f "$PRIMARY/state/t1.meta"
  pass 'the Stop hook lets an idle fleet stop, blocks a blind stop once with the Abacus repair line, and ends the continuation'
}

test_settings_pretool_hooks_deny_and_allow() {
  local matcher tool
  launch --
  bash_payload() { jq -cn --arg cwd "$PRIMARY" --arg c "$1" '{hook_event_name: "PreToolUse", cwd: $cwd, tool_name: "Bash", tool_input: {command: $c}}'; }
  file_payload() { jq -cn --arg cwd "$PRIMARY" --arg t "$1" --arg p "$2" '{hook_event_name: "PreToolUse", cwd: $cwd, tool_name: $t, tool_input: {file_path: $p, content: "x"}}'; }
  run_event PreToolUse Bash "$(bash_payload 'cd projects/demo')"
  case "$EVENT_CODES" in *2*) ;; *) fail "cd into a project must be denied, got $EVENT_CODES" ;; esac
  run_event PreToolUse Bash "$(bash_payload 'bin/fm-watch-arm.sh &')"
  case "$EVENT_CODES" in *2*) ;; *) fail "a shell-backgrounded arm must be denied, got $EVENT_CODES" ;; esac
  run_event PreToolUse Bash "$(bash_payload 'ls projects/demo')"
  [ "$EVENT_CODES" = '0 0 ' ] || fail "a read must be allowed by both shell seatbelts, got $EVENT_CODES: $EVENT_ERR"
  run_event PreToolUse 'Write|Edit|MultiEdit|NotebookEdit' "$(file_payload Write "$PRIMARY/projects/demo/NEW.md")"
  [ "$EVENT_CODES" = '2 ' ] || fail "a project write must be denied, got $EVENT_CODES"
  assert_contains "$EVENT_ERR" '[project-write]' 'project-write deny reason missing'
  run_event PreToolUse 'Write|Edit|MultiEdit|NotebookEdit' "$(file_payload Edit projects/demo/README.md)"
  [ "$EVENT_CODES" = '2 ' ] || fail "a relative project edit must be denied, got $EVENT_CODES"
  run_event PreToolUse 'Write|Edit|MultiEdit|NotebookEdit' "$(file_payload Write "$PRIMARY/data/note.md")"
  [ "$EVENT_CODES" = '0 ' ] || fail "a write outside projects/ must be allowed, got $EVENT_CODES: $EVENT_ERR"
  matcher=$(jq -r '.hooks.PreToolUse[] | select(any(.hooks[]; .command | test("fm-project-write-pretool-check"))) | .matcher' "$SETTINGS")
  for tool in Write Edit MultiEdit NotebookEdit; do
    [[ "$tool" =~ ^($matcher)$ ]] || fail "the project-write matcher '$matcher' does not select $tool"
  done
  [[ Read =~ ^($matcher)$ ]] && fail "the project-write matcher '$matcher' selects Read"
  pass 'PreToolUse denies a cd into a project, a backgrounded arm, and a project write, and allows reads and other writes'
}

test_supervision_protocol_and_repair_line() {
  local out
  out=$(FM_HOME="$PRIMARY" "$PRIMARY/bin/fm-supervision-instructions.sh" --harness abacusai)
  assert_contains "$out" 'SUPERVISION OPERATING INSTRUCTIONS - primary harness: abacusai' 'abacusai must render its own block'
  assert_contains "$out" 'Mode: Abacus AI background-notify supervision.' 'abacusai protocol missing'
  assert_contains "$out" 'run_in_background: true' 'the arm must use the abacusai background task'
  assert_contains "$out" 'Stop hooks kept the agent going 8 times in a row, so it stopped anyway.' 'the Stop continuation cap is not described'
  assert_contains "$out" 'after 20 background resumes' 'the automatic-resume pause is not described'
  assert_contains "$out" 'the next wake or typed message resumes work' 'what ends a cap is not described'
  assert_contains "$out" 're-arm exactly one bin/fm-watch-arm.sh abacusai background task' 'ordinary-wake line missing'
  assert_not_contains "$out" 'supervision-host' 'abacusai must not render the supervision host protocol'
  out=$(FM_HOME="$PRIMARY" "$PRIMARY/bin/fm-supervision-instructions.sh" --harness abacusai --repair-line)
  [ "$out" = 'repair missing watcher supervision with bin/fm-watch-arm.sh as its own abacusai background task (run_in_background), never shell &.' ] \
    || fail "unexpected abacusai repair line: $out"
  pass 'the abacusai protocol renders the background arm, both vendor caps, and its own repair line'
}

test_session_lock_records_the_abacusai_process() {
  local out host_pid lock_pid
  mkdir -p "$PRIMARY/state"
  rm -f "$PRIMARY/state/.lock"
  # shellcheck disable=SC2016 # $PPID and $? must expand in the abacusai-named shell.
  out=$(cd "$PRIMARY" && env -u CLAUDECODE -u CLAUDE_PID -u FM_TASK_ID -u FM_HOME "$FAKE_HOST" -c \
    'printf "ppid=%s\n" "$PPID"; bin/fm-harness.sh; bin/fm-lock.sh >/dev/null 2>&1; echo "lock=$?"')
  host_pid=$(printf '%s\n' "$out" | sed -n 's/^ppid=//p')
  assert_contains "$out" $'\nabacusai\n' 'fm-harness.sh must name abacusai from its ancestry'
  assert_contains "$out" 'lock=0' "fm-lock.sh must take the home lock under abacusai: $out"
  lock_pid=$(sed -n 1p "$PRIMARY/state/.lock")
  [ "$lock_pid" = "$host_pid" ] || fail "the lock must record the abacusai process ($host_pid), got $lock_pid"
  rm -f "$PRIMARY/state/.lock"
  pass 'under abacusai, harness detection names it and the home lock records the abacusai process'
}

fm_test_run \
  test_launch_argv_environment_and_records \
  test_resume_options_pass_through \
  test_relative_executable_survives_the_root_cd \
  test_live_guard_resolves_a_relative_executable \
  test_version_mismatch_warns_and_is_recorded \
  test_refusals \
  test_settings_stop_hook_guards_the_turn_end \
  test_settings_pretool_hooks_deny_and_allow \
  test_supervision_protocol_and_repair_line \
  test_session_lock_records_the_abacusai_process
